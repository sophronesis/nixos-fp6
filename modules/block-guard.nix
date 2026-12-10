{pkgs, ...}: let
  # brick guard (added 2026-08-18, after the qbootctl GPT incident):
  # set every UFS lun the running system has no business writing to
  # kernel-level read-only at boot. a stray dd/qbootctl/etc then gets EROFS
  # instead of eating the GPT slot bits like on 2026-07-18.
  #
  # lun classification is by partlabel content, not /dev/sdX letter, so it
  # survives enumeration order changes:
  #   - lun with modemst1/fsg   -> left rw   (rmtfs writes modem NV there)
  #   - lun with userdata       -> per-partition ro, except misc (BCB is the
  #                                only working reboot-to-bootloader channel)
  #   - every other UFS lun     -> whole-disk ro, INCLUDING its GPT - this is
  #                                the boot_a/boot_b slot-attribute protection
  # sd card (mmcblk*) and usb disks are never touched.
  #
  # this is a safety catch, not a vault: root can lift it deliberately with
  # `block-guard off` (update-boot.sh does exactly that around its dd).
  blockGuard = pkgs.writeShellScriptBin "block-guard" ''
    set -euo pipefail
    PATH=${pkgs.util-linux}/bin:${pkgs.coreutils}/bin:$PATH

    mode="''${1:-status}"

    ufs_disks() {
      for d in /sys/block/sd*; do
        [ -e "$d" ] || continue
        readlink -f "$d/device" | grep -q ufs && echo "/dev/''${d##*/}"
      done
    }

    set_disk() { # $1=disk $2=--setro|--setrw
      labels=$(lsblk -rno PARTLABEL "$1" 2>/dev/null || true)
      if echo "$labels" | grep -qx 'modemst1\|fsg'; then
        echo "block-guard: skip $1 (modem NV lun stays rw)"
      elif echo "$labels" | grep -qx 'userdata'; then
        lsblk -rno NAME,PARTLABEL "$1" | while read -r name label; do
          [ -n "$label" ] || continue
          [ "$label" = misc ] && continue
          # persist is guarded like the rest since 2026-12-04: the sensor
          # registry and the fingerprint templates nixos needs were copied
          # to /var/lib/fp6-persist and nothing mounts android's persist
          # any more (the rw allowlist from 2026-11-25 let our chown break
          # android's sensors)
          blockdev "$2" "/dev/$name"
        done
        echo "block-guard: $1 partitions $2 (misc kept rw for BCB)"
      else
        blockdev "$2" "$1"
        echo "block-guard: $1 whole-disk $2"
      fi
    }

    case "$mode" in
      on)  for d in $(ufs_disks); do set_disk "$d" --setro; done ;;
      off) for d in $(ufs_disks); do set_disk "$d" --setrw; done
           echo "block-guard: DISARMED - re-arm with 'block-guard on' when done" ;;
      status)
        for d in $(ufs_disks); do
          echo "$d ro=$(blockdev --getro "$d")"
          lsblk -rno NAME,PARTLABEL "$d" | while read -r name label; do
            [ -n "$label" ] || continue
            echo "  /dev/$name ro=$(blockdev --getro "/dev/$name") $label"
          done
        done ;;
      *) echo "usage: block-guard on|off|status"; exit 1 ;;
    esac
  '';
  # flash a boot.img to the booted slot's boot partition from the running
  # system (no fastboot): unlocks only boot_<slot> on its LUN, after setting
  # every other partition there read-only on its own, and re-arms on exit.
  # see the script header (2026-11-30).
  flashBoot = pkgs.writeShellApplication {
    name = "fp6-flash-boot";
    runtimeInputs = with pkgs; [util-linux coreutils findutils gnugrep gnused];
    text = builtins.readFile ../scripts/fp6-flash-boot.sh;
  };
in {
  environment.systemPackages = [blockGuard flashBoot];

  systemd.services.block-guard = {
    description = "Set unused UFS luns read-only (qbootctl brick guard)";
    wantedBy = ["multi-user.target"];
    after = ["local-fs.target"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${blockGuard}/bin/block-guard on";
    };
  };
}
