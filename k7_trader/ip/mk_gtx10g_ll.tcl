# One-off (tx-k7-gtll, 2026-12-03): split the 2-lane gtx10g wizard IP into two 1-lane IPs.
#   gtx10g    : SFP B only (X0Y6), buffered, as before.
#   gtx10g_ll : SFP A only (X0Y7), RX buffer bypassed, TX buffered (since 0x00110006; 0x00110005 bypassed both).
#               The 1-lane wizard only offers Auto phase alignment, which the GTX does not complete
#               (sim/tb_gtcore); eth10g uses its wrapper (gtx10g_ll_multi_gt) and startup FSMs through
#               rtl/gtx_ll_lane.v with its own RX aligner (rtl/gtx_rx_phalign.v).
#   vivado -mode batch -nojournal -nolog -source ip/mk_gtx10g_ll.tcl
set d [file normalize [file dirname [info script]]]
create_project -in_memory -part xc7k325tffg676-2
read_ip $d/gtx10g/gtx10g.xci
set src [get_ips gtx10g]
set cfg {}
foreach p [list_property $src CONFIG.*] {
  if {$p eq "CONFIG.Component_Name"} continue
  lappend cfg $p [get_property $p $src]
}
create_ip -name gtwizard -vendor xilinx.com -library ip -version [lindex [split [get_property IPDEF $src] :] 3] \
  -module_name gtx10g_ll -dir $d
set ll [get_ips gtx10g_ll]
set_property -dict $cfg $ll
set_property -dict {CONFIG.gt6_val false CONFIG.gt0_val_txbuf_en true CONFIG.gt0_val_rxbuf_en false} $ll
# gtx10g itself: its gt7_val is read-only once read from the .xci, so recreate it from the same CONFIG
export_ip_user_files -of_objects [get_files $d/gtx10g/gtx10g.xci] -no_script -quiet
remove_files [get_files $d/gtx10g/gtx10g.xci]
file delete -force $d/gtx10g
create_ip -name gtwizard -vendor xilinx.com -library ip -version [lindex [split [get_property IPDEF $ll] :] 3] \
  -module_name gtx10g -dir $d
set src [get_ips gtx10g]
set_property -dict $cfg $src
set_property -dict {CONFIG.gt7_val false} $src
foreach i [list $src $ll] {
  foreach p {gt6_val gt7_val gt0_val_txbuf_en gt0_val_rxbuf_en gt0_val_tx_buffer_bypass_mode gt0_val_rx_buffer_bypass_mode gt0_val_protocol_file gt0_val_tx_line_rate gt0_val_dfe_mode gt0_val_drp_clock} {
    puts "CFG $i $p = [get_property CONFIG.$p $i]"
  }
}
generate_target all [get_ips]
# gtx10g_llm: NOT used by the build since 0x00110006 (TX buffered); kept for sim/tb_gtcore BYP=2 and branch
# tx-k7-gtll-txexp only. (Added after review-k7ll, 2026-12-03): the same channel settings with both lanes and both buffers off,
# which makes the wizard generate its manual phase-alignment FSMs (gtx10g_llm_TX/RX_MANUAL_PHASE_ALIGN, with
# gtx10g_llm_sync_pulse). gtx_ll_lane.v uses those modules with NUMBER_OF_LANES = 1 (exactly what tb_gtcore
# BYP=2 validated); the IP's own top level and GT wrapper are never instantiated (nothing of it is placed).
# Its output products are generated like any IP (not copied into rtl/: the wizard's files are AMD's).
create_ip -name gtwizard -vendor xilinx.com -library ip -version [lindex [split [get_property IPDEF $ll] :] 3] \
  -module_name gtx10g_llm -dir $d
set llm [get_ips gtx10g_llm]
set_property -dict $cfg $llm
set_property -dict {CONFIG.gt0_val_txbuf_en false CONFIG.gt0_val_rxbuf_en false} $llm
set_property -dict {CONFIG.gt0_val_tx_buffer_bypass_mode Manual CONFIG.gt0_val_rx_buffer_bypass_mode Manual} $llm
foreach p {gt6_val gt7_val gt0_val_txbuf_en gt0_val_rxbuf_en gt0_val_tx_buffer_bypass_mode gt0_val_rx_buffer_bypass_mode} {
  puts "CFG gtx10g_llm $p = [get_property CONFIG.$p $llm]"
}
generate_target all $llm
