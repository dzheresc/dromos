# fpgaflash

Reads, writes, verifies and erases the SPI configuration flash of both lab cards over PCIe (also `status`, `bootsts`, `--dry-run`), and reloads the FPGA from flash (`reboot`). It works with any design that keeps the common BAR0 SPI master and REBOOT register, which both `ku5p_exchange` and `k7_trader` do.

Copied from `ku5p_pcie/host/fpgaflash.cpp` in dzheresc/HW (5a8311d). The design it was written for, and its history, stay in HW.

Build it with any C++17 compiler, static so the binary runs on the lab box:

    g++ -O2 -Wall -std=c++17 -static -o fpgaflash fpgaflash.cpp

Usage (needs root; the source header lists every option):

    sudo ./fpgaflash list
    sudo ./fpgaflash -b ku5p info
    sudo ./fpgaflash -b ku5p read backup.bin
    sudo ./fpgaflash -b ku5p --golden write top.bin     # KU5P image at address 0
    sudo ./fpgaflash -b k7 write top.bin
    sudo ./fpgaflash -b k7 reboot

Notes:

- **Writing address 0 on the KU5P.** This version refuses unless you pass `--golden`, because a bad image there needs the JTAG cable to recover. The older build on oldgamer (`~/ku5p_pcie/bin/fpgaflash`, 2026-11-20) has no such check.
- **After `reboot`.** The cards come back with PCI memory decode off, so BAR reads return 0xFFFFFFFF. Turn it back on with `sudo setpci -s 01:00.0 COMMAND=0002:0002` (KU5P), and the same for 02:00.0 (K7).
- **Backups.** The images that were in flash before 2026-12-01 are backed up on oldgamer in `~/flash_backups/`. The README there has the restore steps.
