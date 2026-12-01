# Volatile JTAG load of $KU_BUILD/top.bit (default build/) into the KU5P through a (remote) hw_server.
# The flash is not touched: a power cycle or `fpgaflash -b ku5p reboot` returns to the flash image.
# Usage: vivado -mode batch -source program.tcl -tclargs [host:port] [noprog]
#   (oldgamer's hw_server: 192.168.0.215:3121; load_jtag.sh wraps this with the PCI remove / rescan)
set url [expr {[llength $argv] > 0 ? [lindex $argv 0] : "192.168.0.215:3121"}]
set noprog [expr {[lsearch $argv noprog] >= 0}]
set d [file normalize [file dirname [info script]]]
set bdir [expr {[info exists ::env(KU_BUILD)] ? $::env(KU_BUILD) : "build"}]
set bp [file normalize [file join $d $bdir]]   ;# KU_BUILD absolute, or relative to this folder
source $d/open_ku5p.tcl
set dev [open_ku5p $url]
if {[file exists $bp/top.ltx]} {
  set_property PROBES.FILE $bp/top.ltx $dev
  set_property FULL_PROBES.FILE $bp/top.ltx $dev
}
if {!$noprog} {
  puts "bitstream: $bp/top.bit"
  set_property PROGRAM.FILE $bp/top.bit $dev
  program_hw_devices $dev
  ku5p_done $dev
}
refresh_hw_device $dev
close_hw_target
disconnect_hw_server
close_hw_manager
