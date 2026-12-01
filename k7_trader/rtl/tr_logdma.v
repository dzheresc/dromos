// k7_trader log DMA (v2 log transport, ku5p_exchange/doc/logdma.md): BAR0 0x100..0x17F and the
// engine that copies log records from tr_log's user-side FIFO into a ring of host memory blocks.
// PCIe user clock (250 MHz, 64-bit AXI-ST, 7 Series integrated block).
//
// 1. Record serializer: while EN, takes one 64-byte record from tr_log (rec_take, when rec_ready)
//    and writes it as 8 little-endian 64-bit words into the prefetch FIFO. Never takes a record
//    without room for all of it, so the FIFO only ever holds whole records.
// 2. Writer: k7_cap's cap_dma writer, unchanged except: the block table has 64 entries (LUTRAM);
//    a data TLP carries whole records only (the prefetch level is counted in 8-word units), so the
//    head is always a multiple of 64 bytes; `stalled` shows the wait for ring space. Posted MWr,
//    3DW below 4 GB / 4DW above, never across an MPS-aligned boundary; an 8-byte head writeback to
//    STAT after STAT_THR bytes or TIMEOUT idle; never more than ring size ahead of TAIL.
// 3. EN = 0: the serializer stops taking records; the writer sends what it holds and writes the
//    final head back; BUSY stays 1 until then. RESET (ignored while BUSY) zeroes head, reported
//    head, block index and the prefetch FIFO. `dma_mode` (EN or BUSY) turns tr_log's PIO LOG_DATA
//    reads off.
// 4. ABORT (LDMA_CTRL[2], or the keep-alive: no LDMA_TAIL write for LDMA_KA_MS ms while EN): EN off
//    at once; a TLP already on the stream is finished, no further TLP (not even a head writeback);
//    then the serializer and the prefetch FIFO are emptied and the records they held counted in
//    LDMA_ABORT_RECS (log_seq gaps for the reader); BUSY clears; STATUS ABORTED / KA_EXPIRED stick
//    until RESET.
// Register writes here are not logged (they never reach the trader's 0xE00 range).
`default_nettype none
module tr_logdma (
  input  wire          clk,
  input  wire          rst,            // power-on / link reset

  // register bus (0x100..0x17F, already registered once in tr_regbus); rdata is valid the cycle
  // after req
  input  wire          req, we,
  input  wire [11:2]   addr,
  input  wire [31:0]   wdata,
  output reg  [31:0]   rdata = 32'd0,

  input  wire [15:0]   requester_id,
  input  wire          bus_master_en,  // PCI command bit 2
  input  wire [2:0]    cfg_mps,        // Device Control MPS code (0 = 128, else 256)

  // tr_log user side
  input  wire          rec_ready,      // a record is at the FIFO head and may be taken
  input  wire [511:0]  rec_data,
  output wire          rec_take,       // one-cycle: pop it
  output wire          dma_mode,       // EN or BUSY: PIO LOG_DATA off

  // TLP stream to the PCIe core (through the TX arbiter)
  output reg  [63:0]   tx_tdata = 0,
  output reg  [7:0]    tx_tkeep = 0,
  output reg           tx_tlast = 1'b0,
  output reg           tx_tvalid = 1'b0,
  input  wire          tx_tready
);
  function [31:0] bswap(input [31:0] x); bswap = {x[7:0], x[15:8], x[23:16], x[31:24]}; endfunction

  // ---------------- registers ----------------
  reg         r_en = 1'b0;
  reg         r_rst = 1'b0;                 // one-cycle engine reset from LDMA_CTRL.RESET
  reg  [15:0] r_ka_ms = 16'd200;            // keep-alive, ms (0 = off)
  reg         ab_req = 1'b0;                // abort requested (bit 2 or keep-alive), until flushed
  reg         ab_flush = 1'b0;              // one cycle: empty the serializer and the prefetch FIFO
  reg         st_aborted = 1'b0, st_ka = 1'b0;
  reg  [31:0] c_abort_recs = 32'd0;
  reg         ka_restart = 1'b0;            // a TAIL write or EN set
  reg  [17:0] ka_pre = 18'd0;               // 250000 cycles = 1 ms
  reg  [15:0] ka_cnt = 16'd0;
  wire        ka_fire = r_en && r_ka_ms != 16'd0 && ka_cnt >= r_ka_ms;
  reg  [4:0]  r_blk_shift = 5'd21;
  reg  [6:0]  r_nblocks = 7'd1;
  reg  [5:0]  r_tbl_idx = 6'd0;
  reg  [31:0] r_tbl_lo = 32'd0, r_tbl_hi = 32'd0;
  reg  [15:0] r_timeout = 16'd2500;
  reg  [63:0] r_stat_addr = 64'd0;
  reg  [31:0] r_stat_thr = 32'd4096;
  reg  [31:0] r_tail = 32'd0;
  reg  [31:0] hi_hold = 32'd0;
  reg         tbl_we = 1'b0;
  reg  [5:0]  tbl_waddr = 6'd0;
  reg  [63:0] tbl_wdata = 64'd0;

  wire        erst = rst | r_rst;           // engine reset
  reg         armed = 1'b0;                 // EN was set since the last reset: the writer runs
  always @(posedge clk) if (erst || ab_flush) armed <= 1'b0; else if (r_en) armed <= 1'b1;
  wire        run = armed & bus_master_en;

  wire [63:0] head;
  reg  [63:0] c_records = 0, c_tlps = 0, c_stall = 0;
  reg  [63:0] head_r = 0;                   // bytes written to the ring (the writer's head)
  reg         stalled = 1'b0;
  wire        busy;
  // registered: the PIO gate in tr_log follows EN / BUSY a cycle later (the path from the prefetch
  // level through BUSY to tr_log's pop logic was the 1a47a2c build's worst, +0.048 ns); there is
  // only ever one reader, and BUSY is already stretched over 4 cycles
  reg         dma_mode_r = 1'b0;
  always @(posedge clk) dma_mode_r <= rst ? 1'b0 : (r_en | busy);
  assign dma_mode = dma_mode_r;

  // the bus as it arrives (tr_regbus registers it once for every block)
  wire        q_req = req & (addr[11:7] == 5'b00010);   // 0x100..0x17F
  wire        q_we  = we;
  wire [6:2]  q_a   = addr[6:2];
  wire [31:0] q_wd  = wdata;
  wire wr = q_req & q_we;
  wire rd = q_req & ~q_we;
  reg [31:0] rd_c;
  always @* begin
    rd_c = 32'd0;
    if (rd) case (q_a)
      5'h00: rd_c = {31'd0, r_en};
      5'h01: rd_c = {26'd0, st_ka, st_aborted, stalled, bus_master_en, busy, r_en};
      5'h02: rd_c = {16'd0, r_ka_ms};
      5'h03: rd_c = {5'd0, 4'd0, r_nblocks, 11'd0, r_blk_shift};
      5'h04: rd_c = {26'd0, r_tbl_idx};
      5'h05: rd_c = r_tbl_lo;
      5'h06: rd_c = r_tbl_hi;
      5'h07: rd_c = {16'd0, r_timeout};
      5'h08: rd_c = r_stat_addr[31:0];
      5'h09: rd_c = r_stat_addr[63:32];
      5'h0A: rd_c = r_stat_thr;
      5'h0B: rd_c = r_tail;
      5'h0C: rd_c = head[31:0];
      5'h0D: rd_c = hi_hold;
      5'h0E: rd_c = c_records[31:0];
      5'h0F: rd_c = c_tlps[31:0];
      5'h10: rd_c = c_stall[31:0];
      5'h11: rd_c = c_abort_recs;
      5'h1F: rd_c = 32'h4C444D41;       // "LDMA"
      default: rd_c = 32'd0;
    endcase
  end
  // rdata registered: valid the cycle after req; HEAD_LO latches HEAD_HI at the same edge
  always @(posedge clk) if (req) rdata <= rd_c;
  always @(posedge clk) if (rd && q_a == 5'h0C) hi_hold <= head[63:32];
  always @(posedge clk) begin
    r_rst  <= 1'b0;
    tbl_we <= 1'b0;
    ka_restart <= 1'b0;
    if (r_rst) r_tail <= 32'd0;               // TAIL counts from 0 after RESET
    if (wr) case (q_a)
      5'h00: begin
        // ABORT wins over EN in the same write; after an abort EN stays off until RESET
        r_en <= q_wd[0] & ~q_wd[2] & ~st_aborted & ~ab_req;
        if (q_wd[0] && !r_en) ka_restart <= 1'b1;
        if (q_wd[1] && !busy) r_rst <= 1'b1;   // ignored while BUSY
        if (q_wd[2]) ab_req <= 1'b1;
      end
      5'h02: r_ka_ms <= q_wd[15:0];
      5'h03: begin
        r_blk_shift <= (q_wd[4:0] < 5'd12) ? 5'd12 : (q_wd[4:0] > 5'd30 ? 5'd30 : q_wd[4:0]);
        r_nblocks   <= (q_wd[26:16] == 0) ? 7'd1 : (q_wd[26:16] > 11'd64 ? 7'd64 : q_wd[22:16]);
      end
      5'h04: r_tbl_idx <= q_wd[5:0];
      5'h05: r_tbl_lo  <= q_wd;
      5'h06: begin
        r_tbl_hi <= q_wd;
        tbl_we <= 1'b1;  tbl_waddr <= r_tbl_idx;  tbl_wdata <= {q_wd, r_tbl_lo};
      end
      5'h07: r_timeout <= (q_wd[15:0] == 0) ? 16'd1 : q_wd[15:0];
      5'h08: r_stat_addr[31:0]  <= {q_wd[31:3], 3'b000};
      5'h09: r_stat_addr[63:32] <= q_wd;
      5'h0A: r_stat_thr <= q_wd;
      5'h0B: begin r_tail <= q_wd; ka_restart <= 1'b1; end
      default: ;
    endcase
    // keep-alive expiry: abort as if bit 2 had been written
    if (ka_fire) begin r_en <= 1'b0;  ab_req <= 1'b1;  st_ka <= 1'b1; end
    if (ab_req) st_aborted <= 1'b1;
    if (ab_flush) ab_req <= 1'b0;
    if (r_rst) begin st_aborted <= 1'b0;  st_ka <= 1'b0; end
    if (rst) begin
      r_en <= 1'b0;  r_rst <= 1'b0;  r_tail <= 32'd0;  ab_req <= 1'b0;  st_aborted <= 1'b0;  st_ka <= 1'b0;
      r_ka_ms <= 16'd200;
    end
  end

  // keep-alive timer: ms since the last TAIL write / EN set, counted only while EN
  always @(posedge clk) begin
    if (!r_en || ka_restart || erst) begin
      ka_pre <= 18'd0;  ka_cnt <= 16'd0;
    end else if (ka_pre == 18'd249999) begin
      ka_pre <= 18'd0;
      if (ka_cnt != 16'hFFFF) ka_cnt <= ka_cnt + 1'b1;
    end else ka_pre <= ka_pre + 1'b1;
  end

  // ---------------- record serializer -> prefetch FIFO ----------------
  wire [63:0] pf_data;
  wire        pf_valid;
  wire        pf_pop;
  wire [9:0]  pf_avail;
  wire [9:0]  pf_free;
  reg         pf_we = 1'b0;
  reg  [63:0] pf_wdata = 0;

  afifo #(.W(64), .AW(9), .SAME_CLK(1)) prefetch (
    .wclk(clk), .wrst(erst | ab_flush), .wr_en(pf_we), .wr_data(pf_wdata), .wr_free(pf_free),
    .rclk(clk), .rrst(erst | ab_flush), .rd_data(pf_data), .rd_valid(pf_valid), .rd_pop(pf_pop), .rd_avail(pf_avail)
  );

  // registered: room for one whole record plus the one being written
  reg         pf_room = 1'b0;
  always @(posedge clk) pf_room <= (pf_free >= 10'd24);
  reg [511:0] sr = 0;
  reg [3:0]   sn = 0;                       // words of `sr` still to write
  assign rec_take = r_en && rec_ready && sn == 4'd0 && pf_room && !erst;
  always @(posedge clk) begin
    pf_we <= 1'b0;
    // sr follows the FIFO head on every idle cycle (sn == 0) and shifts while a record is written
    // out; rec_take only starts the count. So the 512 sr flops are loaded on sn alone, not on
    // rec_take (FIFO head -> dma_ready -> take: the c9d3e40 build's worst userclk path, +0.035 ns).
    if (sn == 4'd0) sr <= rec_data;
    else            sr <= sr >> 64;
    if (erst || ab_flush) begin
      sn <= 4'd0;
    end else if (rec_take) begin
      sn <= 4'd8;
      c_records <= c_records + 1'b1;
    end else if (sn != 4'd0) begin
      pf_we <= 1'b1;  pf_wdata <= sr[63:0];
      sn <= sn - 1'b1;
    end
    // abort: the records taken but not sent are discarded; RECORDS then counts the records written
    if (ab_flush) c_records <= {6'd0, head_r[63:6]};
    if (erst) c_records <= 0;
  end

  // ---------------- block table ----------------
  (* ram_style = "distributed" *) reg [63:0] tbl [0:63];
  reg  [5:0]  nxt_idx = 0;
  reg  [63:0] nxt_base = 0;
  always @(posedge clk) begin
    if (tbl_we) tbl[tbl_waddr] <= tbl_wdata;
    nxt_base <= tbl[nxt_idx];
  end

  // ---------------- writer (k7_cap cap_dma) ----------------
  localparam W_RESET = 4'd0, W_CALC = 4'd1, W_DECIDE = 4'd2, W_HDR1 = 4'd3, W_DATA = 4'd4,
             W_LAST = 4'd5, W_END = 4'd6, W_LOAD = 4'd7, W_CALC2 = 4'd8;
  reg [3:0]  ws = W_RESET;
  assign head = head_r;
  reg [63:0] addr_b = 0;           // bus address of head
  reg [31:0] blk_off = 0;
  reg [63:0] reported = 0;
  reg [15:0] wait_cnt = 0;         // idle cycles (4 ns) data / an unreported head has waited
  reg [3:0]  settle = 0;

  wire [5:0]  mps_words = (cfg_mps == 3'd0) ? 6'd16 : 6'd32;   // 128 or 256 bytes
  wire [31:0] blk_size  = 32'd1 << r_blk_shift;
  // flow control uses min(R, 1 GB): exact for the rings the contract allows, and a larger
  // (clamped-in) geometry only stalls earlier, never overwrites (head - tail is compared in 32 bits)
  wire [36:0] ring_full = {30'd0, r_nblocks} << r_blk_shift;
  wire [31:0] ring_size = (ring_full > 37'h4000_0000) ? 32'h4000_0000 : ring_full[31:0];

  reg  [5:0]  c_max = 0;           // words up to the next MPS boundary (a multiple of 8)
  reg  [31:0] c_free = 0;          // free bytes in the host ring
  reg  [9:0]  c_avail = 0;         // whole records in the prefetch FIFO, in words
  reg         c_thresh = 1'b0;
  reg  [5:0]  t_words = 0;
  reg         t_stat = 1'b0;
  reg         t_4dw = 1'b0;
  reg  [63:0] t_addr = 0;
  reg  [5:0]  t_left = 0;
  reg  [31:0] carry = 0;

  wire [9:0]  avail_rec = {pf_avail[9:3], 3'b000};
  wire [5:0]  avail6  = (c_avail > 10'd32) ? 6'd32 : c_avail[5:0];
  wire [5:0]  c_words = (avail6 < c_max) ? avail6 : c_max;
  wire        unrep   = (head_r != reported);
  reg  [5:0]  q_words = 0;
  reg         q_free_ok = 1'b0, q_full = 1'b0, q_nz = 1'b0, q_timed_out = 1'b0, q_thresh = 1'b0, q_unrep = 1'b0;
  reg         a_4dw = 1'b0, s_4dw = 1'b0;
  always @(posedge clk) begin
    a_4dw <= (addr_b[63:32] != 32'd0);
    s_4dw <= (r_stat_addr[63:32] != 32'd0);
  end
  wire        go_stat_th = q_unrep && q_thresh;
  wire        go_data = q_free_ok && q_nz && (q_full || q_timed_out);
  wire        go_stat_idle = q_unrep && q_timed_out;

  wire        sel_stat = go_stat_th || !go_data;
  wire [63:0] h_addr = sel_stat ? r_stat_addr : addr_b;
  wire        h_4dw  = sel_stat ? s_4dw : a_4dw;
  wire [9:0]  h_len  = sel_stat ? 10'd2 : {3'd0, q_words, 1'b0};
  wire [31:0] h_dw0  = {3'b010 | {2'b00, h_4dw}, 5'b00000, 1'b0, 3'b000, 4'b0000, 1'b0, 1'b0, 2'b00, 2'b00, h_len};
  wire [31:0] h_dw1  = {requester_id, 8'd0, 4'hF, 4'hF};

  wire [63:0] src = t_stat ? head_r : pf_data;
  wire        adv = !tx_tvalid || tx_tready;
  wire        src_ok = t_stat || pf_valid;

  assign pf_pop = !t_stat && adv && pf_valid &&
                  ((ws == W_HDR1 && !t_4dw) || (ws == W_DATA));

  wire [63:0] head_n = t_stat ? head_r : head_r + {t_words, 3'b000};
  wire [63:0] rep_n  = t_stat ? head_r : reported;
  reg         idle_inc = 1'b0;
  // "prefetch FIFO not empty", registered: pf_avail is a pointer subtraction (3 carry chains), and
  // pf_avail != 0 -> idle_inc was 3c7262e's second-worst userclk path (+0.118 ns). One cycle late
  // here only delays the idle count (TIMEOUT) and BUSY's release by a cycle; BUSY rises with
  // sn / pf_we before the FIFO level does.
  reg pf_ne = 1'b0;
  always @(posedge clk) pf_ne <= erst ? 1'b0 : (pf_avail != 0);
  always @(posedge clk) idle_inc <= (pf_ne || unrep) && wait_cnt != 16'hFFFE;

  reg  [31:0] p_blk_off_n = 0;
  reg         p_cross = 1'b0;
  reg  [63:0] p_addr_n = 0, p_head_n = 0;
  reg  [5:0]  p_idx_n = 0;
  always @(posedge clk) begin
    p_blk_off_n <= blk_off + {t_words, 3'b000};
    p_cross     <= (blk_off + {t_words, 3'b000}) == blk_size;
    p_addr_n    <= addr_b + {t_words, 3'b000};
    p_head_n    <= head_n;
    p_idx_n     <= ({1'b0, nxt_idx} + 1'b1 == r_nblocks) ? 6'd0 : nxt_idx + 1'b1;
  end

  always @(posedge clk) begin
    if (erst) begin
      ws <= W_RESET;  tx_tvalid <= 1'b0;  tx_tlast <= 1'b0;
      head_r <= 0;  reported <= 0;  blk_off <= 0;  nxt_idx <= 0;  wait_cnt <= 0;
      settle <= 0;  t_stat <= 1'b0;  stalled <= 1'b0;
    end else begin
      if (tx_tvalid && tx_tready) begin
        tx_tvalid <= 1'b0;
        tx_tlast  <= 1'b0;
      end
      case (ws)
        W_RESET: begin
          nxt_idx <= 0;
          settle  <= run ? settle + 1'b1 : 4'd0;
          if (settle == 4'd4) begin
            addr_b  <= nxt_base;
            nxt_idx <= (r_nblocks == 7'd1) ? 6'd0 : 6'd1;
            settle  <= 0;
            ws <= W_LOAD;
          end
        end
        W_CALC: begin
          c_max    <= mps_words - (head_r[8:3] & (mps_words - 1'b1));
          c_free   <= ring_size - (head_r[31:0] - r_tail);
          c_avail  <= avail_rec;
          c_thresh <= (head_r[31:0] - reported[31:0]) >= r_stat_thr;
          if (idle_inc) wait_cnt <= wait_cnt + 1'b1;
          ws <= W_CALC2;
        end
        W_CALC2: begin
          q_words     <= c_words;
          q_nz        <= (c_words != 0);
          q_full      <= (avail6 >= c_max);
          q_free_ok   <= (c_free >= {23'd0, c_words, 3'b000});
          q_timed_out <= (wait_cnt >= r_timeout);
          q_thresh    <= c_thresh;
          q_unrep     <= unrep;
          if (idle_inc) wait_cnt <= wait_cnt + 1'b1;
          ws <= W_DECIDE;
        end
        W_DECIDE: if (adv) begin
          stalled <= run && q_nz && !q_free_ok;
          if (run && q_nz && !q_free_ok && !stalled) c_stall <= c_stall + 1'b1;  // a new wait for ring space
          if (run && !ab_req && (go_stat_th || go_data || go_stat_idle)) begin
            t_stat  <= sel_stat;
            t_4dw   <= h_4dw;
            t_addr  <= h_addr;
            t_words <= sel_stat ? 6'd1 : q_words;
            tx_tdata <= {h_dw1, h_dw0};  tx_tkeep <= 8'hFF;  tx_tvalid <= 1'b1;
            ws <= W_HDR1;
          end else begin
            if (idle_inc) wait_cnt <= wait_cnt + 1'b1;
            ws <= W_CALC;
          end
        end
        W_HDR1: if (adv) begin
          if (t_4dw) begin
            tx_tdata <= {t_addr[31:2], 2'b00, t_addr[63:32]};
            tx_tkeep <= 8'hFF;  tx_tvalid <= 1'b1;
            t_left <= t_words;
            ws <= W_DATA;
          end else if (src_ok) begin
            tx_tdata <= {bswap(src[31:0]), t_addr[31:2], 2'b00};
            tx_tkeep <= 8'hFF;  tx_tvalid <= 1'b1;
            carry  <= src[63:32];
            t_left <= t_words - 1'b1;
            ws <= (t_words == 6'd1) ? W_LAST : W_DATA;
          end
        end
        W_DATA: if (adv && src_ok) begin
          tx_tkeep <= 8'hFF;  tx_tvalid <= 1'b1;
          t_left <= t_left - 1'b1;
          if (t_4dw) begin
            tx_tdata <= {bswap(src[63:32]), bswap(src[31:0])};
            if (t_left == 6'd1) begin tx_tlast <= 1'b1; ws <= W_END; end
          end else begin
            tx_tdata <= {bswap(src[31:0]), bswap(carry)};
            carry <= src[63:32];
            if (t_left == 6'd1) ws <= W_LAST;
          end
        end
        W_LAST: if (adv) begin
          tx_tdata <= {32'd0, bswap(carry)};  tx_tkeep <= 8'h0F;
          tx_tvalid <= 1'b1;  tx_tlast <= 1'b1;
          ws <= W_END;
        end
        W_END: begin
          wait_cnt <= 0;
          c_tlps <= c_tlps + 1'b1;
          c_max    <= mps_words - (p_head_n[8:3] & (mps_words - 1'b1));
          c_free   <= ring_size - (p_head_n[31:0] - r_tail);
          c_avail  <= avail_rec;
          c_thresh <= (p_head_n[31:0] - rep_n[31:0]) >= r_stat_thr;
          if (t_stat) begin
            reported <= head_r;
            ws <= W_CALC2;
          end else begin
            head_r <= p_head_n;
            if (p_cross) begin
              blk_off <= 0;
              addr_b  <= nxt_base;
              nxt_idx <= p_idx_n;
              settle  <= 0;
              ws <= W_LOAD;
            end else begin
              blk_off <= p_blk_off_n;
              addr_b  <= p_addr_n;
              ws <= W_CALC2;
            end
          end
        end
        W_LOAD: begin
          settle <= settle + 1'b1;
          if (settle == 4'd2) ws <= W_CALC;
        end
        default: ws <= W_RESET;
      endcase
    end
    // abort, once no TLP is on the stream: nothing more is sent (no head writeback either); what the
    // engine held is discarded and counted (records taken minus records written)
    if (ab_flush) begin
      ws <= W_RESET;  reported <= head_r;  stalled <= 1'b0;  wait_cnt <= 0;  settle <= 0;
      c_abort_recs <= c_abort_recs + (c_records[31:0] - head_r[37:6]);
    end
    if (erst) begin c_tlps <= 0; c_stall <= 0; c_abort_recs <= 32'd0; end
  end

  wire at_tlp_boundary = !(ws == W_HDR1 || ws == W_DATA || ws == W_LAST || ws == W_END) && !tx_tvalid;
  always @(posedge clk) ab_flush <= ab_req && !ab_flush && at_tlp_boundary && !erst;

  // BUSY: EN, a record in the serializer or the prefetch FIFO, a TLP in progress, a head not yet
  // written back, or an abort not yet done. Stretched over 4 cycles to cover the pipeline between those.
  wire busy_raw = r_en | ab_req | ab_flush | (sn != 4'd0) | pf_we | pf_ne | (pf_avail != 0) | unrep |
                  (ws == W_HDR1) | (ws == W_DATA) | (ws == W_LAST) | (ws == W_END);
  reg  [3:0] busy_sh = 4'd0;
  always @(posedge clk) busy_sh <= erst ? 4'd0 : {busy_sh[2:0], busy_raw};
  assign busy = busy_raw | (|busy_sh);
endmodule
`default_nettype wire
