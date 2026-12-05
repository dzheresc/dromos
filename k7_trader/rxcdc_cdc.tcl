# rxcdc_cdc.tcl: constraints for tr_rxcdc (trader_port's RX crossing since 0x0011000D, design-owned; eth_cdc.tcl
# covers only the vendored verilog-ethernet FIFOs), after ku5p_exchange/rxcdc_cdc.tcl (b5e8b65).
#
# One instance (port_tr/g_rxq.u_rxq; a '.' in the generate name, so matched with .*):
#  - pointers: the write pointer crosses MAC RX clock -> TX PCS clock as Gray (wpg_reg -> rxq_wpg_s1_reg, then
#    rxq_wpg_s2_reg) and the read pointer back (rpg_reg -> rxq_rpg_s1_reg). All clocks are in set_clock_groups
#    -asynchronous, so only set_bus_skew bounds the bits against each other: min(source, destination period), as
#    eth_cdc.tcl. wp_reg / rp_reg are in -from defensively (the Gray MSB equals the binary MSB).
#  - the LUTRAM data (written in the RX clock, read asynchronously into trader_port's / tr_shell's TX PCS clock logic) is
#    not constrained here: set_max_delay -datapath_only is IGNORED between async clock groups, and a data-vs-pointer
#    set_bus_skew over its ~4200 endpoints risked stalling the route (review-am S1, #23; the KU5P's stalled). build.tcl
#    checks it after route instead (RXCDC DATA gate: every path from the LUTRAM below one core period).
#  - rxq_wrst_s1/s2 (wr_rst into the core clock): a plain 2-flop sync, ASYNC_REG in the RTL.
# Uses eth_cdc.tcl's ethcdc_skew / ethcdc_re. Expected: 2 pointer bus skews. Source
# after eth_cdc.tcl, before opt_design.
set rxcdc_n 0
foreach c [lsort [get_cells -quiet -hier -regexp {.*u_rxq/rxq_wpg_s1_reg\[0\]}]] {
  set pf [regsub {rxq_wpg_s1_reg\[0\]$} $c ""]
  foreach {src dst} {wpg rxq_wpg_s1 rpg rxq_rpg_s1} {
    set nto [llength [get_cells -quiet "${pf}${dst}_reg[*]"]]
    if {$nto != 6} { error "rxcdc_cdc: ${pf}${dst}: $nto bits, expected 6" }
    set bin [string map {wpg wp rpg rp} $src]
    incr rxcdc_n [ethcdc_skew [list "${pf}${src}_reg[*]" "${pf}${bin}_reg[*]"] "${pf}${dst}_reg[*]" "${pf} tr_rxcdc $src"]
  }
}
puts "rxcdc_cdc: $rxcdc_n tr_rxcdc pointer bus-skew constraints"
if {$rxcdc_n != 2} { error "rxcdc_cdc: $rxcdc_n tr_rxcdc constraints, expected 2 (register names changed?)" }
