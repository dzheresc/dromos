#!/usr/bin/env python3
# Writes build_gate.tcl next to build.tcl: build.tcl plus a Max Skew gate right after place_design (tx-ex-gtll).
# The gate prints every GTYE4 / PCIe Max Skew margin ("MAXSKEW MARGIN ...") and stops the build ("GATE FAIL ...")
# if a QSFP GT USRCLK / USRCLK2 pair is below +0.2 ns or any other row is negative; build/maxskew_place.rpt.
# Always regenerate from the current build.tcl (a stale copy once missed an IP). Usage, pinned to node 1:
#   python3 build_gate.py && source /opt/Xilinx/Vivado/2024.2/settings64.sh && \
#   numactl --cpunodebind=1 --membind=1 vivado -mode batch -nojournal -log build_build.log -source build_gate.tcl
#   then: grep -E '^(GATE FAIL|ERROR)' build_build.log   (echoed Tcl lines start with '#': do not match them)
import os
d = os.path.dirname(os.path.abspath(__file__))
s = open(os.path.join(d, 'build.tcl')).read()
o = 'set d [file normalize [file dirname [info script]]]'
assert s.count(o) == 1
o2 = '\nplace_design\n'
assert s.count(o2) == 1
s = s.replace(o2, '''\nplace_design
set msr [report_pulse_width -max_skew -return_string]
set msbad 0
foreach l [split $msr "\\n"] {
  if {[regexp {Max Skew} $l] && [regexp {\\s(-?[0-9.]+)\\s+\\S+\\s+\\S+$} $l m sl]} {
    puts "MAXSKEW MARGIN $sl [lindex $l end-1] [lindex [split [lindex $l end] /] end]"
    set lim [expr {[string match *qsfp/* $l] ? 0.2 : 0.0}]
    if {$sl < $lim} { incr msbad; puts "MAXSKEW BELOW $lim $l" }
  }
}
puts "MAXSKEW CHECK after place: $msbad below limit"
report_pulse_width -max_skew -file $d/build/maxskew_place.rpt
if {$msbad} { error "GATE FAIL: $msbad Max Skew margins below limit after place_design (build/maxskew_place.rpt)" }
''')
open(os.path.join(d, 'build_gate.tcl'), 'w').write(s)
print('wrote', os.path.join(d, 'build_gate.tcl'))
