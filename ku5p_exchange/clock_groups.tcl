# Sourced by build.tcl after synth_design (the GT user clocks are auto-derived and only exist from then on).
# All domains are asynchronous to each other. Crossings are 2-flop syncs, gray-coded counters (rate_meter)
# and reset synchronizers. The GT user clocks are generated from qsfp_refclk, so they need their own groups:
# each RX clock is recovered from its own link partner.
set tx [get_clocks -quiet -filter {NAME =~ gtwiz_userclk_tx_srcclk_out*}]
set rx [lsort [get_clocks -quiet -filter {NAME =~ gtwiz_userclk_rx_srcclk_out*}]]
puts "CLOCKS tx: $tx"
puts "CLOCKS rx: $rx"
if {[llength $tx] != 4 || [llength $rx] != 4} { error "expected 4 TX and 4 RX GT user clocks" }
# ku5p_exchange: the core clock (MMCM from the QSFP oscillator) is its own group, and every lane
# TX clock too: they have no fixed phase to each other (separate TXOUTCLK dividers) and the shell
# crosses between each of them and the core clock in async FIFOs / Gray counters.
set core [get_clocks -of_objects [get_pins u_ex/u_mmcm/CLKOUT0]]
puts "CLOCKS core: $core"
if {[llength $core] != 1} { error "core clock not found" }
set groups [list -group [get_clocks cfgmclk] -group [get_clocks -include_generated_clocks pcie_refclk] \
                 -group [get_clocks qsfp_refclk] -group [get_clocks sys_clk] -group $core]
# gt_lane: USRCLK2 = USRCLK / 2 (4-byte internal width) is a BUFG_GT-divided, auto-generated clock of each
# srcclk; the BUFGCE-gated PCS clocks are the same clocks as their USRCLK2. Group each lane with its generated clocks.
foreach c $tx { lappend groups -group [get_clocks -include_generated_clocks $c] }
foreach c $rx { lappend groups -group [get_clocks -include_generated_clocks $c] }
set_clock_groups -name async_all -asynchronous {*}$groups

# gt_lane low-latency lanes (4-byte internal width): each GT gets USRCLK and USRCLK2 from two BUFG_GTs, which must arrive skew-matched
# (GTYE4 Max Skew RXUSRCLK2-RXUSRCLK / TXUSRCLK2-TXUSRCLK, 1.14 ns). The gated PCS BUFGCE loads USRCLK2, and
# without a group the placer split the RX pair on lanes 1 and 3 (2.55 ns skew). One CLOCK_DELAY_GROUP per pair.
set ngrp 0
foreach dir {tx rx} {
  foreach u [get_cells -hier -filter "REF_NAME == BUFG_GT && NAME =~ qsfp/*_${dir}_main.bufg_gt_usrclk_inst"] {
    set u2 [get_cells -quiet [string map {bufg_gt_usrclk_inst bufg_gt_usrclk2_inst} $u]]
    if {[llength $u2] != 1} { continue }   ;# buffered lane: USRCLK2 = USRCLK, one BUFG_GT
    set nets [get_nets -of_objects [get_pins [list $u/O $u2/O]]]
    set_property CLOCK_DELAY_GROUP gtusr_${dir}_$ngrp $nets
    puts "CLOCK_DELAY_GROUP gtusr_${dir}_$ngrp: $nets"
    incr ngrp
  }
}
set npair [llength [get_cells -quiet -hier -filter {REF_NAME == BUFG_GT && NAME =~ qsfp/*_main.bufg_gt_usrclk2_inst}]]
if {$ngrp != $npair || $ngrp == 0} { error "GT USRCLK pairs: grouped $ngrp, USRCLK2 BUFG_GTs $npair" }

