# cdc_gate.tcl: report_cdc Critical clock pairs, sourced by build.tcl after route (also usable on a routed dcp:
#   open_checkpoint build/routed.dcp; source cdc_gate.tcl). Counts the real "Critical <source> <destination>" pair
# rows of the report_cdc summary (the old line regexp let \s span newlines and matched about every other row).
# Every Critical pair must be on the allow-list, else GATE FAIL:
#   - sys_clk -> each GT user clock, user_clk -> sys_clk: present since before 0x0010000F (reset / config
#     signals into the GT wizards and the PCIe block), unchanged;
#   - rxf2* -> clk_mmcm (lanes 1 / 2 RX into the core, since 0x00100012): ex_rxcdc's async-read LUTRAM, which
#     report_cdc does not recognise as a FIFO; allowed only if every Critical detail row of the pair starts at
#     u_cdc/mem_reg (its data paths are checked by the RXCDC DATA gate).
# Sets cdc_npairs / cdc_nunexp and prints "CDC PAIRS".
set cdc_s [report_cdc -return_string]
set cdc_npairs 0;  set cdc_nunexp 0;  set cdc_nrx 0
foreach l [split $cdc_s "\n"] {
  if {![regexp {^Critical\s+(\S+)\s+(\S+)\s} $l -> src dst]} { continue }
  incr cdc_npairs
  set ok 0
  if {$src eq "sys_clk" && [regexp {userclk_(rx|tx)} $dst]} { set ok 1 }
  if {$src eq "user_clk" && $dst eq "sys_clk"} { set ok 1 }
  if {[string match rxf2* $src] && $dst eq "clk_mmcm"} {
    set d [report_cdc -details -return_string -from [get_clocks $src] -to [get_clocks $dst]]
    set nrow 0;  set nbad 0
    foreach r [split $d "\n"] {
      if {![regexp {^\s*\d+\s+CDC-\d+\s+Critical\s} $r]} { continue }
      incr nrow
      if {![regexp {\su_ex/rx\[\d\]\.u_cdc/mem_reg\S*\s} $r]} { incr nbad;  if {$nbad <= 3} { puts "CDC PAIRS: $src -> $dst unexpected row: [string trim $r]" } }
    }
    puts "CDC PAIRS: $src -> $dst: $nrow Critical rows, $nbad not from ex_rxcdc's LUTRAM"
    if {$nrow > 0 && $nbad == 0} { set ok 1;  incr cdc_nrx }
  }
  if {!$ok} { incr cdc_nunexp;  puts "CDC PAIRS: UNEXPECTED Critical pair $src -> $dst" }
}
puts "CDC PAIRS: $cdc_npairs Critical clock pairs ($cdc_nrx ex_rxcdc), $cdc_nunexp unexpected"
