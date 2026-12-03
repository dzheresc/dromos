#!/usr/bin/env python3
# Writes build_gate.tcl next to build.tcl: build.tcl plus clocking gates for the SFP A buffer bypass (tx-k7-gtll),
# as ku5p_exchange's build_gate.py. Always regenerate from the current build.tcl. The gates:
#   after opt_design  GT CLOCK CHECK: SFP A's GTXE2 (gt0_gtx10g_ll_i) TXUSRCLK / TXUSRCLK2 are driven by the TX MMCM's
#                     two BUFGs (eth/u_txmmcm/u_b0, u_b1), whose MMCM input is one BUFG fed by that same GTXE2's
#                     TXOUTCLK (the TX delay aligner's loop); RXUSRCLK / RXUSRCLK2 by eth/rxclk[0].u_mmcm's BUFGs,
#                     whose input BUFG is fed by its RXOUTCLK. SFP B's GTXE2 shares the TX BUFGs.
#   after place       MAXSKEW: every report_pulse_width -max_skew row >= 0 (build/maxskew_place.rpt).
#   after route       CLOCK INTERACTION: no "unsafe" / "No Common" row (all crossings in async groups or
#                     constrained), and exactly one clock on SFP A's TXOUTCLK.
# Usage, pinned to node 1:
#   python3 build_gate.py && numactl --cpunodebind=1 --membind=1 /opt/Xilinx/Vivado/2024.2/bin/vivado -mode batch \
#     -nojournal -log build_build.log -source build_gate.tcl
#   then: grep -E '^(GATE|GT CLOCK|MAXSKEW CHECK|CLOCK INTERACTION|ERROR|BUILD DONE)' build_build.log
import os
d = os.path.dirname(os.path.abspath(__file__))
s = open(os.path.join(d, 'build.tcl')).read()

opt = '\nopt_design\n'
assert s.count(opt) == 1
s = s.replace(opt, r'''
opt_design
proc gate_drv_cell {pin} {
  set n [get_nets -top_net_of_hierarchical_group -of_objects [get_pins $pin]]
  set p [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == OUT}]
  if {[llength $p] != 1} { error "GATE FAIL: GT CLOCK CHECK: $pin has [llength $p] drivers ($p)" }
  return [get_cells -of_objects $p]
}
proc gate_gt_clocks {} {
  set ga [get_cells -hier -filter {REF_NAME == GTXE2_CHANNEL && NAME =~ *gt0_gtx10g_ll_i*}]
  set gb [get_cells -hier -filter {REF_NAME == GTXE2_CHANNEL && NAME =~ *gt0_gtx10g_i*}]
  if {[llength $ga] != 1 || [llength $gb] != 1} { error "GATE FAIL: GT CLOCK CHECK: SFP A/B GTXE2 count [llength $ga]/[llength $gb]" }
  foreach {pin want} {TXUSRCLK eth/u_txmmcm/u_b0 TXUSRCLK2 eth/u_txmmcm/u_b1
                      RXUSRCLK eth/rxclk[0].u_mmcm/u_b0 RXUSRCLK2 eth/rxclk[0].u_mmcm/u_b1} {
    set c [gate_drv_cell $ga/$pin]
    if {$c ne $want} { error "GATE FAIL: GT CLOCK CHECK: $ga/$pin driven by $c, want $want" }
  }
  foreach pin {TXUSRCLK TXUSRCLK2} want {eth/u_txmmcm/u_b0 eth/u_txmmcm/u_b1} {
    set c [gate_drv_cell $gb/$pin]
    if {$c ne $want} { error "GATE FAIL: GT CLOCK CHECK: $gb/$pin driven by $c, want $want" }
  }
  foreach {mmcm bufg src} [list eth/u_txmmcm/u_mmcm eth/u_txoutbufg $ga/TXOUTCLK \
                                {eth/rxclk[0].u_mmcm/u_mmcm} {eth/rxclk[0].u_bufg} $ga/RXOUTCLK] {
    set c [gate_drv_cell $mmcm/CLKIN1]
    if {$c ne $bufg} { error "GATE FAIL: GT CLOCK CHECK: $mmcm/CLKIN1 driven by $c, want $bufg" }
    set n [get_nets -top_net_of_hierarchical_group -of_objects [get_pins $bufg/I]]
    set p [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == OUT}]
    if {$p ne $src} { error "GATE FAIL: GT CLOCK CHECK: $bufg/I driven by $p, want $src" }
  }
  puts "GT CLOCK CHECK ok: SFP A TX/RX user clocks from its own TXOUTCLK / RXOUTCLK through BUFG + MMCM + BUFGs"
}
gate_gt_clocks
''')

pl = '\nplace_design {*}[envdir PLACE_DIRECTIVE ExtraTimingOpt]\n'
assert s.count(pl) == 1
s = s.replace(pl, pl + r'''set msr [report_pulse_width -max_skew -return_string]
set msbad 0
foreach l [split $msr "\n"] {
  if {[regexp {Max Skew} $l] && [regexp {\s(-?[0-9.]+)\s+\S+\s+\S+$} $l m sl]} {
    puts "MAXSKEW MARGIN $sl [lindex $l end]"
    if {$sl < 0.0} { incr msbad; puts "MAXSKEW BELOW 0 $l" }
  }
}
puts "MAXSKEW CHECK after place: $msbad below limit"
report_pulse_width -max_skew -file $d/build/maxskew_place.rpt
if {$msbad} { error "GATE FAIL: $msbad Max Skew margins below 0 after place_design (build/maxskew_place.rpt)" }
''')

wb = '\nwrite_bitstream -force build/top.bit\n'
assert s.count(wb) == 1
s = s.replace(wb, r'''
set cir [report_clock_interaction -return_string]
set cibad 0
foreach l [split $cir "\n"] {
  if {[regexp {unsafe|No Common Clock} $l]} { incr cibad; puts "CLOCK INTERACTION BAD $l" }
}
set txo [get_clocks -quiet -of_objects [get_pins -hier -filter {NAME =~ *gt0_gtx10g_ll_i*gtxe2_i/TXOUTCLK}]]
if {[llength $txo] != 1} { incr cibad; puts "CLOCK INTERACTION BAD: SFP A TXOUTCLK clocks: $txo" }
puts "CLOCK INTERACTION: $cibad unsafe rows"
if {$cibad} { error "GATE FAIL: $cibad unsafe clock interactions (report_clock_interaction)" }
write_bitstream -force build/top.bit
''')
open(os.path.join(d, 'build_gate.tcl'), 'w').write(s)
print('wrote', os.path.join(d, 'build_gate.tcl'))
