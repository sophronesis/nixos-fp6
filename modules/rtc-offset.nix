# RTC offset: keep the wall clock across reboots without network (2026-12-04).
#
# the PMIC rtc (rtc-pm8xxx, PMK8550 rtc@6100) counts seconds since it was
# last reset and linux cannot set it: the dts node has no allow-set-time, no
# nvmem `offset` cell and no qcom,uefi-rtc-info. so at boot the kernel sets
# 1970-01-02, systemd lifts that to the last saved time
# (/var/lib/systemd/timesync/clock), and only NTP gives the real time. while
# offline the phone stays at the moment of its last shutdown.
#
# android solves this with a saved offset (time_daemon). this is the same
# idea in userspace, entirely on the SD card - no PMIC or android writes:
#   save    - while the clock is NTP-synced, store `<offset> <rtc>` where
#             offset = wall clock - rtc (every 30 min and at shutdown)
#   restore - early at boot: clock = rtc + offset, unless the rtc now reads
#             less than when the offset was saved (it was reset in between,
#             e.g. a hard reset: then the offset means nothing and systemd's
#             saved-time floor stays until NTP)
# the rtc keeps counting through power-off, suspend and android boots, so
# the offset stays valid until the next rtc reset.
#
# stopgap until the best long-term fix is settled (TODO.md): a kernel nvmem
# offset in a free PMIC SDAM cell would give the right time from the first
# log line, but needs an SDAM byte android/firmware provably don't use.
{pkgs, ...}: let
  rtc = "/sys/class/rtc/rtc0/since_epoch";
  state = "/var/lib/rtc-offset/offset";
  synced = "/run/systemd/timesync/synchronized";

  restore = pkgs.writeShellScript "rtc-offset-restore" ''
    set -eu
    [ -r ${rtc} ] || { echo "no rtc0"; exit 0; }
    [ -r ${state} ] || { echo "no saved offset yet (needs one NTP sync)"; exit 0; }
    read -r off saved < ${state}
    now_rtc=$(cat ${rtc})
    if [ "$now_rtc" -lt "$saved" ]; then
      echo "rtc reads $now_rtc < $saved at save time: it was reset, offset unusable"
      exit 0
    fi
    t=$((now_rtc + off))
    now=$(date +%s)
    if [ "$t" -le "$now" ]; then
      echo "rtc+offset ($(date -d @$t -Is)) is not ahead of the clock ($(date -d @$now -Is)), leaving it"
      exit 0
    fi
    date -s "@$t" > /dev/null
    echo "clock set from rtc+offset: $(date -Is) (was $(date -d @$now -Is))"
  '';

  save = pkgs.writeShellScript "rtc-offset-save" ''
    set -eu
    [ -r ${rtc} ] || exit 0
    # only a clock NTP vouched for this boot may define the offset
    [ -e ${synced} ] || { echo "not NTP-synced this boot, keeping the saved offset"; exit 0; }
    now_rtc=$(cat ${rtc})
    now=$(date +%s)
    mkdir -p "$(dirname ${state})"
    echo "$((now - now_rtc)) $now_rtc" > ${state}.tmp
    mv ${state}.tmp ${state}
  '';
in {
  systemd.services.rtc-offset-restore = {
    description = "Set the clock from the RTC plus the saved offset";
    wantedBy = ["sysinit.target"];
    after = ["local-fs.target"];
    before = ["sysinit.target" "time-set.target" "systemd-timesyncd.service"];
    unitConfig.DefaultDependencies = false;
    path = [pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = restore;
    };
  };

  # periodic save (the offset barely moves; this just keeps rtc drift small)
  systemd.services.rtc-offset-save = {
    description = "Save the RTC offset while the clock is NTP-synced";
    path = [pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = save;
    };
  };
  systemd.timers.rtc-offset-save = {
    wantedBy = ["timers.target"];
    timerConfig = {
      OnBootSec = "5min";
      OnUnitActiveSec = "30min";
    };
  };

  # save once more on the way down (ExecStop runs while /var is still mounted)
  systemd.services.rtc-offset-save-shutdown = {
    description = "Save the RTC offset at shutdown";
    wantedBy = ["multi-user.target"];
    after = ["local-fs.target" "time-sync.target"];
    path = [pkgs.coreutils];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.coreutils}/bin/true";
      ExecStop = save;
    };
  };
}
