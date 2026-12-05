`timescale 1ns / 1ps
// ku5p_exchange per-symbol engine dispatcher (doc/symeng.md): ex_tap's engine input -> NENG match engines.
//
// Routing (the type byte at msg[7:0], the symbol u16 at msg[47:32], the source at [257:256]):
//   OE 'O' / 'X' with symbol < 4          -> engine symbol % NENG
//   CTRL band 'B' / halt 'H', symbol < 4  -> engine symbol % NENG
//   CTRL CLEAR 'K' / snapshot 'S'         -> every engine (broadcast)
//   anything else (bad symbol, unknown type, unknown CTRL) -> engine 0 (its 'J' / log record consumes nothing)
// Per engine a 32-entry FIFO (LUTRAM). Single-engine words add 0 cycles: while the engine's FIFO is empty, the input
// word is offered to the engine combinationally (as ex_merge's BYPASS) and only goes into the FIFO if the engine does
// not take it in that cycle. Its TVALID does not depend on any TREADY. A broadcast always goes through the FIFOs
// (it must be taken by every engine, and an engine's TVALID must not wait on another engine's TREADY); CLEAR and the
// 1 ms snapshot are not latency-critical.
// The tap's word is accepted (e_ready) when every target FIFO has room; that does not depend on the engines' TREADY.
// FIFO pointers: synchronous reset from core rst only.
`default_nettype none
module ex_disp #(
    parameter integer NENG = 2,
    parameter integer AW = 5                  // FIFO depth 2^AW
) (
    input  wire                 clk, rst,
    input  wire                 e_valid,
    input  wire [287:0]         e_data,
    output wire                 e_ready,
    output wire [NENG-1:0]      q_valid,
    output wire [NENG*288-1:0]  q_data,
    input  wire [NENG-1:0]      q_ready
);
    localparam [1:0] SRC_CTRL = 2'd1;
    wire [7:0]  typ  = e_data[7:0];
    wire [15:0] sym  = e_data[47:32];
    wire        ctrl = e_data[257:256] == SRC_CTRL;
    wire        bcast = ctrl & (typ == "K" || typ == "S");
    wire        by_sym = (ctrl ? (typ == "B" || typ == "H") : (typ == "O" || typ == "X")) && sym < 16'd4;
`ifdef MUT_DISP_SYMBIT
    wire [1:0]  tgt = by_sym ? sym[1] : 2'd0;                      // mutant: routes by the wrong symbol bit
`else
    wire [1:0]  tgt = by_sym ? (sym[1:0] % NENG) : 2'd0;
`endif

    wire [NENG-1:0] sel, full, empty;
    genvar g;
    generate for (g = 0; g < NENG; g = g + 1) begin : q
        assign sel[g] = bcast | (tgt == g);
        (* ram_style = "distributed" *) reg [287:0] mem [0:(1 << AW) - 1];
        reg [AW:0] wp = 0, rp = 0;
        assign empty[g] = wp == rp;
        wire [AW:0] used = wp - rp;                                // (sized: a 32-bit (wp - rp) never equals 2^AW after a wrap)
`ifdef MUT_DISP_NOFULL
        assign full[g]  = 1'b0;                                    // mutant: a full FIFO does not stop the input
`else
        assign full[g]  = used[AW];
`endif
`ifdef MUT_DISP_NOBYPASS
        wire byp = 1'b0;                                           // mutant: every word through the FIFO (+1 cycle)
`else
        wire byp = empty[g] & ~bcast;                              // offer the input word directly
`endif
        assign q_valid[g] = byp ? (e_valid & sel[g]) : ~empty[g];
        assign q_data[288*g +: 288] = byp ? e_data : mem[rp[AW-1:0]];
        wire take_in = e_valid & e_ready & sel[g];                 // the tap's word is accepted this cycle
        wire wr = take_in & ~(byp & q_ready[g]);                   // not taken directly: into the FIFO
        wire rd = ~byp & ~empty[g] & q_ready[g];
        always @(posedge clk) begin
            if (wr) mem[wp[AW-1:0]] <= e_data;
            if (rst) begin wp <= 0; rp <= 0; end
            else begin
                if (wr) wp <= wp + 1'b1;
                if (rd) rp <= rp + 1'b1;
            end
        end
    end endgenerate

    // accepted when every target has room (a FIFO slot; a direct take needs none, but room is kept for it anyway,
    // so e_ready does not depend on the engines' TREADY)
    assign e_ready = &(~sel | ~full);
endmodule
`default_nettype wire
