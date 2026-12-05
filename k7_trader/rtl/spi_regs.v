// Register block with a buffered single-lane SPI master for the config flash.
//
// Register map (32-bit words, byte offsets):
//   0x000 ID       RO  0x4B375043 ("K7PC")
//   0x004 VERSION  RO  0x0011000D (k7_trader; minor 1: log DMA at 0x100..0x17F; 2: FCS speculation; 3: reserved (GTX buffer bypass);
//                                4: PHY pipeline trim; 5: SFP A GTX TX/RX buffer bypass (bad TX on HW);
//                                6: SFP A GTX RX buffer bypass only, on top of 4; 7, 8: verif-only TX experiments
//                                (tx-k7-gtll-txexp); 9: 6 + strategy parameter replay after a shell reset;
//                                A: 9 + the strategy core in hand-written RTL, tr_strat_rtl; B: A + #16's review
//                                fixes, host writes wait for the parameter replay; C: B + tr_log holds across a reset,
//                                tr_rx releases 2 cycles sooner after the FCS verdict; D: C + the low-latency RX
//                                crossing tr_rxcdc in trader_port, 2 cycles less)
//   0x008 STATUS   RO  [0] busy  [1] CS asserted
//   0x00C CTRL     RW  [7:0] SCK half period in clk cycles (min 4, reset 8 = 15.6 MHz at 250 MHz)
//   0x010 XFER     WO  [10:0] byte count (1..1024), [31] keep CS asserted after
//                      the transfer (to continue a command in the next one).
//                      Writing XFER starts a transfer; writing it while busy
//                      is ignored.
//   0x014 SCRATCH  RW
//   0x018 LINK     RO  PCIe status (see top.v)
//   0x01C CSREL    WO  any write releases CS (when idle)
//   0x020 ETH_STAT RO  10GBASE-R status, live:
//                      [0] QPLL lock [1] TX MMCM lock [3:2] TX FSM done B,A [5:4] RX FSM done B,A
//                      [7:6] TX reset done B,A [9:8] RX reset done B,A [11:10] RX MMCM lock B,A
//                      [13] SFP A RX buffer-bypass phase alignment done (since 0x00110006; [12] 0, [15:14] 0;
//                      0x00110005 had RX, TX alignment done at [13:12]);
//                      [4] (A) is its RX FSM's done = its RX alignment done (= [13]); [5] (B) as before
//                      [23:16] SFP A, [31:24] SFP B: [0] block lock [1] high BER [2] rx_status
//                      [7:3] PCS error count (low bits)
//   0x024..0x040 ETH rates RO, updated once a second: 0x024 TX PCS clock Hz, 0x028 SFP A RX
//                      PCS clock Hz, 0x02C/0x030/0x034 SFP A idle / local fault / remote fault
//                      words per second, 0x038/0x03C/0x040 the same for SFP B
//   0x044 ETH_RXWD RO  GT RX restarts per SFP (eth10g.v, rx_lock_wd.v), each saturating at 255:
//                      [7:0] A, [15:8] B by the lock watchdog (PHY RX reset request, or 100 ms
//                      without a block-lock heartbeat); [23:16] A, [31:24] B all full RX restarts by
//                      the GT wizard's RX FSM (bring-up, its own 100 us no-lock retries, the watchdog's)
//   0x048 ETH_RXESC RO [7:0] A, [15:8] B: watchdog escalations to the wizard's soft_reset_rx (0.75 s
//                      without a qualified lock; restarts both cages' RX, clears the DFE holds; at most
//                      one per 10 s), counted for the cage(s) that asked, saturating at 255
//   0x400..0x7FC TXBUF RW  bytes to send, byte i at word i/4 bits [8*(i%4)+:8]
//   0x800..0xBFC RXBUF RO  bytes received, same layout
// SPI mode 0, MSB first, MOSI on D0, MISO on D1, D2/D3 (WP#/HOLD#) held high.
`default_nettype none
module spi_regs (
  input  wire        clk,
  input  wire        rst,

  input  wire        req,
  input  wire        we,
  input  wire [11:2] addr,
  input  wire [31:0] wdata,
  output reg         ack,
  output reg  [31:0] rdata,

  input  wire [31:0] link_status,
  input  wire [31:0] eth_stat,
  input  wire [255:0] eth_rates,
  input  wire [47:0] eth_rxwd,      // eth10g clk domain, six Gray-coded bytes: synchronised here

  output reg         spi_sck,
  output reg         spi_cs_n,
  output reg         spi_mosi,
  input  wire        spi_miso,
  output wire        busy_o,
  output reg         reboot_go = 1'b0   // REBOOT (0x0FC) written with "BOOT"
);
  reg [7:0]  half;
  reg [31:0] scratch;

  reg [31:0] txmem [0:255];
  reg [7:0]  rxb0 [0:255];
  reg [7:0]  rxb1 [0:255];
  reg [7:0]  rxb2 [0:255];
  reg [7:0]  rxb3 [0:255];

  // engine state
  reg        busy;
  reg        keep_cs;
  reg [10:0] nbytes;
  reg [9:0]  idx;
  reg [2:0]  bitn;
  reg        phase;      // 0: SCK low, 1: SCK high
  reg [7:0]  cnt;
  reg [7:0]  sh_tx, sh_rx;
  reg        init_done;
  reg [3:0]  init_cnt;

  assign busy_o = busy | ~init_done;

  // ETH_RXWD / ETH_RXESC: 2-flop sync of the Gray counts (set_bus_skew in top.xdc), then decode per byte
  (* ASYNC_REG = "TRUE" *) reg [47:0] rxwd_s1 = 48'd0, rxwd_s2 = 48'd0;
  reg [47:0] rxwd_bin = 48'd0;
  function [7:0] g2b(input [7:0] x);
    integer i; begin g2b[7] = x[7]; for (i = 6; i >= 0; i = i - 1) g2b[i] = g2b[i+1] ^ x[i]; end
  endfunction
  always @(posedge clk) begin
    rxwd_s1  <= eth_rxwd;
    rxwd_s2  <= rxwd_s1;
    rxwd_bin <= {g2b(rxwd_s2[47:40]), g2b(rxwd_s2[39:32]), g2b(rxwd_s2[31:24]), g2b(rxwd_s2[23:16]),
                 g2b(rxwd_s2[15:8]), g2b(rxwd_s2[7:0])};
  end

  // register reads / writes
  always @(posedge clk) begin
    ack <= req;
    reboot_go <= req && we && addr[11:2] == 10'h03F && wdata == 32'h424F4F54;
    if (req && we && addr[11:10] == 2'b01) txmem[addr[9:2]] <= wdata;
    if (req) begin
      case (addr[11:10])
        2'b00: case (addr[9:2])
          8'h00: rdata <= 32'h4B375043;
          8'h01: rdata <= 32'h0011000D;   // k7_trader, log DMA, FCS speculation, PHY trim, SFP A GT RX buffer bypass, param replay (+ write hold), RTL strategy core, FCS release, RX crossing tr_rxcdc
          8'h02: rdata <= {30'd0, ~spi_cs_n, busy_o};
          8'h03: rdata <= {24'd0, half};
          8'h05: rdata <= scratch;
          8'h06: rdata <= link_status;
          8'h08: rdata <= eth_stat;
          8'h09, 8'h0A, 8'h0B, 8'h0C, 8'h0D, 8'h0E, 8'h0F, 8'h10:
                 rdata <= eth_rates[32*(addr[9:2]-8'h09) +: 32];
          8'h11: rdata <= rxwd_bin[31:0];
          8'h12: rdata <= {16'd0, rxwd_bin[47:32]};
          8'h3F: rdata <= 32'h52425431;   // REBOOT signature "RBT1"
          default: rdata <= 32'd0;
        endcase
        2'b01: rdata <= txmem[addr[9:2]];
        2'b10: rdata <= {rxb3[addr[9:2]], rxb2[addr[9:2]], rxb1[addr[9:2]], rxb0[addr[9:2]]};
        default: rdata <= 32'd0;
      endcase
    end
    if (rst) begin
      half <= 8'd8;   // 250 MHz user clock: 15.6 MHz SCK as in k7_nic
      scratch <= 32'd0;
    end else if (req && we && addr[11:10] == 2'b00) begin
      if (addr[9:2] == 8'h03) half <= (wdata[7:0] < 8'd4) ? 8'd4 : wdata[7:0];
      if (addr[9:2] == 8'h05) scratch <= wdata;
    end
  end

  wire [31:0] txw = txmem[idx[9:2]];
  wire [7:0]  txbyte = txw[8*idx[1:0] +: 8];

  reg miso_q;
  always @(posedge clk) miso_q <= spi_miso;

  wire start = req && we && addr[11:2] == 10'h004 && !busy && init_done && wdata[10:0] != 11'd0;
  wire csrel = req && we && addr[11:2] == 10'h007 && !busy && init_done;

  always @(posedge clk) begin
    if (rst) begin
      busy <= 1'b0;
      spi_sck <= 1'b0;
      spi_cs_n <= 1'b1;
      spi_mosi <= 1'b1;
      init_done <= 1'b0;
      init_cnt <= 4'd0;
      cnt <= 8'd0;
      phase <= 1'b0;
    end else if (!init_done) begin
      // STARTUPE2 drops the first USRCCLKO edges after configuration:
      // give it 8 dummy clocks with CS high.
      cnt <= cnt + 8'd1;
      if (cnt == 8'd15) begin
        cnt <= 8'd0;
        spi_sck <= ~spi_sck;
        init_cnt <= init_cnt + 4'd1;
        if (init_cnt == 4'd15) init_done <= 1'b1;
      end
    end else if (!busy) begin
      spi_sck <= 1'b0;
      if (csrel) spi_cs_n <= 1'b1;
      if (start) begin
        busy    <= 1'b1;
        keep_cs <= wdata[31];
        nbytes  <= wdata[10:0];
        idx     <= 10'd0;
        bitn    <= 3'd7;
        phase   <= 1'b0;
        cnt     <= 8'd0;
        spi_cs_n <= 1'b0;
        sh_tx   <= 8'd0;
      end
    end else begin
      // first cycle of a byte: load the shift register
      cnt <= cnt + 8'd1;
      if (phase == 1'b0) begin
        if (cnt == 8'd0) begin
          spi_mosi <= (bitn == 3'd7) ? txbyte[7] : sh_tx[7];
          if (bitn == 3'd7) sh_tx <= txbyte;
        end
        if (cnt == half - 8'd1) begin
          cnt <= 8'd0;
          phase <= 1'b1;
          spi_sck <= 1'b1;
        end
      end else begin
        if (cnt == half - 8'd1) begin
          // sample at the end of the high phase (MISO registered once more)
          sh_rx <= {sh_rx[6:0], miso_q};
          sh_tx <= {sh_tx[6:0], 1'b0};
          cnt <= 8'd0;
          phase <= 1'b0;
          spi_sck <= 1'b0;
          bitn <= bitn - 3'd1;
          if (bitn == 3'd0) begin
            case (idx[1:0])
              2'd0: rxb0[idx[9:2]] <= {sh_rx[6:0], miso_q};
              2'd1: rxb1[idx[9:2]] <= {sh_rx[6:0], miso_q};
              2'd2: rxb2[idx[9:2]] <= {sh_rx[6:0], miso_q};
              2'd3: rxb3[idx[9:2]] <= {sh_rx[6:0], miso_q};
            endcase
            idx <= idx + 10'd1;
            if ({1'b0, idx} == nbytes - 11'd1) begin
              busy <= 1'b0;
              if (!keep_cs) spi_cs_n <= 1'b1;
            end
          end
        end
      end
    end
  end
endmodule
`default_nettype wire
