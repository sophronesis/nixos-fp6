# NixOS module for Qualcomm modem support on Fairphone 5.
#
# This module enables the userspace services required for the QDM5577 modem:
# - ModemManager: High-level modem management.
# - msm-modem-uim-selection: SIM card slot selection.
# - pd-mapper: Protection Domain Mapper (routes messages between subsystems).
# - rmtfs: Remote Filesystem Service (provides calibration partition access).
# - tqftpserv: TFTP server over QRTR (provides firmware to modem).
#
# Note: qrtr-ns is not needed as the kernel provides QRTR namespace functionality.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.nixos-fairphone-fp6.modem;
in {
  options.nixos-fairphone-fp6.modem = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Enable Qualcomm modem support for Fairphone 5.

        This sets up the necessary userspace services to manage the QDM5577 modem.
      '';
    };

    verbose = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Enable verbose logging for modem services.

        When enabled, adds the -v flag to pd-mapper, rmtfs, and tqftpserv services,
        which causes them to output detailed debug information. This is useful for
        troubleshooting modem issues but produces more log output.
      '';
    };

    pinFile = lib.mkOption {
      type = lib.types.nullOr lib.types.path;
      default = null;
      description = ''
        Path to a file containing the SIM PIN1 (e.g. an agenix secret at
        /run/agenix/sim-pin). When set, the PIN is verified automatically
        after UIM provisioning - but only while at least 2 retries remain,
        so a wrong PIN can never PUK-lock the card.
      '';
    };

    quickSuspendResume = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Enable ModemManager's --test-quick-suspend-resume for better power management.

        When enabled, ModemManager will use quick suspend/resume functionality,
        which improves power management on Qualcomm devices. This is recommended
        by PostmarketOS for Qualcomm modems. Some users might want to disable this
        if it causes stability issues.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    # Ensure the modem packages are available.
    environment.systemPackages = with pkgs; [
      libqmi # Required for UIM selection script.
      pd-mapper
      qrtr
      rmtfs
      tqftpserv
    ];

    # Enable ModemManager for high-level modem management.
    networking.modemmanager.enable = true;

    # Override ModemManager service to optionally add --test-quick-suspend-resume flag for better
    # power management. This is recommended for Qualcomm devices by PostmarketOS.
    # Also anchor it to boot: without NetworkManager nothing dbus-activates MM,
    # so the whole uim-selection chain never runs (observed 2026-07-18).
    systemd.services.ModemManager = {
      wantedBy = ["multi-user.target"];
      serviceConfig.ExecStart = lib.mkForce [
        "" # Clear the default ExecStart.
        # the configured package, not pkgs.modemmanager: modules/gnss.nix swaps in
        # the FP6-patched ModemManager (gnss8 GPS) via networking.modemmanager.package
        "${config.networking.modemmanager.package}/sbin/ModemManager${lib.optionalString cfg.quickSuspendResume " --test-quick-suspend-resume"}"
      ];
    };

    systemd.services = {
      # Start the modem remoteproc AFTER the userspace helpers are up.
      # The rproc does not auto-boot on this kernel, and booting it without
      # rmtfs (EFS access) crashes it ~30s in - then the recovery worker
      # wedges in D-state (ipa_cmd_pipeline_clear_wait) until hard reset.
      modem-rproc-start = {
        description = "Boot the Qualcomm modem remoteproc";
        after = ["rmtfs.service" "pd-mapper.service" "tqftpserv.service"];
        requires = ["rmtfs.service" "pd-mapper.service" "tqftpserv.service"];
        wantedBy = ["multi-user.target"];
        script = ''
          for d in /sys/class/remoteproc/remoteproc*; do
            if [ "$(cat "$d/name" 2>/dev/null)" = "modem" ]; then
              state=$(cat "$d/state" 2>/dev/null)
              [ "$state" = "running" ] && exit 0
              if [ "$state" = "offline" ]; then
                echo "starting modem rproc at $d"
                # a wedged rproc blocks this write in D-state forever -
                # background it and let the poll below + TimeoutStartSec bound us
                sh -c "echo start > '$d/state'" &
                for i in $(seq 1 20); do
                  [ "$(cat "$d/state")" = "running" ] && exit 0
                  sleep 1
                done
                echo "modem did not reach running in 20s (state: $(cat "$d/state"))"
                exit 1
              fi
              echo "modem rproc in state '$state' - not touching"
              exit 1
            fi
          done
          echo "no modem remoteproc found"
          exit 1
        '';
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          TimeoutStartSec = "40s";
        };
      };

      # TFTP server over QRTR. Provides firmware files to the modem at runtime via the QRTR protocol.
      tqftpserv = {
        description = "TFTP server over QRTR";
        wantedBy = ["multi-user.target"];

        serviceConfig = {
          ExecStart = "${pkgs.tqftpserv}/bin/tqftpserv${lib.optionalString cfg.verbose " -v"}";
          Restart = "always";
          RestartSec = "1";
        };
      };

      # Protection Domain Mapper. Routes messages between modem and DSP subsystems.
      pd-mapper = {
        description = "Qualcomm Protection Domain Mapper";
        wantedBy = ["multi-user.target"];

        serviceConfig = {
          ExecStart = "${pkgs.pd-mapper}/bin/pd-mapper${lib.optionalString cfg.verbose " -v"}";
          Restart = "always";
          RestartSec = "1";
        };
      };

      # Remote Filesystem Service. Provides access to the modem's calibration partitions.
      # Uses -P flag to access raw EFS partitions (modemst1, modemst2, fsg, fsc) from
      # /dev/disk/by-partlabel/ instead of files.
      rmtfs = {
        description = "Qualcomm Remote Filesystem Service";
        wantedBy = ["multi-user.target"];

        serviceConfig = {
          ExecStart = "${pkgs.rmtfs}/bin/rmtfs -r -P -s${lib.optionalString cfg.verbose " -v"}";
          Restart = "always";
          RestartSec = "1";
          TimeoutStopSec = "10";
        };
      };

      # SIM card slot selection. This service runs before ModemManager and configures which SIM slot
      # to use. It automatically selects the first present SIM card.
      # Waits for modem services to be ready before running.
      msm-modem-uim-selection = {
        description = "Qualcomm modem SIM card slot selection";
        before = ["ModemManager.service"];
        after = ["modem-rproc-start.service" "rmtfs.service" "pd-mapper.service" "tqftpserv.service"];
        requires = ["modem-rproc-start.service" "rmtfs.service" "pd-mapper.service" "tqftpserv.service"];
        wantedBy = ["ModemManager.service"];
        path = with pkgs; [libqmi gawk gnugrep coreutils];

        script = ''
          # Wait for modem to be ready by checking QRTR node availability.
          # Uses exponential backoff: starts at 1s, doubles each attempt until 60s max.
          attempt=1
          sleep_time=1
          max_sleep=60

          while true; do
            if qmicli --silent -pd qrtr://0 --uim-get-card-status &>/dev/null; then
              echo "Modem ready after $attempt attempt(s)"
              break
            fi

            echo "Waiting for modem to be ready (attempt $attempt, sleeping ''${sleep_time}s)..."
            sleep "$sleep_time"

            # Exponential backoff: double sleep time until we reach max_sleep.
            if [ "$sleep_time" -lt "$max_sleep" ]; then
              sleep_time=$((sleep_time * 2))
              if [ "$sleep_time" -gt "$max_sleep" ]; then
                sleep_time="$max_sleep"
              fi
            fi

            attempt=$((attempt + 1))
          done

          QMICLI_MODEM="qmicli --silent -pd qrtr://0"
          QMI_CARDS=$($QMICLI_MODEM --uim-get-card-status)
          if ! printf "%s" "$QMI_CARDS" | grep -Fq "Primary GW:   session doesn't exist"
          then
              $QMICLI_MODEM --uim-change-provisioning-session='activate=no,session-type=primary-gw-provisioning' > /dev/null
          fi
          FIRST_PRESENT_SLOT=$(printf "%s" "$QMI_CARDS" | grep "Card state: 'present'" -m1 -B1 | head -n1 | cut -c7-7)
          FIRST_PRESENT_AID=$(printf "%s" "$QMI_CARDS" | grep "usim (2)" -m1 -A3 | tail -n1 | awk '{print $1}')
          $QMICLI_MODEM --uim-change-provisioning-session="slot=$FIRST_PRESENT_SLOT,activate=yes,session-type=primary-gw-provisioning,aid=$FIRST_PRESENT_AID" > /dev/null
        '';
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          Restart = "on-failure";
          RestartSec = "5";
          # bound the qmicli wait loop - an unreachable modem must fail the
          # unit instead of hanging nixos-rebuild switch activation forever
          TimeoutStartSec = "90s";
        };
      };
    };

    # Automatic SIM PIN1 unlock from a secret file (agenix). Runs after
    # UIM provisioning and before ModemManager so MM meets an unlocked SIM.
    # (separate path-syntax definition: merging `// optionalAttrs` into the
    # literal above breaks the parser's attrpath merging with
    # systemd.services.ModemManager - "attribute already defined")
    systemd.services.sim-pin-unlock = lib.mkIf (cfg.pinFile != null) {
        description = "Unlock SIM PIN1 from secret";
        before = ["ModemManager.service"];
        after = ["msm-modem-uim-selection.service"];
        # wants, NOT requires: uim-selection's first attempt often races the
        # modem rproc and fails (its Restart then succeeds ~10s later), and a
        # hard requires cancels this oneshot for the whole boot (seen
        # 2026-08-18: "Dependency failed"). our own qmicli loop below waits
        # for the card anyway.
        wants = ["msm-modem-uim-selection.service"];
        wantedBy = ["ModemManager.service"];
        path = with pkgs; [libqmi gnugrep coreutils];
        script = ''
          QMI="qmicli --silent -pd qrtr://0"
          for i in $(seq 1 30); do
            STATUS=$($QMI --uim-get-card-status 2>/dev/null) || { sleep 2; continue; }
            if printf '%s' "$STATUS" | grep -q "enabled-verified"; then
              echo "SIM already unlocked"; exit 0
            fi
            if printf '%s' "$STATUS" | grep -q "pin1-or-upin-pin-required"; then
              # tail, not head: the line is "PIN1 retries: '3'" and head -1
              # grabs the 1 out of "PIN1" - the guard then refuses forever
              # (bit us 2026-08-18: reported "only 1 retries" on a 3/3 SIM)
              RETRIES=$(printf '%s' "$STATUS" | grep "PIN1 retries" | grep -oE "[0-9]+" | tail -1)
              if [ "''${RETRIES:-0}" -ge 2 ]; then
                if $QMI --uim-verify-pin=PIN1,"$(cat ${cfg.pinFile})"; then
                  # push the PIN through ModemManager as well: a qmicli-level
                  # verify leaves MM "locked" and --enable refuses ("device
                  # locked") despite a verified SIM (seen 2026-11-22)
                  ${pkgs.modemmanager}/bin/mmcli -i any --pin "$(cat ${cfg.pinFile})" >/dev/null 2>&1 || true
                  echo "SIM PIN verified"; exit 0
                fi
                echo "PIN verify FAILED - not retrying (protecting remaining retries)"
                exit 1
              fi
              echo "refusing to try: only ''${RETRIES:-0} PIN retries left, fix manually"
              exit 1
            fi
            sleep 2
          done
          echo "SIM never reached a decodable PIN state"
          exit 1
        '';
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "120s";
      };
    };
  };
}
