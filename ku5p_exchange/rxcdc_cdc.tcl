# rxcdc_cdc.tcl: bus-skew bounds for ex_rxcdc's own async FIFO (0x0010000F, design-owned; eth_cdc.tcl covers only
# the vendored verilog-ethernet FIFOs, and the xpm_fifo_async it replaces carried its own constraints).
#
# Per instance (one per OE lane, ex_core rx[0..1].u_cdc): the write pointer crosses lane RX clock -> core clock as
# Gray (wpg_reg -> rxq_wpg_s1_reg, then rxq_wpg_s2_reg, ASYNC_REG in the RTL) and the read pointer core -> lane RX
# clock (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups -asynchronous, so only set_bus_skew bounds the
# bits against each other: min(source, destination period), as eth_cdc.tcl / rate_cdc.tcl / xpm_cdc_gray. wp_reg /
# rp_reg are in -from defensively: the Gray MSB equals the binary MSB, so synthesis may merge the two registers.
# The LUTRAM data (written in the lane clock, read asynchronously into ex_rx's core-clock logic) is NOT constrained
# here: a set_max_delay is overridden by the async clock groups, and a data-vs-pointer set_bus_skew over its ~1400
# endpoints per lane stalled route_design (0x00100010, b5e8b65). build.tcl's RXCDC DATA gate checks it after route
# instead: every path from the LUTRAM cells must have a data path delay below one core period (a beat is first used
# two core edges after its write pointer is captured in rxq_wpg_s1).
# Uses eth_cdc.tcl's ethcdc_skew (fails on a missing path or a source of another clock not in -from).
# Expected: 2 instances x 2 pointer bus skews = 4. Source after eth_cdc.tcl, before opt_design.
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
}
puts "rxcdc_cdc: $rxcdc_n ex_rxcdc pointer bus-skew constraints"
if {$rxcdc_n != 4} { error "rxcdc_cdc: $rxcdc_n ex_rxcdc constraints, expected 4 (register names changed?)" }
