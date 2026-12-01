`timescale 1ns / 1ps
// Per-lane GT RX lock recovery for qsfp10g.v (one instance per lane). Without it a lane whose RX came
// out of its one reset with the CDR / DFE wedged (far end not clean yet) never locks again: R3 saw
// lane 2 of the KU5P exchange at hiBER with the RX clock at +1870 ppm until the next load.
//   - reset_req: eth_phy_10g's serdes_rx_reset_req (its RX watchdog: no block lock or saturated bad
//     blocks for 16 x 125 us), a 1-cycle pulse in rxclk; ignored while rx_rst. This is what
//     Corundum wires to the GT RX datapath reset (a retry about every 2 ms while there is no lock).
//   - backstop in the free-running clock, in case rxclk itself stops: no block-lock heartbeat for
//     BACKSTOP_MS. The heartbeat is a toggle in rxclk, flipped every 256 rxclk cycles while block lock
//     is 1, so a lock level frozen at 1 by a stopped rxclk does not hold the backstop off (PR #65 review).
// Either one pulses rx_dp_reset (gtwiz_reset_rx_datapath_in: GTRXRESET, i.e. RX PMA, CDR, DFE and
// PCS) for PULSE freerun cycles, ORed with the manual QCTRL bit. There is no escalation to
// rx_pll_and_datapath: QPLL0 is shared by all four lanes (in lane 0's wizard), so a PLL reset would
// drop every lane's TX and RX, and the datapath reset already restarts the whole RX channel.
// Two saturating (255) counts, Gray coded for the 2-flop crossing into the register clock (each
// changes at most every ~2 ms):
//   retries_gray  every watchdog RX datapath reset (bring-up included: a partner that takes 0.5 s to
//                 start its TX costs ~250 of them);
//   episodes_gray lock-loss episodes: watchdog resets that start a new recovery after the lane had held a
//                 qualified lock (block lock with uninterrupted heartbeats for QUAL_US, 10 ms) since the
//                 last reset. Bring-up before the first lock counts 0; one outage with many retries counts
//                 1, also when the RX locks for a few us at a time while the partner's laser comes up
//                 (R3: one 2 s ens6 bounce counted 27 episodes when a 256-cycle heartbeat qualified).
`default_nettype none
module rx_lock_wd #(
    parameter integer FR_HZ       = 100_000_000,   // freerun
    parameter integer BACKSTOP_MS = 100,
    parameter integer PULSE       = 16,
    parameter integer QUAL_US     = 10000          // lock time that qualifies a lane for a new episode
) (
    input  wire       freerun,
    input  wire       rxclk,
    input  wire       rx_rst,           // rxclk domain: the PCS is held in reset
    input  wire       reset_req,        // rxclk domain, from eth_phy_10g
    input  wire       block_lock,       // rxclk domain
    input  wire       manual,           // freerun domain (QCTRL lane RX reset, already synchronized)
    output reg        rx_dp_reset = 1'b0,
    output reg  [7:0] retries_gray = 8'd0,
    output reg  [7:0] episodes_gray = 8'd0
);
    localparam integer LIM = FR_HZ / 1000 * BACKSTOP_MS;
    localparam integer CW  = $clog2(LIM + 1);
    localparam integer QLIM = FR_HZ / 1000000 * QUAL_US;
    localparam integer QW   = $clog2(QLIM + 1);
    // heartbeat edges come every 256 rxclk (1.64 us at 156.25 MHz, 164 freerun cycles); a gap of more
    // than HB_GAP freerun cycles means the lock was interrupted (a drop of >~525 rxclk always counts as
    // one, <~270 never). HB_GAP is in freerun cycles: 5 us at FR_HZ = 100 MHz; it must stay above one
    // heartbeat period (1.64 us, 164 freerun cycles) or no lane would ever qualify, so retune it for another FR_HZ.
    localparam [9:0]   HB_GAP = 10'd500;

    reg req_t = 1'b0;
    reg hb_t = 1'b0;
    reg [7:0] hb_div = 8'd0;
    always @(posedge rxclk) begin
        if (reset_req && !rx_rst) req_t <= ~req_t;
        if (block_lock && !rx_rst) begin
            hb_div <= hb_div + 1'b1;
            if (hb_div == 8'd255) hb_t <= ~hb_t;
        end else hb_div <= 8'd0;                     // an edge needs 256 consecutive locked cycles
    end

    (* ASYNC_REG = "TRUE" *) reg [2:0] req_s = 3'd0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] hb_s = 3'd0;
    reg  [CW-1:0] nolock = 0;
    reg  [7:0]    pulse = 8'd0;
    reg  [7:0]    retries = 8'd0, episodes = 8'd0;
    reg           was_locked = 1'b0;                 // a qualified lock since the last watchdog reset
    reg  [9:0]    since_hb = 10'h3FF;                // freerun cycles since the last heartbeat edge
    reg  [QW-1:0] qcnt = 0;                          // freerun cycles of uninterrupted lock
    wire          fire = (req_s[2] ^ req_s[1]) | (nolock == LIM[CW-1:0]);
    always @(posedge freerun) begin
        req_s  <= {req_s[1:0], req_t};
        hb_s   <= {hb_s[1:0], hb_t};
        if (hb_s[2] ^ hb_s[1]) since_hb <= 10'd0;
        else if (since_hb != 10'h3FF) since_hb <= since_hb + 1'b1;
        if (fire || since_hb > HB_GAP) qcnt <= 0;
        else if (qcnt != QLIM[QW-1:0]) qcnt <= qcnt + 1'b1;
        if (fire) begin
            nolock <= 0;
            pulse  <= PULSE[7:0];
            if (retries != 8'hFF) retries <= retries + 1'b1;
            if (was_locked && episodes != 8'hFF) episodes <= episodes + 1'b1;
            was_locked <= 1'b0;
        end else begin
            if (hb_s[2] ^ hb_s[1]) nolock <= 0;                 // lock heartbeat seen
            else if (nolock != LIM[CW-1:0]) nolock <= nolock + 1'b1;
            if (qcnt == QLIM[QW-1:0]) was_locked <= 1'b1;      // qualified lock
            if (pulse != 0) pulse <= pulse - 1'b1;
        end
        rx_dp_reset  <= manual | (pulse != 0);
        retries_gray  <= retries ^ (retries >> 1);
        episodes_gray <= episodes ^ (episodes >> 1);
    end
endmodule
`default_nettype wire
