# gt_lane low-latency lanes: each GT's USRCLK / USRCLK2 BUFG_GTs (in the wizard) and the fabric's third /2 BUFG_GT
# (qsfp10g.v llck.u_txf / u_rxf) must leave every PMA reset on the same edge: their CLR pins must be driven by one
# net (one driver pin; after place, one BUFG_GT_SYNC). Separate CLR nets can release the /2 dividers a source cycle
# apart: USRCLK2 and the fabric copy in anti-phase, which STA (one clock) does not see. Sourced by build.tcl after
# opt_design; also works on a routed checkpoint. Errors out unless every low-latency lane and direction checks.
# Everything runs inside procs: no globals (a loop variable named d once overwrote build.tcl's project dir $d).
proc gtclr_driver {bufg} {
  set n [get_nets -top_net_of_hierarchical_group -of_objects [get_pins $bufg/CLR]]
  return [get_pins -quiet -leaf -of_objects $n -filter {DIRECTION == OUT}]
}
proc gtclr_check {} {
  set gtclr_ok 0
  set gtclr_bad 0
  foreach f [get_cells -quiet -hier -filter {REF_NAME == BUFG_GT && (NAME =~ qsfp/*llck.u_txf || NAME =~ qsfp/*llck.u_rxf)}] {
    set dir [expr {[string match *u_txf $f] ? "TX" : "RX"}]
    set lane [lindex [split $f /] 1]
    set gt [get_cells -hier -filter "REF_NAME == GTYE4_CHANNEL && NAME =~ qsfp/$lane/*"]
    if {[llength $gt] != 1} { error "GT CLR CHECK: $f: [llength $gt] GTYE4_CHANNELs in qsfp/$lane" }
    set bufs [list $f]
    foreach p [list ${dir}USRCLK ${dir}USRCLK2] {
      set d [get_pins -quiet -leaf -of_objects [get_nets -top_net_of_hierarchical_group -of_objects [get_pins $gt/$p]] -filter {DIRECTION == OUT}]
      set c [get_cells -quiet -of_objects $d]
      if {[llength $c] != 1 || [get_property REF_NAME $c] ne "BUFG_GT"} { error "GT CLR CHECK: $gt/$p not driven by one BUFG_GT ($d)" }
      lappend bufs $c
    }
    set drv [lsort -unique [lmap b $bufs {gtclr_driver $b}]]
    if {[llength $drv] == 1 && $drv ne ""} {
      incr gtclr_ok
      puts "GT CLR CHECK ok $lane $dir: 3 BUFG_GT CLRs from $drv"
    } else {
      incr gtclr_bad
      puts "GT CLR CHECK BAD $lane $dir: CLR drivers $drv ($bufs)"
    }
  }
  if {$gtclr_bad || $gtclr_ok == 0} { error "GT CLR CHECK FAIL: $gtclr_bad lane directions with split CLR nets, $gtclr_ok ok" }
  puts "GT CLR CHECK: $gtclr_ok low-latency lane directions share one CLR net"
}
gtclr_check
