# tr_strat_core mutants (`MUT_*` defines in k7_trader/rtl/tr_strat_core.v)

Run: `rtl/mutants_hand.sh` (each against tb_rtl.sv on seed-1 model vectors, isolated + stress `+longbp`; tb_sbs.sv
n=2000, all 7 phases incl. the mid-stream resets (phase 5) and the log FIFO limit (phase 6); and a short tb_sbs
`+freeclk=6` run for the white-box now-latch check). A run with missing result lines prints ERROR.
Result 2026-12-04 (review-am's #17 should-fixes and re-review): 37 of 38 caught; MUT_WIN_ANY is equivalent (below).

| mutant | what it breaks | caught by |
|---|---|---|
| MUT_ACK0 | ack_timeout 0 no longer disables timeouts | tb_rtl |
| MUT_CLIP0 | clip 0 not "disabled" | tb_sbs |
| MUT_DEDUP_FIRE | a FIRED decision deduplicated like the others | tb_rtl, tb_sbs |
| MUT_DEP_PARAM0 | a parameter-fired order gets dep 0, not the last MD input's | tb_sbs (tb_rtl does not compare dep) |
| MUT_EDGE_SIDE | realised edge added to the wrong side | tb_rtl, tb_sbs |
| MUT_EDGE_STRICT | buy edge `<` instead of `<=` | tb_rtl, tb_sbs |
| MUT_ENABLE_RAW | ENABLE value not normalised (0x100 -> 0) | tb_rtl, tb_sbs |
| MUT_ENABLE_TDIS | an ENABLE write does not clear the timed-out latch | tb_rtl, tb_sbs |
| MUT_GAP_KEEP | gap / epoch does not clear known tops | tb_rtl, tb_sbs |
| MUT_LATE_FV | late fill uses the current fv | tb_rtl, tb_sbs |
| MUT_LATE_KEEP | late order not cleared on its final response | tb_rtl (isolated), tb_sbs |
| MUT_LIVE_FV | live fill uses the current fv, not the order's | tb_rtl, tb_sbs |
| MUT_NO_CLAMP | clip / max_pos not clamped | tb_rtl |
| MUT_NO_DEDUP | every decision logged | tb_rtl, tb_sbs |
| MUT_NO_TDIS | a timeout does not disable the symbol | tb_rtl, tb_sbs |
| MUT_POS_LT | position limit `q < 0` instead of `q <= 0` | tb_rtl, tb_sbs |
| MUT_PRIO_KILL | disabled checked before kill | tb_rtl, tb_sbs |
| MUT_PRIO_OUTST | edge checked before outstanding | tb_rtl, tb_sbs |
| MUT_PRIO_RATE | rate checked before position | tb_rtl, tb_sbs |
| MUT_RATE_GT | rate `>` instead of `>=` | tb_rtl, tb_sbs |
| MUT_RATE_NOINC | a fire does not count in the window | tb_rtl, tb_sbs |
| MUT_ROOM_FILL | room not updated on a fill | tb_rtl, tb_sbs |
| MUT_ROOM_PARAM | room not updated on a max_pos write | tb_rtl, tb_sbs |
| MUT_RST_EN | reset does not clear ENABLE | tb_sbs phase 5 (mid-stream resets, ENABLE replayed only for symbols 0-1); also tb_t2t's reset section |
| MUT_RST_KNOWN | reset leaves `known` (review-am) | tb_sbs phase 5 |
| MUT_LCNT9 | an event is taken with 8 log entries free, not 9 (review-am) | tb_sbs phase 6: fill 8 + 9 records -> the sim-only overflow check (tr_strat_core + tb_sbs) |
| MUT_DEC_NOHOLD | the decision step does not wait for a full order register (review-am) | tb_rtl stress, tb_sbs |
| MUT_NOW_LATE | now sampled at the take, not one cycle before (review-am) | tb_sbs `+freeclk` white-box now-latch check (per-event time hides it from the stream compares) |
| MUT_A_FINAL | a lone 'A' ends the outstanding order (review-am, 'lone A final') | tb_rtl, tb_sbs; tb_t2t split section |
| MUT_NOWO | the order's send time (o_sent) sampled at DEC from now_q, not the event's time (review-am) | tb_sbs (timeouts) |
| MUT_ADONE | a live 'A' routed to the done branch with an S_DONE record (review-am) | tb_rtl, tb_sbs |
| MUT_TAKE_FULL | takes (and decides) while the order register is full | tb_rtl stress `+longbp`, tb_sbs |
| MUT_TMO_GE | timeout `>=` instead of `>` | tb_rtl |
| MUT_TMO_ORDER | timeout records in descending symbol order | tb_rtl, tb_sbs |
| MUT_TOKEN_WRAP0 | token wraps to 0 (the HLS bug fixed in 828ac8e) | tb_sbs token-wrap phase, tb_rtl `tokwrap` vectors (ST_TOK0) |
| MUT_UNM_SIDE | unmatched fill on the wrong side | tb_rtl, tb_sbs |
| MUT_WIN_NORESET | the rate window never restarts on a new ms | tb_rtl, tb_sbs |
| MUT_WIN_ANY | the rate window (win_ok, window, in_window) updated on every decision, not only on RATE / FIRED | **equivalent** (not detectable) |

MUT_WIN_ANY is equivalent: on a decision before the rate check, the mutant stores `window = now_ms` and
`in_window = inw`, where `inw` is 0 on a new ms (`!win_ok || now_ms != window`) and the old `in_window` otherwise.
The next evaluation in the same ms then computes `inw` = the stored value; the original, without the early store,
computes 0 (new window) or the same old `in_window`, i.e. the same number. The only state that differs is win_ok /
window themselves, and they feed nothing but that `inw`.
