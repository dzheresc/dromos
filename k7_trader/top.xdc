## k7_trader (from k7_link): PCIe Gen2 x4 + 10GBASE-R on both SFP cages, ARP/ping/UDP echo on each

## Board clock / LEDs
set_property PACKAGE_PIN F17 [get_ports sys_clk]
set_property IOSTANDARD LVCMOS33 [get_ports sys_clk]
create_clock -period 10.000 -name sys_clk [get_ports sys_clk]
set_property PACKAGE_PIN A19 [get_ports {led[0]}]
set_property PACKAGE_PIN B20 [get_ports {led[1]}]
set_property PACKAGE_PIN A20 [get_ports {led[2]}]
set_property PACKAGE_PIN A17 [get_ports {led[3]}]
set_property PACKAGE_PIN B17 [get_ports {led[4]}]
set_property PACKAGE_PIN A18 [get_ports {led[5]}]
set_property IOSTANDARD LVCMOS33 [get_ports {led[*]}]
set_false_path -to [get_ports {led[*]}]

## PCIe (quad 115)
set_property PACKAGE_PIN E17 [get_ports pcie_perst_n]
set_property IOSTANDARD LVCMOS33 [get_ports pcie_perst_n]
set_property PULLUP true [get_ports pcie_perst_n]
set_false_path -from [get_ports pcie_perst_n]
set_property PACKAGE_PIN H6 [get_ports pcie_refclk_p]
set_property PACKAGE_PIN H5 [get_ports pcie_refclk_n]
create_clock -period 10.000 -name pcie_refclk [get_ports pcie_refclk_p]
# The PCIe IP's own XDC puts lanes 0..3 on X0Y7..X0Y4 (the SFP quad on this board);
# the board routes them to quad 115: lane 0 X0Y3 (J4) ... lane 3 X0Y0 (R4).
set_property LOC GTXE2_CHANNEL_X0Y3 [get_cells -hier -filter {REF_NAME == GTXE2_CHANNEL && NAME =~ pcie/*pipe_lane?0?.gt_wrapper*}]
set_property LOC GTXE2_CHANNEL_X0Y2 [get_cells -hier -filter {REF_NAME == GTXE2_CHANNEL && NAME =~ pcie/*pipe_lane?1?.gt_wrapper*}]
set_property LOC GTXE2_CHANNEL_X0Y1 [get_cells -hier -filter {REF_NAME == GTXE2_CHANNEL && NAME =~ pcie/*pipe_lane?2?.gt_wrapper*}]
set_property LOC GTXE2_CHANNEL_X0Y0 [get_cells -hier -filter {REF_NAME == GTXE2_CHANNEL && NAME =~ pcie/*pipe_lane?3?.gt_wrapper*}]
set_property PACKAGE_PIN J4 [get_ports {pci_exp_rxp[0]}]
set_property PACKAGE_PIN L4 [get_ports {pci_exp_rxp[1]}]
set_property PACKAGE_PIN N4 [get_ports {pci_exp_rxp[2]}]
set_property PACKAGE_PIN R4 [get_ports {pci_exp_rxp[3]}]

## SFP+ cages (quad 116, QPLL from the 156.25 MHz refclk on F6/F5)
set_property PACKAGE_PIN F6 [get_ports sfp_refclk_p]
set_property PACKAGE_PIN F5 [get_ports sfp_refclk_n]
create_clock -period 6.400 -name sfp_refclk [get_ports sfp_refclk_p]

set_property PACKAGE_PIN B6 [get_ports sfp_a_rx_p]
set_property PACKAGE_PIN B5 [get_ports sfp_a_rx_n]
set_property PACKAGE_PIN A4 [get_ports sfp_a_tx_p]
set_property PACKAGE_PIN A3 [get_ports sfp_a_tx_n]
set_property PACKAGE_PIN D14 [get_ports sfp_a_tx_disable]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_a_tx_disable]
set_false_path -to [get_ports sfp_a_tx_disable]

set_property PACKAGE_PIN C4 [get_ports sfp_b_rx_p]
set_property PACKAGE_PIN C3 [get_ports sfp_b_rx_n]
set_property PACKAGE_PIN B2 [get_ports sfp_b_tx_p]
set_property PACKAGE_PIN B1 [get_ports sfp_b_tx_n]
set_property PACKAGE_PIN C14 [get_ports sfp_b_tx_disable]
set_property IOSTANDARD LVCMOS33 [get_ports sfp_b_tx_disable]
set_false_path -to [get_ports sfp_b_tx_disable]

## Config flash (dual-purpose bank 14 pins; CCLK via STARTUPE2)
set_property PACKAGE_PIN C23 [get_ports flash_cs_n]
set_property PACKAGE_PIN B24 [get_ports {flash_dq[0]}]
set_property PACKAGE_PIN A25 [get_ports {flash_dq[1]}]
set_property PACKAGE_PIN B22 [get_ports {flash_dq[2]}]
set_property PACKAGE_PIN A22 [get_ports {flash_dq[3]}]
set_property IOSTANDARD LVCMOS33 [get_ports {flash_cs_n flash_dq[*]}]
set_property PULLUP true [get_ports {flash_dq[*]}]
# The flash interface runs at <= 16 MHz with whole user_clk cycles of margin.
set_false_path -to [get_ports {flash_cs_n flash_dq[*]}]
set_false_path -from [get_ports {flash_dq[*]}]

## Reboot (IPROG via ICAPE2) runs on STARTUPE2 CFGMCLK (nominal 65 MHz, constrained with margin)
create_clock -period 12.000 -name cfgmclk [get_pins startup/CFGMCLK]

## SFP A GTX (gtx_ll_lane.v): eth10g instantiates the gtx10g_ll wizard's pieces, not its top level, so the
## IP's XDC (scoped to that module) does not apply: its clocks and synchroniser false path are here (the
## false path also covers the gtx10g_llm manual phase-alignment FSMs' sync blocks in eth/u_gta). Vivado's
## "Could not find module 'gtx10g_ll'" / 'gtx10g_llm' critical warnings about those IP XDCs are expected.
## TXOUTCLK = TXPLLREFCLK_DIV1 (156.25 MHz, the TX MMCM input), RXOUTCLK = RXOUTCLKPMA (322.27 MHz).
create_clock -name sfp_a_txoutclk -period 6.400 [get_pins -hier -filter {NAME =~ *gt0_gtx10g_ll_i*gtxe2_i/TXOUTCLK}]
create_clock -name sfp_a_rxoutclk -period 3.10303 [get_pins -hier -filter {NAME =~ *gt0_gtx10g_ll_i*gtxe2_i/RXOUTCLK}]
set_false_path -to [get_cells -hier -filter {NAME =~ eth/u_gta/* && NAME =~ *data_sync_reg1}]

## Async clock domains: sys clk, PCIe refclk (and its generated user clocks), SFP refclk with SFP A's
## TXOUTCLK (sfp_a_txoutclk above, a primary clock: the TX MMCM's input since 0x00110005, so the TX user / PCS
## clocks), and one recovered RX clock per cage (A: sfp_a_rxoutclk above, B: the gtx10g IP XDC's clock). Crossings use synchronisers,
## Gray-coded counters, or a toggle handshake (eth10g.v, top.v).
set_clock_groups -asynchronous \
  -group [get_clocks sys_clk] \
  -group [get_clocks -include_generated_clocks {pcie_refclk txoutclk_x0y0}] \
  -group [get_clocks -include_generated_clocks {sfp_refclk sfp_a_txoutclk}] \
  -group [get_clocks -include_generated_clocks sfp_a_rxoutclk] \
  -group [get_clocks -include_generated_clocks -of_objects [get_pins -hier -filter {NAME =~ *gt0_gtx10g_i*gtxe2_i/RXOUTCLK}]] \
  -group [get_clocks cfgmclk]

## Configuration
set_property CFGBVS VCCO [current_design]
set_property CONFIG_VOLTAGE 3.3 [current_design]
set_property BITSTREAM.CONFIG.SPI_BUSWIDTH 4 [current_design]
set_property BITSTREAM.GENERAL.COMPRESS TRUE [current_design]

## k7_trader: the KILL engage sequence crosses user_clk -> TX PCS clock Gray-coded (tr_shell.v);
## the async clock groups leave it unconstrained, so bound its skew to min(source, destination period):
## a Gray count steps once per source clock (user_clk, 4.0 ns), so 4.000 (as eth_cdc.tcl, xpm_cdc_gray).
set_bus_skew -from [get_cells trader/u_eseq_g_reg[*]] -to [get_cells trader/eg_s1_reg[*]] 4.000
## The lost-write capture (offset / value / count for the 0x30/0x0120 record) is read in the TX PCS
## clock after a toggle sync; bound its skew the same way.
set_bus_skew -from [get_cells {trader/u_lost_reg[*] trader/u_lost_a_reg[*] trader/u_lost_v_reg[*]}] -to [get_cells trader/m_rec_reg[*]] 6.000
## GT RX restart counts (eth10g.v rx_lock_wd, ETH_RXWD 0x044 / ETH_RXESC 0x048 in spi_regs): six Gray-coded
## bytes, sys_clk -> user_clk, 2-flop sync. Bound the skew to min(source 10 ns, destination 4 ns).
set_bus_skew -from [get_cells eth/rxwd_reg[*]] -to [get_cells regs/rxwd_s1_reg[*]] 4.000

# HLS strategy core: its one-hot FSM state bits each drive ~270 CE/D loads (5.3 ns of route at 347b26c);
# replicate in synthesis. hls, 347b26c: core worst +0.126 -> +0.402. It matches only with the HLS core
# (tr_shell HLS_CORE=1, what build.tcl always builds). With the stub core (HLS_CORE=0) no cell matches and
# set_property raises CRITICAL WARNING [Common 17-55]: delete this line for a stub build. (A guarded
# "-unmanaged" Tcl version was tried: Vivado then treats the property as implementation-only, so it
# would not replicate in synthesis.)
set_property MAX_FANOUT 48 [get_cells -hier -filter {NAME =~ *g_core.u_core/core/ap_CS_fsm_reg*}]
