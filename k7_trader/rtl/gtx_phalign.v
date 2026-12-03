// GTX buffer-bypass phase alignment, single lane, manual mode (UG476 "TX/RX buffer bypass", single-lane
// manual). The 1-lane 7-series wizard only generates the auto mode, which the GTXE2 does not complete
// (sim/tb_gtcore: TXPHALIGNDONE never rises after TXDLYSRESETDONE); its 2-lane manual FSM, run with one
// lane, does complete, and this is the same sequence:
//   TX (TX = 1): DLYSRESET until DLYSRESETDONE, PHINIT until PHINITDONE rises, PHALIGN until PHALIGNDONE
//                rises, then DLYEN until PHALIGNDONE rises again -> done. DLYEN then stays high.
//   RX (TX = 0): DLYSRESET until DLYSRESETDONE, PHALIGN until PHALIGNDONE rises, then DLYEN until
//                PHALIGNDONE rises again -> done. DLYEN then stays high.
// (TX/RX PHALIGNEN = 1 and PHDLYRESET = 0 are tied by gtx_ll_lane.) The GT status inputs come from the user
// clock domains and are synchronised here. `rst` (the startup FSM's RESET_PHALIGNMENT) and `run` low both
// return to idle with every output low; `run` (its RUN_PHALIGNMENT) starts it. The startup FSM times
// the whole sequence out (time_out_wait_bypass) and restarts the channel.
`default_nettype none
module gtx_phalign #(
    parameter TX = 1
) (
    input  wire clk,              // stable clock (sysclk_in)
    input  wire rst,
    input  wire run,
    output reg  done = 1'b0,
    output reg  dlysreset = 1'b0,
    input  wire dlysresetdone,
    output reg  phinit = 1'b0,    // TX only
    input  wire phinitdone,       // TX only
    output reg  phalign = 1'b0,
    input  wire phaligndone,
    output reg  dlyen = 1'b0
);
    (* ASYNC_REG = "TRUE" *) reg [2:0] s_rd = 0, s_id = 0, s_ad = 0;
    always @(posedge clk) begin
        s_rd <= {s_rd[1:0], dlysresetdone};
        s_id <= {s_id[1:0], phinitdone};
        s_ad <= {s_ad[1:0], phaligndone};
    end
    wire rd = s_rd[1];
    wire id_rise = s_id[1] & ~s_id[2];
    wire ad_rise = s_ad[1] & ~s_ad[2];

    localparam [2:0] IDLE = 3'd0, DLYRST = 3'd1, PHINIT = 3'd2, PHALIGN = 3'd3, DLYEN = 3'd4, DONE = 3'd5;
    reg [2:0] st = IDLE;
    always @(posedge clk) begin
        if (rst || !run) begin
            st <= IDLE; done <= 1'b0;
            dlysreset <= 1'b0; phinit <= 1'b0; phalign <= 1'b0; dlyen <= 1'b0;
        end else case (st)
            IDLE:    begin dlysreset <= 1'b1; st <= DLYRST; end
            DLYRST:  if (rd) begin
                         dlysreset <= 1'b0;
                         if (TX) begin phinit <= 1'b1; st <= PHINIT; end
                         else    begin phalign <= 1'b1; st <= PHALIGN; end
                     end
            PHINIT:  if (id_rise) begin phinit <= 1'b0; phalign <= 1'b1; st <= PHALIGN; end
            PHALIGN: if (ad_rise) begin phalign <= 1'b0; dlyen <= 1'b1; st <= DLYEN; end
            DLYEN:   if (ad_rise) begin done <= 1'b1; st <= DONE; end
            default: ;
        endcase
    end
endmodule
`default_nettype wire
