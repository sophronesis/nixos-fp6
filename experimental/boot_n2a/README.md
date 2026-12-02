# boot_n2a - switch nixos -> android from the running nixos

> ⚠️ **experimental and dangerous. its write path has never been run.**
> it writes the same partition-table fields that `qbootctl -s` writes, and
> `qbootctl -s` has bricked this phone into EDL before. EDL on the FP6
> means the repair center. the safe ways to switch slots are:
> - `fastboot set_active b` from a computer (the `fp6-reboot-to` skill)
> - letting abl fall back by itself once slot A runs out of retries
>
> nothing in the nixos config imports this folder. nothing here is built
> or installed.

## goal

switch the active slot from A (nixos) to B (android) without a computer.
it does exactly what the phone's own bootloader (abl) does for
`fastboot set_active b`, then reboots into the bootloader. fastboot
becomes the checkpoint before android runs.

## how the FP6 decides what boots

the UFS storage has 6 logical units (luns), `/dev/sda` .. `/dev/sdf`, each
with its own GPT. A/B partitions come in pairs `X_a` / `X_b`. three things
pick the copy that runs:

1. **`bBootLunEn`, a UFS device attribute (1 or 2).** the boot ROM loads
   `xbl` from lun 1 (`xbl_a`, sdb) or lun 2 (`xbl_b`, sdc). no partition
   table involved.
2. **partition type guids.** xbl, uefi and abl find their next image by
   type guid.
   - in most pairs the active copy carries the real guid and the inactive
     copy carries the placeholder `77036cd4-03d5-42bb-8ed1-37e5a88baa34`.
     with slot A active, 23 pairs look like that.
   - 10 pairs carry two different real guids (`uefi`, `vbmeta_system`, ...)
     or the same guid twice (`init_boot`, `xbl`).
   - `studybk` has drifted, see findings.
3. **the slot byte**, bits 48-55 of each entry's attributes:

   | bits | meaning |
   |---|---|
   | 48-49 | priority (0-3) |
   | 50 | active |
   | 51-53 | retry count |
   | 54 | boot successful |
   | 55 | unbootable |

   abl only interprets it on `boot_a` / `boot_b`. on every boot it takes
   the active one:
   - successful: boot it
   - not successful, retries left: retry -1, then boot
   - retries at 0: mark it unbootable, switch to the other slot, reboot
     (`HandleActiveSlotUnbootable`)

   nixos never marks itself successful, so slot A drains one retry per
   boot. that's why `fastboot set_active a` keeps resetting it to 7.

## what `fastboot set_active` really does

decompiled from the FP6's own abl (16.115 `LinuxLoader.efi`,
`SetActiveSlot` at `0x176b0`, no symbols, found by its debug strings). it
is the same code as qualcomm's reference
`QcomModulePkg/Library/BootLib/PartitionTableUpdate.c`.

`SetActiveSlot(new, ResetSuccessBit)`:

1. **`boot_<new>`:** priority 3, active, retry 7, clear "unbootable". fastboot
   passes `ResetSuccessBit = TRUE`, which also clears "successful".
   ```c
   uVar2 = uVar13 & 0xff7fffffffffffff;                          // clear bit 55
   if (successful && reset) uVar2 = uVar13 & 0xff3fffffffffffff;  // + bit 54
   *(uint *)(entry + 0x34) = (uint)(uVar2 >> 0x20) | 0x3f0000;    // bits 48-53
   ```
2. **`boot_<old>`:** clear priority and active, set priority 2.
3. **only if the slot changes:**
   - **`SwitchPtnSlots`:** build the pair list by scanning the tables of
     **all** luns. no hardcoded list, 34 pairs on this phone. swap the type
     guid of every pair, unconditionally.
   - **flip `bBootLunEn`:** 1 -> 2 for `_b`, 2 -> 1 for `_a`
     ("Switching the boot lun from 1 to 2").
   - **`MarkPtnActive`:** on every partition of every lun, set the active
     bit if the name ends in the new suffix, clear it otherwise.

two extra FP6 checks run at boot:
- `ValidateSlotGuids`: "BootableSlot %s does not have valid guids"
- the boot lun vs slot cross-check: "Boot lun: %x and BootableSlot: %s do
  not match"

## why qbootctl bricks it, and what this tool does differently

| | abl / boot_n2a | qbootctl |
|---|---|---|
| which pairs | every pair found in the tables (34) | hardcoded 2018-era list (12 of the 34) |
| type guids | swapped to the new slot | written back unchanged, so flags and guids disagree |
| boot lun | flipped | flipped |
| errors | abl runs inside the bootloader; boot_n2a checks everything before the first write, then writes backups before primaries | earlier luns stay written, no rollback |

sources: linux-msm/qbootctl issue #4 (an FP6 owner confirms the brick)
and PR #7 (an unmerged fix that still misses 11 of the FP6's pairs).

## how boot_n2a does it

`boot_n2a.py switch b`:

1. **plan (read-only).**
   - read both GPT copies of all 6 luns plus `bBootLunEn` from sysfs, every
     device opened `O_RDONLY`.
   - refuse unless all of this holds:
     - checksums valid, primary == backup
     - one active slot
     - real guids on the active side
     - boot lun agrees with the slot
   - apply the abl logic above to an in-memory copy, save before/after
     images, print every change. today a -> b is 127 changes on sda, sdb,
     sdc and sde, plus boot lun 1 -> 2.
2. **gates:**
   1. a `verify` record for this exact direction exists, i.e. the
      prediction once matched what the real abl wrote, byte for byte
   2. block-guard was lifted **by hand** on exactly the disks it writes
   3. you type `switch to b`
   4. the tables did not change since planning
3. **write:**
   - every backup GPT first, then every primary GPT, then `bBootLunEn`
     through ufs-bsg (`SG_IO` query UPIU, a port of qbootctl's `ufs-bsg.c`)
   - firmware reads the primaries, so a crash during the backups still
     boots the old slot
   - each write is `O_SYNC` + `fsync`, the block cache is dropped
     (`BLKFLSBUF`) and the bytes are read back
   - read-only is set again afterwards
4. **reboot to the bootloader:**
   - needs `CONFIG_NVMEM_SPMI_SDAM` + `CONFIG_NVMEM_REBOOT_MODE` (see findings)
   - without them it tells you to hold volume-down
   - in fastboot: `fastboot getvar current-slot` must say `b`, then
     `fastboot reboot`

## usage

```sh
python3 boot_n2a.py status                  # read-only overview
python3 boot_n2a.py plan b --out DIR        # read-only simulation, saved to DIR
python3 boot_n2a.py dump --out DIR          # read-only copy of the live tables
python3 boot_n2a.py verify DIR [--images D] # read-only: real abl result vs DIR's prediction
python3 boot_n2a.py bootlun                 # ufs-bsg READ query (never run yet)
python3 boot_n2a.py switch b                # WRITES - only after validation
python3 test_offline.py DIR                 # offline checks of a plan, no device
```

## validation

`switch` refuses until `verify` has recorded a match for that direction.

- **re-arm slot A (`a -> a`), fully testable on nixos:**
  1. `plan a --out P`
  2. on fw16: `fastboot set_active a`, then boot nixos
  3. `verify P`

  this covers only the boot flags and the boot lun fix. it's also useful
  on its own: `switch a` resets slot A's retry count without a computer.
- **a -> b (the real switch):**
  1. `plan b --out P`
  2. on fw16: `fastboot set_active b`
  3. read the tables **while B is active**:
     - root on android + a raw GPT dump. an `--images` import from raw
       `dd` output is still a TODO.
     - or `fastboot boot` of the nixos image with B active. this probably
       fails, because abl merges android's vendor_boot_b/dtbo_b into it.
  4. `verify P --images DUMP`

  a fastboot round trip (`set_active b` then `set_active a`) cancels every
  guid swap out, so it proves nothing about the pair list.

## recovery

- **fastboot reachable:** `fastboot set_active a` or `b`. abl rewrites guids,
  flags and boot lun with its own logic. it also fixes a boot lun that
  disagrees with the slot by itself ("Boot lun mismatch switch ...").
- **fastboot says `Device Error` / boots misbehave:** reflash the stock GPT of
  the boot lun from the factory zip. this worked for another FP6 owner after
  a qbootctl brick:
  ```sh
  cat gpt_main4.bin gpt_backup4.bin > gpt_both4.bin
  fastboot flash partition:4 gpt_both4.bin
  ```
  slot flags and the nixos boot_a setup must be redone afterwards.
- **no fastboot at all:** EDL, which means the repair center.

## status

| what | where | result |
|---|---|---|
| `status`, `plan b` | phone, read-only, 2026-12-02 | ok: crcs valid and primary == backup on all 6 luns, 34 pairs, boot lun 1, digest `0f79d768` |
| `test_offline.py` on that plan | fw16 | 4/4: deterministic, clean B state, round trip changes only boot_a/boot_b, verify logic |
| `verify` against a real `fastboot set_active` | - | **not done** |
| `bootlun` (ufs-bsg read query) | - | **never run** |
| `switch` (any write) | - | **never run** |

## findings along the way

- **`studybk` drifted.** the factory table has its real guid on `_a`. the
  live table, with A active, has it on `_b`. probably an OTA switched slots
  through android's boot HAL, which handles a different partition set than
  abl. abl swaps it blindly anyway, so the port does too, and only this one
  pair is tolerated (`GUID_PARITY_IGNORE`).
- **`vbmeta_system_a/_b` live on sda**, the big userdata lun. a switch
  writes that disk too.
- **reboot to bootloader.** the dts already has `nvmem-reboot-mode` on the
  PMIC (SDAM2 byte 0x48: bootloader = 2, recovery = 1, same cell as stock
  android). only the two kernel options are off. they were enabled once
  (commit `40699dc`, april) and were lost when the kernel config moved to
  the pmOS base.
- **the old `../../reboot-bootloader.sh` writes `bootonce-bootloader` into
  misc.** the FP6 abl's strings know `boot-recovery`, `boot-fastboot`,
  `reboot-fastboot` and `reboot-recovery`, but not `bootonce-bootloader`. so
  that script most likely just reboots normally (unverified).

## files

| file | what |
|---|---|
| `boot_n2a.py` | the tool, commented to map every step onto the abl code |
| `test_offline.py` | offline checks of a saved plan |
| `re/extract_abl.py` | `abl.elf` -> `LinuxLoader.efi` (LZMA firmware volume -> AArch64 PE), with the 16.115 hashes |
| `re/DecompSlot.java` | headless ghidra script that decompiled the slot functions |

the decompiled C, the factory images and the plan from the phone stay
outside the repo, in `~/.tmp/tmp/rebootmode/`.

## references

- linux-msm/qbootctl issue #4, "get device bricked after qbootctl -s"
  (FP6 confirmed, plus the GPT-reflash fix)
- linux-msm/qbootctl PR #7, "bootctrl: fix slot switching that bricks the phone"
- qualcomm reference abl, `QcomModulePkg/Library/BootLib/PartitionTableUpdate.c`
  (read from a public SM8650 mirror)
- nura wiki, Fairphone (Gen. 6): "qbootctl DOES NOT WORK on Nura and WILL BRICK your device"
