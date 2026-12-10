#!/usr/bin/env python3
"""offline checks of boot_n2a's abl port - no phone, no device access.

usage: test_offline.py PLAN_DIR
  PLAN_DIR is the output of `boot_n2a.py plan b --out PLAN_DIR` copied off the
  phone (before/ + after/ partition table images + plan.json).

checks:
  1. determinism: re-simulating the plan's switch from before/ reproduces after/
  2. after/ is a clean state for the new slot (real guids on its side, boot lun agrees)
  3. round trip: switching after/ back again restores before/ exactly, except
     boot_a/boot_b's retry count and successful bit (SetActiveSlot resets those)
  4. verify logic: after/ matches itself and does not match before/
"""

import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import boot_n2a as n2a  # noqa: E402


def main():
    pdir = sys.argv[1]
    before = n2a.State.from_images(os.path.join(pdir, "before"))
    after = n2a.State.from_images(os.path.join(pdir, "after"))
    src, dst = n2a.active_slot(before), n2a.active_slot(after)
    fails = 0

    def check(ok, what):
        nonlocal fails
        print(f"{'ok  ' if ok else 'FAIL'} {what}")
        fails += not ok

    check(n2a.set_active_slot(before, dst).digest() == after.digest(),
          f"1. re-simulating {src} -> {dst} reproduces after/")
    rep = n2a.guid_report(after, dst)
    lun_ok = (after.bootlun, dst) in ((1, "a"), (2, "b"))
    check(not rep["BAD"] and lun_ok,
          f"2. after/ is clean for slot {dst} (BAD {rep['BAD']}, boot lun {after.bootlun})")
    back = n2a.set_active_slot(after, src)
    rest = [line for line in n2a.diff(before, back) if " boot_a " not in line and " boot_b " not in line]
    check(not rest, f"3. round trip {src} -> {dst} -> {src} changes only boot_a/boot_b "
          f"({len(n2a.diff(before, back))} boot flag changes, other: {rest or 'none'})")
    check(not n2a.diff(after, after) and n2a.diff(after, before),
          "4. verify compares: after/ == after/, after/ != before/")
    sys.exit(1 if fails else 0)


if __name__ == "__main__":
    main()
