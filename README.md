# nixos on fairphone 6

nixos flake for the [fairphone 6](https://wiki.nura.eco/wiki/Fairphone_(Gen._6)_(fairphone-fp6))
(SM7635, codename "milos") running plasma-mobile. dual-boots with android
16.115: **slot A = nixos, slot B = android** - never write slot B without
explicit intent.

<p align="center">
  <img src="docs/screenshots/plasma-mobile-fp6-ukb.png" width="300"
       alt="plasma mobile on the fp6: konsole with the fp6-ukb on-screen keyboard">
</p>

based on [gian-reto/nixos-fairphone-fp5](https://github.com/gian-reto/nixos-fairphone-fp5),
the nixos port for the fairphone 5. this repo started as a port of it to the
fp6 and keeps its layout (see provenance below).

> ⚠️ **do not use `qbootctl` to switch slots for dual boot.** it bricked
> this phone into EDL, and EDL on the fp6 means the fairphone repair center.
> the fp6 boots differently from what qbootctl assumes: its bootloader finds
> the A/B pairs by scanning the partition tables of all 6 UFS luns (34
> pairs), swaps their type guids and flips the UFS boot lun. qbootctl works
> from an older fixed partition list and swaps the guids wrongly. the
> postmarketOS wiki carries the same warning:
> [linux-msm/qbootctl#4](https://github.com/linux-msm/qbootctl/issues/4)
> ([possible unbrick instructions](https://github.com/linux-msm/qbootctl/issues/4#issuecomment-6147861211)).
> switch slots with `fastboot set_active` from a computer (see dual boot
> below). [`experimental/boot_n2a`](experimental/boot_n2a/) is our own
> reimplementation of what the fp6's bootloader does on `set_active`,
> rebuilt from its decompiled `SetActiveSlot`, but its write path has never
> been run: **untested**, don't use it either.

## hardware

- qualcomm snapdragon 7s gen 3 (SM7635, "volcano" in android dt-land, "milos" in mainline)
- 1116x2484 oled, 8 GB ram, UFS 3.1
- kernel: [milos-mainline/linux](https://github.com/milos-mainline/linux) `v7.1.2-milos`
  with the postmarketOS milos config (see `packages/kernel`)
- sensors live on the qualcomm ADSP sensor core (SSC) - reached over fastrpc,
  no i2c sensor drivers involved (see sensors below)

## status

feature list and the postmarketOS column come from the device infobox on the
[postmarketOS wiki](https://wiki.nura.eco/wiki/Fairphone_(Gen._6)_(fairphone-fp6))
(snapshot 2026-12-10). the nixos column is this config on kernel 7.1.2 +
batch K1, last checked on the phone 2026-12-04.

| feature | postmarketOS | this nixos | notes |
|---|---|---|---|
| **device** | | | |
| flashing | ✅ works | ✅ works | boot.img via fastboot to `boot_a`, rootfs on the sd card |
| usb networking | ✅ works | ✅ works | rndis `172.16.42.1` + serial gadget, re-bound on resume |
| internal storage | ✅ works | ✅ works | UFS is readable; writes are blocked by `modules/block-guard.nix` on purpose (android lives there) |
| sd card | ✅ works | ✅ works | holds the nixos rootfs |
| battery | ✅ works | ✅ works | pmic-glink battmgr + ucsi |
| screen | ✅ works | ✅ works | nt37705 panel, 120 Hz, msm dpu |
| touchscreen | ✅ works | ✅ works | |
| **multimedia** | | | |
| 3d acceleration | ✅ works | ✅ works | adreno 810, renderD128 |
| audio | ❌ broken | ✅ works | speakers (2x aw88261) + handset mic work; a bluetooth headset works too, playback and its mic; earpiece and usb-c connected jack untested |
| camera | 🟡 partial | 🟡 partial | ✅ main back camera (imx896)<br>✅ ultra-wide back camera (ov13b10)<br>❌ front camera (s5kkd1)<br><br>the front camera has no kernel driver anywhere yet: there is only a dts node that wires it as a generic MIPI CCS sensor, the ccs probe fails, and a failed sensor takes camss down with it, so it's dropped from the dtb. the back cameras run through libcamera + soft ISP with autofocus, one at a time (both route through the same CSID), and stills top out at the binned 4088x3072 (no 50 MP remosaic) |
| camera flash | ✅ works | ✅ works | `white:flash` led |
| **connectivity** | | | |
| wi-fi | 🟡 partial | ✅ works | 2.4 + 5 GHz (board data variant `Fairphone_Gen_6`, `packages/fp6-wifi-board`), self-heal watchdog |
| bluetooth | ✅ works | ✅ works | |
| gps | ❌ broken | ❔ untested | patched ModemManager + libqmi git (`packages/modemmanager-fp6`). the engine starts, 0 fixes indoors, never tried under open sky |
| nfc | ❌ broken | 🟡 partial | s3fwrn5 driver (S3NRN4V) + neard, the adapter powers on; reading a tag is untested |
| **modem** | | | |
| calls | 🟡 partial | 🟡 partial | VoLTE through imsd registers with Telekom DE (2026-12-04); a real call is untested |
| sms | ✅ works | ✅ works | both directions on 2026-07-18 (older kernel), not rechecked since |
| mobile data | ✅ works | ✅ works | LTE + 5G NR |
| **misc** | | | |
| disk encryption | ✅ works | ➖ not set up | plain ext4 rootfs |
| usb otg | ✅ works | ❔ untested | |
| fingerprint | ❌ broken | ✅ works | ft9391 via fingerprintd, reuses android's enrolled prints read-only; unlocks the lock screen |
| **sensors** | | | |
| accelerometer | ❌ broken | ✅ works | qualcomm SSC on the adsp: hexagonrpcd + libssc + iio-sensor-proxy |
| magnetometer | ❌ broken | ✅ works | qmc630x |
| ambient light | ❌ broken | ✅ works | |
| proximity | ❌ broken | ✅ works | |
| hall effect | ✅ works | ✅ works | `SW_LID` on gpio-keys |
| haptics | ✅ works | ✅ works | aw86938, FF_RUMBLE input device |
| barometer | ❌ broken | ✅ works | goertek spl07, through a patched libssc pressure class |

not in the postmarketOS table:

| feature | this nixos | notes |
|---|---|---|
| gyroscope | ✅ works | up to 500 Hz through libssc (`ssccli`, `fp6-record`). iio-sensor-proxy has no gyro type, so normal apps don't see it |
| ToF (proximity sensor, vl53l3cx) | 🟡 partial | chip detected (K1 dts node + mainline vl53l1x driver), no ranging - needs ST's L3 driver |
| hw video decode | ✅ works | iris: h264 / hevc / vp9 |
| hw video encode | 🟡 partial | encodes, but the stream claims SPS level 1.0 |
| suspend | 🟡 partial | s2idle after 5 min idle, on battery only (never on AC). suspending with the screen on hangs the gpu; powerdevil turns the screen off first |
| lime switch | 🟡 partial | `SW_MUTE_DEVICE` arrives, nothing handles it |
| on-screen keyboard | ✅ works | fp6-ukb swipe keyboard as kwin's input method |
| eSIM | ❔ untested | |

## what this config does differently

- **keyboard**: `fp6-ukb` (`packages/fp6-ukb`, `modules/ukb.nix`), our
  rewrite of android's [Unexpected Keyboard](https://github.com/Julow/Unexpected-Keyboard)
  for KWin, in python. it reads Unexpected Keyboard's own XML layouts
  (EN/UA/RU, swipe up/down on space to switch): tap a key for its centre
  symbol, swipe towards one of 8 directions for the symbol drawn there, and
  real Ctrl/Alt/Meta/Fn modifiers. it's KWin's input method since
  2026-11-28, the slot maliit had: KWin starts it and shows its panel for
  every text field, the lock screen included. keys go out through uinput,
  each press buzzes the haptics motor, a clipboard pane keeps the last 20
  copies, and key sizes match the android app.
  `nixos-fairphone-fp6.ukb.inputMethod = false` brings maliit back
  (`kwinrc` `InputMethod` is set immutable either way, since plasma-mobile
  writes its own over it)
- **block-guard**: protects android's partitions, added after qbootctl
  bricked this fairphone from the linux side (`modules/block-guard.nix`).
  at boot it makes every UFS lun nixos has no business writing to read-only at the
  kernel level, so a stray `dd` or qbootctl gets EROFS instead of eating the
  GPT slot bits. luns are picked by partition label, not by `/dev/sdX`
  letter: the modemst1/fsg lun stays writable (rmtfs keeps modem NV there),
  the userdata lun goes read-only per partition except `misc` (the
  reboot-to-bootloader channel), and every other lun goes read-only as a
  whole disk, GPT included - that's what guards the boot_a/boot_b slot
  bits. android's `persist` is guarded too; nixos keeps its own copies of
  the sensor registry and fingerprint templates in `/var/lib/fp6-persist`.
  the sd card and usb disks are never touched. it's a safety catch, not a
  vault: `block-guard off|on|status` lifts and re-arms it, and
  `fp6-flash-boot` flashes a boot.img to the booted slot from the running
  system by unlocking only `boot_<slot>`
- **no suspend**: all sleep targets disabled (`systemd.targets.*`) - a
  suspended phone drops off usb+wifi mid-build and only a cable replug
  revives the gadget
- **wizard kill**: plasma-mobile spawns the first-start wizard on every
  session; a oneshot kills it ~12 s after graphical.target
- **wifi self-heal**: pings the *current* default gateway over wlan0 every
  15 s; 4 failures = bounce wlan0 + re-apply the ath11k cure
  (reg DE, power_save off, mtu 1400). never restarts NetworkManager
- **no lock while charging**: powerdevil AC profile - no dim, no display
  off, no idle lock; battery behavior untouched
- **sensors**: hexagonrpcd (adsp rootpd + sensorspd) + libssc 0.4.4 +
  iio-sensor-proxy 3.9 built with the SSC backend, hexagonfs firmware from
  [FairBlobs/FP6-firmware](https://github.com/FairBlobs/FP6-firmware)
- **kernel ccache**: faster kernel rebuilds. on-device kernel builds
  compile through a persistent ccache in `/var/cache/ccache` (passed into
  the build sandbox with `nix.settings.extra-sandbox-paths`, made writable
  for `nixbld` by
  tmpfiles). `CC` is a small `ccwrap` dispatcher (`packages/kernel`):
  kconfig probe calls (`-Wa,--version`, `--version`, `/dev/null`, stdin) go
  straight to gcc, because ccache swallows the assembler banner that
  `scripts/as-version.sh` parses; everything else runs `ccache gcc`. the
  `CCACHE_*` settings are exported inside the wrapper (`NOHASHDIR`, 10G,
  `COMPILERCHECK=content`, `UMASK=002` for the shared nixbld users) -
  set as derivation attrs they never reach the build under
  `__structuredAttrs`, and without `NOHASHDIR` each build's unique cwd went
  into every cache key (0% hits). result: a patch batch rebuilds in ~15 min
  instead of ~40 (camera C1+C2: 25 real compiles, 7109 cache hits). a
  kernel config change still rebuilds cold, since every object includes the
  generated config header

## layout

- `flake.nix` - nixosConfigurations `minimal` (the phone) and `qemu` (dev)
- `hosts/minimal/` - the phone: users, plasma-mobile, power, sensors,
  udev, modem, wifi self-heal
- `modules/` - hardware (fw + kernel + dtb), modem (sim unlock),
  bootmac (wifi mac), resize-rootfs, block-guard (protects UFS luns)
- `packages/` - milos kernel, FP6 firmware (+ hexagonfs), hexagonrpcd,
  libssc, qrtr family (rmtfs, pd-mapper, tqftpserv), bootmac, pil-squasher
- `overlays/fairphone-fp6/` - wires the packages + the SSC iio-sensor-proxy
- `secrets/` - agenix: sim pin (rekeyed per host, see `secrets/secrets.nix`)
- `lab-log/` - session notes: bring-up plans, debugging timelines

## building

on-device delta build (the fast path, ~minutes for config changes):

```sh
# from a machine with the tree: ship it to the phone
tar --exclude='nixos-fp6/.git' -cf tree.tar nixos-fp6
scp tree.tar root@<phone>:/tmp/

# on the phone, inside tmux (the ssh session drops mid-build otherwise)
tmux new-session -d -s rebuild \
  'cd /root/nixos-fp6 && nix --extra-experimental-features nix-command-flakes \
   build .#nixosConfigurations.minimal.config.system.build.toplevel \
   -o /root/result-top 2>/tmp/rebuild.log && echo READY'

nix-env -p /nix/var/nix/profiles/system --set /root/result-top
/reroot
```

full sd-card images (`rootfs-image-minimal`) need an aarch64 builder: the
phone itself or the mac's colima VM. kernel builds on the phone go through
ccache (see above): ~15-35 min for a patch batch, longer after a kernel config
change, which invalidates most of the cache.

## dual boot

slot A = nixos, slot B = android. switch from the bootloader only:

```sh
adb reboot bootloader            # from android
fastboot --set-active=a          # nixos
fastboot --set-active=b          # android
fastboot reboot
```

every write gets an explicit ack. never qbootctl from the booted OS - on
this device it bricks the GPT and EDL recovery is fairphone-repair-center
only.

## secrets

`secrets/sim-pin.age` - age-encrypted, recipients in
`secrets/secrets.nix` (phone host key + recovery key). rekey after
re-imaging the phone (host keys regenerate).

## provenance

- base: [gian-reto/nixos-fairphone-fp5](https://github.com/gian-reto/nixos-fairphone-fp5) -
  the flake layout, `hosts/minimal`, the bootmac, modem and resize-rootfs
  modules, the qrtr family (qrtr, qmic, rmtfs, pd-mapper, tqftpserv + their
  firmware-path patches), pil-squasher and the firmware/kernel package
  skeletons all started from it, then got adapted to the fp6 (SM7635/milos)
- device status wiki: [nura wiki - fairphone-fp6](https://wiki.nura.eco/wiki/Fairphone_(Gen._6)_(fairphone-fp6))
- kernel: [milos-mainline/linux](https://github.com/milos-mainline/linux)
- [Catcrafts](https://catcrafts.net/about) (Jorijn van der Graaf, "TheMightyCat"),
  who brought most of the fp6 up on postmarketOS:
  - blog: [catcrafts.net/posts](https://catcrafts.net/posts) - a write-up per
    feature (gps, nfc, audio, calls, sensors, main camera, fingerprint, ...)
  - git: [forgejo.catcrafts.net/Catcrafts](https://forgejo.catcrafts.net/Catcrafts) -
    the [milos-linux](https://forgejo.catcrafts.net/Catcrafts/milos-linux)
    kernel tree (combined-stable + feature branches), fp6-img, imsd,
    fingerprintd, audioreach-topology
  - camera: the main camera kernel modules started from his patches - batch
    C3 0010-0020: the IMX896 sensor driver, the DW9784 AF/OIS driver, the
    milos csiphy/csid bits and the fp6 camera dts. plus his libcamera fork
    (`packages/libcamera-fp6`)
  - also from him: most of the audio batches A1/A2 (A1 also carries Val
    Packett's aw88261 series) + the topology (`packages/fp6-audio`),
    most of K1 (NFC, suspend fixes, dts singles), imsd for VoLTE
    (`packages/imsd`), fingerprintd (`modules/fingerprint.nix`) and the
    ModemManager gnss8 patches for GPS (`modules/gnss.nix`)
- other camera work: nondescriptpointer (Thomas Colliers) did the camss
  platform + ultra-wide bring-up that batch C1+C2 is rebased from (taken from
  catcrafts' tree); David Heidelberg (with Petr Hodina) wrote the camss C-PHY
  series, C3 0001-0009
- sensor stack: port of [nura/pmaports MR 7405](https://gitlab.nura.eco/nura/pmaports/-/merge_requests/7405)
  - libssc by Dylan Van Assche, hexagonrpcd from linux-msm, hexagonfs
    firmware from [FairBlobs/FP6-firmware](https://github.com/FairBlobs/FP6-firmware)
- on-screen keyboard: `fp6-ukb` is a rewrite of android's
  [Julow/Unexpected-Keyboard](https://github.com/Julow/Unexpected-Keyboard)
  and ships its XML layouts
- alpine packaging reference: community/hexagonrpcd, community/libssc,
  community/iio-sensor-proxy

## license

MIT, see [LICENSE](LICENSE). this covers the nix code, scripts and docs
here. third-party patches keep their own licenses (mostly GPL-2.0 kernel
patches), and the vendor files (`packages/fp6-wifi-board/bdwlan.elf`,
`packages/sensors-vendor/files`, firmware fetched at build time) are
proprietary, from fairphone's stock android.
