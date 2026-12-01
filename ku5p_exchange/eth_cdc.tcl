# eth_cdc.tcl: constraints for the clock-domain crossings inside the vendored verilog-ethernet modules
# (axis_async_fifo, also inside eth_mac_10g_fifo), after upstream's syn/vivado/axis_async_fifo.tcl and
# eth_mac_fifo.tcl. Shared file: byte-identical copies in every design folder that uses verilog-ethernet
# (k7_trader, k7_link, ku5p_exchange, ...); change them together. Owner: R3.
#
# Method: set_bus_skew only. The designs put all clocks in set_clock_groups -asynchronous, which overrides
# set_max_delay -datapath_only between those clocks (it would be ignored: see report_exceptions -ignored),
# but set_bus_skew still applies. Every multi-bit crossing gets a skew bound of min(source period,
# destination period): a Gray pointer steps at most once per source clock, so its bits stay in order only
# if their skew is below a source period, and the destination samples once per its own period (the same
# bound as XPM's xpm_cdc_gray). The frame FIFOs' committed write pointer is a binary bus captured on the
# read side two edges after its update toggle is seen; the toggle is put into the same constraint, so the
# data bits are bounded relative to the toggle, not only to each other. Single-bit synchronizers get
# ASYNC_REG (placement, report_cdc). XPM CDCs (xpm_fifo_async, xpm_cdc_*) carry their own constraints.
#
# Instances are found by their synchronizer registers, so flattened hierarchy and any instance name work:
# every axis_async_fifo has rd_ptr_gray_sync1_reg_reg[*] (read pointer, Gray, into the write clock). Its
# write pointer crosses either as Gray (wr_ptr_gray_sync1_reg_reg[*], plain FIFO) or, in frame FIFOs (the
# eth_mac_10g_fifo copies), as the committed pointer captured after a synced update toggle
# (wr_ptr_sync_commit_reg_reg -> wr_ptr_commit_sync_reg_reg); one of the two must exist. The count is
# cross-checked against the hierarchical cells of type axis_async_fifo when the hierarchy is kept.
# Errors (stops the build): no instance at all; an instance without a write-pointer crossing; a constraint
# whose -to registers have no path from its -from registers; a register of another clock that reaches a
# -to register's D input but is not in -from (a renamed or merged source bit). The build also fails on a
# violated bus skew and on "No bus skew paths found" (build.tcl).
# Source after synth_design, before opt_design:   source $d/eth_cdc.tcl

proc ethcdc_re {s} { return [regsub -all {[][{}()*+?.\\^$|]} $s {\\&}] }
# the clock(s) of a cell collection (no lindex: it turns a cell object into a bare name, which
# -of_objects does not take)
proc ethcdc_clk {cells} {
  return [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $cells -filter {REF_PIN_NAME == C}]]
}
# set_bus_skew -from FROM -to TO, bound min(source, destination period). FROM / TO: cell patterns; the
# first pattern of each names the source / destination clock. Checks that every startpoint of another clock
# in the fan-in of TO's D pins is in FROM, and that there is at least one. Returns 1, or 0 when FROM and TO
# run on the same clock (a FIFO instantiated with s_clk = m_clk: no crossing, nothing to constrain).
proc ethcdc_skew {from to what} {
  set sclk [ethcdc_clk [get_cells -quiet [lindex $from 0]]]
  set dclk [ethcdc_clk [get_cells -quiet [lindex $to 0]]]
  set from [get_cells -quiet $from]
  set to [get_cells -quiet $to]
  if {![llength $from] || ![llength $to]} { error "eth_cdc: $what: missing registers" }
  if {![llength $sclk] || ![llength $dclk]} { error "eth_cdc: $what: no clock on its registers" }
  set dnames [get_property NAME $dclk]
  if {[lsort [get_property NAME $sclk]] eq [lsort $dnames]} { puts "eth_cdc: $what: same clock ($dnames), not a crossing"; return 0 }
  set fset [dict create]
  foreach c $from { dict set fset $c 1 }
  set nin 0
  foreach c [all_fanin -quiet -startpoints_only -flat -only_cells [get_pins -quiet -of_objects $to -filter {REF_PIN_NAME == D}]] {
    set ck [ethcdc_clk $c]
    if {![llength $ck] || [lsearch -exact $dnames [get_property NAME $ck]] >= 0} { continue }
    if {![dict exists $fset $c]} { error "eth_cdc: $what: $c ([get_property NAME $ck]) reaches the synchronizer but is not in -from" }
    incr nin
  }
  if {$nin == 0} { error "eth_cdc: $what: no path from -from to -to" }
  set_bus_skew -from $from -to $to [expr {min([get_property -min PERIOD $sclk], [get_property -min PERIOD $dclk])}]
  return 1
}

set ethcdc_n 0
set ethcdc_nskew 0
set ethcdc_found [dict create]
foreach a [get_cells -quiet -hier -regexp {.*rd_ptr_gray_sync1_reg_reg\[0\]}] {
  set p [regsub {/?rd_ptr_gray_sync1_reg_reg\[0\]$} $a ""]
  dict set ethcdc_found $p 1
  set pf [expr {$p eq "" ? "" : "$p/"}]
  # read pointer (Gray) -> write clock
  # (rd_ptr_reg too: synthesis may merge the Gray MSB, equal to the binary MSB, into it)
  incr ethcdc_nskew [ethcdc_skew [list "${pf}rd_ptr_gray_reg_reg[*]" "${pf}rd_ptr_reg_reg[*]"] "${pf}rd_ptr_gray_sync1_reg_reg[*]" "$p rd_ptr_gray"]
  # write pointer -> read clock: Gray, or the frame FIFO's committed pointer
  set wg [get_cells -quiet "${pf}wr_ptr_gray_sync1_reg_reg[*]"]
  set wc [get_cells -quiet "${pf}wr_ptr_commit_sync_reg_reg[*]"]
  if {[llength $wg]} {
    incr ethcdc_nskew [ethcdc_skew [list "${pf}wr_ptr_gray_reg_reg[*]" "${pf}wr_ptr_reg_reg[*]"] "${pf}wr_ptr_gray_sync1_reg_reg[*]" "$p wr_ptr_gray"]
  }
  if {[llength $wc]} {
    incr ethcdc_nskew [ethcdc_skew [list "${pf}wr_ptr_sync_commit_reg_reg[*]" "${pf}wr_ptr_update_reg_reg"] \
                       [list "${pf}wr_ptr_commit_sync_reg_reg[*]" "${pf}wr_ptr_update_sync1_reg_reg"] "$p wr_ptr_commit"]
  }
  if {![llength $wg] && ![llength $wc]} { error "eth_cdc: $p: no write-pointer crossing found" }
  # synchronizer stages
  foreach re [list "(wr|rd)_ptr_gray_sync\[12\]_reg_reg\\\[\\d+\\\]" \
                   "wr_ptr_update(_ack)?_sync\[123\]_reg_reg" "(overflow|bad_frame|good_frame)_sync\[234\]_reg_reg"] {
    set c [get_cells -quiet -regexp "[ethcdc_re $pf]$re"]
    if {[llength $c]} { set_property ASYNC_REG TRUE $c }
  }
  # reset synchronizers: asserted asynchronously, released through the sync chain
  set rst [get_cells -quiet -regexp "[ethcdc_re $pf](s|m)_rst_sync\[123\]_reg_reg"]
  if {[llength $rst]} {
    set_property ASYNC_REG TRUE $rst
    set rp [get_pins -quiet -of_objects $rst -filter {IS_PRESET || IS_CLEAR}]
    if {[llength $rp]} { set_false_path -to $rp }
  }
  incr ethcdc_n
}
if {$ethcdc_n == 0} { error "eth_cdc: no axis_async_fifo found (register names changed?)" }

# eth_mac_10g_fifo status toggles (independent bits: ASYNC_REG on the synchronizer stages only)
set ethcdc_nmac 0
foreach a [get_cells -quiet -hier -regexp {.*(tx|rx)_sync_reg_2_reg\[0\]}] {
  set p [regsub {/?(tx|rx)_sync_reg_2_reg\[0\]$} $a ""]
  set c [get_cells -quiet -regexp "[ethcdc_re [expr {$p eq "" ? "" : "$p/"}]](tx|rx)_sync_reg_\[23\]_reg\\\[\\d+\\\]"]
  if {[llength $c]} { set_property ASYNC_REG TRUE $c; incr ethcdc_nmac }
}

# cross-check against the cell type where the hierarchy is kept. A FIFO of that type not found by its
# synchronizer registers is accepted only as a same-clock FIFO (s_clk = m_clk) whose synchronizers
# synthesis removed: no pointer synchronizer left and every clock pin inside on one clock. Anything else
# is an error.
set ethcdc_ntype 0
set ethcdc_nsame 0
foreach c [get_cells -quiet -hier -filter {IS_PRIMITIVE == 0 && ORIG_REF_NAME == axis_async_fifo}] {
  incr ethcdc_ntype
  if {[dict exists $ethcdc_found [get_property NAME $c]]} { continue }
  set inside [get_cells -quiet -hier -regexp -filter {IS_PRIMITIVE} "[ethcdc_re [get_property NAME $c]]/.*"]
  set syncs [filter -quiet $inside {NAME =~ *ptr_gray_sync* || NAME =~ *ptr_commit_sync*}]
  set clks [get_clocks -quiet -of_objects [get_pins -quiet -of_objects $inside -filter {IS_CLOCK}]]
  if {[llength $syncs] == 0 && [llength $clks] == 1} {
    puts "eth_cdc: [get_property NAME $c]: same clock ([get_property NAME $clks]), synchronizers removed by synthesis, not a crossing"
    incr ethcdc_nsame
  } else {
    error "eth_cdc: axis_async_fifo [get_property NAME $c] not found by its synchronizer registers ([llength $syncs] sync cells, [llength $clks] clocks)"
  }
}
if {$ethcdc_ntype > 0 && $ethcdc_ntype != $ethcdc_n + $ethcdc_nsame} {
  error "eth_cdc: $ethcdc_n axis_async_fifo found by synchronizer registers + $ethcdc_nsame same-clock, $ethcdc_ntype by cell type"
}
puts "eth_cdc: $ethcdc_n axis_async_fifo by synchronizer registers + $ethcdc_nsame same-clock without them ($ethcdc_ntype by cell type), $ethcdc_nskew bus-skew constraints, $ethcdc_nmac eth_mac_10g_fifo status synchronizers"
