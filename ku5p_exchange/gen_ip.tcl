# Generate all IP once: vivado -mode batch -source gen_ip.tcl
# Needs Vivado 2024.2 with Kintex UltraScale+ devices.
#
# pcie_ku     PCIe endpoint, same settings as ku5p_pcie (Gen3 x8, 256-bit @ 250 MHz, 10ee:9021, BAR0 4 KB)
# jtag_axi_m  JTAG-to-AXI register master (only useful with a JTAG cable on the KU5P)
# gty10g_full GTY wizard, 10GBASE-R preset: QPLL0 (COMMON) + one channel. QSFP lane 1 (X0Y12).
# gty10g_ch   the same channel without COMMON, for QSFP lanes 2-4 (X0Y13..X0Y15), fed by gty10g_full's QPLL0.
#   10.3125 Gb/s from the 100 MHz QSFP oscillator (MGTREFCLK0_227, K7/K6): QPLL0 fractional N = 103.125.
#   Buffered lanes (gty10g_full, gty10g_ch): 64B66B_ASYNC gearbox, TX / RX buffers, 156.25 MHz user clocks.
# gty10g_ll_ch: low-latency lanes (tx-ex-gtll, VERSION 0x00100006, qsfp10g GTLL_LANES, default lanes 1 and 2):
#   64B66B sync gearbox with a 4-byte internal width, TX and RX buffers bypassed (the wizard's buffer-bypass controllers in the core), RXUSRCLK from RXOUTCLKPMA (the
#   recovered clock). 64-bit user data: TXUSRCLK2 = RXUSRCLK2 = 161.13 MHz with one paused cycle in 33
#   (TXSEQUENCE 32 / RXDATAVALID low); qsfp10g.v runs the PCS and MAC on BUFGCE-gated copies (156.25 M edges
#   per second). sim/tb_gtlat.sv: 101 ns XGMII to XGMII per direction against 171 ns with the 64B66B_ASYNC
#   gearbox and the TX/RX buffers. The wizard offers the sync gearbox only with the 4-byte internal width and
#   only when TX and RX are set together, in one set_property -dict.
#   One wizard per lane (as in Corundum's eth_xcvr_phy_10g_gty_quad_wrapper): each lane has its own
#   reset controller and RX user clock, so a dead lane does not hold the others in reset.
#   Channel LOCs come from the pins in top.xdc (DISABLE_LOC_XDC).
set d [file normalize [file dirname [info script]]]
set part "xcku5p-ffvb676-1-e"
create_project -in_memory -part $part
file mkdir $d/ip
set width X8
set speed 8.0_GT/s
set ifw 256_bit
set freq 250
set quad GTY_Quad_226
# PCIe endpoint (pcie4_uscale_plus): 10ee:9021, BAR0 = 4 KB 32-bit memory, no interrupts
file delete -force $d/ip/pcie_ku
create_ip -name pcie4_uscale_plus -vendor xilinx.com -library ip -module_name pcie_ku -dir $d/ip
set ip [get_ips pcie_ku]
set cfg [list \
  CONFIG.mode_selection {Advanced} \
  CONFIG.PL_LINK_CAP_MAX_LINK_WIDTH $width CONFIG.PL_LINK_CAP_MAX_LINK_SPEED $speed \
  CONFIG.axisten_if_width $ifw CONFIG.axisten_freq $freq \
  CONFIG.AXISTEN_IF_RC_STRADDLE {false} \
  CONFIG.coreclk_freq {250} CONFIG.en_ext_clk {false} \
  CONFIG.REF_CLK_FREQ {100_MHz} \
  CONFIG.PF0_DEVICE_ID {9021} CONFIG.PF0_SUBSYSTEM_VENDOR_ID {10EE} CONFIG.PF0_SUBSYSTEM_ID {0007} \
  CONFIG.PF0_CLASS_CODE {058000} \
  CONFIG.pf0_bar0_enabled {true} CONFIG.pf0_bar0_type {Memory} CONFIG.pf0_bar0_64bit {false} \
  CONFIG.pf0_bar0_prefetchable {false} CONFIG.pf0_bar0_scale {Kilobytes} CONFIG.pf0_bar0_size {4} \
  CONFIG.PF0_INTERRUPT_PIN {NONE} CONFIG.pf0_msi_enabled {false} CONFIG.pf0_msix_enabled {false} \
]
set_property -dict $cfg $ip
if {$quad ne ""} {
  set_property -dict [list CONFIG.en_gt_selection {true} CONFIG.select_quad $quad] $ip
}
# IDs last: changing link/quad settings re-derives the default device ID
set_property -dict [list CONFIG.PF0_DEVICE_ID {9021} CONFIG.PF0_SUBSYSTEM_VENDOR_ID {10EE} CONFIG.PF0_SUBSYSTEM_ID {0007}] $ip
# vendor XDMA on this -1 part runs the PCIe core clock at 250 MHz (2017.4 defaults to 500)
set_property CONFIG.coreclk_freq {250} $ip
generate_target all $ip

# JTAG-to-AXI master for register access when the PCIe link is not available
file delete -force $d/ip/jtag_axi_m
create_ip -name jtag_axi -vendor xilinx.com -library ip -module_name jtag_axi_m -dir $d/ip
set_property -dict [list CONFIG.PROTOCOL {2} CONFIG.M_AXI_ADDR_WIDTH {32} CONFIG.M_AXI_DATA_WIDTH {32}] [get_ips jtag_axi_m]
generate_target all [get_ips jtag_axi_m]

# ---------------- GTY 10GBASE-R ----------------
set line_rate 10.3125
set refclk 100
# QPLL0 fractional-N: the wizard runs the VCO at the line rate (QPLL0 clkout rate HALF, VCO 10.3125 GHz),
# so N = 10312.5 / 100 = 103.125 -> FBDIV 103 + 0.125 * 2^24 = 2097152 (checked: QPLL0_SDM_CFG0 0x0000,
# SDM0DATA 0x0200000; an integer-N rate gives SDM_CFG0 0x0080)
set fracn [expr {int(round(fmod($line_rate * 1000 / $refclk, 1) * pow(2, 24)))}]
puts "QPLL0 fracn $fracn"
set ports {rxpolarity_in txpolarity_in loopback_in txdiffctrl_in txpostcursor_in txprecursor_in
           rxcdrlock_out rxbufstatus_out txbufstatus_out gtpowergood_out rxpmaresetdone_out txpmaresetdone_out}
set cfg [list \
  CONFIG.TX_LINE_RATE $line_rate CONFIG.RX_LINE_RATE $line_rate \
  CONFIG.TX_PLL_TYPE QPLL0 CONFIG.RX_PLL_TYPE QPLL0 \
  CONFIG.TX_QPLL_FRACN_NUMERATOR $fracn CONFIG.RX_QPLL_FRACN_NUMERATOR $fracn \
  CONFIG.TX_REFCLK_FREQUENCY $refclk CONFIG.RX_REFCLK_FREQUENCY $refclk \
  CONFIG.TX_USER_DATA_WIDTH 64 CONFIG.RX_USER_DATA_WIDTH 64 \
  CONFIG.RX_EQ_MODE DFE \
  CONFIG.SECONDARY_QPLL_ENABLE false \
  CONFIG.LOCATE_RESET_CONTROLLER CORE \
  CONFIG.LOCATE_TX_USER_CLOCKING CORE CONFIG.LOCATE_RX_USER_CLOCKING CORE \
  CONFIG.LOCATE_USER_DATA_WIDTH_SIZING CORE \
  CONFIG.FREERUN_FREQUENCY 100 \
  CONFIG.DISABLE_LOC_XDC 1 \
]
# buffered (the 64B66B_ASYNC gearbox, TX / RX buffers: the preset's) and low-latency (sync gearbox, buffers bypassed)
set buffered [list CONFIG.TX_INT_DATA_WIDTH 64 CONFIG.RX_INT_DATA_WIDTH 64]
set lowlat [list CONFIG.TX_INT_DATA_WIDTH 32 CONFIG.RX_INT_DATA_WIDTH 32 \
  CONFIG.TX_DATA_ENCODING 64B66B CONFIG.TX_BUFFER_MODE 0 CONFIG.TX_OUTCLK_SOURCE TXPROGDIVCLK \
  CONFIG.RX_DATA_DECODING 64B66B CONFIG.RX_BUFFER_MODE 0 CONFIG.RX_OUTCLK_SOURCE RXOUTCLKPMA]
foreach {name locate extra mode} {gty10g_full CORE {gtrefclk00_in qpll0lock_out qpll0outclk_out qpll0outrefclk_out} buffered
                                  gty10g_ch EXAMPLE_DESIGN {} buffered
                                  gty10g_ll_ch EXAMPLE_DESIGN {} lowlat} {
  file delete -force $d/ip/$name
  create_ip -name gtwizard_ultrascale -vendor xilinx.com -library ip -module_name $name -dir $d/ip
  set ip [get_ips $name]
  set_property CONFIG.preset GTY-10GBASE-R $ip
  set_property -dict [list CONFIG.TX_QPLL_FRACN_NUMERATOR $fracn CONFIG.RX_QPLL_FRACN_NUMERATOR $fracn] $ip
  set_property -dict [concat $cfg [set $mode]] $ip   ;# one dict: the wizard offers 64B66B only with TX and RX set together
  set_property -dict [list CONFIG.CHANNEL_ENABLE X0Y12 CONFIG.TX_MASTER_CHANNEL X0Y12 CONFIG.RX_MASTER_CHANNEL X0Y12 \
    CONFIG.LOCATE_COMMON $locate CONFIG.ENABLE_OPTIONAL_PORTS [concat $ports $extra]] $ip
  generate_target all $ip
  foreach p {TX_DATA_ENCODING RX_DATA_DECODING TX_BUFFER_MODE RX_BUFFER_MODE RX_INT_DATA_WIDTH TX_LINE_RATE TX_REFCLK_FREQUENCY TX_QPLL_FRACN_NUMERATOR
             TX_USER_DATA_WIDTH TX_INT_DATA_WIDTH TX_OUTCLK_SOURCE RX_OUTCLK_SOURCE TXPROGDIV_FREQ_VAL LOCATE_COMMON} {
    puts "CHK $name $p = [get_property CONFIG.$p $ip]"
  }
}
