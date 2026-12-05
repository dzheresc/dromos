# Non-project build: vivado -mode batch -source build.tcl   (Vivado 2024.2)
# env: TRADER_PORT=A|B (default A); STRAT=rtl|hls|stub, the strategy core (default rtl: tr_strat_rtl; hls needs
#      hls/strategy/run.sh csynth first); ALLOW_TIMING_FAIL=1 writes a bitstream even if timing fails (bring-up only);
#      PLACE_DIRECTIVE / ROUTE_DIRECTIVE: Vivado directives for place_design / route_design
#      (default ExtraTimingOpt / AggressiveExplore; "Default" = Vivado's default);
#      RXCDC_RDREG=1 registers tr_rxcdc's output (top RXCDC_RDREG; +1 core cycle on the RX crossing, the timing /
#      route-runtime fallback: the LUTRAM data bus skew then ends on ~80 registers instead of ~4200 tr_shell endpoints)
# ip/*.xci started as copies from k7_cap (2017.4) and were upgraded by upgrade_ip.tcl.
set d [file normalize [file dirname [info script]]]
cd $d
file mkdir build
# no image of an earlier build may survive a failed (or gated) one
file delete -force build/top.bit build/top.bin build/top.ltx build/top.prm
create_project -in_memory -part xc7k325tffg676-2
read_ip [list $d/ip/gtx10g/gtx10g.xci $d/ip/gtx10g_ll/gtx10g_ll.xci $d/ip/status_vio/status_vio.xci \
              $d/ip/pcie_x4/pcie_x4.xci $d/ip/jtag_axi_m/jtag_axi_m.xci]
set_property generate_synth_checkpoint false [get_files *.xci]
generate_target all [get_ips]
# the strategy core: STRAT=rtl (tr_strat_rtl, default), hls (generate it first with hls/strategy/run.sh csynth), stub
set strat [expr {[info exists env(STRAT)] ? $env(STRAT) : "rtl"}]
if {$strat ni {rtl hls stub}} { error "STRAT must be rtl, hls or stub" }
set sc [dict get {rtl 2 hls 1 stub 0} $strat]
set hv {}
if {$strat eq "hls"} {
  set hv [glob -nocomplain $d/hls/strategy/work/hls/syn/verilog/*.v]
  if {[llength $hv] == 0} { error "no HLS core: run hls/strategy/run.sh csynth first" }
}
puts "STRAT $strat (tr_shell HLS_CORE $sc)"
# tr_strat_hls.v instantiates the HLS core's `strategy`: read it only with that core
set rv [lsearch -all -inline -not [glob $d/rtl/*.v] *tr_strat_hls.v]
if {$strat eq "hls"} { lappend rv $d/rtl/tr_strat_hls.v }
read_verilog [concat $rv [glob $d/rtl/verilog-ethernet/*.v] $hv]
read_xdc $d/top.xdc
# TRADER_PORT=A|B in the environment picks the cage that carries the trader (default A)
set tp [expr {[info exists env(TRADER_PORT)] ? $env(TRADER_PORT) : "A"}]
if {$tp ni {A B}} { error "TRADER_PORT must be A or B" }
puts "TRADER_PORT $tp"
set rr [expr {[info exists env(RXCDC_RDREG)] ? $env(RXCDC_RDREG) : 0}]
if {$rr ni {0 1}} { error "RXCDC_RDREG must be 0 or 1" }
puts "RXCDC_RDREG $rr"
synth_design -top top -include_dirs $d/rtl -generic TRADER_PORT=\"$tp\" -generic STRAT_CORE=$sc -generic RXCDC_RDREG=$rr
# verilog-ethernet CDCs: bus-skew bounds on the async FIFO pointers, ASYNC_REG (shared file, see header)
source $d/eth_cdc.tcl
# tr_rxcdc (trader_port's RX crossing): pointer bus skews (see header); its LUTRAM data: RXCDC DATA gate after route
source $d/rxcdc_cdc.tcl
write_checkpoint -force build/synth.dcp
# Implementation directives: place ExtraTimingOpt, route AggressiveExplore by default (the userclk and
# txclk paths are tight: WNS +0.098 with them vs +0.035 without, c9d3e40, 2026-11-30).
# PLACE_DIRECTIVE / ROUTE_DIRECTIVE in the environment override them; "Default" means none.
proc envdir {name def} {
  global env
  set v [expr {[info exists env($name)] ? $env($name) : $def}]
  return [expr {$v eq "" || $v eq "Default" ? {} : [list -directive $v]}]
}
puts "IMPL place [envdir PLACE_DIRECTIVE ExtraTimingOpt] route [envdir ROUTE_DIRECTIVE AggressiveExplore]"
opt_design
place_design {*}[envdir PLACE_DIRECTIVE ExtraTimingOpt]
phys_opt_design
route_design {*}[envdir ROUTE_DIRECTIVE AggressiveExplore]
phys_opt_design
write_checkpoint -force build/routed.dcp
report_timing_summary -file build/timing.rpt
report_utilization -file build/util.rpt
report_clock_interaction -file build/clock_interaction.rpt
report_cdc -file build/cdc.rpt
report_drc -file build/drc.rpt
set bskew [report_bus_skew -return_string]
set f [open build/bus_skew.rpt w]; puts $f $bskew; close $f
report_exceptions -ignored -file build/exceptions_ignored.rpt
if {[regexp {VIOLATED} $bskew]} { error "bus skew VIOLATED: see build/bus_skew.rpt" }
if {[regexp {No bus skew paths found} $bskew]} { error "a set_bus_skew constraint has no paths: see build/bus_skew.rpt" }
# RXCDC DATA gate (review-am S1, #23): tr_rxcdc's LUTRAM is written in the RX clock and read asynchronously into the
# core clock, in async clock groups (a set_max_delay there is ignored; a data-vs-pointer bus skew over its ~4200
# endpoints risked stalling the route). Every path from the LUTRAM cells (up to 4 per endpoint) must have a data path delay below one core
# period: a beat is first used two core edges after its write pointer is captured in rxq_wpg_s1.
set rxm [get_cells -quiet -hier -regexp -filter {IS_PRIMITIVE && PRIMITIVE_GROUP == DMEM} {.*u_rxq/mem_reg.*}]
if {![llength $rxm]} { error "GATE FAIL: RXCDC DATA: no tr_rxcdc LUTRAM cells (u_rxq/mem_reg*)" }
set rxs [get_cells -quiet -hier -regexp {.*u_rxq/rxq_wpg_s1_reg\[0\]}]
if {[llength $rxs] != 1} { error "GATE FAIL: RXCDC DATA: [llength $rxs] u_rxq/rxq_wpg_s1_reg[0]" }
set rxper [get_property -min PERIOD [get_clocks -of_objects [get_pins -of_objects $rxs -filter {IS_CLOCK}]]]
set rxp [get_timing_paths -quiet -from $rxm -max_paths 100000 -nworst 4]
if {![llength $rxp]} { error "GATE FAIL: RXCDC DATA: no timing paths from the tr_rxcdc LUTRAM" }
if {[llength $rxp] >= 100000} { error "GATE FAIL: RXCDC DATA: 100000 paths (the cap): some may be unchecked" }
set rxw 0.0;  set rxwp {}
foreach p $rxp {
  set dd [get_property DATAPATH_DELAY $p]
  if {![string is double -strict $dd]} { error "GATE FAIL: RXCDC DATA: no DATAPATH_DELAY on $p" }
  if {$dd > $rxw} { set rxw $dd;  set rxwp $p }
}
set f [open build/rxcdc_data.rpt w]; puts $f [report_timing -of_objects $rxwp -return_string]; close $f
puts "RXCDC DATA: [llength $rxp] paths from [llength $rxm] LUTRAM cells, worst data path delay $rxw ns (limit $rxper): [get_property ENDPOINT_PIN $rxwp]"
if {$rxw >= $rxper} { error "GATE FAIL: RXCDC DATA: data path delay $rxw >= core period $rxper (build/rxcdc_data.rpt)" }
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
write_bitstream -force build/top.bit
write_debug_probes -force build/top.ltx
write_cfgmem -force -format bin -interface SPIx4 -size 32 -loadbit "up 0x0 build/top.bit" -file build/top.bin
puts "BUILD DONE  TRADER_PORT $tp  WNS $wns  WHS $whs$tnote"
