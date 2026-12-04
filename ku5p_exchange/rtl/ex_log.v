`timescale 1ns / 1ps
// ku5p_exchange event log, v1 PIO transport (protocol.md "Logging", "Transport to the host").
// Core clock side: NS source ports, each with a 16-record FIFO (port 0 = the engine-boundary tap,
// already in processing order). A round-robin arbiter takes one record per cycle, applies the kind
// enables (LOG_CTRL; register-write records 0x20/0x0100 always pass), fills in ts (now_ns when the
// record was queued at its source), component 1 and the log sequence number, and writes it into
// a 4096 x 512 b FIFO in URAM (xpm_fifo_sync "ultra", 8 URAM). A full FIFO drops the record and
// counts it in `drops` (LOG_DROPS); its log seq is used up, so the gap shows where. A source FIFO
// that is full refuses the push (room low): the tap stalls the engine streams then (arbiter
// contention only); the other sources drop and count it in `drops` too.
// A mover copies records into a 16-record async FIFO to user_clk for the PIO read side.
// LOG_COUNT = records written (counted in the core clock, Gray-crossed, so it can only lag) minus
// records popped by the reader (user clock, exact): it never counts a record that is not there.
// LOG_CLEAR (from k7_trader's tr_log): the user side drains at once; the core side, when the
// write arrives (clr_v), zeroes `drops`, writes a marker (kind 0xFF, no log seq) and right after it
// the LOG_CLEAR write record (clr_rec). The drain stops after popping the marker, so the LOG_CLEAR
// record is the first record after the gap it explains.
// user_clk side: LOG_COUNT / LOG_DATA reads, 16 words per record, popped on the 16th; reading
// LOG_COUNT restarts a partial record at word 0; LOG_DATA on an empty log returns 0.
// v2 DMA (doc/logdma.md, ex_logdma.v): dm_valid / dm_data / dm_pop hand whole records to the DMA
// engine (first word fall through, pop in the same cycle). While pio_off (LDMA EN or BUSY) LOG_DATA
// reads return 0 and pop nothing; LOG_COUNT still counts the records not yet popped. The DMA port
// is closed while a LOG_CLEAR drain runs (and in the cycle of the clear), so the records it discards
// never reach the ring. A marker is never data: one at the head outside a drain (back-to-back
// LOG_CLEARs: the drain ends at the first marker) is popped and dropped here, so neither LOG_DATA nor
// the DMA port ever sees it. Register reads are at least 5 user cycles apart (pcie_cq_pio and the
// JTAG-AXI bridge have one access in flight); after a record pops the next one is at the head 2
// cycles later (3 when a stray marker is dropped first), so a LOG_DATA read never sees a stale head.
`default_nettype none
module ex_log #(
    parameter integer NS = 6
) (
    input  wire              clk, rst,
    input  wire [63:0]       now_ns,
    input  wire [NS-1:0]     push,
    input  wire [NS*512-1:0] rec,
    output wire [NS-1:0]     room,
    output wire [NS-1:0]     room2,
    input  wire [8:0]        kind_en,     // 0x01 0x02 0x03 0x04 0x05 0x10 0x20 0x30 0x40
    input  wire              clr_v,
    input  wire [511:0]      clr_rec,
    output wire              clr_busy,
    output reg  [31:0]       drops = 32'd0,
    output reg  [31:0]       seq_last = 32'd0,
    // user_clk side
    input  wire              uclk, urst,
    input  wire              rd_count,
    input  wire              rd_data,
    input  wire              clear,
    output reg  [31:0]       rdata = 32'd0,
    input  wire              pio_off,
    output wire              dm_valid,
    output wire [511:0]      dm_data,
    output wire              dm_rec,      // dm_data is a record (not a LOG_CLEAR marker)
    input  wire              dm_pop
);
    `include "ex_defs.vh"

    // ---------------- sources ----------------
    wire [NS-1:0]       hv;
    wire [NS*512-1:0]   hq;
    reg  [NS-1:0]       pop;
    wire [NS-1:0]       src_room, src_room2;
    assign room2 = src_room2;
    assign room = src_room;
    reg  [31:0]         src_drops = 32'd0;
    genvar g;
    generate for (g = 0; g < NS; g = g + 1) begin : src
        ex_lfifo #(.W(512), .AW(4)) f (.clk(clk), .rst(rst), .push(push[g]),
            .d({rec[512*g + 64 +: 448], now_ns}), .room(src_room[g]), .room2(src_room2[g]),
            .valid(hv[g]), .q(hq[512*g +: 512]), .pop(pop[g]));
    end endgenerate
    // pushes refused by a full source FIFO (the tap never pushes without room)
    wire [NS-1:0] refused = push & ~src_room;
    function [31:0] popc(input [NS-1:0] x);
        integer j; begin popc = 0; for (j = 0; j < NS; j = j + 1) popc = popc + x[j]; end
    endfunction

    function kind_on(input [7:0] k, input [8:0] en);
        case (k)
            K_OE_IN: kind_on = en[0];  K_OE_OUT: kind_on = en[1];  K_MD_OUT: kind_on = en[2];
            K_MD_IN: kind_on = en[3];  K_HDR: kind_on = en[4];  K_DECISION: kind_on = en[5];
            K_STATE: kind_on = en[6];  K_ERROR: kind_on = en[7];  K_STATS: kind_on = en[8];
            default: kind_on = 1'b1;
        endcase
    endfunction
    function rec_on(input [511:0] r, input [8:0] en);
        rec_on = (r[79:72] == K_STATE && r[111:96] == S_PCIE_WRITE) || kind_on(r[79:72], en);
    endfunction

    // ---------------- arbiter (round robin) ----------------
    reg [2:0]   cl_st = 3'd0;     // 1: marker, 2: LOG_CLEAR record
    reg [511:0] cl_rec = 512'd0;
    assign clr_busy = (cl_st != 3'd0) | clr_v;
    reg [$clog2(NS)-1:0] last = 0;
    reg          sel_v;
    reg [511:0]  sel_r;
    wire         wr_busy;                    // the URAM FIFO's write side in reset (below)
    integer i, j;
    // The URAM FIFO's write side is busy for a few cycles after every reset (xpm wr_rst_busy). Nothing is taken
    // from the source FIFOs then: they hold (the tap stalls the engine, the other sources see room low) instead of
    // the record being written into the busy FIFO and dropped (tb_logrst: 2 records lost per core reset before;
    // the k7_trader tr_log bug of the same shape lost the parameter replay's first records on every vio_rst).
`ifdef MUT_LOG_NOHOLD
    wire         hold = 1'b0;
`else
    wire         hold = wr_busy;
`endif
    always @* begin
        pop = 0;  sel_v = 1'b0;  sel_r = 512'd0;
        if (cl_st == 3'd0 && !clr_v && !hold) begin
            for (i = NS; i >= 1; i = i - 1) begin
                j = (last + i) % NS;
                if (hv[j]) begin pop = 0; pop[j] = 1'b1; sel_v = 1'b1; sel_r = hq[512*j +: 512]; end
            end
        end
    end
    integer k;
    always @(posedge clk) begin
        for (k = 0; k < NS; k = k + 1) if (pop[k]) last <= k;
        if (rst) last <= 0;
    end

    // ---------------- numbering and the URAM FIFO ----------------
    reg          w_en = 1'b0, w_mark = 1'b0;
    reg [511:0]  w_d = 512'd0;
    wire         full;
    function [511:0] number(input [511:0] r, input [31:0] sq);
        number = {r[511:160], sq, r[127:72], 8'd1, r[63:0]};
    endfunction
    always @(posedge clk) begin
        w_en <= 1'b0;  w_mark <= 1'b0;
        if (clr_v) begin
            cl_st <= 3'd1;  cl_rec <= {clr_rec[511:64], now_ns};  drops <= 32'd0;
        end else if (cl_st == 3'd1) begin
            if (!full && !wr_busy) begin
                w_en <= 1'b1;  w_mark <= 1'b1;  w_d <= {432'd0, 8'hFF, 72'd0};  cl_st <= 3'd2;
            end
        end else if (cl_st == 3'd2) begin
            w_en <= 1'b1;  w_d <= number(cl_rec, seq_last + 1'b1);  seq_last <= seq_last + 1'b1;
            cl_st <= 3'd0;
        end else if (sel_v && rec_on(sel_r, kind_en)) begin
            w_en <= 1'b1;  w_d <= number(sel_r, seq_last + 1'b1);  seq_last <= seq_last + 1'b1;
        end
        // every lost record counts: a full URAM FIFO (at most 1 per cycle) plus every refused push
        if (!clr_v) drops <= drops + ((w_en && !w_mark && (full || wr_busy)) ? 32'd1 : 32'd0) + popc(refused);
        if (rst) begin w_en <= 1'b0; cl_st <= 3'd0; drops <= 32'd0; seq_last <= 32'd0; end
    end
    wire w_ok = w_en & ~full & ~wr_busy;

    wire [511:0] u_dout;  wire u_empty, u_rbusy;  reg u_rd = 1'b0;
    xpm_fifo_sync #(
        .FIFO_MEMORY_TYPE("ultra"), .FIFO_WRITE_DEPTH(4096), .WRITE_DATA_WIDTH(512), .READ_DATA_WIDTH(512),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .USE_ADV_FEATURES("0000"), .ECC_MODE("no_ecc"),
        .DOUT_RESET_VALUE("0"), .FULL_RESET_VALUE(0), .PROG_EMPTY_THRESH(10), .PROG_FULL_THRESH(10),
        .RD_DATA_COUNT_WIDTH(13), .WR_DATA_COUNT_WIDTH(13), .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0)
    ) big (
        .wr_clk(clk), .rst(rst), .wr_en(w_ok), .din(w_d), .full(full), .wr_rst_busy(wr_busy),
        .rd_en(u_rd), .dout(u_dout), .empty(u_empty), .rd_rst_busy(u_rbusy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .overflow(), .prog_full(), .wr_data_count(), .almost_full(), .wr_ack(), .underflow(), .prog_empty(),
        .almost_empty(), .data_valid(), .sbiterr(), .dbiterr(), .rd_data_count()
    );
    // records written (markers excluded): for LOG_COUNT
    reg [15:0] n_wr = 16'd0;
    always @(posedge clk) begin
        if (w_ok && !w_mark) n_wr <= n_wr + 1'b1;
        if (rst) n_wr <= 16'd0;
    end

    // mover: URAM FIFO -> 16-record async FIFO
    wire a_full, a_wbusy, a_empty, a_rbusy;  wire [511:0] a_dout;  reg a_rd = 1'b0;  wire stray;
    always @* u_rd = ~u_empty & ~u_rbusy & ~a_full & ~a_wbusy;
    xpm_fifo_async #(
        .FIFO_MEMORY_TYPE("distributed"), .FIFO_WRITE_DEPTH(16), .WRITE_DATA_WIDTH(512), .READ_DATA_WIDTH(512),
        .READ_MODE("fwft"), .FIFO_READ_LATENCY(0), .USE_ADV_FEATURES("0000"), .CDC_SYNC_STAGES(2),
        .ECC_MODE("no_ecc"), .RELATED_CLOCKS(0), .DOUT_RESET_VALUE("0"), .FULL_RESET_VALUE(0),
        .PROG_EMPTY_THRESH(5), .PROG_FULL_THRESH(10), .RD_DATA_COUNT_WIDTH(5), .WR_DATA_COUNT_WIDTH(5),
        .SIM_ASSERT_CHK(0), .WAKEUP_TIME(0)
    ) cdc (
        .wr_clk(clk), .rst(rst), .wr_en(u_rd), .din(u_dout), .full(a_full), .wr_rst_busy(a_wbusy),
        .rd_clk(uclk), .rd_en(a_rd | (dm_pop & dm_valid) | stray), .dout(a_dout), .empty(a_empty), .rd_rst_busy(a_rbusy),
        .sleep(1'b0), .injectsbiterr(1'b0), .injectdbiterr(1'b0),
        .overflow(), .prog_full(), .wr_data_count(), .almost_full(), .wr_ack(), .underflow(), .prog_empty(),
        .almost_empty(), .data_valid(), .sbiterr(), .dbiterr(), .rd_data_count()
    );
    wire [15:0] n_wr_u;
    xpm_cdc_gray #(.DEST_SYNC_FF(3), .INIT_SYNC_FF(0), .REG_OUTPUT(1), .SIM_ASSERT_CHK(0),
                   .SIM_LOSSLESS_GRAY_CHK(0), .WIDTH(16))
        cnt_cdc (.src_clk(clk), .src_in_bin(n_wr), .dest_clk(uclk), .dest_out_bin(n_wr_u));

    // ---------------- user side ----------------
    reg [3:0]  widx = 4'd0;
    reg        drain = 1'b0;
    reg [15:0] n_rd = 16'd0;                // records popped (markers excluded)
    wire       have = ~a_empty & ~a_rbusy;
    wire [15:0] cnt = n_wr_u - n_rd;
    // DMA port: closed during a drain, in the cycle of a clear, and the cycle after a registered pop
    wire   mark     = a_dout[79:72] == 8'hFF;
    assign stray    = have & mark & ~drain & ~clear & ~a_rd;    // marker outside a drain: drop it now
    assign dm_valid = have & ~drain & ~clear & ~a_rd & ~mark;
    assign dm_data  = a_dout;
    assign dm_rec   = ~mark;
    wire   dm_inc   = dm_valid & dm_pop & dm_rec;
    always @(posedge uclk) begin
        a_rd <= 1'b0;
        if (rd_count) begin
            rdata <= drain ? 32'd0 : {16'd0, cnt};
            widx  <= 4'd0;
        end else if (rd_data) begin
            if (have && !drain && !pio_off && !mark && cnt != 16'd0) begin
                rdata <= a_dout[32*widx +: 32];
                widx  <= widx + 1'b1;
                if (widx == 4'd15) begin a_rd <= 1'b1; n_rd <= n_rd + 1'b1; end
            end else rdata <= 32'd0;
        end
        if (clear) begin drain <= 1'b1;  widx <= 4'd0; end
        else if (drain && have && !a_rd && !rd_data) begin
            a_rd <= 1'b1;
            if (a_dout[79:72] == 8'hFF) drain <= 1'b0;   // the marker: done
            else n_rd <= n_rd + 1'b1;
        end
        // a DMA pop never coincides with the pops above: those need a PIO read (pio_off is set
        // while the DMA runs) or a drain (dm_valid is 0 then)
        if (dm_inc) n_rd <= n_rd + 1'b1;
        if (urst) begin widx <= 4'd0;  drain <= 1'b0;  a_rd <= 1'b0;  n_rd <= 16'd0; end
    end
endmodule
`default_nettype wire
