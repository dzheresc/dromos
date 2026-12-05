# rxcdc_cdc.tcl: constraints for tr_rxcdc (trader_port's RX crossing since 0x0011000D, design-owned; eth_cdc.tcl
# covers only the vendored verilog-ethernet FIFOs), after ku5p_exchange/rxcdc_cdc.tcl.
#
# One instance (port_tr/g_rxq.u_rxq):
#  - the write pointer crosses MAC RX clock -> TX PCS clock as Gray (wpg_reg -> rxq_wpg_s1_reg, then rxq_wpg_s2_reg)
#    and the read pointer back (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups -asynchronous, so only
#    set_bus_skew bounds the bits against each other: min(source, destination period), as eth_cdc.tcl. wp_reg / rp_reg
#    are in -from defensively (the Gray MSB equals the binary MSB, synthesis may merge the two).
#  - the LUTRAM data (written in the RX clock, read asynchronously into trader_port's and tr_shell's TX PCS clock
#    logic): set_max_delay -datapath_only one TX PCS clock period from the RAM cells. A beat is read at least 2 core
#    cycles after its write pointer leaves the RX side, so one period keeps the data ahead of the pointer with margin.
#    This exception applies under set_clock_groups -asynchronous (checked on KU5P 0x0010000F, a LUTRAM startpoint).
#  - rxq_wrst_s1/s2 (wr_rst into the core clock, asserted asynchronously): ASYNC_REG in the RTL; false path to their
#    preset pins.
# Uses eth_cdc.tcl's ethcdc_skew. Expected: 2 pointer bus skews + 1 data max delay = 3. Source after eth_cdc.tcl,
# before opt_design.
set rxcdc_n 0
foreach c [lsort [get_cells -quiet -hier -regexp {.*u_rxq/rxq_wpg_s1_reg\[0\]}]] {
  set pf [regsub {rxq_wpg_s1_reg\[0\]$} $c ""]
  foreach {src dst} {wpg rxq_wpg_s1 rpg rxq_rpg_s1} {
    set bin [string map {wpg wp rpg rp} $src]
    incr rxcdc_n [ethcdc_skew [list "${pf}${src}_reg[*]" "${pf}${bin}_reg[*]"] "${pf}${dst}_reg[*]" "${pf} tr_rxcdc $src"]
  }
  # the LUTRAM cells (7-series: RAM32M / RAMD32, PRIMITIVE_GROUP DMEM), the startpoints of the read data
  set mem [get_cells -quiet -hier -filter "NAME =~ ${pf}mem_reg* && IS_PRIMITIVE && PRIMITIVE_GROUP == DMEM"]
  if {![llength $mem]} { error "rxcdc_cdc: ${pf}: no LUTRAM cells (mem_reg*)" }
  set cper [get_property -min PERIOD [ethcdc_clk [get_cells "${pf}rxq_wpg_s1_reg[0]"]]]
  set_max_delay -datapath_only -from $mem $cper
  puts "rxcdc_cdc: ${pf}: [llength $mem] LUTRAM cells, set_max_delay -datapath_only $cper"
  incr rxcdc_n
  set rp [get_pins -quiet -of_objects [get_cells -quiet "${pf}rxq_wrst_s*_reg"] -filter {IS_PRESET || IS_CLEAR}]
  if {![llength $rp]} { error "rxcdc_cdc: ${pf}: no rxq_wrst preset pins" }
  set_false_path -to $rp
}
puts "rxcdc_cdc: $rxcdc_n tr_rxcdc constraints (pointer bus skew + LUTRAM data max delay)"
if {$rxcdc_n != 3} { error "rxcdc_cdc: $rxcdc_n tr_rxcdc constraints, expected 3 (register names changed?)" }
