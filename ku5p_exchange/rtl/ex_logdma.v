`timescale 1ns / 1ps
// ku5p_exchange v2 log transport: log DMA engine (doc/logdma.md, the contract shared with k7_trader).
// PCIe user clock (250 MHz), pcie4_uscale_plus requester request (RQ) interface, 256-bit, DWORD-aligned,
// straddle off; posted memory writes only, so no tags and no completions.
//
// Records come from ex_log's user-clock side (dm_* port, first word fall through) into an NBUF-record
// buffer (distributed RAM) while EN and bus master are on. The writer sends them to the host ring as
// MWr TLPs of 1..min(MPS, 256 B)/64 records that never cross an MPS-aligned boundary (so never a 4 KB or
// block boundary), and an 8-byte MWr of the head H (bytes since RESET) to STAT after STAT_THR new bytes,
// or when H has been unreported for TIMEOUT x 4 ns, or when EN is off and the buffer is empty. A partial
// batch goes out once data has waited TIMEOUT. Posted writes stay in order, so every byte below a
// written-back H is in host memory. The writer never writes byte H while H - TAIL >= R (mod 2^32); R
// is clamped to 1 GB for this check (the contract's limit; a larger ring only stalls earlier).
//
// Ring: nblocks blocks of 2^blk_shift bytes, block i at table[i]. Records never straddle a block.
//
// TLP layout (256-bit beats): beat 0 = {payload DW0..3, descriptor DW0..3}; payload word i (256 bits,
// half i%2 of record i/2) supplies DW 4i..4i+7, so beat k carries {word k [127:0], word k-1 [255:128]}
// and a data TLP of n records has 2n + 1 beats (the last one 4 DWs). Payload DW j of a record is
// LOG_DATA word j (little-endian, no byte swap on the US+ AXI-ST interface): byte-identical to v1.
//
// ABORT (CTRL[2], or the keep-alive running out): EN goes to 0 at once and no more records are taken;
// a TLP already started on the RQ stream is finished (whole TLPs only; its records count in HEAD);
// every other record in the buffer is discarded and counted in ABORT_RECS; no head writeback follows
// (nor any other TLP) until RESET; BUSY clears when that TLP has gone; EN writes are ignored until
// RESET. Keep-alive: while EN, a TAIL write or setting EN restarts a KA_MS ms timer (250000 cycles per
// ms); running out aborts and sets KA_EXPIRED. KA_MS = 0: off.
//
// Registers (BAR0 0x100..0x17F, user clock, 1-cycle reads, 0 elsewhere; writes are not logged):
//   0x100 CTRL      RW [0] EN; [1] RESET (self-clearing, ignored while BUSY); [2] ABORT (self-clearing,
//                      wins over bit 0 in the same write)
//   0x104 STATUS    R  [0] EN (CTRL[0] as applied: 0 after ABORT) [1] BUSY [2] bus master [3] waiting for ring
//                      space with data to send (also while a stop drains)
//                      [4] ABORTED [5] KA_EXPIRED (both sticky until RESET)
//   0x108 KA_MS     RW [15:0] keep-alive in ms (reset 200; 0 = off)
//   0x10C BLKCFG    RW [4:0] blk_shift 12..30 [26:16] nblocks 1..64 (clamped; reads back the clamped values)
//   0x110 TBL_IDX   RW [5:0];  0x114 TBL_LO RW (staged);  0x118 TBL_HI RW (stores {HI, LO} at IDX)
//   0x11C TIMEOUT   RW [15:0] 4 ns units (reset 2500 = 10 us; 0 is stored as 1)
//   0x120/0x124 STAT_LO/HI RW (LO bits [2:0] read 0);  0x128 STAT_THR RW (reset 4096);  0x12C TAIL RW (0 after RESET)
//   0x130/0x134 HEAD_LO/HI R (reading LO latches HI);  0x138 RECORDS;  0x13C TLPS;  0x140 STALLS
//   0x144 ABORT_RECS R records discarded by aborts (counters 0x138..0x144 and the sticky bits clear on RESET)
//   0x17C LDMA_ID   R  0x4C444D41 "LDMA"
// STALLS counts episodes: each time the writer starts waiting for ring space with data to send.
`default_nettype none
module ex_logdma #(
    parameter integer NBUF = 8               // records in the engine buffer (power of 2, >= 4)
) (
    input  wire          clk, rst,
    // register bus (user clock): req is a 1-cycle strobe, rdata valid the cycle after
    input  wire          req, we,
    input  wire [11:2]   addr,
    input  wire [31:0]   wdata,
    output reg  [31:0]   rdata = 32'd0,
    // PCIe configuration
    input  wire [1:0]    max_payload,        // cfg_max_payload: 0 128 B, 1 256 B, 2/3 larger (256 used)
    input  wire          bme,                // cfg_function_status[2]
    // records from ex_log
    input  wire          s_valid,
    input  wire [511:0]  s_data,
    input  wire          s_rec,              // 0: a LOG_CLEAR marker (popped and dropped)
    output wire          s_pop,
    output wire          pio_off,            // EN or BUSY: LOG_DATA PIO reads return 0
    // requester request
    output reg  [255:0]  rq_tdata = 256'd0,
    output reg  [7:0]    rq_tkeep = 8'd0,
    output reg           rq_tlast = 1'b0,
    output reg           rq_tvalid = 1'b0,
    output wire [61:0]   rq_tuser,
    input  wire          rq_tready
);
    localparam integer BW = $clog2(NBUF);

    // ---------------- registers ----------------
    reg         en = 1'b0;
    reg  [4:0]  r_shift = 5'd21;
    reg  [10:0] r_nblk = 11'd1;
    reg  [5:0]  tbl_idx = 6'd0;
    reg  [31:0] tbl_lo = 32'd0, tbl_hi = 32'd0;
    reg  [15:0] timeout = 16'd2500;
    reg  [63:0] stat_addr = 64'd0;
    reg  [31:0] stat_thr = 32'd4096;
    reg  [31:0] tail = 32'd0;
    reg  [31:0] head_hi_l = 32'd0;
    reg  [31:0] c_records = 32'd0, c_tlps = 32'd0, c_stalls = 32'd0, c_abort = 32'd0;
    reg  [15:0] ka_ms = 16'd200;
    reg         aborted = 1'b0, ka_exp = 1'b0, abort_pend = 1'b0;
    wire        abort_req;                                // CTRL[2] write or keep-alive expiry
    (* ram_style = "distributed" *) reg [63:0] tbl [0:63];
    integer z;
    initial for (z = 0; z < 64; z = z + 1) tbl[z] = 64'd0;

    wire [11:0] off = {addr, 2'b00};
    wire        sel = off[11:7] == 5'b0001_0;            // 0x100..0x17F
    wire        wr  = req & we & sel;
    wire        run = en & bme;

    // ---------------- engine state ----------------
    reg  [63:0] head = 64'd0, rep = 64'd0;
    reg  [5:0]  blk = 6'd0;
    reg  [30:0] boff = 31'd0;                             // byte offset of head in its block
    reg  [511:0] buff [0:NBUF-1];
    reg  [BW:0] wp = 0, rp = 0;
    wire [BW:0] cnt = wp - rp;
    localparam [2:0] S_CALC = 3'd0, S_CALC2 = 3'd1, S_DEC = 3'd2, S_BODY = 3'd3, S_TAIL = 3'd4, S_END = 3'd5;
    reg  [2:0]  st = S_CALC;
    reg         waiting = 1'b0;
    wire        sending = (st == S_BODY) | (st == S_TAIL) | (st == S_END) | rq_tvalid;
    wire        busy = en | (cnt != 0) | ((head != rep) & ~aborted) | sending | abort_pend;
    assign pio_off = busy;

    // configuration, clamped and registered
    reg  [4:0]  shift = 5'd21;
    reg  [6:0]  nbl = 7'd1;
    reg  [30:0] blk_size = 31'd1 << 21;
    reg  [30:0] reff = 31'd1 << 21;                       // ring size for flow control, <= 1 GB
    reg  [2:0]  mps_rec = 3'd2;                           // records per MPS (2 or 4)
    wire [36:0] ring_w = {30'd0, nbl} << shift;
    always @(posedge clk) begin
        shift    <= (r_shift < 5'd12) ? 5'd12 : (r_shift > 5'd30) ? 5'd30 : r_shift;
        nbl      <= (r_nblk == 11'd0) ? 7'd1 : (r_nblk > 11'd64) ? 7'd64 : r_nblk[6:0];
        blk_size <= 31'd1 << shift;
        reff     <= (ring_w > 37'h0040000000) ? 31'h40000000 : ring_w[30:0];
        mps_rec  <= (max_payload == 2'd0) ? 3'd2 : 3'd4;
    end

    // RESET (CTRL[1], ignored while BUSY) or the engine reset
    wire do_reset = (wr && off[6:2] == 5'h00 && wdata[1] && !busy) || rst;
    // ---------------- register access ----------------
    always @(posedge clk) begin
        rdata <= 32'd0;
        if (wr) case (off[6:2])
            5'h00: if (!wdata[2] && !aborted) en <= wdata[0];    // ABORT wins; EN locked until RESET
            5'h02: ka_ms <= wdata[15:0];
            5'h03: begin r_shift <= wdata[4:0]; r_nblk <= wdata[26:16]; end
            5'h04: tbl_idx <= wdata[5:0];
            5'h05: tbl_lo <= wdata;
            5'h06: begin tbl_hi <= wdata; tbl[tbl_idx] <= {wdata, tbl_lo}; end
            5'h07: timeout <= (wdata[15:0] == 16'd0) ? 16'd1 : wdata[15:0];
            5'h08: stat_addr[31:0] <= {wdata[31:3], 3'b000};   // 8-byte aligned, as tr_logdma
            5'h09: stat_addr[63:32] <= wdata;
            5'h0A: stat_thr <= wdata;
            5'h0B: tail <= wdata;
            default: ;
        endcase
        if (req && !we && sel) case (off[6:2])
            5'h00: rdata <= {31'd0, en};
            5'h01: rdata <= {26'd0, ka_exp, aborted, waiting, bme, busy, en};   // [0] EN (CTRL after ABORT), as tr_logdma
            5'h02: rdata <= {16'd0, ka_ms};
            5'h03: rdata <= {5'd0, 4'd0, nbl, 11'd0, shift};
            5'h04: rdata <= {26'd0, tbl_idx};
            5'h05: rdata <= tbl_lo;
            5'h06: rdata <= tbl_hi;
            5'h07: rdata <= {16'd0, timeout};
            5'h08: rdata <= stat_addr[31:0];
            5'h09: rdata <= stat_addr[63:32];
            5'h0A: rdata <= stat_thr;
            5'h0B: rdata <= tail;
            5'h0C: begin rdata <= head[31:0]; head_hi_l <= head[63:32]; end
            5'h0D: rdata <= head_hi_l;
            5'h0E: rdata <= c_records;
            5'h0F: rdata <= c_tlps;
            5'h10: rdata <= c_stalls;
            5'h11: rdata <= c_abort;
            5'h1F: rdata <= 32'h4C444D41;
            default: ;
        endcase
        if (rst) begin
            en <= 1'b0;  r_shift <= 5'd21;  r_nblk <= 11'd1;  tbl_idx <= 6'd0;  timeout <= 16'd2500;
            stat_addr <= 64'd0;  stat_thr <= 32'd4096;  tail <= 32'd0;  ka_ms <= 16'd200;
        end
        if (abort_req) en <= 1'b0;
        if (do_reset) tail <= 32'd0;                       // TAIL counts from 0 after RESET (logdma.md, tr_logdma)
    end

    // ---------------- keep-alive ----------------
    reg  [17:0] ka_pre = 18'd0;                            // 250000 cycles = 1 ms
    reg  [15:0] ka_cnt = 16'd0;
    reg         ka_fire = 1'b0;
    wire        ka_restart = (wr && off[6:2] == 5'h0B) || (wr && off[6:2] == 5'h00 && wdata[0] && !en);
    always @(posedge clk) begin
        ka_fire <= 1'b0;
        if (!en || ka_restart) begin ka_pre <= 18'd0; ka_cnt <= 16'd0; end
        else begin
            ka_pre <= (ka_pre == 18'd249999) ? 18'd0 : ka_pre + 1'b1;
            if (ka_pre == 18'd249999 && ka_cnt != 16'hFFFF) ka_cnt <= ka_cnt + 1'b1;
            if (ka_ms != 16'd0 && ka_cnt >= ka_ms && !ka_fire) ka_fire <= 1'b1;
        end
        if (rst) ka_fire <= 1'b0;
    end
    assign abort_req = (wr && off[6:2] == 5'h00 && wdata[2]) || ka_fire;

    // ---------------- record buffer ----------------
    assign s_pop = s_valid & run & (~s_rec | (cnt < NBUF));
    always @(posedge clk) begin
        if (s_pop && s_rec) begin buff[wp[BW-1:0]] <= s_data; wp <= wp + 1'b1; end
        if (rst) wp <= 0;
    end

    // ---------------- writer ----------------
    // current head address: table read and add, refreshed every cycle (S_END -> S_DEC is 3 cycles)
    reg  [63:0] base_q = 64'd0, addr_q = 64'd0;
    always @(posedge clk) begin
        base_q <= tbl[blk];
        addr_q <= base_q + {33'd0, boff};
    end

    reg  [15:0] waitc = 16'd0;
    reg  [2:0]  c_bnd = 3'd0, c_avail = 3'd0;
    reg  [31:0] c_used = 32'd0;
    reg         c_thr = 1'b0, c_unrep = 1'b0, c_timed = 1'b0, c_drain = 1'b0;
    reg  [2:0]  q_n = 3'd0;
    reg         q_space = 1'b0, q_full = 1'b0, q_thr = 1'b0, q_unrep = 1'b0, q_timed = 1'b0, q_drain = 1'b0, q_empty = 1'b0;
    wire [2:0]  n_c = (c_avail < c_bnd) ? c_avail : c_bnd;
    wire [32:0] free_c = {2'b00, reff} - {1'b0, c_used};
    wire        go_stat_th = q_unrep & q_thr;
    wire        go_data    = (q_n != 3'd0) & q_space & (q_full | q_timed | q_drain);
    wire        go_stat    = q_unrep & (q_thr | q_timed | (q_drain & q_empty) | (q_drain & ~q_space));
    wire        sel_stat   = go_stat_th | ~go_data;
    wire        wrun       = bme & ~aborted & ~abort_pend;   // the writer can send (EN or a stop's drain)
    wire        adv        = ~rq_tvalid | rq_tready;

    reg         t_stat = 1'b0;
    reg  [2:0]  t_n = 3'd0;
    reg  [2:0]  wi = 3'd0;                                 // payload word index in the TLP
    reg  [127:0] carry = 128'd0;
    wire [511:0] cur = buff[rp[BW-1:0]];
    wire [255:0] word = wi[0] ? cur[511:256] : cur[255:0];
    function [127:0] desc(input [63:0] a, input [10:0] dwc);
        desc = {1'b0, 3'b000, 3'b000, 1'b0, 16'h0000, 8'h00, 16'h0000, 1'b0, 4'b0001, dwc, a[63:2], 2'b00};
    endfunction
    assign rq_tuser = {54'd0, 4'hF, 4'hF};                // last BE, first BE (all writes >= 2 DW)
    wire [30:0] nbytes = {22'd0, t_n, 6'd0};

    always @(posedge clk) begin
        if (rq_tvalid && rq_tready) begin rq_tvalid <= 1'b0; rq_tlast <= 1'b0; end
        if ((cnt != 0 || head != rep) && waitc != 16'hFFFF) waitc <= waitc + 1'b1;
        case (st)
            S_CALC: begin
                c_bnd   <= mps_rec - ({1'b0, head[7:6]} & (mps_rec - 1'b1));
                c_avail <= (cnt > 4) ? 3'd4 : cnt[2:0];
                c_used  <= head[31:0] - tail;
                c_thr   <= (head[31:0] - rep[31:0]) >= stat_thr;
                c_unrep <= head != rep;
                c_timed <= waitc >= timeout;
                c_drain <= ~en;
                st <= S_CALC2;
            end
            S_CALC2: begin
                q_n     <= n_c;
                q_space <= ~free_c[32] & (free_c[31:0] >= {23'd0, n_c, 6'd0});
                q_full  <= c_avail >= c_bnd;
                q_thr   <= c_thr;  q_unrep <= c_unrep;  q_timed <= c_timed;  q_drain <= c_drain;
                q_empty <= c_avail == 3'd0;
                st <= S_DEC;
            end
            S_DEC: if (adv) begin
                // waiting for ring space with data to send: also while a stop (EN = 0) drains, as tr_logdma
                waiting <= wrun & (q_n != 3'd0) & ~q_space;
                if (wrun & (q_n != 3'd0) & ~q_space & ~waiting) c_stalls <= c_stalls + 1'b1;
                if (bme && !aborted && !abort_pend && !do_reset && (go_stat_th || go_data || go_stat)) begin
                    t_stat <= sel_stat;
                    t_n    <= q_n;
                    rq_tvalid <= 1'b1;
                    if (sel_stat) begin
                        rq_tdata <= {64'd0, head, desc(stat_addr, 11'd2)};
                        rq_tkeep <= 8'h3F;  rq_tlast <= 1'b1;
                        st <= S_END;
                    end else begin
                        rq_tdata <= {word[127:0], desc(addr_q, {4'd0, q_n, 4'd0})};
                        rq_tkeep <= 8'hFF;  rq_tlast <= 1'b0;
                        carry <= word[255:128];
                        wi <= 3'd1;
                        st <= S_BODY;
                    end
                end else st <= S_CALC;
            end
            S_BODY: if (adv) begin
                rq_tdata <= {word[127:0], carry};  rq_tkeep <= 8'hFF;  rq_tvalid <= 1'b1;
                carry <= word[255:128];
                if (wi[0]) rp <= rp + 1'b1;                          // second half: record done
                wi <= wi + 1'b1;
                if (wi == {t_n[1:0] - 2'd1, 1'b1}) st <= S_TAIL;    // word 2n-1 sent (n = 4: t_n[1:0] = 0)
            end
            S_TAIL: if (adv) begin
                rq_tdata <= {128'd0, carry};  rq_tkeep <= 8'h0F;  rq_tlast <= 1'b1;  rq_tvalid <= 1'b1;
                st <= S_END;
            end
            S_END: begin
                waitc  <= 16'd0;
                wi     <= 3'd0;
                c_tlps <= c_tlps + 1'b1;
                if (t_stat) rep <= head;
                else begin
                    head <= head + {33'd0, nbytes};
                    c_records <= c_records + t_n;
                    if (boff + nbytes == blk_size) begin
                        boff <= 31'd0;
                        blk  <= (blk + 1'b1 == nbl) ? 6'd0 : blk + 1'b1;
                    end else boff <= boff + nbytes;
                end
                st <= S_CALC;
            end
            default: st <= S_CALC;
        endcase
        // abort: flag it at once; discard the buffer once no TLP is on the stream
        if (abort_req) begin abort_pend <= 1'b1; aborted <= 1'b1; waiting <= 1'b0; if (ka_fire) ka_exp <= 1'b1; end
        else if (abort_pend && !sending) begin
            c_abort <= c_abort + cnt;  rp <= wp;  abort_pend <= 1'b0;
        end
        if (do_reset) begin
            head <= 64'd0;  rep <= 64'd0;  blk <= 6'd0;  boff <= 31'd0;  rp <= wp;  waitc <= 16'd0;
            c_records <= 32'd0;  c_tlps <= 32'd0;  c_stalls <= 32'd0;  waiting <= 1'b0;
            c_abort <= 32'd0;  aborted <= 1'b0;  ka_exp <= 1'b0;  abort_pend <= 1'b0;
            // restart the decision pipeline: after an abort it may still hold an unreported head
            st <= S_CALC;  q_unrep <= 1'b0;  q_n <= 3'd0;
        end
        if (rst) begin
            st <= S_CALC;  rq_tvalid <= 1'b0;  rq_tlast <= 1'b0;  rp <= 0;
            wi <= 3'd0;         // a link reset in S_BODY must not leave the next TLP's beat 0 on a record's 2nd half
        end
    end
endmodule
`default_nettype wire
