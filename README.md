# nixos on fairphone 6

nixos flake for the [fairphone 6](https://wiki.nura.eco/wiki/Fairphone_(Gen._6)_(fairphone-fp6))
(SM7635, codename "milos") running plasma-mobile. dual-boots with android
16.115: **slot A = nixos, slot B = android** - never write slot B without
explicit intent.

## hardware

- qualcomm snapdragon 7s gen 3 (SM7635, "volcano" in android dt-land, "milos" in mainline)
- 1116x2484 oled, 8 GB ram, UFS 3.1
- kernel: [milos-mainline/linux](https://github.com/milos-mainline/linux) `v7.1.2-milos`
  with the postmarketOS milos config (see `packages/kernel`)
- sensors live on the qualcomm ADSP sensor core (SSC) - reached over fastrpc,
  no i2c sensor drivers involved (see sensors below)

## status

| part | state |
|---|---|
| display / gpu / backlight | works (adreno 810 + nt37705 panel) |
| touchscreen | works |
| wifi | works - 2.4 GHz only (5 GHz broken upstream, WCN6755) |
| bluetooth | works |
| modem / calls / sms / data | works (sim pin auto-unlock via agenix + ModemManager) |
| keyboard (maliit on-screen) | works - absolute-exec desktop file, see `hosts/minimal` |
| suspend / screen-off | **disabled at config level** - the phone stays up while charging |
| first-start wizard | auto-killed ~12 s after session start |
| sensors (accel/light/prox) | stack packaged (libssc + hexagonrpcd + SSC iio-sensor-proxy) - testing in progress |
| haptics / thermal zones / hall | works |
| audio, camera, gps, nfc, fingerprint | broken upstream (nura wiki tracks enablement) |
| USB gadget (rndis + serial) | flaky after suspend - physical replug re-runs type-C detection |

## what this config does differently

- **keyboard**: kwin `InputMethod` points at a desktop file with an
  *absolute* store exec path - the upstream bare-name exec fails silently
  at kwin session start (zero log trace, 2026-11-24)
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

full image builds for the sd card need an aarch64 builder (the on-device
kernel build takes 3-6 h and once corrupted the store - avoid).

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

- kernel: [milos-mainline/linux](https://github.com/milos-mainline/linux)
- device status wiki: [nura wiki - fairphone-fp6](https://wiki.nura.eco/wiki/Fairphone_(Gen._6)_(fairphone-fp6))
- sensor stack: port of [nura/pmaports MR 7405](https://gitlab.nura.eco/nura/pmaports/-/merge_requests/7405)
  - libssc by Dylan Van Assche, hexagonrpcd from linux-msm, hexagonfs
    firmware from [FairBlobs/FP6-firmware](https://github.com/FairBlobs/FP6-firmware)
- alpine packaging reference: community/hexagonrpcd, community/libssc,
  community/iio-sensor-proxy
