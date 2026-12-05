# rxcdc_cdc.tcl: constraints for tr_rxcdc (trader_port's RX crossing since 0x0011000D, design-owned; eth_cdc.tcl
# covers only the vendored verilog-ethernet FIFOs), after ku5p_exchange/rxcdc_cdc.tcl (b5e8b65).
#
# One instance (port_tr/g_rxq.u_rxq; a '.' in the generate name, so matched with .*):
#  - pointers: the write pointer crosses MAC RX clock -> TX PCS clock as Gray (wpg_reg -> rxq_wpg_s1_reg, then
#    rxq_wpg_s2_reg) and the read pointer back (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups
#    -asynchronous, so only set_bus_skew bounds the bits against each other: min(source, destination period), as
#    eth_cdc.tcl. wp_reg / rp_reg are in -from defensively (the Gray MSB equals the binary MSB).
#  - the LUTRAM data (written in the RX clock, read asynchronously into trader_port's / tr_shell's TX PCS clock logic):
#    set_max_delay -datapath_only is IGNORED between clocks in set_clock_groups -asynchronous (eth_cdc.tcl header; it
#    does not show in report_exceptions -ignored either), so the data is bounded RELATIVE TO ITS WRITE POINTER: one
#    set_bus_skew from {LUTRAM primitives, wpg} to {every TX PCS clock endpoint the LUTRAM outputs reach, rxq_wpg_s1},
#    one core period. A beat is first used (captured by a core endpoint) at the second core edge after the edge
#    that took its pointer into rxq_wpg_s1 (s1 -> s2, the not-empty compare after s2, used), so
#    data that arrives within one period of the pointer settles a full period before it is used. The endpoints' clocks are taken from any
#    clock pin (IS_CLOCK: FF C, LUTRAM WCLK, BRAM CLKARDCLK/CLKBWRCLK, SRL CLK, DSP CLK), not only pins named C, so
#    no RAM endpoint drops out; an endpoint without a clock, or of another clock, stops the build.
#  - rxq_wrst_s1/s2 (wr_rst into the core clock, asserted asynchronously): ASYNC_REG in the RTL; false path to their
#    preset pins.
# Uses eth_cdc.tcl's ethcdc_skew / ethcdc_re. Expected: 2 pointer bus skews + 1 data-vs-pointer bus skew = 3. Source
# after eth_cdc.tcl, before opt_design.
set rxcdc_n 0
proc rxcdc_anyclk {cell} {
  return [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $cell -filter {IS_CLOCK}]]
}
foreach c [lsort [get_cells -quiet -hier -regexp {.*u_rxq/rxq_wpg_s1_reg\[0\]}]] {
  set pf [regsub {rxq_wpg_s1_reg\[0\]$} $c ""]
  foreach {src dst} {wpg rxq_wpg_s1 rpg rxq_rpg_s1} {
    set nto [llength [get_cells -quiet "${pf}${dst}_reg[*]"]]
    if {$nto != 6} { error "rxcdc_cdc: ${pf}${dst}: $nto bits, expected 6" }
    set bin [string map {wpg wp rpg rp} $src]
    incr rxcdc_n [ethcdc_skew [list "${pf}${src}_reg[*]" "${pf}${bin}_reg[*]"] "${pf}${dst}_reg[*]" "${pf} tr_rxcdc $src"]
  }
  # the LUTRAM cells (7-series: RAMD32 inside the RAM32M macros, PRIMITIVE_GROUP DMEM), the startpoints of the read data
  set mem [get_cells -quiet -hier -regexp -filter {IS_PRIMITIVE && PRIMITIVE_GROUP == DMEM} "[ethcdc_re $pf]mem_reg.*"]
  if {![llength $mem]} { error "rxcdc_cdc: ${pf}: no LUTRAM cells (mem_reg*)" }
  set cclk [ethcdc_clk [get_cells "${pf}rxq_wpg_s1_reg[0]"]]
  set cname [get_property NAME $cclk]
  set cper [get_property -min PERIOD $cclk]
  set ends [get_cells -quiet -of_objects [all_fanout -quiet -endpoints_only -flat [get_pins -of_objects $mem -filter {DIRECTION == OUT}]]]
  set dends {}
  set mset [dict create]
  foreach m $mem { dict set mset $m 1 }
  foreach e $ends {
    # (the LUTRAM cells themselves show up in their own fanout: they are the sources, RX clock)
    if {[dict exists $mset $e]} { continue }
    if {![get_property IS_SEQUENTIAL $e] && [get_property PRIMITIVE_GROUP $e] ni {DMEM BMEM}} { continue }
    set ck [rxcdc_anyclk $e]
    if {![llength $ck]} { error "rxcdc_cdc: ${pf}: endpoint $e after the LUTRAM has no clock" }
    if {[lsearch -exact [get_property NAME $ck] $cname] < 0} { error "rxcdc_cdc: ${pf}: endpoint $e after the LUTRAM is on [get_property NAME $ck], not $cname" }
    lappend dends $e
  }
  if {![llength $dends]} { error "rxcdc_cdc: ${pf}: no core-clock endpoint after the LUTRAM" }
  set_bus_skew -from [concat $mem [get_cells "${pf}wpg_reg[*]"]] -to [concat $dends [get_cells "${pf}rxq_wpg_s1_reg[*]"]] $cper
  set nram [llength [filter $dends {PRIMITIVE_GROUP == DMEM || PRIMITIVE_GROUP == BMEM}]]
  puts "rxcdc_cdc: ${pf}: [llength $mem] LUTRAM cells, [llength $dends] $cname endpoints ($nram RAM): data bus skew vs the write pointer $cper"
  incr rxcdc_n
  set rp [get_pins -quiet -of_objects [get_cells -quiet "${pf}rxq_wrst_s*_reg"] -filter {IS_PRESET || IS_CLEAR}]
  if {![llength $rp]} { error "rxcdc_cdc: ${pf}: no rxq_wrst preset pins" }
  set_false_path -to $rp
}
puts "rxcdc_cdc: $rxcdc_n tr_rxcdc constraints (pointer bus skews + LUTRAM data vs pointer bus skew)"
if {$rxcdc_n != 3} { error "rxcdc_cdc: $rxcdc_n tr_rxcdc constraints, expected 3 (register names changed?)" }
