// tr_rx alone, self-checking (directed cases from the PR #82 review-2 bench tb_rxu.sv, made into checks):
// datagrams as raw RX beats; every committed entry and every log record is compared, field by field,
// with an expected list, in order, and nothing may be left over or missing.
//   - MD: first datagram (epoch record), in order, a seq gap (gap record + header flag), an epoch change,
//     a snapshot (does not advance the seq);
//   - OE: first, in order, ahead (OE gap record), behind (duplicate: dropped, its record, no id taken),
//     seq 1 with another ts48 (restart record), an epoch change with a gap (expectation back at 1);
//   - cut frames: a 1-beat bad frame as the first frame after reset, 20 cycles after a datagram and right
//     after a datagram that logs a gap record (all: no effect, no record); 2, 3 and 4 beats (ignored); a datagram cut to 5 beats with bad and with good FCS
//     (no slot leaked, E_BAD_FCS / E_LENGTH record, header all zero), to 6 beats (no header byte yet:
//     zero) and 7 beats (header word 0, so the seq); a bad magic (E_MAGIC); a frame to another port
//     (ignored);
//   - FCS speculation (every MD datagram here is speculative: flags bit 7): a 2-message datagram with a bad
//     FCS (both messages out, then the rollback marker: a synthetic header, flags gap + synthetic, and an
//     all-zero message; records E_BAD_FCS then E_SPEC_ROLLBACK with 2 released), the same cut to 13 beats
//     with a good FCS (1 message out; E_LENGTH, rollback with 1), then the same seq again: no gap (the seq
//     state was not advanced).
// The record fields checked: kind, code, dgram id, w (peer ip / event word), port, aux and the 16-byte
// header in msg; the header entry's seq, epoch, flags, dgram id, peer ip / port, count; message tokens.
`timescale 1ns/1ps
module tb_rx;
    `include "tr_defs.vh"
    reg clk = 0; always #2 clk = ~clk;
    reg rst = 1;
    reg [63:0] cyc = 0; always @(posedge clk) cyc <= cyc + 1;
    reg s_valid = 0, s_last = 0, s_user = 0; reg [63:0] s_data = 0; reg [7:0] s_keep = 0;
    wire e_valid; wire [281:0] e_data; wire id_req; reg [15:0] idc = 1;
    wire lg_push; wire [511:0] lg_rec; wire ev_md, ev_oe, ev_drop, ev_gap, ev_epoch; wire [5:0] ev_nmsg;
    always @(posedge clk) if (id_req) idc <= idc + 1;
    tr_rx dut (.clk(clk), .rst(rst), .now_cyc(cyc), .now_ns(cyc * 4), .s_valid(s_valid), .s_data(s_data), .s_keep(s_keep),
        .s_last(s_last), .s_user(s_user), .e_valid(e_valid), .e_data(e_data), .e_pop(e_valid), .id_req(id_req), .id_in(idc),
        .lg_push(lg_push), .lg_rec(lg_rec), .lg_room(1'b1), .ev_md(ev_md), .ev_oe(ev_oe), .ev_drop(ev_drop), .ev_gap(ev_gap),
        .ev_epoch(ev_epoch), .ev_nmsg(ev_nmsg));

    integer err = 0, nent = 0, nrec = 0, ndrop = 0;
    task automatic fail(input string m); begin $display("FAIL %s (cyc %0d)", m, cyc); err = err + 1; end endtask

    // ---------------- expectations ----------------
    // entry: hdr = 1: {seq, epoch, flags, id, ip, port, count}; hdr = 0: message token
    typedef struct { bit hdr; int seq; int ep; int flags; int id; int ip; int port; int cnt; int tok; } ent_t;
    typedef struct { int kind; int code; int id; int w; int port; int aux; int hseq; bit hzero; } rec_t;
    ent_t xe[$];  rec_t xr[$];
    task automatic xhdr(input int seq, input int ep, input int flags, input int id, input int port, input int cnt);
        ent_t e; e.hdr = 1; e.seq = seq; e.ep = ep; e.flags = flags; e.id = id; e.ip = 32'h0A140002; e.port = port; e.cnt = cnt;
        xe.push_back(e);
    endtask
    // the rollback marker's header: seq 0, epoch ep, from 0.0.0.0:0, count 1
    task automatic xmk(input int ep, input int id);
        ent_t e; e.hdr = 1; e.seq = 0; e.ep = ep; e.flags = {ep[7:0], 8'b0100_1001}; e.id = id; e.ip = 0; e.port = 0; e.cnt = 1;
        xe.push_back(e);
    endtask
    task automatic xmsg(input int tok); ent_t e; e.hdr = 0; e.tok = tok; xe.push_back(e); endtask
    task automatic xrec(input int kind, input int code, input int id, input int w, input int port, input int aux,
                        input int hseq, input bit hzero);
        rec_t r; r.kind = kind; r.code = code; r.id = id; r.w = w; r.port = port; r.aux = aux; r.hseq = hseq; r.hzero = hzero;
        xr.push_back(r);
    endtask
    function automatic int mdflags(input int ep, input bit snap, input bit ech, input bit gap);
        return {ep[7:0], 2'b10, snap, ech, gap, 2'b00, 1'b1};   // [7]: speculative
    endfunction

    always @(posedge clk) if (!rst) begin
        if (e_valid) begin : ce
            ent_t x;
            nent = nent + 1;
            if (xe.size() == 0) fail($sformatf("unexpected entry %s", e_data[272] ? "HEADER" : "message"));
            else begin
                x = xe.pop_front();
                if (e_data[272] != x.hdr) fail($sformatf("entry %0d: %s, want %s", nent, e_data[272] ? "HEADER" : "message", x.hdr ? "HEADER" : "message"));
                else if (x.hdr) begin
                    if (e_data[63:32] != x.seq)  fail($sformatf("header %0d: seq %0d, want %0d", nent, e_data[63:32], x.seq));
                    if (e_data[71:64] != x.ep)   fail($sformatf("header %0d: epoch %0d, want %0d", nent, e_data[71:64], x.ep));
                    if (e_data[21:16] != x.cnt)  fail($sformatf("header %0d: count %0d, want %0d", nent, e_data[21:16], x.cnt));
                    if (e_data[271:256] != x.flags) fail($sformatf("header %0d (seq %0d): flags %04x, want %04x", nent, x.seq, e_data[271:256], x.flags));
                    if (e_data[255:240] != x.id) fail($sformatf("header %0d (seq %0d): dgram id %0d, want %0d", nent, x.seq, e_data[255:240], x.id));
                    if (e_data[239:224] != x.port || e_data[223:192] != x.ip) fail($sformatf("header %0d: peer %h:%0d", nent, e_data[223:192], e_data[239:224]));
                end else if (e_data[95:64] != x.tok) fail($sformatf("entry %0d: message token %0d, want %0d", nent, e_data[95:64], x.tok));
            end
        end
        if (lg_push) begin : cr
            rec_t x;
            nrec = nrec + 1;
            if (xr.size() == 0) fail($sformatf("unexpected record kind %02x code %04x", lg_rec[79:72], lg_rec[111:96]));
            else begin
                x = xr.pop_front();
                if (lg_rec[79:72] != x.kind || lg_rec[111:96] != x.code)
                    fail($sformatf("record %0d: kind %02x code %04x, want %02x %04x", nrec, lg_rec[79:72], lg_rec[111:96], x.kind, x.code));
                else begin
                    if (lg_rec[127:112] != x.id)   fail($sformatf("record %0d (%04x): dgram id %0d, want %0d", nrec, x.code, lg_rec[127:112], x.id));
                    if (lg_rec[191:160] != x.w)    fail($sformatf("record %0d (%04x): w %0d, want %0d", nrec, x.code, lg_rec[191:160], x.w));
                    if (lg_rec[207:192] != x.port) fail($sformatf("record %0d (%04x): port %0d, want %0d", nrec, x.code, lg_rec[207:192], x.port));
                    if (lg_rec[255:224] != x.aux)  fail($sformatf("record %0d (%04x): aux %0d, want %0d", nrec, x.code, lg_rec[255:224], x.aux));
                    if (x.hzero ? lg_rec[383:256] != 0 : lg_rec[319:288] != x.hseq)
                        fail($sformatf("record %0d (%04x): header seq %0d / %h, want %s", nrec, x.code, lg_rec[319:288], lg_rec[383:256],
                                       x.hzero ? "all zero" : $sformatf("%0d", x.hseq)));
                end
            end
        end
        if (ev_drop) ndrop = ndrop + 1;
    end

    // ---------------- frames ----------------
    byte unsigned fr[$];
    localparam int MDP = 9100, OEP = 9200, PEER = 9100;
    // a datagram from 10.20.0.2:PEER to 10.20.0.1:port, n messages, message i carries token tok0 + i
    task automatic mk(input int port, input bit oe, input int seq, input int n, input int tok0, input int ep,
                      input bit snap, input longint ts48, input bit badmagic = 0);
        int ulen = 24 + 32 * n, tot = ulen + 20;
        fr = {};
        fr = {8'h02,8'h4B,8'h37,8'h00,8'h00,8'h6E, 8'h02,8'h00,8'h00,8'h00,8'h00,8'h01, 8'h08,8'h00,
              8'h45,8'h00, tot[15:8], tot[7:0], 8'h00,8'h00, 8'h00,8'h00, 8'h40,8'd17, 8'h00,8'h00,
              8'd10,8'd20,8'd0,8'd2, 8'd10,8'd20,8'd0,8'd1,
              PEER[15:8], PEER[7:0], port[15:8], port[7:0], ulen[15:8], ulen[7:0], 8'h00,8'h00,
              badmagic ? 8'h00 : 8'h4D ^ (oe ? 8'h02 : 8'h00), badmagic ? 8'h00 : 8'h44 ^ (oe ? 8'h01 : 8'h00),
              n[7:0], 8'h02, seq[7:0], seq[15:8], seq[23:16], seq[31:24], ep[7:0], {7'd0, snap},
              ts48[7:0], ts48[15:8], ts48[23:16], ts48[31:24], ts48[39:32], ts48[47:40]};
        for (int i = 0; i < n; i++) begin
            automatic int t = tok0 + i;
            fr = {fr, 8'h51, 8'h00,8'h00,8'h00, 8'h00,8'h00,8'h00,8'h00, t[7:0], t[15:8], t[23:16], t[31:24]};
            for (int j = 12; j < 32; j++) fr.push_back(8'h00);
        end
        while (fr.size() < 60) fr.push_back(8'h00);
    endtask
    // send the first nbeats beats of fr (0: all); bad = s_user on the last beat; b2b: return in the cycle
    // after the last beat, so a following frame starts at once; else gap idle cycles after it
    task automatic send(input int nbeats, input bit bad, input bit b2b, input int gap);
        int nb = (fr.size() + 7) / 8;
        if (nbeats != 0) nb = nbeats;
        for (int i = 0; i < nb; i++) begin
            @(negedge clk);
            s_valid = 1; s_keep = 0; s_data = 0;
            for (int j = 0; j < 8; j++) if (8 * i + j < fr.size()) begin s_data[8*j +: 8] = fr[8 * i + j]; s_keep[j] = 1; end
            s_last = (i == nb - 1); s_user = s_last && bad;
        end
        if (!b2b) begin @(negedge clk); s_valid = 0; s_last = 0; s_user = 0; repeat (gap) @(negedge clk); end
    endtask
    task automatic idle(input int n); begin @(negedge clk); s_valid = 0; s_last = 0; s_user = 0; repeat (n) @(negedge clk); end endtask

    int id = 1;      // next dgram id
    int ul;
    initial begin
        repeat (5) @(negedge clk); rst = 0; repeat (3) @(negedge clk);
        // a 1-beat bad frame as the very first frame after reset: no effect, no record
        mk(MDP, 0, 96, 1, 960, 1, 0, 48'h0);  send(1, 1, 0, 20);
        // ---- MD ----
        // A: first datagram: epoch record (old epoch 0 -> 1), header flags: epoch change
        mk(MDP, 0, 1, 1, 100, 1, 0, 48'h1);  xhdr(1, 1, mdflags(1, 0, 1, 0), id, PEER, 1);  xmsg(100);
        xrec(K_STATE, S_EPOCH, id, 0, 0, 1, 1, 0);  id++;  send(0, 0, 0, 20);
        // B: in order
        mk(MDP, 0, 2, 1, 200, 1, 0, 48'h2);  xhdr(2, 1, mdflags(1, 0, 0, 0), id++, PEER, 1);  xmsg(200);  send(0, 0, 0, 20);
        // a 1-beat bad frame 20 cycles after B: no effect, no record (bug a: rolled wp back to B's header slot)
        mk(MDP, 0, 99, 1, 990, 1, 0, 48'h0);  send(1, 1, 0, 20);
        // C, D: delivered intact
        mk(MDP, 0, 3, 1, 300, 1, 0, 48'h3);  xhdr(3, 1, mdflags(1, 0, 0, 0), id++, PEER, 1);  xmsg(300);  send(0, 0, 0, 20);
        mk(MDP, 0, 4, 2, 400, 1, 0, 48'h4);  xhdr(4, 1, mdflags(1, 0, 0, 0), id++, PEER, 2);  xmsg(400);  xmsg(401);  send(0, 0, 0, 20);
        // cut to 2, 3 and 4 beats (bad FCS): ended before the address was complete, not to us: ignored
        mk(MDP, 0, 5, 1, 940, 1, 0, 48'h0);  send(2, 1, 0, 20);  send(3, 1, 0, 20);  send(4, 1, 0, 20);
        // a datagram cut to 5 beats, bad FCS: no slot leaked (bug b), E_BAD_FCS record (header not received: zeros)
        mk(MDP, 0, 5, 1, 950, 1, 0, 48'h0);  ul = 24 + 32;
        xrec(K_ERROR, E_BAD_FCS, 0, 32'h0A140002, PEER, ul, 0, 1);  send(5, 1, 0, 20);
        // the same with a good FCS: E_LENGTH
        xrec(K_ERROR, E_LENGTH, 0, 32'h0A140002, PEER, ul, 0, 1);  send(5, 0, 0, 20);
        // E: seq 6 (D carried 4 and 5), in order: nothing of the cut frames reached the buffer
        mk(MDP, 0, 6, 1, 600, 1, 0, 48'h6);  xhdr(6, 1, mdflags(1, 0, 0, 0), id++, PEER, 1);  xmsg(600);  send(0, 0, 0, 20);
        // F: seq 8 (gap, expected 7), then a 1-beat bad frame in the very next cycle (the collision note):
        // the gap record must survive and the 1-beat frame log nothing
        mk(MDP, 0, 8, 1, 800, 1, 0, 48'h8);  xhdr(8, 1, mdflags(1, 0, 0, 1), id, PEER, 1);  xmsg(800);
        xrec(K_ERROR, E_SEQ_GAP, id, 8, 7, 1, 8, 0);  id++;  send(0, 0, 1, 0);
        mk(MDP, 0, 98, 1, 980, 1, 0, 48'h0);  send(1, 1, 0, 20);
        // G: seq 9, 2 messages
        mk(MDP, 0, 9, 2, 900, 1, 0, 48'h9);  xhdr(9, 1, mdflags(1, 0, 0, 0), id++, PEER, 2);  xmsg(900);  xmsg(901);  send(0, 0, 0, 20);
        // cut to 6 beats (bad FCS): the first header word received; cut to 7 beats (good FCS): the header
        // (payload word k arrives on beat 6 + k: 6 beats carry no header byte, 7 beats header word 0 with the seq)
        mk(MDP, 0, 10, 1, 960, 1, 0, 48'h0);  xrec(K_ERROR, E_BAD_FCS, 0, 32'h0A140002, PEER, ul, 0, 1);  send(6, 1, 0, 20);
        xrec(K_ERROR, E_LENGTH, 0, 32'h0A140002, PEER, ul, 10, 0);  send(7, 0, 0, 20);
        // bad magic: E_MAGIC with the header
        mk(MDP, 0, 9, 1, 970, 1, 0, 48'h0, 1);  xrec(K_ERROR, E_MAGIC, 0, 32'h0A140002, PEER, ul, 9, 0);  send(0, 0, 0, 20);
        // another port: ignored
        mk(9300, 0, 9, 1, 975, 1, 0, 48'h0);  send(0, 0, 0, 20);
        // snapshot (seq = the next number 11, not consumed), then seq 11 in order
        mk(MDP, 0, 11, 1, 1110, 1, 1, 48'hB);  xhdr(11, 1, mdflags(1, 1, 0, 0), id++, PEER, 1);  xmsg(1110);  send(0, 0, 0, 20);
        mk(MDP, 0, 11, 1, 1111, 1, 0, 48'hB);  xhdr(11, 1, mdflags(1, 0, 0, 0), id++, PEER, 1);  xmsg(1111);  send(0, 0, 0, 20);
        // epoch change: epoch 2, seq 1 -> epoch record (1 -> 2)
        mk(MDP, 0, 1, 1, 1200, 2, 0, 48'hC);  xhdr(1, 2, mdflags(2, 0, 1, 0), id, PEER, 1);  xmsg(1200);
        xrec(K_STATE, S_EPOCH, id, 1, 0, 2, 1, 0);  id++;  send(0, 0, 0, 20);
        // speculation: seq 2 of epoch 2, 2 messages, bad FCS: both messages are out, then the marker
        ul = 24 + 64;
        mk(MDP, 0, 2, 2, 1300, 2, 0, 48'hD);  xhdr(2, 2, mdflags(2, 0, 0, 0), id++, PEER, 2);  xmsg(1300);  xmsg(1301);
        xmk(2, id++);  xmsg(0);
        xrec(K_ERROR, E_BAD_FCS, 0, 32'h0A140002, PEER, ul, 2, 0);
        xrec(K_ERROR, E_SPEC_ROLLBACK, 0, 32'h0A140002, PEER, {16'h011B, 10'd0, 6'd2}, 2, 0);  send(0, 1, 0, 20);
        // the same cut to 13 beats (message 0 complete on beat 11), good FCS: 1 message out, E_LENGTH
        mk(MDP, 0, 2, 2, 1310, 2, 0, 48'hD);  xhdr(2, 2, mdflags(2, 0, 0, 0), id++, PEER, 2);  xmsg(1310);
        xmk(2, id++);  xmsg(0);
        xrec(K_ERROR, E_LENGTH, 0, 32'h0A140002, PEER, ul, 2, 0);
        xrec(K_ERROR, E_SPEC_ROLLBACK, 0, 32'h0A140002, PEER, {16'h0112, 10'd0, 6'd1}, 2, 0);  send(13, 0, 0, 20);
        // the same seq again, good: no gap (a failed datagram does not advance the seq)
        mk(MDP, 0, 2, 2, 1320, 2, 0, 48'hD);  xhdr(2, 2, mdflags(2, 0, 0, 0), id++, PEER, 2);  xmsg(1320);  xmsg(1321);
        send(0, 0, 0, 20);
        // ---- OE (port 9200, magic OE; header flags 0) ----
        mk(OEP, 1, 1, 1, 2100, 1, 0, 48'h111);  xhdr(1, 1, 0, id++, PEER, 1);  xmsg(2100);  send(0, 0, 0, 20);
        mk(OEP, 1, 2, 2, 2200, 1, 0, 48'h112);  xhdr(2, 1, 0, id++, PEER, 2);  xmsg(2200);  xmsg(2201);  send(0, 0, 0, 20);
        // ahead: seq 6 while 4 is expected -> OE gap record (w seq 6, port = expected 4, aux = diff 2)
        mk(OEP, 1, 6, 1, 2600, 1, 0, 48'h116);  xhdr(6, 1, 0, id, PEER, 1);  xmsg(2600);
        xrec(K_ERROR, E_OE_GAP, id, 6, 4, 2, 6, 0);  id++;  send(0, 0, 0, 20);
        // behind: seq 3 while 7 is expected -> duplicate, dropped, no id (w 3, port 7, aux 7)
        mk(OEP, 1, 3, 1, 2300, 1, 0, 48'h113);  xrec(K_ERROR, E_OE_DUP, 0, 3, 7, 7, 3, 0);  send(0, 0, 0, 20);
        // seq 1 with another ts48 than the session's seq-1 datagram -> restart, delivered (w 1, port 7, aux 7)
        mk(OEP, 1, 1, 1, 2010, 1, 0, 48'h999);  xhdr(1, 1, 0, id, PEER, 1);  xmsg(2010);
        xrec(K_ERROR, E_OE_RESTART, id, 1, 7, 7, 1, 0);  id++;  send(0, 0, 0, 20);
        // seq 1 again with the same ts48 -> a duplicate of it (w 1, port 2, aux 2)
        mk(OEP, 1, 1, 1, 2011, 1, 0, 48'h999);  xrec(K_ERROR, E_OE_DUP, 0, 1, 2, 2, 1, 0);  send(0, 0, 0, 20);
        // a 1-beat bad frame right after an OE datagram, then one more in order
        mk(OEP, 1, 2, 1, 2020, 1, 0, 48'h99A);  xhdr(2, 1, 0, id++, PEER, 1);  xmsg(2020);  send(0, 0, 1, 0);
        mk(OEP, 1, 97, 1, 2970, 1, 0, 48'h0);  send(1, 1, 0, 20);
        mk(OEP, 1, 3, 1, 2030, 1, 0, 48'h99B);  xhdr(3, 1, 0, id++, PEER, 1);  xmsg(2030);  send(0, 0, 0, 20);
        // OE epoch change (exchange CLEAR) with seq 5: the expectation restarts at 1, so a gap of 4
        // (w 5, port = expected 1, aux = diff 4), not one against the old epoch's 4
        mk(OEP, 1, 5, 1, 2050, 2, 0, 48'h99C);  xhdr(5, 2, 0, id, PEER, 1);  xmsg(2050);
        xrec(K_ERROR, E_OE_GAP, id, 5, 1, 4, 5, 0);  id++;  send(0, 0, 0, 20);
        idle(40);
        if (xe.size() != 0) fail($sformatf("%0d expected entries missing (next: %s seq %0d tok %0d)", xe.size(),
                                           xe[0].hdr ? "HEADER" : "message", xe[0].seq, xe[0].tok));
        if (xr.size() != 0) fail($sformatf("%0d expected records missing (next: code %04x)", xr.size(), xr[0].code));
        if (dut.wp != dut.rp || dut.cp != dut.rp) fail($sformatf("buffer not empty at the end: wp %0d cp %0d rp %0d", dut.wp, dut.cp, dut.rp));
        $display("%0d entries, %0d records, %0d drop events, %0d errors", nent, nrec, ndrop, err);
        if (ndrop != 9) fail($sformatf("%0d drop events, want 9 (4 cut frames to us, bad magic, 2 OE duplicates, 2 speculative)", ndrop));
        if (!err) $display("PASS");
        $finish;
    end
    initial begin #2ms; $display("FAIL timeout"); $finish; end
endmodule
