## XCKU5P-FFVB676 PCIe board (xcku5p-1ffvb676) -- ku5p_10g: PCIe + flash programmer + QSFP28 4 x 10GBASE-R
## Pins from the vendor demo (Demo/XCKU5P_PCIe_DDR4_ETH/IO_KU5P.xdc) and schematic.

## PCIe
# PERST# from the edge connector (schematic net PCIe_RST, bank 84, 3.3 V)
set_property -dict {PACKAGE_PIN K9 IOSTANDARD LVCMOS33} [get_ports pcie_perst_n]
set_property PULLUP true [get_ports pcie_perst_n]
set_false_path -from [get_ports pcie_perst_n]

# 100 MHz edge-connector refclk on MGTREFCLK0_226 (P7/P6).
set_property PACKAGE_PIN P7 [get_ports pcie_refclk_p]
set_property PACKAGE_PIN P6 [get_ports pcie_refclk_n]
create_clock -period 10.000 -name pcie_refclk [get_ports pcie_refclk_p]

# Lanes run DOWNWARD over quads 226-225 (vendor IO_KU5P.xdc pins; their IP's
# select_quad says 225, but these pins override it):
#   lane 0 = RXP3_226 F2 / TXP3_226 G5 = X0Y11 ... lane 7 = RXP0_225 Y2 / TXP0_225 AA5 = X0Y4
# Pin the ports exactly like the vendor XDC; these override the IP's own channel LOCs
# (each 4-lane channel container still lands whole in one quad).
set_property PACKAGE_PIN F2  [get_ports {pci_exp_rxp[0]}]
set_property PACKAGE_PIN H2  [get_ports {pci_exp_rxp[1]}]
set_property PACKAGE_PIN K2  [get_ports {pci_exp_rxp[2]}]
set_property PACKAGE_PIN M2  [get_ports {pci_exp_rxp[3]}]
set_property PACKAGE_PIN P2  [get_ports {pci_exp_rxp[4]}]
set_property PACKAGE_PIN T2  [get_ports {pci_exp_rxp[5]}]
set_property PACKAGE_PIN V2  [get_ports {pci_exp_rxp[6]}]
set_property PACKAGE_PIN Y2  [get_ports {pci_exp_rxp[7]}]
set_property PACKAGE_PIN G5  [get_ports {pci_exp_txp[0]}]
set_property PACKAGE_PIN J5  [get_ports {pci_exp_txp[1]}]
set_property PACKAGE_PIN L5  [get_ports {pci_exp_txp[2]}]
set_property PACKAGE_PIN N5  [get_ports {pci_exp_txp[3]}]
set_property PACKAGE_PIN R5  [get_ports {pci_exp_txp[4]}]
set_property PACKAGE_PIN U5  [get_ports {pci_exp_txp[5]}]
set_property PACKAGE_PIN W5  [get_ports {pci_exp_txp[6]}]
set_property PACKAGE_PIN AA5 [get_ports {pci_exp_txp[7]}]

## User LEDs (silkscreen LED2..LED7), bank 84
set_property -dict {PACKAGE_PIN J11 IOSTANDARD LVCMOS33} [get_ports -quiet {led[0]}]
set_property -dict {PACKAGE_PIN H12 IOSTANDARD LVCMOS33} [get_ports -quiet {led[1]}]
set_property -dict {PACKAGE_PIN J12 IOSTANDARD LVCMOS33} [get_ports -quiet {led[2]}]
set_property -dict {PACKAGE_PIN J13 IOSTANDARD LVCMOS33} [get_ports -quiet {led[3]}]
set_property -dict {PACKAGE_PIN J14 IOSTANDARD LVCMOS33} [get_ports -quiet {led[4]}]
set_property -dict {PACKAGE_PIN J15 IOSTANDARD LVCMOS33} [get_ports -quiet {led[5]}]
set_false_path -to [get_ports -quiet {led[*]}]

## Config flash: MT25QU128ABA1ESE (128 Mbit, 1.8 V) on the dedicated bank-0
## pins, driven through STARTUPE3 (no LOCs). SPI clock <= 16 MHz, both ends
## registered: no timing needed.
set_false_path -through [get_pins {startup/DO[*]}]
set_false_path -through [get_pins startup/FCSBO]
set_false_path -through [get_pins startup/USRCCLKO]
set_false_path -through [get_pins {startup/DI[*]}]

## Second flash of a dual QSPI pair: this board has none; build.tcl dual adds dual_qspi.xdc.

## Configuration (vendor demo: SPIx4 at 51 MHz). 128 Mbit -> 3-byte addressing.
set_property CONFIG_VOLTAGE 1.8 [current_design]
set_property CONFIG_MODE SPIx4 [current_design]
set_property BITSTREAM.CONFIG.CONFIGRATE 51.0 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]

## Reboot (IPROG) logic runs on STARTUPE3 CFGMCLK (nominal 50 MHz, constrained with margin)
create_clock -period 16.000 -name cfgmclk [get_pins startup/CFGMCLK]
# (clock groups: at the end of the file, after the QSFP clock exists)
# The only crossing into cfgmclk is the sticky reboot request into a 3-flop synchronizer.
set_false_path -to [get_cells {reboot/req_s_reg[0]}]

## QSFP28 on GTY quad 227 (schematic sheet 11: connector Rx1..4 / Tx1..4 -> MGT227 channel 0..3,
## P to P, so no polarity swap at the cage). Lane n = X0Y(12+n). The pins place the channels.
set_property PACKAGE_PIN K7 [get_ports qsfp_refclk_p]
set_property PACKAGE_PIN K6 [get_ports qsfp_refclk_n]
create_clock -period 10.000 -name qsfp_refclk [get_ports qsfp_refclk_p]

## 100 MHz system oscillator (Y1), bank 66 (HP, 1.2 V), GC pair, AC-coupled and biased on the board: the free-running
## clock (top.v). DIFF_SSTL12 checked on the card 2026-12-02 (probe: MMCM lock, 99.99985 MHz vs the QSFP oscillator).
set_property -dict {PACKAGE_PIN H23 IOSTANDARD DIFF_SSTL12} [get_ports sys_clk_p]
set_property -dict {PACKAGE_PIN H24 IOSTANDARD DIFF_SSTL12} [get_ports sys_clk_n]
create_clock -period 10.000 -name sys_clk [get_ports sys_clk_p]
set_property PACKAGE_PIN D2 [get_ports {qsfp_rx_p[0]}]
set_property PACKAGE_PIN C4 [get_ports {qsfp_rx_p[1]}]
set_property PACKAGE_PIN B2 [get_ports {qsfp_rx_p[2]}]
set_property PACKAGE_PIN A4 [get_ports {qsfp_rx_p[3]}]
set_property PACKAGE_PIN F7 [get_ports {qsfp_tx_p[0]}]
set_property PACKAGE_PIN E5 [get_ports {qsfp_tx_p[1]}]
set_property PACKAGE_PIN D7 [get_ports {qsfp_tx_p[2]}]
set_property PACKAGE_PIN B7 [get_ports {qsfp_tx_p[3]}]

## QSFP control/status, bank 86 (3.3 V; the vendor ibert XDC says LVCMOS25, which is wrong for this bank).
## SCL A9 / SDA H9 are not used yet.
set_property -dict {PACKAGE_PIN J9  IOSTANDARD LVCMOS33} [get_ports qsfp_modsel_n]
set_property -dict {PACKAGE_PIN A10 IOSTANDARD LVCMOS33} [get_ports qsfp_reset_n]
set_property -dict {PACKAGE_PIN E11 IOSTANDARD LVCMOS33} [get_ports qsfp_lpmode]
set_property -dict {PACKAGE_PIN G10 IOSTANDARD LVCMOS33} [get_ports qsfp_modprs_n]
set_property -dict {PACKAGE_PIN C9  IOSTANDARD LVCMOS33} [get_ports qsfp_int_n]
set_false_path -to [get_ports {qsfp_modsel_n qsfp_reset_n qsfp_lpmode}]
set_false_path -from [get_ports {qsfp_modprs_n qsfp_int_n}]

## The asynchronous clock groups are set in build.tcl after synth_design (clock_groups.tcl): the GT
## user clocks are auto-derived and do not exist yet while synthesis reads this file.
