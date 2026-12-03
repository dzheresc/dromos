// GT-pin protocol checker for one GTX lane in TX/RX buffer bypass with manual phase alignment (UG476 single-lane
// sequence), event-driven on the GTXE2 pins (tb_gtlane, tb_gtll). Counts and prints violations:
//   TX: after GTTXRESET, TXDLYSRESET must pulse and TXDLYSRESETDONE rise while it is high; TXPHINIT may rise
//       only after that (and with TXDLYSRESET low); TXPHALIGN only after TXPHINITDONE rose during TXPHINIT;
//       TXDLYEN only after TXPHALIGNDONE rose during TXPHALIGN; the alignment done only after all of it.
//   RX: the same without PHINIT (RXPHALIGN only after RXDLYSRESETDONE, RXDLYEN only after RXPHALIGNDONE rose
//       during RXPHALIGN, done only after all of it), from GTRXRESET.
`timescale 1ps / 1ps
`default_nettype none
module gtx_bypass_chk #(parameter string NAME = "lane") (
    input wire gttxreset, txdlysreset, txdlysresetdone, txphinit, txphinitdone, txphalign, txphaligndone, txdlyen, tx_done,
    input wire gtrxreset, rxdlysreset, rxdlysresetdone, rxphalign, rxphaligndone, rxdlyen, rx_done
);
    integer errs = 0;
    task automatic bad(input string m); begin
        errs = errs + 1;
        if (errs <= 10) $display("ERR %0.3f us: %s protocol: %s", $realtime / 1e6, NAME, m);
    end endtask

    // ---- TX ----
    reg t_dr = 0, t_rd = 0, t_id = 0, t_ad = 0;
    always @(posedge gttxreset) begin t_dr = 0; t_rd = 0; t_id = 0; t_ad = 0; end
    always @(posedge txdlysreset) begin t_dr = 1; t_rd = 0; t_id = 0; t_ad = 0; end
    always @(posedge txdlysresetdone) if (txdlysreset) t_rd = 1;
    always @(posedge txphinit) if (!t_rd || txdlysreset) bad("TXPHINIT before TXDLYSRESETDONE");
    always @(posedge txphinitdone) if (txphinit) t_id = 1;
    always @(posedge txphalign) if (!t_id) bad("TXPHALIGN before TXPHINITDONE");
    always @(posedge txphaligndone) if (txphalign) t_ad = 1;
    always @(posedge txdlyen) if (!t_ad) bad("TXDLYEN before TXPHALIGNDONE");
    always @(posedge tx_done) if (!(t_dr && t_rd && t_id && t_ad)) bad("TX alignment done without the full sequence since GTTXRESET");

    // ---- RX ----
    reg r_dr = 0, r_rd = 0, r_ad = 0;
    always @(posedge gtrxreset) begin r_dr = 0; r_rd = 0; r_ad = 0; end
    always @(posedge rxdlysreset) begin r_dr = 1; r_rd = 0; r_ad = 0; end
    always @(posedge rxdlysresetdone) if (rxdlysreset) r_rd = 1;
    always @(posedge rxphalign) if (!r_rd || rxdlysreset) bad("RXPHALIGN before RXDLYSRESETDONE");
    always @(posedge rxphaligndone) if (rxphalign) r_ad = 1;
    always @(posedge rxdlyen) if (!r_ad) bad("RXDLYEN before RXPHALIGNDONE");
    always @(posedge rx_done) if (!(r_dr && r_rd && r_ad)) bad("RX alignment done without the full sequence since GTRXRESET");
endmodule
`default_nettype wire
