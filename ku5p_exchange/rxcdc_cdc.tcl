# rxcdc_cdc.tcl: bus-skew bounds for ex_rxcdc's own async FIFO (0x0010000F, design-owned; eth_cdc.tcl covers only
# the vendored verilog-ethernet FIFOs, and the xpm_fifo_async it replaces carried its own constraints).
#
# Per instance (one per OE lane, ex_core rx[0..1].u_cdc): the write pointer crosses lane RX clock -> core clock as
# Gray (wpg_reg -> rxq_wpg_s1_reg, then rxq_wpg_s2_reg, ASYNC_REG in the RTL) and the read pointer core -> lane RX
# clock (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups -asynchronous, so only set_bus_skew bounds the
# bits against each other: min(source, destination period), as eth_cdc.tcl / rate_cdc.tcl / xpm_cdc_gray. wp_reg /
# rp_reg are in -from defensively: the Gray MSB equals the binary MSB, so synthesis may merge the two registers.
# The LUTRAM data (written in the lane clock, read asynchronously in the core clock) is not constrained, as the RAM
# of every axis_async_fifo here: it is read at least 2 core cycles after its write pointer leaves the lane side.
# Uses eth_cdc.tcl's ethcdc_skew (fails on a missing path or a source of another clock not in -from).
# Expected: 2 instances x 2 pointers = 4. Source after eth_cdc.tcl, before opt_design.
set rxcdc_n 0
foreach c [lsort [get_cells -quiet -hier -regexp {(.*/)?u_cdc/rxq_wpg_s1_reg\[0\]}]] {
  set pf [regsub {rxq_wpg_s1_reg\[0\]$} $c ""]
  foreach {src dst} {wpg rxq_wpg_s1 rpg rxq_rpg_s1} {
    set nto [llength [get_cells -quiet "${pf}${dst}_reg[*]"]]
    if {$nto != 7} { error "rxcdc_cdc: ${pf}${dst}: $nto bits, expected 7" }
    set bin [string map {wpg wp rpg rp} $src]
    incr rxcdc_n [ethcdc_skew [list "${pf}${src}_reg[*]" "${pf}${bin}_reg[*]"] "${pf}${dst}_reg[*]" "${pf} ex_rxcdc $src"]
  }
}
puts "rxcdc_cdc: $rxcdc_n ex_rxcdc pointer bus-skew constraints"
if {$rxcdc_n != 4} { error "rxcdc_cdc: $rxcdc_n ex_rxcdc crossings constrained, expected 4 (register names changed?)" }
