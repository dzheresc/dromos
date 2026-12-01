#!/bin/sh
# Volatile JTAG load of the KU5P from the build VM: remove the card from oldgamer's PCI bus, program
# $KU_BUILD/top.bit (default build/) through oldgamer's hw_server (program.tcl / open_ku5p.tcl: the KU5P
# cable by serial KU5P_JTAG_SERIAL, an xcku5p check), rescan. The flash is not touched. Tell R3 / lab
# first: the KU5P's lanes go down.
# Usage: ./load_jtag.sh [build dir]     (hw_server must run on oldgamer: hw_server -d -s TCP::3121)
# The build dir may be absolute, relative to the current directory, or relative to this folder.
# KU5P_BDF (default 0000:01:00.0) must be the KU5P (10ee:9021): anything else is refused before the remove,
# so it cannot take the K7 (02:00.0) off the bus. Once removed, a rescan runs on exit, error or Ctrl-C.
set -e
if [ -n "$1" ]; then
  if [ -d "$1" ]; then KU_BUILD=$(cd "$1" && pwd); else KU_BUILD="$1"; fi   # cwd-relative made absolute
  export KU_BUILD
fi
cd "$(dirname "$0")"
BDF=${KU5P_BDF:-0000:01:00.0}
[ -f "${KU_BUILD:-build}/top.bit" ] || { echo "no ${KU_BUILD:-build}/top.bit"; exit 1; }
ids=$(ssh oldgamer "cat /sys/bus/pci/devices/$BDF/vendor /sys/bus/pci/devices/$BDF/device 2>/dev/null" | tr '\n' ' ')
if [ "$ids" != "0x10ee 0x9021 " ]; then
  echo "refusing: $BDF is not the KU5P (10ee:9021): '${ids:-not present}'"
  echo "(if it is already removed, rescan first: ssh oldgamer 'echo 1 | sudo tee /sys/bus/pci/rescan')"
  exit 1
fi
rescan() { ssh oldgamer "echo 1 | sudo tee /sys/bus/pci/rescan >/dev/null; lspci -d 10ee: -nn"; }
trap 'rescan' EXIT
trap 'exit 130' INT TERM
ssh oldgamer "echo 1 | sudo tee /sys/bus/pci/devices/$BDF/remove >/dev/null"
/opt/Xilinx/Vivado/2024.2/bin/vivado -mode batch -nojournal -nolog -source program.tcl -tclargs 192.168.0.215:3121
sleep 1
