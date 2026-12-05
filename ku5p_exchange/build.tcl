# ku5p_exchange non-project build (run gen_ip.tcl once first, and package the HLS engine:
#   (cd hls/match_engine && NODE=0 ./run.sh csynth && NODE=0 ./run.sh package)):
#   vivado -mode batch -source build.tcl [-tclargs [dual] [noleds]]
#   dual:   also drive the second flash of a dual QSPI pair (SPI_BUSWIDTH 8; not on this board)
#   noleds: leave the six user LEDs undriven
# env NENG=1|2 (default 2): the single match engine or the per-symbol engines (doc/symeng.md).
# Outputs: build/top.bit, build/top.ltx, and the flash image(s) build/top*.bin
# (write_cfgmem; with dual, build/top_primary.bin and build/top_secondary.bin).
# env: ALLOW_TIMING_FAIL=1 writes the bitstream even if timing fails (bring-up only; BUILD DONE then
# says TIMING FAILED (overridden)). Earlier outputs are deleted at the start.
set d [file normalize [file dirname [info script]]]
cd $d
file mkdir build
# no image of an earlier build may survive a failed (or gated) one
file delete -force {*}[glob -nocomplain build/top.bit build/top.ltx build/top*.bin build/top*.prm]
set dual [expr {[lsearch $argv dual] >= 0}]
set leds [expr {[lsearch $argv noleds] < 0}]
create_project -in_memory -part xcku5p-ffvb676-1-e
read_ip [list $d/ip/pcie_ku/pcie_ku.xci $d/ip/jtag_axi_m/jtag_axi_m.xci $d/ip/gty10g_full/gty10g_full.xci $d/ip/gty10g_ch/gty10g_ch.xci $d/ip/gty10g_ll_ch/gty10g_ll_ch.xci]
set part [get_property PART [lindex [get_ips pcie_ku] 0]]
if {$part ne "" && $part ne [get_property PART [current_project]]} { set_property PART $part [current_project] }
# the HLS matching engine(s) from their IP catalog packages. env NENG (default 2, doc/symeng.md): 2 = per-symbol
# engines match_engine_e0 / _e1 (packaged by ME_NENG=2 ME_ENG=0|1 ./run.sh csynth / package); 1 = the single engine
set neng [expr {[info exists env(NENG)] ? $env(NENG) : 2}]
if {$neng ni {1 2}} { error "NENG must be 1 or 2" }
puts "NENG $neng"
file mkdir $d/ip
if {$neng == 1} {
  set hls_ip $d/hls/match_engine/work/hls/impl/ip
  if {![file exists $hls_ip/component.xml]} { error "HLS IP not packaged: $hls_ip" }
  set_property ip_repo_paths $hls_ip [current_project]
  update_ip_catalog
  create_ip -vlnv xilinx.com:hls:match_engine:1.0 -module_name match_engine_0 -dir $d/ip -force
} else {
  set repos {}
  foreach e {0 1} {
    set r $d/hls/match_engine/work_n2e$e/hls/impl/ip
    if {![file exists $r/component.xml]} { error "HLS IP not packaged: $r (ME_NENG=2 ME_ENG=$e ./run.sh package)" }
    lappend repos $r
  }
  set_property ip_repo_paths $repos [current_project]
  update_ip_catalog
  foreach e {0 1} { create_ip -vlnv xilinx.com:hls:match_engine_e$e:1.0 -module_name match_engine_e$e -dir $d/ip -force }
}
set_property generate_synth_checkpoint false [get_files *.xci]
generate_target all [get_ips]
read_verilog [concat [glob $d/rtl/*.v] [glob $d/rtl/verilog-ethernet/*.v]]
read_verilog -sv [glob $d/rtl/*.vh]
set_property file_type {Verilog Header} [get_files $d/rtl/*.vh]   ;# only ours: IP headers are read-only
read_xdc $d/top.xdc
if {$dual} { read_xdc $d/dual_qspi.xdc }
set defs [list EX_HLS_IP EX_NENG=$neng]
if {$dual} { lappend defs DUAL_QSPI }
if {$leds} { lappend defs BOARD_LEDS }
set sargs [list -top top -generic LANES=8 -generic DATA_W=256 -include_dirs $d/rtl]
foreach v $defs { lappend sargs -verilog_define $v }
synth_design {*}$sargs
source $d/clock_groups.tcl
# verilog-ethernet CDC constraints: R3's shared eth_cdc.tcl (byte-identical copy, k7_trader/eth_cdc.tcl on
# tx-ethcdc-xdc 95bcaa9, sha256 c398b72a...), after synth_design, before opt_design
source $d/eth_cdc.tcl
# qsfp10g's own Gray crossings (rate_meter), design-owned, in the same style (uses eth_cdc.tcl's ethcdc_skew)
source $d/rate_cdc.tcl
# ex_rxcdc's own async FIFO pointers (0x0010000F), same style
source $d/rxcdc_cdc.tcl
opt_design
# low-latency GT lanes: USRCLK / USRCLK2 / fabric /2 BUFG_GTs share one CLR net per direction (else error)
set d_keep $d
source $d/gt_clr_check.tcl
if {$d ne $d_keep} { error "build.tcl: \$d changed by gt_clr_check.tcl: $d" }
place_design
phys_opt_design
route_design
# routed checkpoint: lets constraint changes (eth_cdc.tcl) be checked without a rebuild:
#   open_checkpoint build/routed.dcp; source eth_cdc.tcl; report_bus_skew; report_exceptions -ignored
write_checkpoint -force build/routed.dcp
report_timing_summary -file build/timing.rpt
report_utilization -file build/util.rpt
report_clocks -file build/clocks.rpt
report_drc -file build/drc.rpt
report_bus_skew -file build/bus_skew.rpt
report_cdc -details -file build/cdc.rpt
report_exceptions -ignored -file build/exceptions_ignored.rpt
set bs [report_bus_skew -return_string]
set nviol [regexp -all {VIOLATED} $bs]
source $d/cdc_gate.tcl
puts "CDC CHECK: bus skew violations $nviol, report_cdc Critical pairs $cdc_npairs, unexpected $cdc_nunexp (build/bus_skew.rpt, build/cdc.rpt)"
if {$cdc_nunexp > 0} { error "GATE FAIL: CDC CHECK: $cdc_nunexp unexpected report_cdc Critical clock pairs (build/cdc.rpt)" }
if {$nviol > 0} { error "CDC CHECK: $nviol bus skew violations (build/bus_skew.rpt)" }
if {[regexp {No bus skew paths found} $bs]} { error "CDC CHECK: a set_bus_skew constraint has no paths (build/bus_skew.rpt)" }
# RXCDC DATA gate (review-am, #22; template: k7_trader build.tcl f6333e5): ex_rxcdc's LUTRAM is written in the lane RX
# clock and read asynchronously into the core clock, in async clock groups (a set_max_delay there is ignored; a
# data-vs-pointer bus skew over its endpoints stalled the route). Per lane, every path from the LUTRAM cells must have a
# data path delay below one core period: a beat is first used two core edges after its write pointer is captured in
# rxq_wpg_s1. -nworst 4 per endpoint; hitting the path cap, finding no path, or a delay >= the period is a GATE FAIL.
set rxcap 200000
set rxng 0
foreach rxs [lsort [get_cells -quiet -hier -regexp {.*u_cdc/rxq_wpg_s1_reg\[0\]}]] {
  set rxpf [regsub {rxq_wpg_s1_reg\[0\]$} [get_property NAME $rxs] ""]
  # (the LUTRAM macros may sit at the top level after implementation, without the "u_ex/" prefix: ku5p-symeng 236bf7a)
  set rxpl [regsub {^u_ex/} $rxpf ""]
  set rxm [get_cells -quiet -hier -regexp -filter {IS_PRIMITIVE && (PRIMITIVE_GROUP == DMEM || PRIMITIVE_SUBGROUP == LUTRAM)} "(u_ex/)?[ethcdc_re $rxpl]mem_reg.*"]
  if {![llength $rxm]} { error "GATE FAIL: RXCDC DATA: ${rxpf}: no LUTRAM cells" }
  # review-am (e9e1f9c): every LUTRAM cell named rx[N].u_cdc/mem_reg*, under any hierarchy, must be in the set checked
  # below (the names moved once: ku5p-symeng 236bf7a). A mismatch is a GATE FAIL, not a smaller set checked silently.
  set rxall [get_cells -quiet -hier -regexp -filter {IS_PRIMITIVE && (PRIMITIVE_GROUP == DMEM || PRIMITIVE_SUBGROUP == LUTRAM)} ".*[ethcdc_re $rxpl]mem_reg.*"]
  # absolute floor (review-am): ex_rxcdc's 64 x 139 LUTRAM is 180 primitive cells per lane (RAM64M8 + its RAMD64E); a
  # rename that drops "mem_reg" altogether would otherwise match 0 = 0. Update it with ex_rxcdc's depth / width.
  if {[llength $rxm] < 180} { error "GATE FAIL: RXCDC DATA: ${rxpf}: [llength $rxm] LUTRAM cells, expected at least 180" }
  if {[llength $rxall] != [llength $rxm]} {
    error "GATE FAIL: RXCDC DATA: ${rxpf}: [llength $rxm] LUTRAM cells matched, [llength $rxall] named *[string trimright $rxpl /]/mem_reg* in the design"
  }
  set rxper [get_property -min PERIOD [get_clocks -of_objects [get_pins -of_objects $rxs -filter {IS_CLOCK}]]]
  set rxp [get_timing_paths -quiet -from $rxm -max_paths $rxcap -nworst 4]
  if {![llength $rxp]} { error "GATE FAIL: RXCDC DATA: ${rxpf}: no timing paths from the LUTRAM" }
  if {[llength $rxp] >= $rxcap} { error "GATE FAIL: RXCDC DATA: ${rxpf}: $rxcap paths (the cap): some may be unchecked" }
  set rxw 0.0;  set rxwp {}
  foreach p $rxp {
    set dd [get_property DATAPATH_DELAY $p]
    if {![string is double -strict $dd]} { error "GATE FAIL: RXCDC DATA: ${rxpf}: no DATAPATH_DELAY on $p" }
    if {$dd > $rxw} { set rxw $dd;  set rxwp $p }
  }
  set f [open build/rxcdc_data_$rxng.rpt w]; puts $f [report_timing -of_objects $rxwp -return_string]; close $f
  puts "RXCDC DATA: ${rxpf}: [llength $rxp] paths from [llength $rxm] LUTRAM cells, worst data path delay $rxw ns (limit $rxper): [get_property ENDPOINT_PIN $rxwp]"
  if {$rxw >= $rxper} { error "GATE FAIL: RXCDC DATA: ${rxpf}: data path delay $rxw >= core period $rxper (build/rxcdc_data_$rxng.rpt)" }
  incr rxng
}
if {$rxng != 2} { error "GATE FAIL: RXCDC DATA: $rxng ex_rxcdc instances checked, expected 2" }
# Timing gate: no bitstream unless every timing constraint is met (setup, hold, recovery/removal,
# pulse width: report_timing_summary's own verdict) and WNS/WHS are numbers, unless
# ALLOW_TIMING_FAIL=1 (exactly "1"; bring-up only: the run then says so, also on BUILD DONE).
set tsum [report_timing_summary -no_detailed_paths -return_string]
set wns [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]]
set whs [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]
set tmet [regexp {All user specified timing constraints are met} $tsum]
set tnum [expr {[string is double -strict $wns] && [string is double -strict $whs]}]
puts "TIMING WNS $wns WHS $whs, constraints [expr {$tmet ? {met} : {NOT met}}]"
set tnote ""
if {!$tnum || !$tmet || $wns < 0 || $whs < 0} {
  set why [expr {$tnum ? "WNS $wns, WHS $whs, constraints [expr {$tmet ? {met} : {NOT met (incl. pulse width)}}]" : "no timing numbers (unconstrained?)"}]
  if {[info exists env(ALLOW_TIMING_FAIL)] && $env(ALLOW_TIMING_FAIL) eq "1"} {
    puts "WARNING timing FAILED ($why): bitstream written anyway because ALLOW_TIMING_FAIL=1"
    set tnote "  TIMING FAILED (overridden)"
  } else {
    error "timing FAILED ($why): no bitstream (see build/timing.rpt; ALLOW_TIMING_FAIL=1 overrides)"
  }
}
set fp [open build/pins.txt w]
foreach p [lsort [get_ports]] { puts $fp "$p [get_property PACKAGE_PIN $p]" }
close $fp
if {$dual} {
  set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 8 [current_design]
} else {
  set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
}
write_bitstream -force build/top.bit
write_debug_probes -force build/top.ltx
# Flash image(s) for fpgaflash (board flash: MT25QU128, 16 MB).
if {$dual} {
  write_cfgmem -force -format bin -size 32 -interface SPIx8 -loadbit "up 0x0 build/top.bit" build/top.bin
} else {
  write_cfgmem -force -format bin -size 16 -interface SPIx4 -loadbit "up 0x0 build/top.bit" build/top.bin
}
# image size vs the MultiBoot update slot (ku5p_10g README, MultiBoot, v2 layout with
# the ku5p_pcie golden: 0x500000-0xFFFFFF, 11534336 bytes)
# MultiBoot is shelved (images are loaded over JTAG), so this is a report, not a gate.
set sz [file size build/top.bin]
if {$sz > 11534336} {
  puts "SIZE WARNING: build/top.bin is $sz bytes, [expr {$sz - 11534336}] over the (shelved) MultiBoot update slot 11534336"
} else {
  puts "SIZE: $sz bytes, [expr {11534336 - $sz}] spare in the (shelved) MultiBoot update slot 11534336"
}
puts "BUILD DONE  part $part  dual $dual  WNS $wns  WHS $whs$tnote"
