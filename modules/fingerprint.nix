{
  config,
  lib,
  pkgs,
  ...
}:
# Fairphone 6 fingerprint (FocalTech FT9391, matched inside the QTEE `focal64`
# trustlet) via catcrafts' fingerprintd - READ-ONLY on android's enrolled
# fingers (decided 2026-11-30, see ~/projects/fp6/TODO.md "fingerprint plan").
#
# why read-only: the templates are QTEE SFS containers on android's persist
# partition, sealed to an anti-rollback counter in the UFS RPMB. both are
# shared with android. a second linux-side store would not isolate anything:
# the trustlet asks for the same paths on both OSes, and a container older than
# the counter is treated as tampered and UNLINKED (catcrafts measured it,
# fingerprintd packaging/fplearn.sh). android re-saves its template after
# matches, so two stores would keep destroying each other. so linux only
# reads: fingers are enrolled and deleted on android.
#
# what keeps android's store safe, in layers:
#   1. the daemon never gets --sfs-writable / --rpmb-write. without them every
#      gpfile write/unlink/rename answers EROFS and every RPMB write is
#      refused (RPMB key programming is refused always).
#   2. our 0001 patch: a read-only daemon refuses fprintd Delete* calls
#      before it touches the finger map or the trustlet.
#   3. it sees the templates only through a read-only bind mount, and the
#      unit has the source in ReadOnlyPaths. since 2026-12-04 the source is
#      not android's persist partition but a copy of its data/ on the SD card
#      (/var/lib/fp6-persist/data, taken with the sensor registry - see
#      hosts/minimal). prints enrolled on android after that date are not
#      seen; re-copy persist/data if that is ever wanted.
#
# kernel side: CONFIG_QCOMTEE=m (packages/kernel). the TZ memory mode stays
# GENERIC (its Kconfig select of SHMBRIDGE loses to the base config's explicit
# choice), same as catcrafts' shipping config.
let
  user = "sph";
  uid = config.users.users.${user}.uid;
  state = "/var/lib/fingerprintd";
  # the SD-card copy of android's persist, read-only, where the SFS root's
  # symlinks point
  persistCopy = "/var/lib/fp6-persist";
  persistRo = "${state}/persist";
  fw = "${state}/fw/focal64.mbn";

  daemonArgs = [
    "--ta=${fw}"
    "--config=${pkgs.fingerprintd}/share/fingerprintd/fingerprintd.json"
    "--sfs-root=${state}/sfs"
    "--state-dir=${state}"
    # android's primary user (group 0) is where the enrolled fingers are
    "--gid-for-uid=${toString uid}:0"
  ];

  # trustlet: Fairphone re-signs focal64 every release, so it comes from the
  # phone's own modem partition (active slot) instead of a pinned blob - same
  # as catcrafts' 20-focal64.manifest (mbn modem_a,modem_b image focal64).
  extract = pkgs.writeShellApplication {
    name = "fp6-focal64-extract";
    runtimeInputs = [pkgs.util-linux pkgs.coreutils pkgs.gnused pkgs.pil-squasher];
    text = ''
      slot=$(sed -n 's/.*androidboot\.slot_suffix=\(_[ab]\).*/\1/p' /proc/cmdline)
      dev=/dev/disk/by-partlabel/modem''${slot:-_a}
      out=${state}/fw
      mkdir -p "$out"
      mnt=$(mktemp -d /run/fp6-focal64.XXXXXX)
      cleanup() { umount "$mnt" 2>/dev/null || true; rmdir "$mnt"; }
      trap cleanup EXIT
      # vfat, read-only: nothing is written to the modem partition
      mount -t vfat -o ro,nosuid,nodev,noexec "$dev" "$mnt"
      pil-squasher "$out/focal64.mbn.new" "$mnt/image/focal64.mdt"
      # a failed re-derive never removes a working trustlet
      mv -f "$out/focal64.mbn.new" "$out/focal64.mbn"
      echo "focal64.mbn from $dev: $(stat -c %s "$out/focal64.mbn") bytes"
    '';
  };

  # hands-on probe for bring-up and for re-reading android's fids after a
  # re-enrol there. the daemon holds the only QTEE session and one sensor
  # reset buys one trustlet init, so it is stopped for the probe and started
  # again after. refuses the write flags outright.
  probe = pkgs.writeShellApplication {
    name = "fp6-fingerprint-probe";
    runtimeInputs = [pkgs.systemd];
    text = ''
      for a in "$@"; do
        case "$a" in
          --sfs-writable|--rpmb-write|--enrol|--cal-save|--probe-remove=*|--probe-learn)
            echo "refusing $a: linux is read-only on android's fingerprint store" >&2
            exit 1 ;;
        esac
      done
      [ $# -gt 0 ] || set -- --probe-tee --gid=0
      systemctl stop fingerprintd.service || true
      trap 'systemctl start fingerprintd.service || true' EXIT
      ${pkgs.fingerprintd}/bin/fingerprintd ${lib.escapeShellArgs daemonArgs} --verbose "$@"
    '';
  };

  # fprintd's command line clients (fprintd-list/-verify/...) only. the full
  # package must stay out of the dbus and systemd paths: its daemon would
  # fight fingerprintd for net.reactivated.Fprint.
  fprintdClients = pkgs.runCommand "fprintd-clients" {} ''
    mkdir -p $out/bin
    ln -s ${pkgs.fprintd}/bin/fprintd-* $out/bin/
  '';
in {
  # pinned to what the phone already has, so the gid mapping above is stable
  users.users.${user}.uid = 1000;

  boot.kernelModules = ["qcomtee"];

  environment.systemPackages = [pkgs.fingerprintd probe fprintdClients];

  # bus policy + activation file (SystemdService=fingerprintd.service)
  services.dbus.packages = [pkgs.fingerprintd];

  # start the daemon when /dev/tee0 shows up, and only then: on a kernel
  # without QCOMTEE nothing here runs (or fails) at all
  services.udev.extraRules = ''
    SUBSYSTEM=="tee", KERNEL=="tee0", TAG+="systemd", ENV{SYSTEMD_WANTS}+="fingerprintd.service"
  '';

  # a read-only view of the SD-card persist copy (root-owned, data/ 0700)
  fileSystems.${persistRo} = {
    device = persistCopy;
    options = ["bind" "ro" "nosuid" "nodev" "noexec"];
  };

  # the SFS root: QTEE asks for absolute android paths and the daemon maps
  # each prefix onto a fixed name below (fingerprintd.tmpfiles.conf):
  #   /mnt/vendor/persist/data/ -> persist-data   (the templates)
  #   /persist/data/            -> root3          (same directory)
  #   /data/vendor/tzstorage/   -> tzstorage
  #   /data/misc/qsee/          -> misc
  systemd.tmpfiles.rules = [
    "d ${state} 0700 root root -"
    "d ${state}/fw 0700 root root -"
    "d ${state}/sfs 0700 root root -"
    "d ${state}/sfs/tzstorage 0700 root root -"
    "d ${state}/sfs/misc 0700 root root -"
    "L+ ${state}/sfs/persist-data - - - - ${persistRo}/data"
    "L+ ${state}/sfs/root3 - - - - ${persistRo}/data"
  ];

  systemd.services.fp6-focal64-extract = {
    description = "FP6: assemble the focal64 fingerprint trustlet from the modem partition";
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = lib.getExe extract;
    };
  };

  systemd.services.fingerprintd = {
    description = "Fingerprint daemon (FocalTech FT9391 behind QTEE, read-only)";
    documentation = ["https://forgejo.catcrafts.net/Catcrafts/fingerprintd"];
    bindsTo = ["dev-tee0.device"];
    requires = ["dbus.service" "fp6-focal64-extract.service"];
    after = ["dev-tee0.device" "dbus.service" "fp6-focal64-extract.service" "systemd-tmpfiles-setup.service"];
    unitConfig.RequiresMountsFor = [persistRo];
    serviceConfig = {
      Type = "simple";
      # --edge-wake: wait on the sensor IRQ instead of polling for a finger.
      # never --sfs-writable / --rpmb-write (see the top of this file).
      ExecStart = "${lib.getExe pkgs.fingerprintd} --daemon --edge-wake ${lib.escapeShellArgs daemonArgs}";
      ReadOnlyPaths = [persistCopy];
      Restart = "on-failure";
      RestartSec = 5;
      KillMode = "mixed";
      TimeoutStopSec = 15;
    };
  };

  # Plasma's lock screen runs kde-fingerprint next to the password stack.
  # nixpkgs' plasma6 module only defines it when services.fprintd is on, which
  # must stay off here - so define it by hand, the same way. pam_fprintd is
  # just a D-Bus client of net.reactivated.Fprint, i.e. of fingerprintd.
  # timeout=60: the lock screen arms the sensor once (catcrafts'
  # fingerprint-auth.pam, default would be 30 s). second route that needs no
  # PAM at all: the daemon's standby unlock (logind Session.Unlock).
  security.pam.services.kde-fingerprint = {
    fprintAuth = true;
    p11Auth = false;
    rules.auth.fprintd.args = ["timeout=60"];
  };
}
