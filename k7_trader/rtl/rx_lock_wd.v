`timescale 1ns / 1ps
// Per-channel GT RX lock recovery for eth10g.v (one instance per SFP cage). K7 port of
// ku5p_exchange/rtl/rx_lock_wd.v (PR #65): the same two triggers, but the reset goes through the
// 7-series GT wizard's own RX startup FSM instead of a GT reset input.
//   - reset_req: eth_phy_10g's serdes_rx_reset_req (its RX watchdog: no block lock or control sync
//     header, or 1023 bad blocks, in each of 16 consecutive 125 us windows), a 1-cycle pulse in
//     rxclk; ignored while rx_rst. This is what Corundum wires to the GT RX reset (a retry about every 2 ms).
//   - backstop in the free-running clock, in case rxclk itself stops: no block-lock heartbeat for
//     BACKSTOP_MS. The heartbeat is a toggle in rxclk, flipped every 256 rxclk cycles while block lock
//     is 1, so a lock level frozen at 1 by a stopped rxclk does not hold the backstop off.
// Either one forces data_valid (-> the wizard's gtN_data_valid_in; otherwise block lock synchronised
// into freerun) low for PULSE freerun cycles. The wizard RX FSM (gtx10g_rx_startup_fsm.v, clocked by
// the same freerun clock) does a full RX restart once data_valid has been low for 100 us: GTRXRESET
// (RX PMA, CDR, DFE, PCS), RX MMCM reset, RXUSERRDY, then waits for reset done and data_valid again.
// PULSE (150 us) covers the 100 us plus margin and ends before the restarted FSM, which takes over
// 30 us to come back to its data_valid check, can see another 100 us of low.
// This is the only per-channel, vendor-sequenced RX reset: the wrapper ignores gtN_gtrxreset_in
// (EXAMPLE_USE_CHIPSCOPE = 0) and soft_reset_rx_in restarts both channels. The RX FSM never resets
// the QPLL (TX_QPLL_USED = RX_QPLL_USED = "TRUE"), which is shared by both cages and their TX.
// The wizard already restarts on its own when data_valid is low for 100 us at a stretch. The
// watchdog adds the cases it misses: a block lock toggling faster than 100 us (each high clears the
// FSM's timer), lock held with saturated bad blocks, and a stopped RX PCS clock with lock frozen at 1
// (the FSM's FSM_DONE state watches nothing but data_valid).
// retries: watchdog firings (saturating at 255). restarts: full RX restarts by the wizard FSM for
// any reason, counted on the rising edge of its RX MMCM reset (gt_restart, freerun domain), including
// bring-up (saturating at 255). Both Gray coded for a 2-flop crossing into the register clock.
// Escalation: a per-cage restart leaves the wizard's DFE AGC / LF hold (RXDFEAGCHOLD, RXDFELFHOLD, set
// 3.6 ms after each lock) in place; only its soft_reset_rx_in clears it, and that restarts both cages'
// RX. esc_req goes high once the cage has gone ESC_MS without a qualified lock (block lock with
// heartbeats for STABLE_MS) and stays high until esc_ack, but only while the hold may be set. It is
// time-based, not a count of firings: a far end that is down but still gives block lock (the zlab CX3
// with ens6d1 admin down) makes eth_phy_10g request a reset every ~2.1 ms, so 8 firings came after
// 16 ms on the card (cddce6a) and a 0.2 s bounce escalated. The hold gate: the wizard sets the hold in
// FSM_DONE once 3.6 ms have passed since its last restart, so `held` is set when data_valid is high
// ADAPT_US (3 ms, the margin covers the wizard's earlier timer start) after the last gt_restart, and
// cleared by soft_rx (the wizard's soft_reset_rx_in: POR / VIO reset or an escalation). A cage that has
// not locked since (empty, far end down) never escalates again; nor does one whose restarts come
// faster than 3 ms (the 2.1 ms PHY-request cadence above), so that is once per outage too. rx_wd_esc (below, one for both cages)
// turns esc_req into a soft_reset_rx_in pulse, at most once per HOLDOFF_MS.
// The time without a qualified lock counts only while `held` is set. Otherwise a cage that had no
// lock for over ESC_MS (a late first lock, or an outage longer than ESC_MS after an escalation) would
// arm `held` 3 ms after it locks, while the time was still saturated, and escalate before the 10 ms
// qualified lock cleared it.
`default_nettype none
module rx_lock_wd #(
    parameter integer FR_HZ       = 100_000_000,   // freerun (eth10g clk, the wizard's sysclk_in)
    parameter integer BACKSTOP_MS = 100,
    parameter integer PULSE       = 15_000,        // 150 us at 100 MHz (the wizard waits 100 us)
    parameter integer ESC_MS      = 750,           // time without a qualified lock before esc_req
    parameter integer STABLE_MS   = 10,            // lock with heartbeats this long is a qualified lock
    parameter integer ADAPT_US    = 3000           // < the wizard's 3.6 ms DFE adaptation time
) (
    input  wire       freerun,
    input  wire       rxclk,            // RX PCS clock (gated: stops while the RX gearbox is in reset)
    input  wire       rx_rst,           // rxclk domain: the PCS is held in reset
    input  wire       reset_req,        // rxclk domain, from eth_phy_10g
    input  wire       block_lock,       // rxclk domain
    input  wire       gt_restart,       // freerun domain: the wizard RX FSM's RX MMCM reset
    output reg        data_valid = 1'b0,       // freerun domain, to the wizard's gtN_data_valid_in
    output reg  [7:0] retries_gray = 8'd0,
    output reg  [7:0] restarts_gray = 8'd0,
    output wire       esc_req,          // freerun domain, level: ask rx_wd_esc for a soft_reset_rx
    input  wire       esc_ack,          // freerun domain, 1 cycle: the escalation started
    input  wire       soft_rx           // freerun domain: the wizard's soft_reset_rx_in
);
    localparam integer LIM = FR_HZ / 1000 * BACKSTOP_MS;
    localparam integer CW  = $clog2(LIM + 1);
    localparam integer PW  = $clog2(PULSE + 1);
    localparam integer SLIM = FR_HZ / 1000 * STABLE_MS;
    localparam integer SW  = $clog2(SLIM + 1);
    localparam integer ELIM = FR_HZ / 1000 * ESC_MS;
    localparam integer EW  = $clog2(ELIM + 1);
    localparam integer HBGAP = FR_HZ / 100_000;     // 10 us: heartbeats come every ~1.6 us while locked
    localparam integer ALIM = FR_HZ / 1000 * ADAPT_US / 1000;
    localparam integer AW  = $clog2(ALIM + 1);

    reg req_t = 1'b0;
    reg hb_t = 1'b0;
    reg [7:0] hb_div = 8'd0;
    always @(posedge rxclk) begin
        if (reset_req && !rx_rst) req_t <= ~req_t;
        if (block_lock && !rx_rst) begin
            hb_div <= hb_div + 1'b1;
            if (hb_div == 8'd255) hb_t <= ~hb_t;
        end
    end

    (* ASYNC_REG = "TRUE" *) reg [2:0] req_s = 3'd0;
    (* ASYNC_REG = "TRUE" *) reg [2:0] hb_s = 3'd0;
    (* ASYNC_REG = "TRUE" *) reg [1:0] lock_s = 2'd0;
    reg  [CW-1:0] nolock = 0;
    reg  [PW-1:0] pulse = 0;
    reg  [7:0]    retries = 8'd0;
    reg  [7:0]    restarts = 8'd0;
    reg           gt_restart_d = 1'b1;   // the FSM's MMCM reset starts high at configuration: not a restart
    reg  [SW-1:0] stable = 0;
    reg  [EW-1:0] noq = 0;                 // freerun cycles without a qualified lock, saturating
    reg  [AW-1:0] since = 0;               // freerun cycles since the last RX restart, saturating
    reg           held = 1'b0;             // the wizard's DFE hold may be set
    wire          alive = lock_s[1] && nolock < HBGAP;
    assign        esc_req = (noq == ELIM[EW-1:0]) && held;
    wire          fire = (req_s[2] ^ req_s[1]) | (nolock == LIM[CW-1:0]);
    always @(posedge freerun) begin
        req_s  <= {req_s[1:0], req_t};
        hb_s   <= {hb_s[1:0], hb_t};
        lock_s <= {lock_s[0], block_lock};
        if (fire) begin
            nolock <= 0;
            pulse  <= PULSE[PW-1:0];
            if (retries != 8'hFF) retries <= retries + 1'b1;
        end else begin
            if (hb_s[2] ^ hb_s[1]) nolock <= 0;                 // lock heartbeat seen
            else if (nolock != LIM[CW-1:0]) nolock <= nolock + 1'b1;
            if (pulse != 0) pulse <= pulse - 1'b1;
        end
        if (!alive) stable <= 0;
        else if (stable != SLIM[SW-1:0]) stable <= stable + 1'b1;
        if (esc_ack || stable == SLIM[SW-1:0] || !held) noq <= 0;   // counts only while armed (PR #77 review)
        else if (noq != ELIM[EW-1:0]) noq <= noq + 1'b1;
        if (gt_restart || soft_rx) since <= 0;
        else if (since != ALIM[AW-1:0]) since <= since + 1'b1;
        if (soft_rx) held <= 1'b0;
        else if (data_valid && since == ALIM[AW-1:0]) held <= 1'b1;
        gt_restart_d <= gt_restart;
        if (gt_restart && !gt_restart_d && restarts != 8'hFF) restarts <= restarts + 1'b1;
        data_valid    <= lock_s[1] && pulse == 0;
        retries_gray  <= retries ^ (retries >> 1);
        restarts_gray <= restarts ^ (restarts >> 1);
    end
endmodule

// One for both cages: turns the cages' esc_req into a pulse on the wizard's soft_reset_rx_in, which
// restarts both RX FSMs from INIT (clearing their DFE holds) and nothing else: the TX FSMs and the QPLL
// have their own reset (soft_reset_tx_in). The other cage's RX drops for about 40 us. After a pulse no
// other one for HOLDOFF_MS (a request waits for it).
// esc_gray_a / _b: escalations requested by cage A / B (one asked by both counts in both), saturating
// at 255, Gray coded for the register clock.
module rx_wd_esc #(
    parameter integer FR_HZ      = 100_000_000,
    parameter integer HOLDOFF_MS = 10_000,
    parameter integer PULSE      = 100            // soft_reset_rx high for 1 us
) (
    input  wire       freerun,
    input  wire [1:0] req,                       // {B, A} esc_req
    output reg  [1:0] ack = 2'b00,               // {B, A} esc_ack
    output reg        soft_reset_rx = 1'b0,
    output reg  [7:0] esc_gray_a = 8'd0,
    output reg  [7:0] esc_gray_b = 8'd0
);
    localparam integer HLIM = FR_HZ / 1000 * HOLDOFF_MS;
    localparam integer HW   = $clog2(HLIM + 1);
    localparam integer PW   = $clog2(PULSE + 1);
    reg [HW-1:0] hold = 0;
    reg [PW-1:0] p = 0;
    reg [7:0]    na = 8'd0, nb = 8'd0;
    wire         go = (req != 2'b00) && hold == 0;
    always @(posedge freerun) begin
        ack <= 2'b00;
        if (go) begin
            hold <= HLIM[HW-1:0];
            p    <= PULSE[PW-1:0];
            ack  <= req;
            if (req[0] && na != 8'hFF) na <= na + 1'b1;
            if (req[1] && nb != 8'hFF) nb <= nb + 1'b1;
        end else begin
            if (hold != 0) hold <= hold - 1'b1;
            if (p != 0) p <= p - 1'b1;
        end
        soft_reset_rx <= (p != 0);
        esc_gray_a    <= na ^ (na >> 1);
        esc_gray_b    <= nb ^ (nb >> 1);
    end
endmodule
`default_nettype wire
