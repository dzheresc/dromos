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
                 -group [get_clocks qsfp_refclk] -group $core]
# gt_lane: USRCLK2 = USRCLK / 2 (4-byte internal width) is a BUFG_GT-divided, auto-generated clock of each
# srcclk; the BUFGCE-gated PCS clocks are the same clocks as their USRCLK2. Group each lane with its generated clocks.
foreach c $tx { lappend groups -group [get_clocks -include_generated_clocks $c] }
foreach c $rx { lappend groups -group [get_clocks -include_generated_clocks $c] }
set_clock_groups -name async_all -asynchronous {*}$groups
