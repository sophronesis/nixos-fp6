#!/usr/bin/env bash
# fp6-flash-boot: write a boot.img to the BOOTED slot's boot partition from the
# running system, without fastboot, while keeping block-guard's protection on
# everything else.
#
# block-guard keeps the boot LUN read-only as a whole disk. that LUN also holds
# the GPT with the A/B slot attributes, abl, tz, xbl and every slot-B partition
# (android). `block-guard off` would unlock all LUNs at once, so this script
# does not use it. instead, for the one LUN that holds boot_<slot>:
#   1. every other partition on it is set read-only on its own
#   2. only then are the disk and the boot partition set writable
#   3. dd to the boot partition, fsync, read back and compare
#   4. the disk and the boot partition go back to read-only on any exit
# during the write window only boot_<slot> and the bare disk node are writable,
# and nothing here touches the bare disk node.
#
# usage: fp6-flash-boot [--dry-run] <boot.img>
set -euo pipefail

dry=0
if [ "${1:-}" = "--dry-run" ]; then dry=1; shift; fi
img="${1:?usage: fp6-flash-boot [--dry-run] <boot.img>}"

die() { echo "fp6-flash-boot: $*" >&2; exit 1; }

[ "$(id -u)" = 0 ] || die "run as root"
[ -f "$img" ] || die "$img: no such file"
[ "$(head -c 8 "$img")" = "ANDROID!" ] || die "$img: not an android boot image (no ANDROID! magic)"

slot=$(sed -nE 's/.*androidboot\.slot_suffix=(_[ab]).*/\1/p' /proc/cmdline)
[ -n "$slot" ] || die "cannot read the booted slot from /proc/cmdline"
[ "$slot" = "_a" ] || die "booted slot is $slot - nixos lives on slot a; refusing"

links=$(find /dev/disk/by-partlabel -maxdepth 1 -name "boot$slot" | wc -l)
[ "$links" = 1 ] || die "expected exactly one boot$slot partlabel, found $links"
part=$(readlink -f "/dev/disk/by-partlabel/boot$slot")
pk=$(lsblk -no PKNAME "$part")
[ -n "$pk" ] || die "no parent disk for $part"
disk="/dev/$pk"
readlink -f "/sys/block/$pk/device" | grep -q ufs || die "$disk is not a UFS LUN"
[ "$(lsblk -no PARTLABEL "$part")" = "boot$slot" ] || die "$part partlabel mismatch"

isz=$(stat -c %s "$img")
psz=$(blockdev --getsize64 "$part")
[ "$isz" -le "$psz" ] || die "image $isz bytes > partition $psz bytes"
want=$(sha256sum "$img" | cut -d' ' -f1)
have=$(head -c "$isz" "$part" | sha256sum | cut -d' ' -f1)

echo "image:     $img ($isz bytes, sha256 ${want:0:16})"
echo "target:    $part = boot$slot on $disk ($psz bytes)"
echo "now holds: sha256 ${have:0:16} over the first $isz bytes"
echo "guard:     disk ro=$(blockdev --getro "$disk") part ro=$(blockdev --getro "$part")"
if [ "$have" = "$want" ]; then echo "boot$slot already holds this image - nothing to do"; exit 0; fi

others=()
while read -r name _; do
  [ "/dev/$name" = "$part" ] && continue
  [ "/dev/$name" = "$disk" ] && continue
  others+=("/dev/$name")
done < <(lsblk -rno NAME,PARTLABEL "$disk")
echo "lock:      ${#others[@]} other partitions on $disk set read-only individually first"

if [ "$dry" = 1 ]; then echo "dry run - nothing written"; exit 0; fi

rearm() {
  blockdev --setro "$disk" || true
  blockdev --setro "$part" || true
  echo "guard re-armed: disk ro=$(blockdev --getro "$disk") part ro=$(blockdev --getro "$part")"
}
trap rearm EXIT

for p in "${others[@]}"; do blockdev --setro "$p"; done
for p in "${others[@]}"; do [ "$(blockdev --getro "$p")" = 1 ] || die "$p did not go read-only"; done
blockdev --setrw "$part"
blockdev --setrw "$disk"

dd if="$img" of="$part" bs=4M conv=fsync status=progress
sync
echo 3 > /proc/sys/vm/drop_caches
got=$(head -c "$isz" "$part" | sha256sum | cut -d' ' -f1)
[ "$got" = "$want" ] || die "read-back mismatch: ${got:0:16} != ${want:0:16} - DO NOT REBOOT, flash from fastboot"
echo "OK: boot$slot now holds sha256 ${want:0:16} (read back from the device)"
