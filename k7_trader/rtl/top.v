// k7_trader (see README.md): fair-value market taker on SFP A, built on k7_link. Both SFP+ cages answer
// ARP, ping and UDP echo (port 7); port A also
// sends a heartbeat ARP request for 10.20.0.2 once a second; port B transmits nothing else.
// PCIe Gen2 x4 endpoint (10ee:7022) with the BAR0 flash programmer
// and the REBOOT register from k7_cap (no capture, no DMA), per-port counters at 0x200/0x240.
//
// GTX: PCIe lanes 0..3 on X0Y3..X0Y0 (quad 115); SFP A/B on X0Y7/X0Y6 (quad 116, QPLL).
// LEDs: 0 heartbeat (sys clk)  1 PCIe link up  2 SFP A link   3 SFP A activity
//       4 SFP B link           5 SFP B activity
`default_nettype none
module top #(
  parameter TRADER_PORT = "A",    // "A" or "B": the SFP cage that carries the trader
  parameter integer STRAT_CORE = 2, // strategy core: 2 RTL (tr_strat_rtl), 1 HLS, 0 stub (tr_shell HLS_CORE)
  parameter integer RXCDC_RDREG = 0 // trader_port's RX crossing (tr_rxcdc): 1 registers its output (+6.2 ns; timing fallback)
) (
  input  wire       sys_clk,        // 100 MHz board oscillator
  output wire [5:0] led,

  input  wire       sfp_refclk_p, sfp_refclk_n,
  input  wire       sfp_a_rx_p, sfp_a_rx_n,
  output wire       sfp_a_tx_p, sfp_a_tx_n,
  output wire       sfp_a_tx_disable,
  input  wire       sfp_b_rx_p, sfp_b_rx_n,
  output wire       sfp_b_tx_p, sfp_b_tx_n,
  output wire       sfp_b_tx_disable,

  input  wire       pcie_perst_n,
  input  wire       pcie_refclk_p,
  input  wire       pcie_refclk_n,
  input  wire [3:0] pci_exp_rxp,
  input  wire [3:0] pci_exp_rxn,
  output wire [3:0] pci_exp_txp,
  output wire [3:0] pci_exp_txn,

  output wire       flash_cs_n,     // FCS_B
  inout  wire [3:0] flash_dq        // D00..D03
);
  // ---------------- clocks / resets ----------------
  wire refclk;
  IBUFDS_GTE2 refclk_ibuf (.O(refclk), .ODIV2(), .CEB(1'b0), .I(pcie_refclk_p), .IB(pcie_refclk_n));
  wire perst_n;
  IBUF perst_ibuf (.I(pcie_perst_n), .O(perst_n));

  wire user_clk, user_reset, user_lnk_up;

  // power-on reset for the register block (independent of the link state)
  reg [7:0] por_cnt = 8'd0;
  wire por = ~por_cnt[7];
  always @(posedge user_clk) if (por) por_cnt <= por_cnt + 8'd1;

  // ---------------- PCIe core ----------------
  wire [63:0] rx_tdata;  wire [7:0] rx_tkeep;  wire rx_tlast, rx_tvalid, rx_tready;  wire [21:0] rx_tuser;
  wire [63:0] tx_tdata;  wire [7:0] tx_tkeep;  wire tx_tlast, tx_tvalid, tx_tready;
  wire [15:0] cfg_command, cfg_dcommand;
  wire [7:0] cfg_bus;  wire [4:0] cfg_dev;  wire [2:0] cfg_fn;
  wire [15:0] cfg_lstatus;
  wire [5:0] ltssm;  wire sel_rate;  wire [1:0] sel_width;  wire cfg_to_turnoff;
  reg turnoff_ok = 1'b0;
  always @(posedge user_clk) turnoff_ok <= cfg_to_turnoff;

  pcie_x4 pcie (
    .pci_exp_txp(pci_exp_txp), .pci_exp_txn(pci_exp_txn),
    .pci_exp_rxp(pci_exp_rxp), .pci_exp_rxn(pci_exp_rxn),
    .int_pclk_out_slave(), .int_pipe_rxusrclk_out(), .int_rxoutclk_out(), .int_dclk_out(),
    .int_mmcm_lock_out(), .int_userclk1_out(), .int_userclk2_out(), .int_oobclk_out(),
    .int_qplllock_out(), .int_qplloutclk_out(), .int_qplloutrefclk_out(), .int_pclk_sel_slave(4'b0),
    .user_clk_out(user_clk), .user_reset_out(user_reset), .user_lnk_up(user_lnk_up), .user_app_rdy(),
    .tx_buf_av(), .tx_cfg_req(), .tx_err_drop(),
    .s_axis_tx_tready(tx_tready), .s_axis_tx_tdata(tx_tdata), .s_axis_tx_tkeep(tx_tkeep),
    .s_axis_tx_tlast(tx_tlast), .s_axis_tx_tvalid(tx_tvalid), .s_axis_tx_tuser(4'b0),
    .tx_cfg_gnt(1'b1),
    .m_axis_rx_tdata(rx_tdata), .m_axis_rx_tkeep(rx_tkeep), .m_axis_rx_tlast(rx_tlast),
    .m_axis_rx_tvalid(rx_tvalid), .m_axis_rx_tready(rx_tready), .m_axis_rx_tuser(rx_tuser),
    .rx_np_ok(1'b1), .rx_np_req(1'b1),
    .fc_cpld(), .fc_cplh(), .fc_npd(), .fc_nph(), .fc_pd(), .fc_ph(), .fc_sel(3'b0),
    .cfg_mgmt_do(), .cfg_mgmt_rd_wr_done(),
    .cfg_status(), .cfg_command(cfg_command), .cfg_dstatus(), .cfg_dcommand(cfg_dcommand), .cfg_lstatus(cfg_lstatus),
    .cfg_lcommand(), .cfg_dcommand2(), .cfg_pcie_link_state(),
    .cfg_pmcsr_pme_en(), .cfg_pmcsr_powerstate(), .cfg_pmcsr_pme_status(), .cfg_received_func_lvl_rst(),
    .cfg_mgmt_di(32'd0), .cfg_mgmt_byte_en(4'd0), .cfg_mgmt_dwaddr(10'd0), .cfg_mgmt_wr_en(1'b0),
    .cfg_mgmt_rd_en(1'b0), .cfg_mgmt_wr_readonly(1'b0),
    .cfg_err_ecrc(1'b0), .cfg_err_ur(1'b0), .cfg_err_cpl_timeout(1'b0), .cfg_err_cpl_unexpect(1'b0),
    .cfg_err_cpl_abort(1'b0), .cfg_err_posted(1'b0), .cfg_err_cor(1'b0), .cfg_err_atomic_egress_blocked(1'b0),
    .cfg_err_internal_cor(1'b0), .cfg_err_malformed(1'b0), .cfg_err_mc_blocked(1'b0), .cfg_err_poisoned(1'b0),
    .cfg_err_norecovery(1'b0), .cfg_err_tlp_cpl_header(48'd0), .cfg_err_cpl_rdy(), .cfg_err_locked(1'b0),
    .cfg_err_acs(1'b0), .cfg_err_internal_uncor(1'b0),
    .cfg_trn_pending(1'b0), .cfg_pm_halt_aspm_l0s(1'b0), .cfg_pm_halt_aspm_l1(1'b0),
    .cfg_pm_force_state_en(1'b0), .cfg_pm_force_state(2'b00), .cfg_dsn(64'h0000_0001_0000_0EE1),
    .cfg_interrupt(1'b0), .cfg_interrupt_rdy(), .cfg_interrupt_assert(1'b0), .cfg_interrupt_di(8'd0),
    .cfg_interrupt_do(), .cfg_interrupt_mmenable(), .cfg_interrupt_msienable(), .cfg_interrupt_msixenable(),
    .cfg_interrupt_msixfm(), .cfg_interrupt_stat(1'b0), .cfg_pciecap_interrupt_msgnum(5'd0),
    .cfg_to_turnoff(cfg_to_turnoff), .cfg_turnoff_ok(turnoff_ok),
    .cfg_bus_number(cfg_bus), .cfg_device_number(cfg_dev), .cfg_function_number(cfg_fn),
    .cfg_pm_wake(1'b0), .cfg_pm_send_pme_to(1'b0),
    .cfg_ds_bus_number(8'd0), .cfg_ds_device_number(5'd0), .cfg_ds_function_number(3'd0),
    .cfg_mgmt_wr_rw1c_as_rw(1'b0),
    .cfg_msg_received(), .cfg_msg_data(), .cfg_bridge_serr_en(), .cfg_slot_control_electromech_il_ctl_pulse(),
    .cfg_root_control_syserr_corr_err_en(), .cfg_root_control_syserr_non_fatal_err_en(),
    .cfg_root_control_syserr_fatal_err_en(), .cfg_root_control_pme_int_en(),
    .cfg_aer_rooterr_corr_err_reporting_en(), .cfg_aer_rooterr_non_fatal_err_reporting_en(),
    .cfg_aer_rooterr_fatal_err_reporting_en(), .cfg_aer_rooterr_corr_err_received(),
    .cfg_aer_rooterr_non_fatal_err_received(), .cfg_aer_rooterr_fatal_err_received(),
    .cfg_msg_received_err_cor(), .cfg_msg_received_err_non_fatal(), .cfg_msg_received_err_fatal(),
    .cfg_msg_received_pm_as_nak(), .cfg_msg_received_pm_pme(), .cfg_msg_received_pme_to_ack(),
    .cfg_msg_received_assert_int_a(), .cfg_msg_received_assert_int_b(), .cfg_msg_received_assert_int_c(),
    .cfg_msg_received_assert_int_d(), .cfg_msg_received_deassert_int_a(), .cfg_msg_received_deassert_int_b(),
    .cfg_msg_received_deassert_int_c(), .cfg_msg_received_deassert_int_d(), .cfg_msg_received_setslotpowerlimit(),
    .pl_directed_link_change(2'b00), .pl_directed_link_width(2'b00), .pl_directed_link_speed(1'b0),
    .pl_directed_link_auton(1'b0), .pl_upstream_prefer_deemph(1'b1),
    .pl_sel_lnk_rate(sel_rate), .pl_sel_lnk_width(sel_width), .pl_ltssm_state(ltssm),
    .pl_lane_reversal_mode(), .pl_phy_lnk_up(), .pl_tx_pm_state(), .pl_rx_pm_state(),
    .pl_link_upcfg_cap(), .pl_link_gen2_cap(), .pl_link_partner_gen2_supported(), .pl_initial_link_width(),
    .pl_directed_change_done(), .pl_received_hot_rst(), .pl_transmit_hot_rst(1'b0),
    .pl_downstream_deemph_source(1'b0),
    .cfg_err_aer_headerlog(128'd0), .cfg_aer_interrupt_msgnum(5'd0), .cfg_err_aer_headerlog_set(),
    .cfg_aer_ecrc_check_en(), .cfg_aer_ecrc_gen_en(), .cfg_vc_tcvc_map(),
    .sys_clk(refclk), .sys_rst_n(perst_n),
    .pcie_drp_clk(1'b1), .pcie_drp_en(1'b0), .pcie_drp_we(1'b0), .pcie_drp_addr(9'd0),
    .pcie_drp_di(16'd0), .pcie_drp_do(), .pcie_drp_rdy()
  );

  // ---------------- PCIe target ----------------
  wire p_req, p_we;  wire [11:2] p_addr;  wire [31:0] p_wdata;
  wire        bus_ack;  wire [31:0] bus_rdata;
  wire        p_ack;                       // bus_ack for a PCIe request (tr_regbus)
  wire        r_req, r_we;  wire [11:2] r_addr;  wire [31:0] r_wdata;   // the register bus (registered)
  wire [63:0] pio_tdata, dma_tdata;  wire [7:0] pio_tkeep, dma_tkeep;
  wire        pio_tlast, pio_tvalid, pio_tready, dma_tlast, dma_tvalid, dma_tready;

  pcie_pio pio (
    .clk(user_clk), .rst(user_reset),
    .rx_tdata(rx_tdata), .rx_tkeep(rx_tkeep), .rx_tlast(rx_tlast), .rx_tvalid(rx_tvalid),
    .rx_tready(rx_tready), .rx_tuser(rx_tuser),
    .tx_tdata(pio_tdata), .tx_tkeep(pio_tkeep), .tx_tlast(pio_tlast), .tx_tvalid(pio_tvalid), .tx_tready(pio_tready),
    .completer_id({cfg_bus, cfg_dev, cfg_fn}),
    .bus_req(p_req), .bus_we(p_we), .bus_addr(p_addr), .bus_wdata(p_wdata),
    .bus_ack(p_ack), .bus_rdata(bus_rdata)
  );

  // ---------------- TX arbiter: MMIO completions (pio) and log DMA writes (k7_cap's) ----------------
  // Ownership is taken at a TLP boundary (pio first) and held until its last beat.
  reg  [1:0]  tx_own = 2'd0;   // 0 free, 1 pio, 2 dma
  wire        g_pio = (tx_own == 2'd1) || (tx_own == 2'd0 && pio_tvalid);
  wire        g_dma = (tx_own == 2'd2) || (tx_own == 2'd0 && !pio_tvalid && dma_tvalid);
  assign tx_tdata  = g_pio ? pio_tdata  : dma_tdata;
  assign tx_tkeep  = g_pio ? pio_tkeep  : dma_tkeep;
  assign tx_tlast  = g_pio ? pio_tlast  : dma_tlast;
  assign tx_tvalid = g_pio ? pio_tvalid : (g_dma & dma_tvalid);
  assign pio_tready = g_pio & tx_tready;
  assign dma_tready = g_dma & tx_tready;
  always @(posedge user_clk) begin
    if (tx_tvalid && tx_tready) tx_own <= tx_tlast ? 2'd0 : (g_pio ? 2'd1 : 2'd2);
    if (user_reset) tx_own <= 2'd0;
  end

  // ---------------- JTAG-to-AXI master (AXI4-Lite) ----------------
  wire [31:0] awaddr, wdata_a, araddr;  wire awvalid, wvalid, arvalid, bready, rready;
  wire [3:0] wstrb;
  wire awready, wready, bvalid, arready, rvalid;
  wire [31:0] rdata_a;

  jtag_axi_m jtag_axi (
    .aclk(user_clk), .aresetn(~por),
    .m_axi_awaddr(awaddr), .m_axi_awprot(), .m_axi_awvalid(awvalid), .m_axi_awready(awready),
    .m_axi_wdata(wdata_a), .m_axi_wstrb(wstrb), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
    .m_axi_bresp(2'b00), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
    .m_axi_araddr(araddr), .m_axi_arprot(), .m_axi_arvalid(arvalid), .m_axi_arready(arready),
    .m_axi_rdata(rdata_a), .m_axi_rresp(2'b00), .m_axi_rvalid(rvalid), .m_axi_rready(rready)
  );

  // PCIe + JTAG-AXI onto the register bus (registered once before it fans out to the blocks)
  tr_regbus regbus (
    .clk(user_clk), .rst(por),
    .p_req(p_req), .p_we(p_we), .p_addr(p_addr), .p_wdata(p_wdata), .p_ack(p_ack),
    .awaddr(awaddr), .awvalid(awvalid), .awready(awready), .wdata_a(wdata_a), .wvalid(wvalid), .wready(wready),
    .bvalid(bvalid), .bready(bready), .araddr(araddr), .arvalid(arvalid), .arready(arready),
    .rvalid(rvalid), .rdata_a(rdata_a), .rready(rready),
    .r_req(r_req), .r_we(r_we), .r_addr(r_addr), .r_wdata(r_wdata), .bus_ack(bus_ack), .bus_rdata(bus_rdata));

  // ---------------- SPI registers + flash pins ----------------
  wire spi_sck, spi_cs_n, spi_mosi, spi_miso, spi_busy;
  wire [31:0] link_status = {16'd0, user_lnk_up, 1'b0, sel_width, 3'd0, sel_rate, 2'b00, ltssm};

  // ---------------- 10GBASE-R on both SFP cages ----------------
  wire [5:0]   eth_led;
  wire [1:0]   eth_link;
  wire [31:0]  eth_stat;
  wire [255:0] eth_rates;
  wire         eth_rates_tgl;
  wire         tx_pcs_clk, tx_pcs_rst, rx_pcs_clk_a, rx_pcs_rst_a, rx_pcs_clk_b, rx_pcs_rst_b;
  wire [63:0]  xgmii_rxd_a, xgmii_rxd_b, xgmii_txd_a, xgmii_txd_b;
  wire [7:0]   xgmii_rxc_a, xgmii_rxc_b, xgmii_txc_a, xgmii_txc_b;
  wire [31:0]  spi_rdata;
  wire [47:0]  eth_rxwd;      // GT RX restart counts (eth10g clk, Gray), ETH_RXWD 0x044, ETH_RXESC 0x048

  eth10g eth (
    .clk(sys_clk), .led(eth_led),
    .stat(eth_stat), .rates(eth_rates), .rates_tgl(eth_rates_tgl),
    .sfp_refclk_p(sfp_refclk_p), .sfp_refclk_n(sfp_refclk_n),
    .sfp_a_rx_p(sfp_a_rx_p), .sfp_a_rx_n(sfp_a_rx_n),
    .sfp_a_tx_p(sfp_a_tx_p), .sfp_a_tx_n(sfp_a_tx_n), .sfp_a_tx_disable(sfp_a_tx_disable),
    .sfp_b_rx_p(sfp_b_rx_p), .sfp_b_rx_n(sfp_b_rx_n),
    .sfp_b_tx_p(sfp_b_tx_p), .sfp_b_tx_n(sfp_b_tx_n), .sfp_b_tx_disable(sfp_b_tx_disable),
    .tx_pcs_clk_o(tx_pcs_clk), .tx_pcs_rst_o(tx_pcs_rst),
    .xgmii_txd_a(xgmii_txd_a), .xgmii_txc_a(xgmii_txc_a),
    .xgmii_txd_b(xgmii_txd_b), .xgmii_txc_b(xgmii_txc_b),
    .rx_pcs_clk_a(rx_pcs_clk_a), .rx_pcs_rst_a(rx_pcs_rst_a),
    .xgmii_rxd_a(xgmii_rxd_a), .xgmii_rxc_a(xgmii_rxc_a),
    .rx_pcs_clk_b(rx_pcs_clk_b), .rx_pcs_rst_b(rx_pcs_rst_b),
    .xgmii_rxd_b(xgmii_rxd_b), .xgmii_rxc_b(xgmii_rxc_b), .link(eth_link), .rxwd(eth_rxwd)
  );

  // ---------------- one MAC + responder per cage ----------------
  localparam [47:0] MAC_A = 48'h02_4B_37_00_00_6E, MAC_B = 48'h02_4B_37_00_01_01;
  localparam [31:0] IP_A  = {8'd10, 8'd20, 8'd0, 8'd1}, IP_B = {8'd10, 8'd10, 8'd0, 8'd1};
  wire [255:0] st_a, st_b;
  wire         st_tgl_a, st_tgl_b, act_a, act_b;

  // TRADER_PORT "A" (default): port A (10.20.0.1, KU5P lane 1) carries the trader plus the
  // k7_link responder and the 1/s ARP heartbeat for the exchange end (10.20.0.2); port B is the
  // plain k7_link responder (10.10.0.1). "B": the same with the cages swapped (trader on SFP B,
  // 10.10.0.1, heartbeat and exchange reset IP 10.10.0.2, e.g. zlab ens6d1); each cage keeps its
  // own MAC, IP and status registers.
  localparam TB = (TRADER_PORT == "B");

  // The trader's reset (trader_port's TX side and tr_shell): eth's TX PCS reset, piped two stages
  // in the TX PCS clock. That net drives ~500 loads across the chip, and its route to tr_shell's
  // reset replicas was a txclk2 worst path (+0.138 ns, 5.6 ns of route). Both trader blocks get
  // this delayed reset: trader_port leaves it two cycles after the rest of the TX PCS domain
  // (eth10g, link_port), and tr_shell, which registers it once more (its replicated rst), one
  // cycle after trader_port. Nothing reaches the shell in that cycle: trader_port's RX FIFO starts
  // empty (a frame takes many cycles to arrive) and the shell's order stream is idle in reset.
  // p2 is the one with the loads (~235 in trader_port, plus tr_shell's rst replicas): it is replicated
  // (max_fanout) so each copy can sit near its loads; p1 feeds only the p2 copies. (#84 review: with
  // max_fanout on p1, p2 stayed one flop driving 309 loads and the path kept its 6 ns route.)
  (* shreg_extract = "no" *)                  reg tr_rst_p1 = 1'b1;
  (* shreg_extract = "no", max_fanout = 32 *) reg tr_rst_p2 = 1'b1;
  always @(posedge tx_pcs_clk) begin tr_rst_p1 <= tx_pcs_rst;  tr_rst_p2 <= tr_rst_p1; end
  wire tr_rst = tr_rst_p2;
  wire        tr_rx_clk  = TB ? rx_pcs_clk_b : rx_pcs_clk_a,  tr_rx_rst  = TB ? rx_pcs_rst_b : rx_pcs_rst_a;
  wire        lk_rx_clk  = TB ? rx_pcs_clk_a : rx_pcs_clk_b,  lk_rx_rst  = TB ? rx_pcs_rst_a : rx_pcs_rst_b;
  wire [63:0] tr_rxd = TB ? xgmii_rxd_b : xgmii_rxd_a,  lk_rxd = TB ? xgmii_rxd_a : xgmii_rxd_b;
  wire [7:0]  tr_rxc = TB ? xgmii_rxc_b : xgmii_rxc_a,  lk_rxc = TB ? xgmii_rxc_a : xgmii_rxc_b;
  wire [63:0] tr_txd, lk_txd;  wire [7:0] tr_txc, lk_txc;
  assign xgmii_txd_a = TB ? lk_txd : tr_txd;  assign xgmii_txc_a = TB ? lk_txc : tr_txc;
  assign xgmii_txd_b = TB ? tr_txd : lk_txd;  assign xgmii_txc_b = TB ? tr_txc : lk_txc;
  localparam [47:0] TR_MAC = TB ? MAC_B : MAC_A,  LK_MAC = TB ? MAC_A : MAC_B;
  localparam [31:0] TR_IP  = TB ? IP_B  : IP_A,   LK_IP  = TB ? IP_A  : IP_B;
  localparam [31:0] EX_IP  = TB ? {8'd10, 8'd10, 8'd0, 8'd2} : {8'd10, 8'd20, 8'd0, 8'd2};
  wire        tr_link = TB ? eth_link[1] : eth_link[0];
  wire [255:0] st_tr, st_lk;  wire st_tgl_tr, st_tgl_lk, act_tr, act_lk;
  assign st_a = TB ? st_lk : st_tr;  assign st_tgl_a = TB ? st_tgl_lk : st_tgl_tr;  assign act_a = TB ? act_lk : act_tr;
  assign st_b = TB ? st_tr : st_lk;  assign st_tgl_b = TB ? st_tgl_tr : st_tgl_lk;  assign act_b = TB ? act_tr : act_lk;

  wire        rb_valid, rb_last, rb_user;  wire [63:0] rb_data;  wire [7:0] rb_keep;
  wire        ot_valid, ot_ready, ot_last, ot_user;  wire [63:0] ot_data;  wire [7:0] ot_keep;
  trader_port #(.LOCAL_MAC(TR_MAC), .LOCAL_IP(TR_IP), .HB_PERIOD(156_250_000), .HB_TPA(EX_IP), .RXCDC_RDREG(RXCDC_RDREG)) port_tr (
    .tx_clk(tx_pcs_clk), .tx_rst(tr_rst), .rx_clk(tr_rx_clk), .rx_rst(tr_rx_rst),
    .xgmii_txd(tr_txd), .xgmii_txc(tr_txc), .xgmii_rxd(tr_rxd), .xgmii_rxc(tr_rxc),
    .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
    .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last), .ot_user(ot_user),
    .st(st_tr), .st_tgl(st_tgl_tr), .act(act_tr));

  wire [31:0] rdata_tr;
  wire         ld_mode, ld_ready, ld_take;
  wire [511:0] ld_data;
  tr_shell #(.LOCAL_MAC(TR_MAC), .LOCAL_IP(TR_IP), .EX_IP(EX_IP), .HLS_CORE(STRAT_CORE)) trader (
    .clk(tx_pcs_clk), .rst_i(tr_rst),
    .rb_valid(rb_valid), .rb_data(rb_data), .rb_keep(rb_keep), .rb_last(rb_last), .rb_user(rb_user),
    .ot_valid(ot_valid), .ot_ready(ot_ready), .ot_data(ot_data), .ot_keep(ot_keep), .ot_last(ot_last), .ot_user(ot_user),
    .link(tr_link),
    .uclk(user_clk), .urst(por), .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata),
    .rdata(rdata_tr),
    .log_dma_mode(ld_mode), .log_dma_ready(ld_ready), .log_dma_data(ld_data), .log_dma_take(ld_take));

  // ---------------- log DMA, BAR0 0x100..0x17F (ku5p_exchange/doc/logdma.md) ----------------
  wire [31:0] rdata_ld;
  tr_logdma logdma (
    .clk(user_clk), .rst(por | user_reset),
    .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .rdata(rdata_ld),
    .requester_id({cfg_bus, cfg_dev, cfg_fn}), .bus_master_en(cfg_command[2]), .cfg_mps(cfg_dcommand[7:5]),
    .rec_ready(ld_ready), .rec_data(ld_data), .rec_take(ld_take), .dma_mode(ld_mode),
    .tx_tdata(dma_tdata), .tx_tkeep(dma_tkeep), .tx_tlast(dma_tlast), .tx_tvalid(dma_tvalid),
    .tx_tready(dma_tready));
  link_port #(.LOCAL_MAC(LK_MAC), .LOCAL_IP(LK_IP)) port_lk (
    .tx_clk(tx_pcs_clk), .tx_rst(tx_pcs_rst), .rx_clk(lk_rx_clk), .rx_rst(lk_rx_rst),
    .xgmii_txd(lk_txd), .xgmii_txc(lk_txc), .xgmii_rxd(lk_rxd), .xgmii_rxc(lk_rxc),
    .st(st_lk), .st_tgl(st_tgl_lk), .act(act_lk));

  wire [31:0] rdata_pa, rdata_pb;
  link_regs #(.MAC(MAC_A), .IP(IP_A)) regs_a (.clk(user_clk), .req(r_req), .addr(r_addr[5:2]),
    .rdata(rdata_pa), .st(st_a), .st_tgl(st_tgl_a), .link(eth_link[0]));
  link_regs #(.MAC(MAC_B), .IP(IP_B)) regs_b (.clk(user_clk), .req(r_req), .addr(r_addr[5:2]),
    .rdata(rdata_pb), .st(st_b), .st_tgl(st_tgl_b), .link(eth_link[1]));

  // register read mux: 0x100..0x17F log DMA, 0x200..0x23F port A, 0x240..0x27F port B,
  // 0xE00..0xFFF trader (all answer one cycle after req; spi_regs acks every request)
  reg sel_a = 1'b0, sel_b = 1'b0, sel_tr = 1'b0, sel_ld = 1'b0;
  always @(posedge user_clk) if (r_req) begin
    sel_a  <= (r_addr[11:6] == 6'h08);
    sel_b  <= (r_addr[11:6] == 6'h09);
    sel_tr <= (r_addr[11:9] == 3'b111);
    sel_ld <= (r_addr[11:7] == 5'b00010);
  end
  assign bus_rdata = sel_a ? rdata_pa : sel_b ? rdata_pb : sel_tr ? rdata_tr : sel_ld ? rdata_ld : spi_rdata;

  // sys_clk -> user_clk. Status bits are independent flags: plain 2-flop sync.
  // Rates hold for 1 s after rates_tgl flips: capture them once the toggle has
  // crossed (by then they are long stable).
  (* ASYNC_REG = "TRUE" *) reg [31:0] eth_stat_s1 = 0, eth_stat_s2 = 0;
  (* ASYNC_REG = "TRUE" *) reg [2:0]  eth_tgl_s = 0;
  reg [255:0] eth_rates_u = 0;
  always @(posedge user_clk) begin
    eth_stat_s1 <= eth_stat;
    eth_stat_s2 <= eth_stat_s1;
    eth_tgl_s   <= {eth_tgl_s[1:0], eth_rates_tgl};
    if (eth_tgl_s[2] != eth_tgl_s[1]) eth_rates_u <= eth_rates;
  end

  wire reboot_go;
  spi_regs regs (
    .clk(user_clk), .rst(por),
    .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .ack(bus_ack), .rdata(spi_rdata),
    .link_status(link_status),
    .eth_stat(eth_stat_s2), .eth_rates(eth_rates_u), .eth_rxwd(eth_rxwd),
    .spi_sck(spi_sck), .spi_cs_n(spi_cs_n), .spi_mosi(spi_mosi), .spi_miso(spi_miso), .busy_o(spi_busy),
    .reboot_go(reboot_go)
  );

  // reboot from flash: IPROG through ICAPE2, clocked by CFGMCLK (~65 MHz)
  wire cfgmclk, icap_clk;
  BUFG cfgmclk_bufg (.I(cfgmclk), .O(icap_clk));
  fpga_reboot #(.FAMILY("7S")) reboot (.clk(user_clk), .go(reboot_go), .icap_clk(icap_clk), .busy());

  STARTUPE2 #(.PROG_USR("FALSE"), .SIM_CCLK_FREQ(0.0)) startup (
    .CFGCLK(), .CFGMCLK(cfgmclk), .EOS(), .PREQ(),
    .CLK(1'b0), .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1), .PACK(1'b0),
    .USRCCLKO(spi_sck), .USRCCLKTS(1'b0), .USRDONEO(1'b1), .USRDONETS(1'b1)
  );

  (* IOB = "TRUE" *) reg cs_q = 1'b1, mosi_q = 1'b1;
  (* IOB = "TRUE" *) reg miso_q;
  always @(posedge user_clk) begin
    cs_q <= spi_cs_n;
    mosi_q <= spi_mosi;
    miso_q <= flash_dq[1];
  end
  assign flash_cs_n  = cs_q;
  assign flash_dq[0] = mosi_q;
  assign flash_dq[1] = 1'bz;
  assign flash_dq[2] = 1'b1;   // WP#
  assign flash_dq[3] = 1'b1;   // HOLD# / RESET#
  assign spi_miso = miso_q;

  // ---------------- LEDs ----------------
  reg [26:0] hb_sys = 27'd0;
  always @(posedge sys_clk) hb_sys <= hb_sys + 27'd1;
  reg [26:0] hb_usr = 27'd0;
  always @(posedge user_clk) hb_usr <= hb_usr + 27'd1;
  assign led = {act_b, eth_link[1], act_a, eth_link[0], user_lnk_up, hb_sys[26]};
endmodule
`default_nettype wire
