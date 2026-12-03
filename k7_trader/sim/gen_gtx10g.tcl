# Generates the gtx10g, gtx10g_ll and gtx10g_llm (sim-only: tb_gtcore BYP=2; not in the build) IP output products next to their .xci (git-ignored, as build.tcl does),
# for tb_rxwd_fsm: the wizard's RX startup FSM in ip/gtx10g/gtx10g/example_design/.
#   vivado -mode batch -nojournal -nolog -source sim/gen_gtx10g.tcl
set d [file normalize [file dirname [info script]]/..]
create_project -in_memory -part xc7k325tffg676-2
read_ip [list $d/ip/gtx10g/gtx10g.xci $d/ip/gtx10g_ll/gtx10g_ll.xci $d/ip/gtx10g_llm/gtx10g_llm.xci]
generate_target all [get_ips]
