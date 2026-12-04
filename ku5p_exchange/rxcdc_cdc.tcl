# rxcdc_cdc.tcl: bus-skew bounds for ex_rxcdc's own async FIFO (0x0010000F, design-owned; eth_cdc.tcl covers only
# the vendored verilog-ethernet FIFOs, and the xpm_fifo_async it replaces carried its own constraints).
#
# Per instance (one per OE lane, ex_core rx[0..1].u_cdc): the write pointer crosses lane RX clock -> core clock as
# Gray (wpg_reg -> rxq_wpg_s1_reg, then rxq_wpg_s2_reg, ASYNC_REG in the RTL) and the read pointer core -> lane RX
# clock (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups -asynchronous, so only set_bus_skew bounds the
# bits against each other: min(source, destination period), as eth_cdc.tcl / rate_cdc.tcl / xpm_cdc_gray. wp_reg /
# rp_reg are in -from defensively: the Gray MSB equals the binary MSB, so synthesis may merge the two registers.
# The LUTRAM data (written in the lane clock, read asynchronously into ex_rx's core-clock logic): set_max_delay
# -datapath_only one core period from the RAM cells (review-am, #22). It is read at least 2 core cycles after its
# write pointer leaves the lane side, so one period keeps the data ahead of the pointer with margin. Unlike a
# max_delay between two FFs of grouped clocks, this one is not ignored under set_clock_groups -asynchronous: checked
# on the 0x0010000F routed dcp (an axis_async_fifo LUTRAM: the path then reports "MaxDelay Path 6.400ns
# -datapath_only", report_exceptions -ignored does not list it); the build log prints the exception per lane.
# Uses eth_cdc.tcl's ethcdc_skew (fails on a missing path or a source of another clock not in -from).
# Expected: 2 instances x (2 pointers + 1 data max_delay) = 6. Source after eth_cdc.tcl, before opt_design.
set rxcdc_n 0
foreach c [lsort [get_cells -quiet -hier -regexp {(.*/)?u_cdc/rxq_wpg_s1_reg\[0\]}]] {
  set pf [regsub {rxq_wpg_s1_reg\[0\]$} $c ""]
  foreach {src dst} {wpg rxq_wpg_s1 rpg rxq_rpg_s1} {
    set nto [llength [get_cells -quiet "${pf}${dst}_reg[*]"]]
    if {$nto != 7} { error "rxcdc_cdc: ${pf}${dst}: $nto bits, expected 7" }
    set bin [string map {wpg wp rpg rp} $src]
    incr rxcdc_n [ethcdc_skew [list "${pf}${src}_reg[*]" "${pf}${bin}_reg[*]"] "${pf}${dst}_reg[*]" "${pf} ex_rxcdc $src"]
  }
  # the LUTRAM primitives (RAMD64E inside the RAM64M8 macros), the startpoints of the read data
  set mem [get_cells -quiet -hier -filter "NAME =~ ${pf}mem_reg* && IS_PRIMITIVE && PRIMITIVE_SUBGROUP == LUTRAM"]
  if {![llength $mem]} { error "rxcdc_cdc: ${pf}: no LUTRAM cells (mem_reg*)" }
  set cper [get_property -min PERIOD [get_clocks -of_objects [get_pins u_ex/u_mmcm/CLKOUT0]]]
  set_max_delay -datapath_only -from $mem $cper
  puts "rxcdc_cdc: ${pf}: [llength $mem] LUTRAM cells, set_max_delay -datapath_only $cper"
  incr rxcdc_n
}
puts "rxcdc_cdc: $rxcdc_n ex_rxcdc constraints (pointer bus skew + LUTRAM data max delay)"
if {$rxcdc_n != 6} { error "rxcdc_cdc: $rxcdc_n ex_rxcdc constraints, expected 6 (register names changed?)" }
