// KU5P board: ku5p_10g = ku5p_pcie (PCIe endpoint 10ee:9021, BAR0 4 KB, config-flash SPI master,
// REBOOT register, ID "KUPC", so `fpgaflash -b ku5p` keeps working) plus 4 x 10GBASE-R on the
// QSFP28 cage (qsfp10g.v, registers at 0xC00, see q_regs below).
//
// Original ku5p_pcie notes:
// KU5P board: PCIe endpoint (pcie4_uscale_plus, default Gen3 x8, 256-bit @ 250 MHz,
// 10ee:9021, BAR0 4 KB) with a BAR0-mapped SPI master for the configuration
// flash. Same register map as k7_pcie (see spi_regs.v), ID "KUPC".
// The same registers are reachable over JTAG through a JTAG-to-AXI master.
//
// UltraScale+ difference from the K7 design: the primary QSPI pins (D00-D03,
// FCS_B, CCLK) are dedicated bank-0 pins, so they have no top-level ports and
// are driven only through STARTUPE3 (DO/DTS/DI/FCSBO/USRCCLKO).
// Define DUAL_QSPI for boards with a second flash (x8 dual QSPI): that one
// sits on the multi-function pins D04-D07 / FCS2_B, which are user I/O.
// Define BOARD_LEDS to drive the six user LEDs.
`default_nettype none
module top #(
  parameter LANES  = 8,
  parameter DATA_W = 256        // must match axisten_if_width in gen_ip.tcl
) (
  input  wire              pcie_perst_n,
  input  wire              pcie_refclk_p,
  input  wire              pcie_refclk_n,
  input  wire [LANES-1:0]  pci_exp_rxp,
  input  wire [LANES-1:0]  pci_exp_rxn,
  output wire [LANES-1:0]  pci_exp_txp,
  output wire [LANES-1:0]  pci_exp_txn,
  // QSFP28 (quad 227, 100 MHz refclk on K7/K6; control pins on bank 86, 3.3 V)
  input  wire              qsfp_refclk_p,
  input  wire              qsfp_refclk_n,
  input  wire              sys_clk_p,      // 100 MHz system oscillator, H23 / H24 (bank 66), DIFF_SSTL12
  input  wire              sys_clk_n,
  input  wire [3:0]        qsfp_rx_p,
  input  wire [3:0]        qsfp_rx_n,
  output wire [3:0]        qsfp_tx_p,
  output wire [3:0]        qsfp_tx_n,
  output wire              qsfp_modsel_n,
  output wire              qsfp_reset_n,
  output wire              qsfp_lpmode,
  input  wire              qsfp_modprs_n,
  input  wire              qsfp_int_n
`ifdef DUAL_QSPI
  ,
  output wire              flash2_cs_n,   // FCS2_B
  inout  wire [3:0]        flash2_dq      // D04..D07
`endif
`ifdef BOARD_LEDS
  ,
  output wire [5:0]        led
`endif
);
  localparam NDW = DATA_W / 32;
`ifdef DUAL_QSPI
  localparam [31:0] FEAT = 32'hB;   // [0] second flash, [1] reboot, [3] QSFP 4x10G
`else
  localparam [31:0] FEAT = 32'hA;   // [1] reboot, [3] QSFP 4x10G (registers at 0xC00)
`endif

  // ---------------- clocks / resets ----------------
  wire refclk_gt, refclk_div2;
  IBUFDS_GTE4 #(.REFCLK_HROW_CK_SEL(2'b00)) refclk_ibuf (
    .O(refclk_gt), .ODIV2(refclk_div2), .CEB(1'b0), .I(pcie_refclk_p), .IB(pcie_refclk_n));
  wire perst_n;
  IBUF perst_ibuf (.I(pcie_perst_n), .O(perst_n));

  wire user_clk, user_reset, user_lnk_up;

  // power-on reset for the register block (independent of the link state)
  reg [7:0] por_cnt = 8'd0;
  wire por = ~por_cnt[7];
  always @(posedge user_clk) if (por) por_cnt <= por_cnt + 8'd1;

  // ---------------- PCIe core ----------------
  wire [DATA_W-1:0] cq_tdata;  wire [NDW-1:0] cq_tkeep;  wire cq_tlast, cq_tvalid, cq_tready;
  wire [87:0]       cq_tuser;
  wire [DATA_W-1:0] cc_tdata;  wire [NDW-1:0] cc_tkeep;  wire cc_tlast, cc_tvalid;  wire [3:0] cc_tready;
  wire [255:0] rq_tdata;  wire [7:0] rq_tkeep;  wire rq_tlast, rq_tvalid;  wire [61:0] rq_tuser;  wire [3:0] rq_tready;
  wire [1:0]  max_payload;  wire [15:0] func_status;
  wire [5:0] ltssm;  wire [1:0] cur_speed;  wire [2:0] neg_width;
  wire       pwr_chg;
  wire       phy_rdy;

  // Unlisted inputs (MSI, cfg_mgmt, ...) are tied low by synthesis. RQ: the log DMA (ex_logdma, posted
  // writes only, so RC is never used).
  pcie_ku pcie (
    .pci_exp_txp(pci_exp_txp), .pci_exp_txn(pci_exp_txn),
    .pci_exp_rxp(pci_exp_rxp), .pci_exp_rxn(pci_exp_rxn),
    .user_clk(user_clk), .user_reset(user_reset), .user_lnk_up(user_lnk_up),

    .s_axis_rq_tdata(rq_tdata), .s_axis_rq_tkeep(rq_tkeep), .s_axis_rq_tlast(rq_tlast),
    .s_axis_rq_tuser(rq_tuser), .s_axis_rq_tvalid(rq_tvalid), .s_axis_rq_tready(rq_tready),
    .m_axis_rc_tdata(), .m_axis_rc_tkeep(), .m_axis_rc_tlast(), .m_axis_rc_tuser(),
    .m_axis_rc_tvalid(), .m_axis_rc_tready(1'b1),

    .m_axis_cq_tdata(cq_tdata), .m_axis_cq_tkeep(cq_tkeep), .m_axis_cq_tlast(cq_tlast),
    .m_axis_cq_tuser(cq_tuser), .m_axis_cq_tvalid(cq_tvalid), .m_axis_cq_tready(cq_tready),
    .s_axis_cc_tdata(cc_tdata), .s_axis_cc_tkeep(cc_tkeep), .s_axis_cc_tlast(cc_tlast),
    .s_axis_cc_tuser(33'd0), .s_axis_cc_tvalid(cc_tvalid), .s_axis_cc_tready(cc_tready),

    .pcie_cq_np_req(2'b11),          // no NP flow control from the user side
    .pcie_cq_np_req_count(),

    .cfg_max_payload(max_payload), .cfg_function_status(func_status),
    .cfg_ltssm_state(ltssm), .cfg_current_speed(cur_speed), .cfg_negotiated_width(neg_width),
    .cfg_dsn(64'h0000_0002_0000_0EE1),
    .cfg_link_training_enable(1'b1),
    .cfg_config_space_enable(1'b1),
    .cfg_power_state_change_interrupt(pwr_chg), .cfg_power_state_change_ack(pwr_chg),
    .cfg_err_cor_in(1'b0), .cfg_err_uncor_in(1'b0), .cfg_flr_done(4'd0),
    .cfg_interrupt_int(4'd0), .cfg_interrupt_pending(4'd0), .cfg_interrupt_sent(),
    .cfg_hot_reset_in(1'b0), .cfg_req_pm_transition_l23_ready(1'b0),

    .sys_clk(refclk_div2), .sys_clk_gt(refclk_gt), .sys_reset(perst_n),   // sys_reset is PERST#, active low
    .phy_rdy_out(phy_rdy)
  );

  // ---------------- PCIe target ----------------
  wire [2:0] pio_state;  wire [31:0] pio_dw0, pio_dw2;
  wire p_req;
  // debug counters (0x024): CQ beats, CC beats, PCIe register accesses
  reg [7:0] cq_cnt = 8'd0, cc_cnt = 8'd0, pb_cnt = 8'd0;
  always @(posedge user_clk) begin
    if (cq_tvalid && cq_tready) cq_cnt <= cq_cnt + 8'd1;
    if (cc_tvalid && cc_tready[0]) cc_cnt <= cc_cnt + 8'd1;
    if (p_req) pb_cnt <= pb_cnt + 8'd1;
  end
  wire [31:0] dbg0;
  wire p_we;  wire [11:2] p_addr;  wire [31:0] p_wdata;
  assign dbg0 = {cq_cnt, cc_cnt, pb_cnt, cq_tvalid, cq_tready, cc_tvalid, cc_tready[0], 1'b0, pio_state};
  wire        bus_ack;  wire [31:0] bus_rdata, spi_rdata;
  reg  [31:0] q_rdata = 32'd0;
  wire [31:0] ex_rdata, ldma_rdata;
  // spi_regs returns 0 for 0x030..0x0F8, 0x100..0x3FC and 0xC00..0xFFC; ex_regs 0 outside 0xE00..0xFFC;
  // ex_logdma 0 outside 0x100..0x17F
  assign bus_rdata = spi_rdata | q_rdata | ex_rdata | ldma_rdata;
  reg         ack_to_pcie;

  pcie_cq_pio #(.DATA_W(DATA_W)) pio (
    .clk(user_clk), .rst(user_reset),
    .cq_tdata(cq_tdata), .cq_tlast(cq_tlast), .cq_tvalid(cq_tvalid), .cq_tready(cq_tready),
    .cq_tuser(cq_tuser),
    .cc_tdata(cc_tdata), .cc_tkeep(cc_tkeep), .cc_tlast(cc_tlast), .cc_tvalid(cc_tvalid),
    .cc_tready(cc_tready[0]),
    .bus_req(p_req), .bus_we(p_we), .bus_addr(p_addr), .bus_wdata(p_wdata),
    .bus_ack(bus_ack & ack_to_pcie), .bus_rdata(bus_rdata),
    .dbg_state(pio_state), .dbg_dw0(pio_dw0), .dbg_dw2(pio_dw2)
  );

  // ---------------- JTAG-to-AXI master (AXI4-Lite) ----------------
  wire [31:0] awaddr, wdata_a, araddr;  wire awvalid, wvalid, arvalid, bready, rready;
  wire [3:0] wstrb;
  reg  awready = 1'b0, wready = 1'b0, bvalid = 1'b0, arready = 1'b0, rvalid = 1'b0;
  reg  [31:0] rdata_a;

  jtag_axi_m jtag_axi (
    .aclk(user_clk), .aresetn(~por),
    .m_axi_awaddr(awaddr), .m_axi_awprot(), .m_axi_awvalid(awvalid), .m_axi_awready(awready),
    .m_axi_wdata(wdata_a), .m_axi_wstrb(wstrb), .m_axi_wvalid(wvalid), .m_axi_wready(wready),
    .m_axi_bresp(2'b00), .m_axi_bvalid(bvalid), .m_axi_bready(bready),
    .m_axi_araddr(araddr), .m_axi_arprot(), .m_axi_arvalid(arvalid), .m_axi_arready(arready),
    .m_axi_rdata(rdata_a), .m_axi_rresp(2'b00), .m_axi_rvalid(rvalid), .m_axi_rready(rready)
  );

  // AXI-Lite to register bus (same as k7_pcie). PCIe has priority.
  localparam A_IDLE = 2'd0, A_WAIT_W = 2'd1, A_WAIT_R = 2'd2;
  reg [1:0]  ast = A_IDLE;
  reg        a_pend = 1'b0, a_we = 1'b0;
  reg [31:0] a_addr_q, a_wdata_q;
  wire       a_go = a_pend & ~p_req;
  reg        ack_to_axi = 1'b0;
  always @(posedge user_clk) begin
    awready <= 1'b0;  wready <= 1'b0;  arready <= 1'b0;
    ack_to_axi <= a_go;
    if (a_go) a_pend <= 1'b0;
    if (bvalid && bready) bvalid <= 1'b0;
    if (rvalid && rready) rvalid <= 1'b0;
    if (por) begin
      ast <= A_IDLE;  bvalid <= 1'b0;  rvalid <= 1'b0;  a_pend <= 1'b0;
    end else case (ast)
      A_IDLE: if (!bvalid && !rvalid && !awready && !arready) begin
        if (awvalid && wvalid) begin
          awready <= 1'b1;  wready <= 1'b1;
          a_addr_q <= awaddr;  a_wdata_q <= wdata_a;
          a_pend <= 1'b1;  a_we <= 1'b1;  ast <= A_WAIT_W;
        end else if (arvalid) begin
          arready <= 1'b1;
          a_addr_q <= araddr;
          a_pend <= 1'b1;  a_we <= 1'b0;  ast <= A_WAIT_R;
        end
      end
      A_WAIT_W: if (ack_to_axi) begin bvalid <= 1'b1; ast <= A_IDLE; end
      A_WAIT_R: if (ack_to_axi) begin rvalid <= 1'b1; rdata_a <= bus_rdata; ast <= A_IDLE; end
      default: ast <= A_IDLE;
    endcase
  end

  wire        r_req   = p_req | a_go;
  wire        r_we    = p_req ? p_we : a_we;
  wire [11:2] r_addr  = p_req ? p_addr : a_addr_q[11:2];
  wire [31:0] r_wdata = p_req ? p_wdata : a_wdata_q;
  always @(posedge user_clk) ack_to_pcie <= p_req;

  // ---------------- SPI registers ----------------
  wire spi_sck, spi_cs_n, spi_mosi, spi_miso, spi_busy, spi_sel;
  wire reboot_go, cfgmclk;
  // LINK: [15] link up, [14:12] negotiated width (0=x1 1=x2 2=x4 3=x8),
  //       [9:8] speed (0=2.5 1=5 2=8 GT/s), [5:0] LTSSM
  // debug: [16] phy_rdy, [17] PERST# (high = released), [18] user_reset,
  //        [29:24] highest LTSSM state seen since configuration
  reg [1:0] perst_s = 2'b00, phy_s = 2'b00;
  reg [5:0] ltssm_max = 6'd0;
  always @(posedge user_clk) begin
    perst_s <= {perst_s[0], perst_n};
    phy_s   <= {phy_s[0], phy_rdy};
    if (ltssm > ltssm_max) ltssm_max <= ltssm;
  end
  wire [31:0] link_status = {2'b00, ltssm_max, 5'd0, user_reset, perst_s[1], phy_s[1],
                             user_lnk_up, neg_width, 2'b00, cur_speed, 2'b00, ltssm};

  // user_clk is 250 MHz here: reset SCK half period 8 -> 15.6 MHz (as on the K7)
  spi_regs #(.ID(32'h4B555043), .VERSION(32'h00100014), .FEAT(FEAT), .HALF_RESET(8'd8)) regs (
    .clk(user_clk), .rst(por),
    .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .ack(bus_ack), .rdata(spi_rdata),
    .link_status(link_status),
    .dbg0(dbg0), .dbg1(pio_dw0), .dbg2(pio_dw2),
    .spi_sck(spi_sck), .spi_cs_n(spi_cs_n), .spi_mosi(spi_mosi), .spi_miso(spi_miso),
    .spi_sel(spi_sel), .busy_o(spi_busy), .reboot_go(reboot_go)
  );

  // ---------------- primary flash via STARTUPE3 ----------------
  reg  cs0_q = 1'b1, mosi_q = 1'b1;
  wire [3:0] sdi;
  always @(posedge user_clk) begin
    cs0_q  <= spi_cs_n | spi_sel;
    mosi_q <= spi_mosi;
  end

  STARTUPE3 #(.PROG_USR("FALSE"), .SIM_CCLK_FREQ(0.0)) startup (
    .CFGCLK(), .CFGMCLK(cfgmclk), .EOS(), .PREQ(),
    .DI(sdi),                          // D00..D03 inputs
    .DO({2'b11, 1'b1, mosi_q}),        // D00 = MOSI, D02 = WP#, D03 = HOLD#/RESET#
    .DTS(4'b0010),                     // D01 (MISO) tristated, others driven
    .FCSBO(cs0_q), .FCSBTS(1'b0),
    .GSR(1'b0), .GTS(1'b0), .KEYCLEARB(1'b1), .PACK(1'b0),
    .USRCCLKO(spi_sck), .USRCCLKTS(1'b0),
    .USRDONEO(1'b1), .USRDONETS(1'b1)
  );

  // ---------------- reboot from flash (IPROG via ICAPE3, clocked by CFGMCLK ~50 MHz) ----------------
  wire icap_clk;
  BUFG cfgmclk_bufg (.I(cfgmclk), .O(icap_clk));
  fpga_reboot #(.FAMILY("USP")) reboot (.clk(user_clk), .go(reboot_go), .icap_clk(icap_clk), .busy());

  reg miso0_q;
  always @(posedge user_clk) miso0_q <= sdi[1];

`ifdef DUAL_QSPI
  // ---------------- second flash on D04..D07 / FCS2_B (shares CCLK) ----------------
  (* IOB = "TRUE" *) reg cs1_q = 1'b1, mosi1_q = 1'b1;
  (* IOB = "TRUE" *) reg miso1_q;
  always @(posedge user_clk) begin
    cs1_q   <= spi_cs_n | ~spi_sel;
    mosi1_q <= spi_mosi;
    miso1_q <= flash2_dq[1];
  end
  assign flash2_cs_n  = cs1_q;
  assign flash2_dq[0] = mosi1_q;
  assign flash2_dq[1] = 1'bz;
  assign flash2_dq[2] = 1'b1;
  assign flash2_dq[3] = 1'b1;
  assign spi_miso = spi_sel ? miso1_q : miso0_q;
`else
  assign spi_miso = miso0_q;
`endif

  // ---------------- QSFP28 4 x 10GBASE-R (registers 0xC00..0xCFC) ----------------
  // 0xC00 QCTRL  RW [0] reset all GT lanes  [7:4] RX datapath reset per lane
  //                 [11:8] RX polarity invert  [15:12] TX polarity invert
  //                 [18:16] GTY LOOPBACK (0 normal, 2 near-end PMA, 4 far-end PMA)
  //                 [23:19] TXDIFFCTRL (reset 5'b11000)  [24] QSFP LPMode  [25] hold QSFP ResetL low
  //                 [26] deselect module (ModSelL high)
  // 0xC04 QSTAT  RO [0] QPLL0 lock  [1] ModPrsL (0 = module present)  [2] IntL
  //                 [7:4] gtpowergood  [11:8] tx reset done  [15:12] rx reset done
  //                 [19:16] tx usrclk active  [23:20] rx usrclk active  [27:24] CDR lock
  //                 [31:28] per lane: low-latency lanes (1, 2): TX or RX buffer-bypass alignment error; buffered
  //                         lanes (0, 3): the async gearbox dropped RXDATAVALID. Sticky until that lane's next RX
  //                         reset (lanes 0 / 3 too: before 0x00100006 their flag stayed set until reconfiguration)
  // 0xC08 TXHZ   RO lane 0's TX PCS clock (buffered lane, 156.25 MHz), Hz, counted over a system-oscillator second
  //                 (system oscillator vs QSFP oscillator: ~-1.5 ppm = ~230 Hz on the card, +-31 kHz at +-200 ppm)
  // 0xC0C QID    RO 0x51534650 ("QSFP")
  // 0xC20 + 0x20*n, lane n = 0..3 (breakout end n+1, GTY X0Y(12+n)):
  //   +0x00 status [0] block lock  [1] high BER  [2] rx_status (lock and no high BER)
  //                [15:8] lock-loss episodes after a 10 ms qualified lock (rx_lock_wd), saturating at 255;
  //                       a link that never holds lock 10 ms counts 0 episodes: check [23:16] retries and the
  //                       FCS errors (LANE_FCS / RX_BAD_FCS) for a flapping lane
  //                [23:16] RX datapath resets by the lock watchdog (PHY reset request about every 2 ms
  //                without lock, or 100 ms without lock), bring-up included, saturating at 255
  //   +0x04 RX PCS clock Hz   +0x08 idle words/s   +0x0C local fault/s   +0x10 remote fault/s
  //   +0x14 bad blocks/s      +0x18 frame starts/s
  // Rates update once a second (window timed from the 100 MHz system oscillator, H23/H24).
  //
  // 0xD00 + 0x40*n, port n = lane n (MAC + ARP/ping/UDP-7 responder, see link_port.v/echo_core.v):
  //   +0x00 RX_GOOD  +0x04 RX_BAD_FCS  +0x08 RX_BAD_FRAME  +0x0C RX_FIFO_OVERFLOW
  //   +0x10 ARP_REPLIES  +0x14 PING_REPLIES  +0x18 UDP_REPLIES  +0x1C TX_FRAMES   (RO, running counts)
  //   +0x20 IP (RW)  +0x24 MAC[47:32] (RW, low 16 bits)  +0x28 MAC[31:0] (RW)
  // Defaults: lane 0 192.168.1.110 (LAN switch), lane 1 10.20.0.2 (K7 SFP A), lane 2 10.30.0.1
  // (zlab ens6), lane 3 10.40.0.1 (Proxmox host); MAC 02:4B:55:00:0<n+1>:01.
  localparam [79:0] ADDR0 = {48'h02_4B_55_00_01_01, 8'd192, 8'd168, 8'd1, 8'd110};
  localparam [79:0] ADDR1 = {48'h02_4B_55_00_02_01, 8'd10, 8'd20, 8'd0, 8'd2};
  localparam [79:0] ADDR2 = {48'h02_4B_55_00_03_01, 8'd10, 8'd30, 8'd0, 8'd1};
  localparam [79:0] ADDR3 = {48'h02_4B_55_00_04_01, 8'd10, 8'd40, 8'd0, 8'd1};
  reg  [4*80-1:0] addr_cfg = {ADDR3, ADDR2, ADDR1, ADDR0};
  wire [4*256-1:0] port_st;
  // 0xE00..0xFFC: the trading registers (ex_core / ex_regs, ku5p_exchange/README.md)
  // ku5p_exchange shell: lane taps / aux TX ports between qsfp10g and ex_core
  wire [3:0]   lane_txclk, lane_txrst, lane_rxclk, lane_rxrst, x_av, x_ar, x_al, x_au, x_rb, x_rl, x_ru, x_rf, x_uf;
  wire         log_pio_off, log_dm_valid, log_dm_rec, log_dm_pop;  wire [511:0] log_dm_data;
  wire [255:0] x_ad, x_rd, x_rts;  wire [31:0] x_ak, x_rk;  wire [63:0] x_ts;  wire core_clk;
  reg  [31:0] qctrl = {5'd0, 1'b0, 1'b0, 1'b0, 5'b11000, 3'd0, 4'd0, 4'd0, 4'd0, 1'b0};
  wire [31:0] q_stat, q_txhz;
  wire [127:0] q_lane;
  wire [32*6*4-1:0] q_rates;
  // free-running 100 MHz: the board's system oscillator (H23/H24, checked on the card 2026-12-02: MMCM lock, -1.5 ppm
  // against the QSFP oscillator). It used to be the QSFP refclk through a BUFG_GT; quad 227's region needs all 24 of
  // its BUFG_GTs for the four lanes' user clocks (qsfp10g.v gt_lane). Drives the GT reset controllers, rx_lock_wd,
  // the per-second rate window and the core MMCM.
  wire q_freerun, sys_clk_ib;
  IBUFDS u_sysclk (.I(sys_clk_p), .IB(sys_clk_n), .O(sys_clk_ib));
  BUFG   u_sysbuf (.I(sys_clk_ib), .O(q_freerun));
  qsfp10g #(.CLK_HZ(250_000_000)) qsfp (
    .clk(user_clk), .rst(por),
    .refclk_p(qsfp_refclk_p), .refclk_n(qsfp_refclk_n),
    .rx_p(qsfp_rx_p), .rx_n(qsfp_rx_n), .tx_p(qsfp_tx_p), .tx_n(qsfp_tx_n),
    .gt_reset(qctrl[0]), .lane_reset(qctrl[7:4]), .rx_pol(qctrl[11:8]), .tx_pol(qctrl[15:12]),
    .loopback(qctrl[18:16]), .tx_diff(qctrl[23:19]),
    .addr_cfg(addr_cfg), .port_st(port_st),
    .lane_txclk(lane_txclk), .lane_txrst(lane_txrst),
    .a_tdata(x_ad), .a_tkeep(x_ak), .a_tvalid(x_av), .a_tready(x_ar), .a_tlast(x_al), .a_tuser(x_au),
    .r_tdata(x_rd), .r_tkeep(x_rk), .r_beat(x_rb), .r_tlast(x_rl), .r_tuser(x_ru), .r_ts(x_rts),
    .r_tfirst(x_rf), .lane_rxclk(lane_rxclk), .lane_rxrst(lane_rxrst), .lane_txufl(x_uf),
    .ts_clk(core_clk), .ts_cyc(x_ts),
    .stat(q_stat), .lane_stat(q_lane), .lane_rates(q_rates), .tx_hz(q_txhz), .freerun(q_freerun)
  );
  assign qsfp_lpmode   = qctrl[24];
  assign qsfp_reset_n  = ~qctrl[25];
  assign qsfp_modsel_n = qctrl[26];
  (* ASYNC_REG = "TRUE" *) reg [1:0] mod_s1 = 2'b11, mod_s2 = 2'b11;
  always @(posedge user_clk) begin
    mod_s1 <= {qsfp_int_n, qsfp_modprs_n};
    mod_s2 <= mod_s1;
  end
  wire q_sel = r_addr[11:8] == 4'hC;
  wire p_sel = r_addr[11:8] == 4'hD;
  wire [1:0] p_n = r_addr[7:6];
  wire [3:0] p_w = r_addr[5:2];
  always @(posedge user_clk) begin
    if (r_req && r_we && q_sel && r_addr[7:2] == 6'd0) qctrl <= r_wdata;
    q_rdata <= 32'd0;
    if (r_req && q_sel) begin
      if (r_addr[7:5] == 3'd0) case (r_addr[4:2])
        3'd0: q_rdata <= qctrl;
        3'd1: q_rdata <= {q_stat[31:3], mod_s2, q_stat[0]};
        3'd2: q_rdata <= q_txhz;
        3'd3: q_rdata <= 32'h51534650;
        default: q_rdata <= 32'd0;
      endcase else if (r_addr[7:5] <= 3'd4) begin
        if (r_addr[4:2] == 3'd0) q_rdata <= q_lane[32 * (r_addr[7:5] - 3'd1) +: 32];
        else if (r_addr[4:2] <= 3'd6)
          q_rdata <= q_rates[32 * (6 * (r_addr[7:5] - 3'd1) + r_addr[4:2] - 3'd1) +: 32];
      end
    end
    if (r_req && r_we && p_sel) case (p_w)
      4'h8: addr_cfg[80*p_n +: 32]      <= r_wdata;
      4'h9: addr_cfg[80*p_n + 64 +: 16] <= r_wdata[15:0];
      4'hA: addr_cfg[80*p_n + 32 +: 32] <= r_wdata;
      default: ;
    endcase
    if (r_req && p_sel) case (p_w)
      4'h8: q_rdata <= addr_cfg[80*p_n +: 32];
      4'h9: q_rdata <= {16'd0, addr_cfg[80*p_n + 64 +: 16]};
      4'hA: q_rdata <= addr_cfg[80*p_n + 32 +: 32];
      default: q_rdata <= p_w[3] ? 32'd0 : port_st[256*p_n + 32*p_w[2:0] +: 32];
    endcase
    if (por) addr_cfg <= {ADDR3, ADDR2, ADDR1, ADDR0};
    if (por) qctrl <= {5'd0, 1'b0, 1'b0, 1'b0, 5'b11000, 3'd0, 4'd0, 4'd0, 4'd0, 1'b0};
  end

  ex_core u_ex (
    .freerun(q_freerun), .por_async(por), .core_clk(core_clk), .core_locked(),
    .lane_txclk(lane_txclk), .lane_txrst(lane_txrst),
    .a_tdata(x_ad), .a_tkeep(x_ak), .a_tvalid(x_av), .a_tready(x_ar), .a_tlast(x_al), .a_tuser(x_au),
    .r_tdata(x_rd), .r_tkeep(x_rk), .r_beat(x_rb), .r_tlast(x_rl), .r_tuser(x_ru), .r_ts(x_rts),
    .r_tfirst(x_rf), .lane_rxclk(lane_rxclk), .lane_rxrst(lane_rxrst), .lane_txufl(x_uf),
    .ts_cyc(x_ts), .addr_cfg(addr_cfg), .port_st(port_st),
    .uclk(user_clk), .urst(por), .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .rdata(ex_rdata),
    .log_pio_off(log_pio_off), .log_dm_valid(log_dm_valid), .log_dm_data(log_dm_data), .log_dm_rec(log_dm_rec),
    .log_dm_pop(log_dm_pop)
  );

  // ---------------- v2 log DMA (BAR0 0x100..0x17F, doc/logdma.md) ----------------
  // Reset with the register block (por) and on a PCIe link reset (user_reset): a TLP half sent when
  // the link drops is abandoned, and the host sets the ring up again.
  ex_logdma u_ldma (
    .clk(user_clk), .rst(por | user_reset),
    .req(r_req), .we(r_we), .addr(r_addr), .wdata(r_wdata), .rdata(ldma_rdata),
    .max_payload(max_payload), .bme(func_status[2]),
    .s_valid(log_dm_valid), .s_data(log_dm_data), .s_rec(log_dm_rec), .s_pop(log_dm_pop), .pio_off(log_pio_off),
    .rq_tdata(rq_tdata), .rq_tkeep(rq_tkeep), .rq_tlast(rq_tlast), .rq_tvalid(rq_tvalid), .rq_tuser(rq_tuser),
    .rq_tready(rq_tready[0])
  );

`ifdef BOARD_LEDS
  reg [27:0] hb = 28'd0;
  always @(posedge user_clk) hb <= hb + 28'd1;
  // LED2..LED7 on the silkscreen = led[0..5]
  // LED6/LED7: QPLL0 lock, any lane with block lock
  assign led = {|{q_lane[96], q_lane[64], q_lane[32], q_lane[0]}, q_stat[0], spi_busy, user_lnk_up, perst_n, hb[27]};
`endif
endmodule
`default_nettype wire
