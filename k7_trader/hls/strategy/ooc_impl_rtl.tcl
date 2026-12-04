# Out-of-context Vivado synth + place + route of the hand-written RTL core (tr_strat_core.v, through the HLS port
# names of rtl/strategy_rtl_tbw.v), same wrapper / clock / budgets as ooc_impl.tcl, for a post-route WNS.
# Usage: vivado -mode batch -nojournal -source ooc_impl_rtl.tcl
# Outputs in work/ooc_rtl/: timing.rpt (summary + 20 worst paths), util.rpt. Clock: ap_clk at the HLS period,
# 0.15 ns uncertainty; I/O budgets below.
set d [file normalize [file dirname [info script]]]
set part xc7k325t-ffg676-2
set period 6.2
file mkdir $d/work/ooc_rtl
create_project -in_memory -part $part
read_verilog $d/../../rtl/tr_strat_core.v $d/rtl/strategy_rtl_tbw.v
read_verilog $d/ooc_wrap.v
# ooc_wrap.v puts a flop on every core port. That models the shell's ap_none level registers and its FIFO/AXIS
# data flops, but NOT the combinational handshake paths of R3's shell (empty_n -> read, the TREADYs; see README
# "v0.3 interface"): those are timed only by the full shell build. The wrapper's own ports are false paths, so the
# report covers the core's internal paths plus the boundary flop <-> core paths.
synth_design -top ooc_wrap -part $part -mode out_of_context -flatten_hierarchy rebuilt
create_clock -name ap_clk -period $period [get_ports clk]
set_clock_uncertainty 0.15 [get_clocks ap_clk]
set_false_path -from [get_ports -filter {DIRECTION == IN && NAME != clk}]
set_false_path -to [get_ports -filter {DIRECTION == OUT}]
opt_design -directive Explore
place_design -directive Explore
# replicate the high-fanout control nets (regslice / FSM state -> wide load enables), then the usual phys_opt
set hfn [get_nets -hier -filter {FLAT_PIN_COUNT > 150 && TYPE == SIGNAL}]
puts "OOC high-fanout nets replicated: [llength $hfn]"
if {[llength $hfn]} { phys_opt_design -force_replication_on_nets $hfn }
phys_opt_design -directive AggressiveExplore
route_design -directive Explore
if {[get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]] < 0.3} { phys_opt_design -directive AggressiveExplore }
report_timing_summary -max_paths 20 -file $d/work/ooc_rtl/timing.rpt
report_utilization -file $d/work/ooc_rtl/util.rpt
puts "OOC RESULT WNS [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -setup]] WHS [get_property SLACK [get_timing_paths -max_paths 1 -nworst 1 -hold]]"
