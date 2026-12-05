`timescale 1ns / 1ps
// ku5p_exchange per-symbol engine output arbiter (doc/symeng.md): NENG engines' oe_out / md_out / log_out -> ex_tap's
// eo / em / el ports (formats unchanged). All paths are unregistered: when one engine has output, its words reach the
// tap in the same cycle (0 added cycles, doc S3).
//
// OE (review-am B1): per word. When only one engine has a word, it goes; when both have one, they alternate word by
// word (round-robin; a hold until `last` let a long sweep run keep A2 waiting, tb_p90 sweep6).
// Each engine's own order is kept; the tap closes datagrams on session changes / idle cycles as before.
// MD: an engine is switched only at `last` (an MD event stays contiguous with its 'Q' last).
// CLEAR (engine words tagged: oe [278], md [259]) and snapshot (md [257]), kept exactly as protocol.md:
//   - OE: only the epoch beats are held (one goes when every engine presents its own). The 'C' 'K' words pass like
//     any other OE word (different symbols may interleave, user rule); a key merge on OE as well as MD deadlocked
//     (an engine's HLS writes OE and MD alternately in CLEAR: tb_clr);
//   - MD: a tagged head waits until every engine's head is tagged (CLEAR word, or its epoch beat);
//   - then the smallest key goes:
//       MD = ('X' before 'Q', symbol);
//       snapshot = symbol;
//     each engine's tagged words are already in key order, so this is a merge of sorted streams;
//   - `last` is cleared on every merged word except the final one;
//   - exactly one OE and one MD epoch beat go on, when every engine presents its own; the others are dropped;
//   - the snapshot merge holds the MD stream from its start until every engine's snapshot run (ended by its word
//     with `last`) is out, so the NSYM 'Q's form one datagram.
// Log: any order; an engine's CLEAR-done record (kind 0x20 code 1) is held until every engine presents its own and the
// CLEAR's OE and MD epoch beats have gone; then ONE record goes, with the summed cancel count (aux), and the
// others are dropped.
`default_nettype none
module ex_earb #(
    parameter integer NENG = 2
) (
    input  wire                 clk, rst,
    input  wire [NENG-1:0]      o_v,
    input  wire [NENG*280-1:0]  o_d,
    output reg  [NENG-1:0]      o_r,
    output reg                  eo_v,
    output reg  [279:0]         eo_d,
    input  wire                 eo_r,
    input  wire [NENG-1:0]      m_v,
    input  wire [NENG*264-1:0]  m_d,
    output reg  [NENG-1:0]      m_r,
    output reg                  em_v,
    output reg  [263:0]         em_d,
    input  wire                 em_r,
    input  wire [NENG-1:0]      l_v,
    input  wire [NENG*512-1:0]  l_d,
    output reg  [NENG-1:0]      l_r,
    output reg                  el_v,
    output reg  [511:0]         el_d,
    input  wire                 el_r
);
    localparam integer EW = (NENG > 1) ? $clog2(NENG) : 1;
`ifdef MUT_EARB_NOMERGE
    localparam integer MRG = 0;                // mutant: no CLEAR / snapshot / epoch merge (tags ignored)
`else
    localparam integer MRG = (NENG > 1);
`endif
    integer e;

    // ---------------- OE ----------------
    reg  [EW-1:0] ocur = 0;
    reg           orun = 1'b0;                 // (mutant MUT_EARB_LAST only) the current engine is mid-run
    reg  [NENG-1:0] otag, ocand;
    reg           oall, oallep;
    reg  [EW-1:0] osel;  reg ofound;
    reg  [15:0]   okey;
    always @* begin
        oall = MRG;  oallep = 1'b1;
        for (e = 0; e < NENG; e = e + 1) begin
            // OE: only the epoch beats are held (the barrier). The CLEAR's 'C' 'K' words (tagged [278]) pass like any
            // other word: OE for different symbols may interleave (user rule), each engine keeps its own book order,
            // and a key merge here deadlocked against the MD merge (doc/symeng.md "CLEAR": an engine blocked
            // writing OE while the other engine's MD 'Q' waited for its MD 'X's; tb_clr). MUT_EARB_OEMERGE restores it.
`ifdef MUT_EARB_OEMERGE
            otag[e]  = MRG & o_v[e] & (o_d[280*e + 278] | o_d[280*e + 261]);
`else
            otag[e]  = MRG & o_v[e] & o_d[280*e + 261];                        // (NENG 1: nothing held)
`endif
            ocand[e] = o_v[e] & ~otag[e];
            oall   = oall & otag[e];
            oallep = oallep & o_v[e] & o_d[280*e + 261];
        end
        o_r = 0;  eo_v = 1'b0;  eo_d = o_d[279:0];  osel = 0;  ofound = 1'b0;  okey = 16'hFFFF;
        if (NENG > 1 && oall) begin
            if (oallep) begin                                  // one epoch beat (engine 0's), all popped
                eo_v = 1'b1;  eo_d = o_d[279:0];
                o_r = {NENG{eo_r}};
            end else begin                                     // (MUT_EARB_OEMERGE only: the old key merge)
                for (e = 0; e < NENG; e = e + 1)
                    if (!o_d[280*e + 261] && (!ofound || o_d[280*e + 32 +: 16] < okey)) begin
                        ofound = 1'b1;  osel = e;  okey = o_d[280*e + 32 +: 16];
                    end
                eo_v = 1'b1;  eo_d = o_d[280*osel +: 280];
                eo_d[260] = 1'b0;
                o_r[osel] = eo_r;
            end
        end else begin
            // the current engine while it has a word, else the first other engine with one
`ifdef MUT_EARB_LAST
            if (orun) begin osel = ocur; ofound = ocand[ocur]; end   // mutant: switch engines only at `last`
            else
`endif
            if (ocand[ocur]) begin osel = ocur; ofound = 1'b1; end
            else for (e = NENG - 1; e >= 0; e = e - 1) if (ocand[e]) begin osel = e; ofound = 1'b1; end
            eo_v = ofound;  eo_d = o_d[280*osel +: 280];
            o_r[osel] = ofound & eo_r;
        end
    end
    always @(posedge clk) begin
        if (eo_v & eo_r & ~(NENG > 1 && oall)) begin
`ifdef MUT_EARB_STICKY
            ocur <= (eo_d[260] && NENG > 1) ? osel + 1'b1 : osel;   // mutant: sticky until `last` (the first RTL)
`elsif MUT_EARB_LAST
            ocur <= (eo_d[260] && NENG > 1) ? osel + 1'b1 : osel;   // mutant (with the orun lock): switch only at `last`
`else
            // per-word round-robin: after each word the other engine goes first if it has one (review-am's bound:
            // a sticky hold let engine 0's 13-word sweep run, under ex_tx back-pressure, hold A2 for 11 transfers,
            // tb_p90 sweep6)
            ocur <= osel + 1'b1;
`endif
            orun <= ~eo_d[260];
        end
        if (rst) begin ocur <= 0; orun <= 1'b0; end
    end
    wire oe_ep_go = NENG > 1 && oall && oallep && eo_r;     // the merged OE epoch beat goes now

    // ---------------- MD ----------------
    reg  [EW-1:0] mcur = 0;
    reg           mmid = 1'b0;                 // inside an event of engine mcur (its `last` not out yet)
    reg           msnap = 1'b0;                // snapshot merge in progress
    reg  [NENG-1:0] mdone = 0;                 // engines whose snapshot run is out
    reg  [NENG-1:0] mtag, mcand, msn;
    reg           mall, mallep, msall;
    reg  [EW-1:0] msel;  reg mfound;
    reg  [16:0]   mkey, k;
    reg           mfinal;
    always @* begin
        mall = 1'b1;  mallep = 1'b1;  msall = 1'b1;
        for (e = 0; e < NENG; e = e + 1) begin
            msn[e]   = MRG & m_v[e] & m_d[264*e + 257];
            mtag[e]  = MRG & m_v[e] & (m_d[264*e + 259] | m_d[264*e + 258] | m_d[264*e + 257]);
            mcand[e] = m_v[e] & ~mtag[e];
            mall   = mall & MRG & m_v[e] & (m_d[264*e + 259] | m_d[264*e + 258]);
            mallep = mallep & m_v[e] & m_d[264*e + 258];
            msall  = msall & msn[e];
        end
        m_r = 0;  em_v = 1'b0;  em_d = m_d[263:0];  msel = 0;  mfound = 1'b0;  mkey = 17'h1FFFF;  mfinal = 1'b0;  k = 0;
        if (NENG > 1 && (msnap || (!mmid && msall))) begin
            // snapshot merge: by symbol among the engines whose run is not out; wait for a missing head
            mfound = 1'b1;
            for (e = 0; e < NENG; e = e + 1)
                if (!mdone[e] && !msn[e]) mfound = 1'b0;
            if (mfound) begin
                mfound = 1'b0;
                for (e = 0; e < NENG; e = e + 1)
                    if (!mdone[e] && (!mfound || {1'b0, m_d[264*e + 32 +: 16]} < mkey)) begin
                        mfound = 1'b1;  msel = e;  mkey = {1'b0, m_d[264*e + 32 +: 16]};
                    end
                // final word: its engine's last, and every other engine's run already out
                mfinal = m_d[264*msel + 256];
                for (e = 0; e < NENG; e = e + 1) if (e != msel && !mdone[e]) mfinal = 1'b0;
                em_v = 1'b1;  em_d = m_d[264*msel +: 264];
`ifndef MUT_EARB_NOLASTCLR
                em_d[256] = mfinal;
`endif
                m_r[msel] = em_r;
            end
        end else if (NENG > 1 && !mmid && mall) begin
            if (mallep) begin
                em_v = 1'b1;  em_d = m_d[263:0];
                m_r = {NENG{em_r}};
            end else begin
                for (e = 0; e < NENG; e = e + 1) begin
                    k = {m_d[264*e +: 8] == "Q", m_d[264*e + 32 +: 16]};
                    if (!m_d[264*e + 258] && (!mfound || k < mkey)) begin mfound = 1'b1;  msel = e;  mkey = k; end
                end
                em_v = 1'b1;  em_d = m_d[264*msel +: 264];
`ifndef MUT_EARB_NOLASTCLR
                em_d[256] = 1'b0;
`endif
                m_r[msel] = em_r;
            end
        end else begin
            // event-atomic: inside an event only its engine; at a boundary the current engine, else another
`ifdef MUT_EARB_MDWORD
            if (mcand[mcur]) begin msel = mcur; mfound = 1'b1; end   // mutant: MD switches mid-event
            else for (e = NENG - 1; e >= 0; e = e - 1) if (mcand[e]) begin msel = e; mfound = 1'b1; end
`else
            if (mmid) begin msel = mcur; mfound = mcand[mcur]; end
            else if (mcand[mcur]) begin msel = mcur; mfound = 1'b1; end
            else for (e = NENG - 1; e >= 0; e = e - 1) if (mcand[e]) begin msel = e; mfound = 1'b1; end
`endif
            em_v = mfound;  em_d = m_d[264*msel +: 264];
            m_r[msel] = mfound & em_r;
        end
    end
    wire md_ep_go = NENG > 1 && !msnap && !mmid && !msall && mall && mallep && em_r;
    always @(posedge clk) begin
        if (em_v & em_r) begin
            if (NENG > 1 && (msnap || (!mmid && msall))) begin
                msnap <= ~mfinal;
                mdone <= mfinal ? {NENG{1'b0}} : (mdone | ({{(NENG-1){1'b0}}, m_d[264*msel + 256]} << msel));
            end else if (!(NENG > 1 && !mmid && mall)) begin
                mcur <= (m_d[264*msel + 256] && NENG > 1) ? msel + 1'b1 : msel;
                mmid <= ~m_d[264*msel + 256];
            end
        end
        if (rst) begin mcur <= 0; mmid <= 1'b0; msnap <= 1'b0; mdone <= 0; end
    end

    // ---------------- log ----------------
    reg  [7:0]    ep_oe = 0, ep_md = 0;        // CLEAR epoch beats out whose CLEAR-done record is not out yet (CLEARs are
                                               // operator actions; 8 bits cannot wrap: tb_earb runs >16 ahead)
    reg  [NENG-1:0] lclr, lcand;
    reg           lall;
    reg  [EW-1:0] lcur = 0, lsel;  reg lfound;
    reg  [31:0]   lsum;
    always @* begin
        lall = 1'b1;  lsum = 0;
        for (e = 0; e < NENG; e = e + 1) begin
            lclr[e]  = MRG && l_v[e] && l_d[512*e + 72 +: 8] == 8'h20 && l_d[512*e + 96 +: 16] == 16'd1;
            lcand[e] = l_v[e] & ~lclr[e];
            lall = lall & lclr[e];
            lsum = lsum + l_d[512*e + 224 +: 32];
        end
        l_r = 0;  el_v = 1'b0;  el_d = l_d[511:0];  lsel = 0;  lfound = 1'b0;
`ifdef MUT_EARB_LOGNOEP
        if (NENG > 1 && lall) begin                            // mutant: CLEAR-done without waiting for the epoch beats
`else
        if (NENG > 1 && lall && ep_oe != 0 && ep_md != 0) begin
`endif
            el_v = 1'b1;  el_d = l_d[511:0];
`ifndef MUT_EARB_LSUM0
            el_d[255:224] = lsum;                              // (mutant MUT_EARB_LSUM0: engine 0's count only)
`endif
            l_r = {NENG{el_r}};
        end else begin
            if (lcand[lcur]) begin lsel = lcur; lfound = 1'b1; end
            else for (e = NENG - 1; e >= 0; e = e - 1) if (lcand[e]) begin lsel = e; lfound = 1'b1; end
            if (NENG == 1) begin lsel = 0; lfound = l_v[0]; end
            el_v = lfound;  el_d = l_d[512*lsel +: 512];
            l_r[lsel] = lfound & el_r;
        end
    end
`ifdef MUT_EARB_LOGNOEP
    wire lg_clr_go = NENG > 1 && lall && el_r;
`else
    wire lg_clr_go = NENG > 1 && lall && ep_oe != 0 && ep_md != 0 && el_r;
`endif
    always @(posedge clk) begin
        if (el_v & el_r & ~lg_clr_go) lcur <= lsel + 1'b1;
        ep_oe <= ep_oe + oe_ep_go - lg_clr_go;
        ep_md <= ep_md + md_ep_go - lg_clr_go;
        if (rst) begin lcur <= 0; ep_oe <= 0; ep_md <= 0; end
    end
endmodule
`default_nettype wire
