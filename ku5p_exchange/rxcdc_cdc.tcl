# rxcdc_cdc.tcl: bus-skew bounds for ex_rxcdc's own async FIFO (0x0010000F, design-owned; eth_cdc.tcl covers only
# the vendored verilog-ethernet FIFOs, and the xpm_fifo_async it replaces carried its own constraints).
#
# Per instance (one per OE lane, ex_core rx[0..1].u_cdc): the write pointer crosses lane RX clock -> core clock as
# Gray (wpg_reg -> rxq_wpg_s1_reg, then rxq_wpg_s2_reg, ASYNC_REG in the RTL) and the read pointer core -> lane RX
# clock (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups -asynchronous, so only set_bus_skew bounds the
# bits against each other: min(source, destination period), as eth_cdc.tcl / rate_cdc.tcl / xpm_cdc_gray. wp_reg /
# rp_reg are in -from defensively: the Gray MSB equals the binary MSB, so synthesis may merge the two registers.
# The LUTRAM data (written in the lane clock, read asynchronously into ex_rx's core-clock logic; review-am, #22):
# a set_max_delay -datapath_only would NOT work here: on an OOC synth of ex_rxcdc with the lane / core clocks in
# set_clock_groups -asynchronous (as the build), the LUTRAM -> core path still reports "Asynchronous Clock Groups"
# (the groups win; xpm_fifo_async's own LUTRAM max delays are ignored the same way). set_bus_skew does apply, so
# the data is bounded RELATIVE TO ITS WRITE POINTER: one bus-skew constraint from {LUTRAM primitives, wpg} to
# {every core-clock endpoint the LUTRAM outputs reach, rxq_wpg_s1}, one core period. A beat is read at least 2
# core cycles after its pointer reaches rxq_wpg_s1, so data arriving within one period of the pointer is stable
# when read. (OOC: 136 data endpoints per lane on a reduced wrapper, skew 1.0 ns, MET.)
# Uses eth_cdc.tcl's ethcdc_skew (fails on a missing path or a source of another clock not in -from).
# Expected: 2 instances x (2 pointer bus skews + 1 data-vs-pointer bus skew) = 6. Source after eth_cdc.tcl, before opt_design.
set rxcdc_n 0
# (names: u_ex/rx[0].u_cdc/..., a '.' before u_cdc, not a '/': match with .* as eth_cdc.tcl does)
foreach c [lsort [get_cells -quiet -hier -regexp {.*u_cdc/rxq_wpg_s1_reg\[0\]}]] {
  set pf [regsub {rxq_wpg_s1_reg\[0\]$} $c ""]
  foreach {src dst} {wpg rxq_wpg_s1 rpg rxq_rpg_s1} {
    set nto [llength [get_cells -quiet "${pf}${dst}_reg[*]"]]
    if {$nto != 7} { error "rxcdc_cdc: ${pf}${dst}: $nto bits, expected 7" }
    set bin [string map {wpg wp rpg rp} $src]
    incr rxcdc_n [ethcdc_skew [list "${pf}${src}_reg[*]" "${pf}${bin}_reg[*]"] "${pf}${dst}_reg[*]" "${pf} ex_rxcdc $src"]
  }
  # the LUTRAM primitives (RAMD64E inside the RAM64M8 macros), the startpoints of the read data
  set mem [get_cells -quiet -hier -regexp -filter {IS_PRIMITIVE && PRIMITIVE_SUBGROUP == LUTRAM} "[ethcdc_re $pf]mem_reg.*"]
  if {![llength $mem]} { error "rxcdc_cdc: ${pf}: no LUTRAM cells (mem_reg*)" }
  set cclk [get_clocks -of_objects [get_pins u_ex/u_mmcm/CLKOUT0]]
  set cper [get_property -min PERIOD $cclk]
  set ends [get_cells -quiet -of_objects [all_fanout -quiet -endpoints_only -flat [get_pins -of_objects $mem -filter {DIRECTION == OUT}]]]
  # every timing endpoint the read data reaches, clocked through ANY clock pin (FFs, RAMB DIN, LUTRAM write
  # data; review-am #22: a C-pin-only clock lookup dropped the BRAM / LUTRAM endpoints). An endpoint without a
  # clock, or of another clock, stops the build instead of being dropped.
  set dends {}
  set memset [dict create]
  foreach c $mem { dict set memset $c 1 }
  set nself 0
  foreach e $ends {
    # the RAM64M8 macro's own cells (RAMH's output is the other RAMDs' write address / data path inside the
    # macro, lane clock): part of the RAM, not a crossing endpoint
    if {[dict exists $memset $e]} { incr nself; continue }
    set ck [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $e -filter {IS_CLOCK}]]
    if {![llength $ck]} { error "rxcdc_cdc: ${pf}: LUTRAM fanout endpoint $e ([get_property REF_NAME $e]) has no clock" }
    if {[lsearch -exact [get_property NAME $ck] [get_property NAME $cclk]] < 0} { error "rxcdc_cdc: ${pf}: LUTRAM fanout endpoint $e on [get_property NAME $ck], not the core clock" }
    lappend dends $e
  }
  if {![llength $dends]} { error "rxcdc_cdc: ${pf}: no core-clock endpoint after the LUTRAM" }
  # RD_REG = 1 (default since 0x00100011): the read data must reach only the output registers q_r (up to 139;
  # synthesis trims unused bits), never ex_rx logic directly
  foreach e $dends {
    if {![regexp {/q_r_reg\[\d+\]$} [get_property NAME $e]]} { error "rxcdc_cdc: ${pf}: LUTRAM read reaches $e, not a q_r register (RD_REG = 1 expected)" }
  }
  set_bus_skew -from [concat $mem [get_cells "${pf}wpg_reg[*]"]] -to [concat $dends [get_cells "${pf}rxq_wpg_s1_reg[*]"]] $cper
  puts "rxcdc_cdc: ${pf}: [llength $mem] LUTRAM cells, [llength $dends] core endpoints ($nself inside the RAM macros skipped): data bus skew vs the write pointer $cper"
  incr rxcdc_n
}
puts "rxcdc_cdc: $rxcdc_n ex_rxcdc constraints (pointer bus skews + LUTRAM data vs pointer bus skew)"
if {$rxcdc_n != 6} { error "rxcdc_cdc: $rxcdc_n ex_rxcdc constraints, expected 6 (register names changed?)" }
