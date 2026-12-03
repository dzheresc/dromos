# Wizard variants for the latency bench (tb_gtlat.sv), into sim/gtlat_ip/<name>. Same base settings as gen_ip.tcl's
# gty10g_full (GTY-10GBASE-R preset, 100 MHz refclk, QPLL0 fracN 103.125, 64-bit, DFE, COMMON in core), then:
#   gty10g_rxll : RX 64B66B sync gearbox, RX buffer bypassed, RXUSRCLK from RXOUTCLKPMA (recovered); TX as today
#   gty10g_txll : TX 64B66B sync gearbox, TX buffer bypassed; RX as today
#   gty10g_ll   : both
#   gty10g_rxsb : RX 64B66B sync gearbox with the RX elastic buffer kept (RXPROGDIVCLK); TX as today
# Usage: vivado -mode batch -source gen_gtlat_ip.tcl [-tclargs name ...]
set d [file normalize [file dirname [info script]]]
create_project -in_memory -part xcku5p-ffvb676-1-e
set line_rate 10.3125
set refclk 100
set fracn [expr {int(round(fmod($line_rate * 1000 / $refclk, 1) * pow(2, 24)))}]
set ports {rxpolarity_in txpolarity_in loopback_in txdiffctrl_in txpostcursor_in txprecursor_in
           rxcdrlock_out rxbufstatus_out txbufstatus_out gtpowergood_out rxpmaresetdone_out txpmaresetdone_out
           gtrefclk00_in qpll0lock_out qpll0outclk_out qpll0outrefclk_out}
set base [list \
  CONFIG.TX_LINE_RATE $line_rate CONFIG.RX_LINE_RATE $line_rate \
  CONFIG.TX_PLL_TYPE QPLL0 CONFIG.RX_PLL_TYPE QPLL0 \
  CONFIG.TX_QPLL_FRACN_NUMERATOR $fracn CONFIG.RX_QPLL_FRACN_NUMERATOR $fracn \
  CONFIG.TX_REFCLK_FREQUENCY $refclk CONFIG.RX_REFCLK_FREQUENCY $refclk \
  CONFIG.TX_USER_DATA_WIDTH 64 CONFIG.TX_INT_DATA_WIDTH 64 \
  CONFIG.RX_USER_DATA_WIDTH 64 CONFIG.RX_INT_DATA_WIDTH 64 \
  CONFIG.RX_EQ_MODE DFE CONFIG.SECONDARY_QPLL_ENABLE false \
  CONFIG.LOCATE_RESET_CONTROLLER CORE CONFIG.LOCATE_TX_USER_CLOCKING CORE CONFIG.LOCATE_RX_USER_CLOCKING CORE \
  CONFIG.LOCATE_USER_DATA_WIDTH_SIZING CORE CONFIG.FREERUN_FREQUENCY 100 CONFIG.DISABLE_LOC_XDC 1 \
]
# The wizard offers the 64B66B (sync) gearbox only with a 4-byte internal width, and only when the whole set is applied
# in one set_property -dict (TX first), as taxi's _ll IP does.
set txa  [list CONFIG.TX_DATA_ENCODING 64B66B_ASYNC CONFIG.TX_INT_DATA_WIDTH 64]
set rxa  [list CONFIG.RX_DATA_DECODING 64B66B_ASYNC CONFIG.RX_INT_DATA_WIDTH 64]
set txll [list CONFIG.TX_DATA_ENCODING 64B66B CONFIG.TX_INT_DATA_WIDTH 32 CONFIG.TX_BUFFER_MODE 0 CONFIG.TX_OUTCLK_SOURCE TXPROGDIVCLK]
set rxll [list CONFIG.RX_DATA_DECODING 64B66B CONFIG.RX_INT_DATA_WIDTH 32 CONFIG.RX_BUFFER_MODE 0 CONFIG.RX_OUTCLK_SOURCE RXOUTCLKPMA]
set rxsb [list CONFIG.RX_DATA_DECODING 64B66B CONFIG.RX_INT_DATA_WIDTH 32 CONFIG.RX_BUFFER_MODE 1]
set all [dict create gty10g_rxll [concat $txa $rxll] gty10g_txll [concat $txll $rxa] gty10g_ll [concat $txll $rxll] gty10g_rxsb [concat $txa $rxsb]]
set names [expr {[llength $argv] ? $argv : [dict keys $all]}]
file mkdir $d/gtlat_ip
foreach name $names {
  file delete -force $d/gtlat_ip/$name
  create_ip -name gtwizard_ultrascale -vendor xilinx.com -library ip -module_name $name -dir $d/gtlat_ip
  set ip [get_ips $name]
  set_property CONFIG.preset GTY-10GBASE-R $ip
  set_property -dict [list CONFIG.TX_QPLL_FRACN_NUMERATOR $fracn CONFIG.RX_QPLL_FRACN_NUMERATOR $fracn] $ip
  if {[catch {set_property -dict [concat $base [dict get $all $name]] $ip} e]} {
    puts "CHK $name NOT OFFERED: [string range $e 0 160]"; remove_files -quiet [get_files -quiet $name.xci]; file delete -force $d/gtlat_ip/$name; continue
  }
  set_property -dict [list CONFIG.CHANNEL_ENABLE X0Y12 CONFIG.TX_MASTER_CHANNEL X0Y12 CONFIG.RX_MASTER_CHANNEL X0Y12 \
    CONFIG.LOCATE_COMMON CORE CONFIG.ENABLE_OPTIONAL_PORTS $ports] $ip
  generate_target simulation $ip
  foreach p {TX_DATA_ENCODING RX_DATA_DECODING TX_BUFFER_MODE RX_BUFFER_MODE TX_OUTCLK_SOURCE RX_OUTCLK_SOURCE
             TXPROGDIV_FREQ_VAL TX_USER_DATA_WIDTH TX_INT_DATA_WIDTH RX_INT_DATA_WIDTH} {
    puts "CHK $name $p = [get_property CONFIG.$p $ip]"
  }
}
