# cdc_gate.tcl: report_cdc Critical clock pairs, sourced by build.tcl after route (also usable on a routed dcp:
#   open_checkpoint build/routed.dcp; source cdc_gate.tcl). Counts the real "Critical <source> <destination>" pair
# rows of the report_cdc summary (the old line regexp let \s span newlines and matched about every other row), opens
# each pair's detail rows and checks EVERY Critical row's Source and Destination pins against the allow-list entry
# of its pair. A pair with no entry, a pair without Critical rows in its details, or any row whose pins do not match
# is unexpected: GATE FAIL in build.tcl. Allow-list ({source clock glob} {destination clock regexp} {source pin
# regexp} {destination pin regexp} name), the pin regexps anchored to the whole field:
#   - sys_clk -> the 8 GT user clocks: qsfp10g's lane polarity flops into the GTYE4 (RX|TX)POLARITY pins
#     (quasi-static configuration, present since before 0x0010000F);
#   - user_clk -> sys_clk: the PCIe register qctrl into qsfp10g's control flops (quasi-static, same);
#   - rxf2* -> clk_mmcm (lanes 1 / 2 RX into the core, since 0x00100012): ex_rxcdc's async-read LUTRAM into ex_rx,
#     which report_cdc does not recognise as a FIFO (its data paths are checked by the RXCDC DATA gate). The LUTRAM
#     macros may come out of implementation at the top level ("rx[0].u_cdc/mem_reg..." without "u_ex/": seen in the
#     ku5p-symeng build 236bf7a), so the source pattern takes either name.
# Sets cdc_npairs / cdc_nunexp and prints "CDC PAIRS" lines (per pair: Critical rows, and the summary).
set cdc_allow {
  {sys_clk  {userclk_(rx|tx)}  {qsfp/ln\[\d\]\.(rx|tx)pol_r_reg/C}  {qsfp/ln\[\d\]\.u_lane/\S*/(RX|TX)POLARITY}  gt-polarity}
  {user_clk {^sys_clk$}        {qctrl_reg\[\d+\]/C}  {qsfp/(ctl_s1_reg\[\d+\]|ln\[\d\]\.(rxpol_r|txpol_r|diff_r|lb_r)_reg(\[\d+\])?)/D}  qctrl}
  {rxf2*    {^clk_mmcm$}       {(u_ex/)?rx\[\d\]\.u_cdc/mem_reg\S*}  {u_ex/fe\[\d\]\.u/\S+}  ex_rxcdc-lutram}
}
set cdc_npairs 0;  set cdc_nunexp 0;  set cdc_sum {}
foreach l [split [report_cdc -return_string] "\n"] {
  if {![regexp {^Critical\s+(\S+)\s+(\S+)\s} $l -> src dst]} { continue }
  incr cdc_npairs
  set ent {}
  foreach a $cdc_allow { if {[string match [lindex $a 0] $src] && [regexp [lindex $a 1] $dst]} { set ent $a;  break } }
  set nrow 0;  set nbad 0
  if {[llength $ent]} {
    foreach r [split [report_cdc -details -return_string -from [get_clocks $src] -to [get_clocks $dst]] "\n"] {
      if {![regexp {^\s*\d+\s+CDC-\d+\s+Critical\s} $r]} { continue }
      incr nrow
      set w [regexp -all -inline {\S+} $r]
      set sp [lindex $w end-1];  set dp [lindex $w end]
      if {![regexp "^[lindex $ent 2]\$" $sp] || ![regexp "^[lindex $ent 3]\$" $dp]} {
        incr nbad;  if {$nbad <= 3} { puts "CDC PAIRS: $src -> $dst: row not on the allow-list ([lindex $ent 4]): $sp -> $dp" }
      }
    }
  }
  set ok [expr {[llength $ent] && $nrow > 0 && $nbad == 0}]
  puts "CDC PAIRS: $src -> $dst: $nrow Critical rows, [expr {[llength $ent] ? [lindex $ent 4] : {no allow-list entry}}], $nbad foreign[expr {$ok ? {} : {  UNEXPECTED}}]"
  lappend cdc_sum "$src->$dst:$nrow"
  if {!$ok} { incr cdc_nunexp }
}
puts "CDC PAIRS: $cdc_npairs Critical clock pairs, $cdc_nunexp unexpected; rows per pair: [join $cdc_sum {, }]"
