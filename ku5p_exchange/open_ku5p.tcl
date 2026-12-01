# Open the KU5P's JTAG target on a (remote) hw_server; the oldgamer hw_server also serves the K7's cable.
# The target is the one whose name ends in the KU5P cable serial, KU5P_JTAG_SERIAL (env; default
# 13620207920da2, the KU5P's Platform Cable since 2026-11-30), matched as the last path component in any
# case. Exactly one must match, and it must hold an xcku5p; otherwise this fails and opens nothing else:
# there is no fallback to other targets, so a wrong serial or a missing cable never touches the K7's chain.
proc open_ku5p {url} {
  set serial [expr {[info exists ::env(KU5P_JTAG_SERIAL)] ? $::env(KU5P_JTAG_SERIAL) : "13620207920da2"}]
  open_hw_manager
  connect_hw_server -url $url
  set ts [lsearch -all -inline -nocase -glob [get_hw_targets] "*/$serial"]   ;# last path component, any case
  if {[llength $ts] != 1} {
    error "JTAG target with serial $serial: found [llength $ts] on $url (targets: [get_hw_targets])"
  }
  open_hw_target [lindex $ts 0]
  set dev [lindex [get_hw_devices -quiet xcku5p*] 0]
  if {$dev eq ""} { close_hw_target; error "no xcku5p on the target with serial $serial" }
  current_hw_device $dev
  puts "KU5P ([get_property PART $dev]) on target [lindex $ts 0]"
  return $dev
}

# DONE check after program_hw_devices. The 7-series scripts read REGISTER.CONFIG_STATUS.BIT14_DONE_PIN, which
# the xcku5p does not have under Vivado 2024.2 (2017.4 had it), so a hard-coded get_property errored after a
# good load. This checks every REGISTER.CONFIG_STATUS / REGISTER.IR property with DONE in its name, whatever
# the bit prefix (BIT14_DONE_PIN, BIT05_DONE, DONE_PIN, DONE_INTERNAL_SIGNAL_STATUS, ...), and fails closed:
# any value other than 1 (0, empty, non-numeric) is an error. ISC_DONE (IR bit 2) is only printed, since it
# reflects the ISC programming flow, not the end of configuration. With no DONE property at all it lists the
# REGISTER.CONFIG_STATUS / REGISTER.IR names (to pin the real name later) and relies on program_hw_devices,
# which itself fails unless the end-of-startup status is HIGH ([Labtools 27-3164]).
proc ku5p_done {dev} {
  catch {refresh_hw_device -update_hw_probes false $dev}
  set props [list_property $dev]
  set regs [lsearch -all -inline -nocase -regexp $props {^REGISTER\.(CONFIG_STATUS|IR)\.}]
  set done [lsearch -all -inline -nocase -regexp $regs {^REGISTER\.[^.]+\.[^.]*DONE}]
  set check [lsearch -all -inline -nocase -not -regexp $done {ISC_DONE}]
  foreach p [lsearch -all -inline -nocase -regexp $done {ISC_DONE}] { puts "DONE: $p = [get_property $p $dev] (not checked)" }
  if {$check eq ""} {
    puts "DONE: no DONE property to check (ISC_DONE aside) on [get_property PART $dev]; program_hw_devices succeeded (end of startup HIGH)"
    puts "  register properties: $regs"
    return
  }
  foreach p $check {
    set v [get_property $p $dev]
    puts "DONE: $p = $v"
    if {!([string is integer -strict $v] && $v == 1)} { error "KU5P DONE not 1 after programming ($p = '$v')" }
  }
}
