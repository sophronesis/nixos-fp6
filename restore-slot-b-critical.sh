#!/usr/bin/env bash
# Restore slot B critical partitions from slot A
# Requires: Magisk-rooted android booted on slot A, USB debugging enabled
# Usage: ./restore-slot-b-critical.sh
set -euo pipefail

adb shell "su -c 'for p in abl tz hyp keymaster devcfg qupfw uefisecapp imagefv aop aop_config; do
  echo \"copying \${p}_a to \${p}_b\"
  dd if=/dev/block/by-name/\${p}_a of=/dev/block/by-name/\${p}_b bs=4M 2>&1 | tail -1
done'"
