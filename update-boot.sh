#!/usr/bin/env bash
set -euo pipefail

# Update boot.img on FP6 from inside NixOS
# Run after nixos-rebuild switch to update the kernel/initrd
#
# Usage: sudo ./update-boot.sh

FLAKE_DIR="$(cd "$(dirname "$0")" && pwd)"
# flash the slot we booted from (NixOS moved to slot a after the android 16
# OTA claimed slot b, 2026-07-18 - never hardcode the slot again)
SLOT=$(sed -nE 's/.*androidboot.slot_suffix=_([ab]).*/\1/p' /proc/cmdline)
[ -z "$SLOT" ] && echo "ERROR: cannot determine current slot" && exit 1
BOOT_PART="/dev/disk/by-partlabel/boot_$SLOT"
echo "current slot: $SLOT -> $BOOT_PART"

if [ "$(id -u)" != "0" ]; then
    echo "run as root"
    exit 1
fi

if [ ! -e "$BOOT_PART" ]; then
    echo "ERROR: $BOOT_PART not found"
    exit 1
fi

echo "=== building boot.img ==="
BOOT_IMG=$(nix build "$FLAKE_DIR#packages.aarch64-linux.boot-image-minimal" --print-out-paths --no-link)
echo "built: $BOOT_IMG ($(stat -c%s "$BOOT_IMG" | numfmt --to=iec))"

echo "=== flashing to boot_$SLOT ==="
# block-guard (2026-08-18) keeps the boot lun kernel-read-only; lift it just
# for this write and re-arm even if dd fails
command -v block-guard >/dev/null && block-guard off
trap 'command -v block-guard >/dev/null && block-guard on' EXIT
dd if="$BOOT_IMG" of="$BOOT_PART" bs=4M
sync

echo "=== done ==="
echo "reboot to use the new kernel"
