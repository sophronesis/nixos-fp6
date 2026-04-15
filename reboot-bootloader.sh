#!/usr/bin/env bash
# Reboot FP6 to fastboot/bootloader mode
# Writes BCB command to misc partition then reboots
[ "$(id -u)" != "0" ] && echo "run as root" && exit 1
printf 'bootonce-bootloader\x00' | dd of=/dev/disk/by-partlabel/misc bs=1 conv=notrunc 2>/dev/null
sync
reboot -f
