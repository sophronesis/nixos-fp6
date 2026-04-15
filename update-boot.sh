#!/usr/bin/env bash
set -euo pipefail

# Update boot.img on FP6 from inside NixOS
# Run after nixos-rebuild switch to update the kernel/initrd
#
# Usage: sudo ./update-boot.sh

FLAKE_DIR="$(cd "$(dirname "$0")" && pwd)"
BOOT_PART="/dev/disk/by-partlabel/boot_b"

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

echo "=== flashing to boot_b ==="
dd if="$BOOT_IMG" of="$BOOT_PART" bs=4M
sync

echo "=== done ==="
echo "reboot to use the new kernel"
