# Open the hw_server target that holds the xc7k325t (the server may expose other cables/boards).
# With K7_JTAG_SERIAL set in the environment (the K7 cable's serial, part of the target name, e.g.
# .../Digilent/210249A0B1C2), only targets whose name contains it are opened, so another board's
# chain is never scanned; the xc7k325t check stays as a guard.
proc open_k7 {url} {
  open_hw_manager
  connect_hw_server -url $url
  set ts [get_hw_targets]
  if {[info exists ::env(K7_JTAG_SERIAL)] && $::env(K7_JTAG_SERIAL) ne ""} {
    set ser $::env(K7_JTAG_SERIAL)
    set ts [lsearch -all -inline -glob $ts "*$ser*"]
    if {[llength $ts] == 0} { error "no JTAG target with serial $ser on $url (targets: [get_hw_targets])" }
  }
  foreach t $ts {
    open_hw_target $t
    set dev [lindex [get_hw_devices -quiet xc7k325t*] 0]
    if {$dev ne ""} { current_hw_device $dev; puts "K7 on target $t"; return $dev }
    close_hw_target $t
  }
  error "No xc7k325t on any JTAG target of $url"
}
