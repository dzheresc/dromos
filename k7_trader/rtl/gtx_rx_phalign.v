// GTX RX buffer-bypass phase alignment, single lane, manual mode: the master-lane sequence of the wizard's
// RX_MANUAL_PHASE_ALIGN (gtx10g_llm IP) without its multi-lane tail.
//   DLYSRESET until DLYSRESETDONE -> PHALIGN until PHALIGNDONE rises -> DLYEN until PHALIGNDONE rises again
//   -> done, DLYEN then held high (as the wizard's PHALIGN_DONE state holds it).
// The wizard FSM run with NUMBER_OF_LANES = 1 continues with S_PHALIGN (no slaves: passes at once) and a second
// DLYEN pass (M_DLYEN2) that waits for another PHALIGNDONE rising edge. Only a one- or two-cycle DLYEN dip
// between the passes could make PHALIGNDONE fall, so it hangs whenever the GT ignores that dip (sim/tb_gtlane:
// stuck in M_DLYEN2 on every RX restart). Its TX FSM special-cases one lane and is used as is (gtx_ll_lane.v).
// Inputs from the RX user clock domain are synchronised (3 flops, the wizard sync_block's depth); each step
// starts one stable-clock cycle after the previous output dropped. `rst` (the RX startup FSM's
// RESET_PHALIGNMENT) or `run` low return to idle with every output low and `done` cleared. The startup FSM
// times the sequence out (time_out_wait_bypass) and restarts the RX.
`default_nettype none
module gtx_rx_phalign (
    input  wire clk,              // stable clock (sysclk)
    input  wire rst,
    input  wire run,
    output reg  done = 1'b0,
    output reg  dlysreset = 1'b0,
    input  wire dlysresetdone,
    output reg  phalign = 1'b0,
    input  wire phaligndone,
    output reg  dlyen = 1'b0
);
    (* ASYNC_REG = "TRUE" *) reg [2:0] s_rd = 3'b000, s_ad = 3'b000;
    reg ad_d = 1'b0;
    always @(posedge clk) begin
        s_rd <= {s_rd[1:0], dlysresetdone};
        s_ad <= {s_ad[1:0], phaligndone};
        ad_d <= s_ad[2];
    end
    wire rd      = s_rd[2];
    wire ad_rise = s_ad[2] & ~ad_d;

    localparam [2:0] IDLE = 3'd0, DLYRST = 3'd1, GAP1 = 3'd2, PHALIGN = 3'd3, GAP2 = 3'd4, DLYEN = 3'd5, DONE = 3'd6;
    reg [2:0] st = IDLE;
    always @(posedge clk) begin
        if (rst || !run) begin
            st <= IDLE; done <= 1'b0; dlysreset <= 1'b0; phalign <= 1'b0; dlyen <= 1'b0;
        end else case (st)
            IDLE:    begin dlysreset <= 1'b1; st <= DLYRST; end
            DLYRST:  if (rd) begin dlysreset <= 1'b0; st <= GAP1; end
            GAP1:    begin phalign <= 1'b1; st <= PHALIGN; end
            PHALIGN: if (ad_rise) begin phalign <= 1'b0; st <= GAP2; end
            GAP2:    begin dlyen <= 1'b1; st <= DLYEN; end
            DLYEN:   if (ad_rise) begin done <= 1'b1; st <= DONE; end
            default: ;                    // DONE: dlyen stays high
        endcase
    end
endmodule
`default_nettype wire
