# Generates the gtx10g IP output products next to ip/gtx10g/gtx10g.xci (git-ignored, as build.tcl does),
# for tb_rxwd_fsm: the wizard's RX startup FSM in ip/gtx10g/gtx10g/example_design/.
#   vivado -mode batch -nojournal -nolog -source sim/gen_gtx10g.tcl
set d [file normalize [file dirname [info script]]/..]
create_project -in_memory -part xc7k325tffg676-2
read_ip $d/ip/gtx10g/gtx10g.xci
generate_target all [get_ips gtx10g]
