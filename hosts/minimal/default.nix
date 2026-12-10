{
  config,
  lib,
  pkgs,
  pkgs-unstable,
  ...
}: {
  imports = [
    ../../modules/hardware.nix
    # modem: re-enabled 2026-07-18 for testing. KNOWN ISSUE on v6.19 kernel:
    # rmtfs/ipa teardown wedges in D-state at shutdown -> hard reset needed.
    # revisit after v7.1.2-milos kernel lands.
    ../../modules/modem.nix
    ../../modules/bootmac.nix
    # brick guard: UFS luns read-only at boot (2026-08-18, post-qbootctl)
    ../../modules/block-guard.nix
    # wall clock across reboots without network: rtc + saved offset (2026-12-04)
    ../../modules/rtc-offset.nix
    # internal speakers: topology, amp profile, UCM (kernel batch A1)
    ../../modules/audio.nix
    # GPS: patched ModemManager for the gnss8 engine + geoclue (userspace only)
    ../../modules/gnss.nix
    # extra Unexpected-style keyboard with Ctrl/Alt/Meta + EN/UA/RU (userspace)
    ../../modules/ukb.nix
    # neovim + the tools the synced AstroNvim config expects
    ../../modules/nvim.nix
    # fingerprint: fingerprintd, read-only on android's enrolled fingers
    # (needs CONFIG_QCOMTEE - inert until /dev/tee0 exists)
    ../../modules/fingerprint.nix
    # cameras: libcamera-fp6 (sensor helpers, soft-ISP AF/AWB) into pipewire
    # + Snapshot (batch C3 userspace)
    ../../modules/camera.nix
    # VoLTE (imsd) + NFC reading (neard) - kernel side is batch K1
    ../../modules/volte.nix
    ../../modules/nfc.nix
  ];

  networking = {
    hostName = "fp6-nixos";
    nameservers = ["1.1.1.1" "8.8.8.8" "9.9.9.9"];
    # NetworkManager since 2026-08-18 late night: plasma mobile's wifi and
    # cellular UIs are NM frontends, and NM+MM also brings the gsm bearer up
    # at boot by itself (retires the planned mmcli-enable oneshot).
    # wpa_supplicant+dhcpcd served from april to this evening - RIP.
    networkmanager = {
      enable = true;
      # ath11k powersave costs ~570ms latency (measured 2026-07-18)
      wifi.powersave = false;
      # NEVER let NM touch the usb gadget: 172.16.42.1 + the laptop cable is
      # the debugging lifeline and is configured by the usb-gadget service
      unmanaged = ["usb0" "rmnet*"];
      # home wifi ssids + key live in secrets/wifi.age (agenix, same
      # recipients as the sim pin); NM-ensure-profiles envsubst's the
      # $WLAN_* vars below from the decrypted env file
      ensureProfiles.environmentFiles = [config.age.secrets.wifi-env.path];
      ensureProfiles.profiles = {
        # 2.4GHz outranks 5G on purpose: from the phone's usual spot the 5G
        # AP is at -97dBm (measured 2026-07-18) and NM flap-loops on it
        # (seen 2026-08-18 night). 5G remains for manual use near the AP.
        wlan-5g = {
          connection = {
            id = "$WLAN_SSID_5G";
            type = "wifi";
            autoconnect = true;
            autoconnect-priority = 5;
          };
          wifi.ssid = "$WLAN_SSID_5G";
          wifi-security = {
            key-mgmt = "wpa-psk";
            psk = "$WLAN_PSK";
          };
        };
        wlan-24 = {
          connection = {
            id = "$WLAN_SSID";
            type = "wifi";
            autoconnect = true;
            autoconnect-priority = 10;
          };
          wifi.ssid = "$WLAN_SSID";
          wifi-security = {
            key-mgmt = "wpa-psk";
            psk = "$WLAN_PSK";
          };
        };
        telekom = {
          connection = {
            id = "telekom";
            type = "gsm";
            autoconnect = true;
          };
          # congstar via telekom (working combo from 2026-07-18: MM bearer on
          # qmapmux0.0, PAP auth)
          gsm = {
            apn = "internet.v6.telekom";
            username = "telekom";
            password = "tm";
          };
        };
      };
    };

    # NM owns dhcp now; two clients on one interface ends badly
    dhcpcd.enable = false;
  };

  nix.settings = {
    experimental-features = ["nix-command" "flakes"];
    max-jobs = 4;
    cores = 8;
    # kernel ccache: share the persistent cache dir into the build sandbox
    extra-sandbox-paths = ["/var/cache/ccache"];
  };
  # the dir must exist at daemon start and be writable by the build users
  systemd.tmpfiles.rules = [
    "d /var/cache/ccache 0770 root nixbld - -"
  ];

  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
    # auth/connection detail in the journal - the sshd wedge (2026-11-22/24)
    # is still undiagnosed; VERBOSE at least leaves fingerprints
    settings.LogLevel = "VERBOSE";
  };

  # cap the persistent journal or it eats the SD card. storage=persistent
  # already comes from the fp6 module; journals surviving reboots is what
  # made the 2026-11-24 hang hunts actually debuggable
  services.journald.extraConfig = ''
    SystemMaxUse=400M
  '';

  # SIM PIN as an age secret (encrypted to the phone's ssh host key +
  # sph's key; see secrets/secrets.nix) - decrypted to /run/agenix at
  # activation, consumed by the sim-pin-unlock service
  age.secrets.sim-pin.file = ../../secrets/sim-pin.age;
  nixos-fairphone-fp6.modem.pinFile = config.age.secrets.sim-pin.path;
  # home wifi ssids + psk as an env file for networkmanager.ensureProfiles
  age.secrets.wifi-env.file = ../../secrets/wifi.age;
  # sph's login/lock-screen password hash (users.users.sph.hashedPasswordFile)
  age.secrets.sph-password.file = ../../secrets/sph-password.age;

  # comma: run anything via `, foo` with the prebuilt nix-index db
  programs.nix-index-database.comma.enable = true;

  services.tailscale.enable = true;
  services.logind.settings.Login.KillUserProcesses = true;
  systemd.settings.Manager.DefaultTimeoutStopSec = "15s";

  # while charging: never blank or lock the screen (2026-11-25 user request).
  # plasma 6 powerdevil profiles live in powerdevilrc (the old
  # powermanagementprofilesrc is migrated away). AC = plugged in. on battery
  # (2026-12-02): suspend (s2idle, see below) after 5 min idle, the rest at
  # the plasma defaults.
  environment.etc."xdg/powerdevilrc".text = ''
    [AC][Display]
    DimDisplay=false
    DisplayOffTimeoutSecs=0
    [AC][SuspendAndShutdown]
    AutoSuspendAction=0
    LockScreen=false
    [Battery][SuspendAndShutdown]
    AutoSuspendAction=1
    AutoSuspendIdleTimeoutSec=300
  '';

  # modem/ipa wedges leave D-state kworkers that hang shutdown forever
  # (dwc3/ep1in console spam, needs 15s power-button hold). arm the SoC
  # watchdog during shutdown so a hung reboot self-resets in 2min instead.
  systemd.settings.Manager.RebootWatchdogSec = "2min";

  # on-device builds: 8GB RAM + full-throttle compiles OOM-killed
  # plasmashell mid-toplevel-build (2026-11-26), and again on 2026-11-30
  # (kernel + libcamera + pipewire in parallel took Telegram and the KDE
  # session down) - zram swap absorbs the spikes. first added in 6c4aba8
  # (gen-14), lost when PR #1 merged; re-applied here.
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };

  # wifi self-heal (2026-11-25): the ath11k firmware stalls silently - zero
  # journal trace, all paths dead, only a reboot recovered it (twice today).
  # this watchdog pings the CURRENT default gateway over wlan0 (dynamic -
  # the old hardcoded-192.168.2.1 killer is retired) and on 4 consecutive
  # failures bounces ONLY the wlan0 interface + re-applies the ath11k cure.
  # NetworkManager is never restarted (that was the network-death cycle).
  # 2026-11-30 fix: awk was not on the unit's path, so `gw` was always empty
  # and every check counted as a failure - it bounced wlan0 every ~68 s
  # since it was added (91 "awk: command not found" in 26 min of one boot),
  # and each bounce dropped the 5 GHz BSS (wpa_supplicant ignore-lists it
  # for 10 s) for 2.4 GHz. now: gawk on the path, the gateway of wlan0's own
  # default route (not whichever default wins - the modem has one too), and
  # no wlan0 default route = not connected = nothing to heal.
  systemd.services.fp6-wifi-selfheal = {
    description = "FP6 wifi self-heal: bounce wlan0 when the gateway goes silent";
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    wantedBy = [ "multi-user.target" ];
    path = [ pkgs.iproute2 pkgs.iputils pkgs.iw pkgs.gawk ];
    serviceConfig = {
      Type = "simple";
      User = "root";
      ExecStart = pkgs.writeShellScript "fp6-wifi-selfheal" ''
        fails=0
        while true; do
          gw=$(ip -4 route show default dev wlan0 2>/dev/null | awk '{print $3; exit}')
          if [ -z "$gw" ]; then
            fails=0
          elif ping -c1 -W3 -I wlan0 "$gw" >/dev/null 2>&1; then
            fails=0
          else
            fails=$((fails+1))
            if [ "$fails" -ge 4 ]; then
              echo "$(date -u) gateway silent x4 - bouncing wlan0"
              ip link set wlan0 down
              sleep 2
              ip link set wlan0 up
              sleep 6
              iw reg set DE 2>/dev/null || true
              iw dev wlan0 set power_save off 2>/dev/null || true
              ip link set wlan0 mtu 1400 2>/dev/null || true
              echo "$(date -u) bounce done"
              fails=0
            fi
          fi
          sleep 15
        done
      '';
    };
  };

  # === ADSP sensor core stack (accel/gyro/light/prox via libssc) ===
  # provenance + full blueprint: lab-log/2026-11-25-sensor-bringup-plan.md;
  # port of nura/pmaports MR 7405 ("device-fairphone-fp6: add sensors
  # support"). the sensors live on the ADSP sensor core, reached over
  # fastrpc - no I2C sensor drivers, no kernel changes.

  # unprivileged user the hexagonrpcd daemons run as (alpine:
  # community/hexagonrpcd 10-fastrpc.rules)
  users.users.fastrpc = {
    isSystemUser = true;
    group = "fastrpc";
  };
  users.groups.fastrpc = {};

  # fastrpc device nodes + the accelerometer mount matrix for libssc
  services.udev.extraRules = ''
    # hexagonrpcd: fastrpc device access (alpine community/hexagonrpcd)
    SUBSYSTEM=="misc", KERNEL=="fastrpc-*", OWNER="fastrpc", GROUP="fastrpc", MODE="600"
    # iio-sensor-proxy with libssc: accelerometer mount matrix (nura MR 7405)
    SUBSYSTEM=="misc", KERNEL=="fastrpc-*", ENV{ACCEL_MOUNT_MATRIX}+="-1, 0, 0; 0, -1, 0; 0, 0, -1"
    # iio-sensor-proxy 3.9's shipped rules tag the fastrpc device only
    # "ssc-light ssc-compass" - the ssc-accel + ssc-proximity driver tags
    # are missing upstream, so those drivers' discover() silently skips
    # the device (zero logs; found live 2026-11-25). without this the
    # accelerometer and proximity never enumerate.
    SUBSYSTEM=="misc", KERNEL=="fastrpc-adsp*", ENV{IIO_SENSOR_PROXY_TYPE}+="ssc-accel ssc-proximity"
  '';

  # --- hexagonfs serving tree (working-SSC-port layout) -----------------
  # the ADSP requests files by ABSOLUTE android path; hexagonrpcd resolves
  # each request as <-R root>/<requested path> (verified in hexagonrpc's
  # apps_std.c). android satisfies:
  #   /vendor/etc/sensors/*    from its vendor image
  #   /mnt/vendor/persist/...  from the persist partition - the PRE-PARSED
  #                            sensor registry (android's cached parse of
  #                            the config jsons + per-sensor calibration).
  #                            per the working Surface-Pro-11 SSC port this
  #                            registry REPLACES oemconfig.so, which does
  #                            not exist on any FP6 partition (verified
  #                            2026-11-25) and is a non-fatal request.
  # we synthesize the same view at /var/lib/hexagonfs-fp6:
  #   hexagonfs base (acdb/dsp/sensors/socinfo from the firmware package)
  #   + android vendor sensor files (sensors-vendor package)
  #   + persist/sensors bind-mounted in from /var/lib/fp6-persist/sensors -
  #     since 2026-12-04 an SD-card copy of android's registry +
  #     calibration (see the persist block below), no longer the partition
  # the SNS framework reads configs/registry ONLY during ADSP boot, so the
  # tree and mounts must be up before the daemons (timing per the SP11
  # recipe).
  systemd.services.hexagonfs-tree = {
    description = "Assemble the hexagonfs serving tree for the ADSP";
    wantedBy = ["multi-user.target"];
    before = ["hexagonrpcd-adsp-rootpd.service" "hexagonrpcd-adsp-sensorspd.service"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      # the copy is 230 MB / 1289 files and took ~40 s of SD-card writes on
      # every boot (2026-12-04 journal audit); it only has to run when one
      # of the two source store paths changes, so a stamp file records them
      ExecStart = let
        firmware = "${pkgs.firmware-fairphone-fp6}/share/qcom/milos/Fairphone/fp6";
        vendorSensors = "${pkgs.sensors-vendor}/share/fp6-vendor-sensors";
      in
        pkgs.writeShellScript "hexagonfs-tree" ''
          set -euo pipefail
          T=/var/lib/hexagonfs-fp6
          stamp="${firmware} ${vendorSensors}"
          if [ "$(cat $T/.stamp 2>/dev/null)" = "$stamp" ]; then
            echo "hexagonfs tree up to date"
            exit 0
          fi
          rm -f $T/.stamp
          mkdir -p $T/vendor/etc/sensors
          # hexagonfs base - FairBlobs FP6-firmware (acdb/dsp/sensors/socinfo)
          cp -r ${firmware}/. $T/
          # authentic android vendor sensor files (configs + sns_reg_config)
          cp -r ${vendorSensors}/. $T/vendor/etc/sensors/
          sync
          echo "$stamp" > $T/.stamp
        '';
    };
  };

  # persist: the ADSP reads its pre-parsed registry from
  # /mnt/vendor/persist/sensors and writes calibration updates back.
  # until 2026-12-04 that was android's persist partition mounted rw, and
  # a `chown -R fastrpc` on it (gen-10) left android's own registry files
  # owned by a uid android doesn't have - rotation broke on android. now
  # android's persist is back to 1000:1000, guarded read-only by
  # block-guard, and not mounted at all. nixos uses a one-time copy on the
  # SD card instead (copied 2026-12-04, content checked by sha256):
  #   /var/lib/fp6-persist/sensors  registry + factory calibration, fastrpc-owned
  #   /var/lib/fp6-persist/data     fingerprint templates (modules/fingerprint.nix)
  # the copy itself is data, not config: a fresh install starts with an
  # empty registry (the DSP re-parses the vendor configs into it) and
  # without factory calibration, unless the copy is restored from a backup
  # (fw16: backups/persist-20261204-prechown.img).
  systemd.tmpfiles.settings."10-fp6-persist" = let
    fastrpc = {
      user = "fastrpc";
      group = "fastrpc";
    };
  in {
    "/var/lib/fp6-persist".d = {
      mode = "0755";
      user = "root";
      group = "root";
    };
    # Z: the whole registry stays writable for the DSP, whatever copies in
    "/var/lib/fp6-persist/sensors" = {
      d = fastrpc // {mode = "0775";};
      Z = fastrpc;
    };
    "/var/lib/fp6-persist/sensors/registry".d = fastrpc // {mode = "0775";};
  };

  # expose it inside the serving tree at the DSP's path
  fileSystems."/var/lib/hexagonfs-fp6/mnt/vendor/persist/sensors" = {
    device = "/var/lib/fp6-persist/sensors";
    options = ["bind"];
  };

  # hexagonrpcd-adsp-rootpd: bootstraps the ADSP root process domain.
  # restart = always: the adsp remoteproc loads async after boot (early
  # starts fail until it's up), and per the SP11 recipe the daemon may
  # also crash on fstempfile write errors after the SNS init - sensors
  # survive that, the daemon just keeps reconnecting.
  systemd.services.hexagonrpcd-adsp-rootpd = {
    description = "Hexagonrpcd ADSP RootPD (fastrpc ADSP bootstrap)";
    wantedBy = ["multi-user.target"];
    after = ["hexagonfs-tree.service"];
    unitConfig.RequiresMountsFor = "/var/lib/hexagonfs-fp6";
    serviceConfig = {
      Type = "simple";
      User = "fastrpc";
      Group = "fastrpc";
      ExecStart = "${pkgs.hexagonrpcd}/bin/hexagonrpcd -f /dev/fastrpc-adsp -d adsp -R /var/lib/hexagonfs-fp6";
      Restart = "always";
      RestartSec = "5s";
    };
  };

  # hexagonrpcd-adsp-sensorspd: attaches the sensor process domain - this
  # is what exposes the sensors to libssc/iio-sensor-proxy. start limit
  # disabled (async adsp load burns the budget otherwise, 2026-11-25).
  systemd.services.hexagonrpcd-adsp-sensorspd = {
    description = "Hexagonrpcd ADSP SensorPD (sensor core userspace)";
    after = ["hexagonrpcd-adsp-rootpd.service" "hexagonfs-tree.service"];
    requires = ["hexagonrpcd-adsp-rootpd.service"];
    wantedBy = ["multi-user.target"];
    startLimitIntervalSec = 0;
    # the sensors PD re-parses its registry at attach and writes it back
    # (upstream hexagonrpc issues #19/#29), so the registry must be
    # mounted and fastrpc-owned first (the tmpfiles rules above; the old
    # preStart chown ran as User=fastrpc and never worked)
    unitConfig.RequiresMountsFor = ["/var/lib/hexagonfs-fp6" "/var/lib/hexagonfs-fp6/mnt/vendor/persist/sensors"];
    serviceConfig = {
      Type = "simple";
      User = "fastrpc";
      Group = "fastrpc";
      ExecStart = "${pkgs.hexagonrpcd}/bin/hexagonrpcd -f /dev/fastrpc-adsp -d adsp -s -R /var/lib/hexagonfs-fp6";
      Restart = "always";
      RestartSec = "5s";
    };
  };

  # QRTR nameserver: QMI service discovery. libssc finds the ADSP's SSC
  # sensor service through it - without it qrtr-lookup shows nothing and
  # every sensor client gets silence (found live 2026-11-25: starting
  # qrtr-ns made service 767 = SSC appear immediately).
  systemd.services.qrtr-ns = {
    description = "QRTR nameserver (QMI service discovery)";
    wantedBy = ["multi-user.target"];
    before = ["hexagonrpcd-adsp-rootpd.service" "iio-sensor-proxy.service"];
    serviceConfig = {
      Type = "simple";
      ExecStart = "${pkgs.qrtr}/bin/qrtr-ns";
      Restart = "always";
      RestartSec = "2s";
    };
  };

  # exposes the sensors as IIO (orientation + ambient light) for plasma.
  # package = the overlay's SSC-enabled iio-sensor-proxy 3.9
  hardware.sensor.iio.enable = true;

  # suspend (2026-12-02, kernel batch K1): s2idle only. tested with rtcwake
  # over tailscale, cable out, screen off: s2idle sleeps the full time and
  # the PMIC RTC alarm wakes it, wifi + tailscale come straight back. "deep"
  # (the kernel default) bounces back after ~50 ms, and suspending with the
  # display on hangs the GPU (GMU stops answering, adreno -16) - powerdevil
  # turns the screen off first, so that path is not taken. no swap partition,
  # so hibernate stays off. suspend was masked since 2026-11-24 because the
  # usb gadget did not come back - the resume hook below re-binds it, and
  # powerdevil never suspends on AC (builds run on the cable).
  systemd.sleep.settings.Sleep.MemorySleepMode = "s2idle";
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;
  powerManagement.resumeCommands = ''
    udc=/sys/kernel/config/usb_gadget/g1/UDC
    if [ ! -s "$udc" ]; then
      ${pkgs.systemd}/bin/systemctl restart usb-gadget.service
    elif ! ${pkgs.iproute2}/bin/ip -4 addr show usb0 2>/dev/null | ${pkgs.gnugrep}/bin/grep -q 172.16.42.1; then
      ${pkgs.iproute2}/bin/ip addr add 172.16.42.1/24 dev usb0 || true
      ${pkgs.iproute2}/bin/ip link set usb0 up || true
    fi
  '';

  # the plasma-mobile first-start wizard blocks the screen after every boot
  # and launches unconditionally: no upstream disable, no config skip flag
  # (wizardFinished is a Wizard-class property, not a config key - verified
  # via kreadconfig6 2026-11-24). declarative kill shortly after the
  # session starts; harmless if the wizard is already gone.
  systemd.services.fp6-wizard-kill = {
    description = "Kill the plasma-mobile first-start wizard";
    after = [ "graphical.target" ];
    wantedBy = [ "graphical.target" ];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "fp6-wizard-kill" ''
        sleep 12
        ${pkgs.procps}/bin/pkill -f plasma-mobile-initial-start || true
      '';
    };
  };

  # terminal: force 256 colors in interactive shells - ssh sessions and
  # the phone's terminal otherwise land on plain xterm TERM values and
  # ncurses apps render without colors
  programs.bash.interactiveShellInit = ''
    export TERM=xterm-256color
  '';
  programs.zsh.interactiveShellInit = ''
    export TERM=xterm-256color
  '';

  environment.systemPackages = with pkgs; [
    # camera: kamoso (KDE camera app) + gstreamer bayer elements - the
    # ov13b10 v4l2 node delivers packed 10-bit bayer (pgAA), gst bayer2rgb
    # debayers it live for preview/recording
    kdePackages.kamoso
    gst_all_1.gstreamer
    gst_all_1.gst-plugins-base
    gst_all_1.gst-plugins-good
    gst_all_1.gst-plugins-bad
    v4l-utils
    # live sensor panel: all five sensors + global/ground/local height
    # (runtime band-aid from 2026-11-25 promoted to the tree)
    (pkgs.writeShellScriptBin "sensor-live" (builtins.readFile ./sensor-live.sh))
    iw
    tailscale
    htop
    vim
    pciutils
    usbutils
    lshw
    wpa_supplicant
    net-tools
    busybox
    ethtool
    wget
    curl
    tmux
    git
    python3
    # wayland compositors for display testing
    weston
    cage
    foot
    alacritty
    fastfetch
    firefox
    chafa
    feh
    imv
    wvkbd
    btop
    # GL probes for the pkgs-unstable mesa driver (eglinfo / kmscube must
    # report FD810 before WLR_RENDERER=pixman gets dropped)
    mesa-demos
    kmscube
    # plasma mobile (BRINGUP_PLAN track C): pin-version everything
    kdePackages.plasma-mobile
    # mobileshell hard-imports org.kde.plasma.networkmanagement (folio dies
    # to a black screen without it, found 2026-08-18) - the qml module works
    # even without the NetworkManager daemon
    kdePackages.plasma-nm
    maliit-keyboard
    # apps (2026-11-30). both in cache.nixos.org for aarch64 at this pin.
    telegram-desktop
    # Spotify: the official client is x86_64-only. spot is a native
    # GTK4/libadwaita client (adaptive, phone-sized) on librespot - needs a
    # Premium account, signs in through the browser (OAuth).
    spot
  ];

  # WiFi fixes for ath11k WCN6750
  systemd.services.wifi-fix = {
    description = "WiFi regulatory domain and power save fix";
    before = ["NetworkManager.service"];
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = with pkgs; [iw iproute2 ethtool];
    script = ''
      iw reg set DE 2>/dev/null || true
      sleep 1
      ip link set wlan0 mtu 1400 2>/dev/null || true
      iw dev wlan0 set power_save off 2>/dev/null || true
      ethtool -K wlan0 tx off rx off gro off gso off tso off 2>/dev/null || true
    '';
  };

  # USB composite gadget (serial + RNDIS ethernet) for SSH access
  systemd.services.usb-gadget = {
    description = "USB Composite Gadget (Serial + Ethernet)";
    after = ["systemd-modules-load.service"];
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    path = with pkgs; [kmod iproute2];
    script = ''
      # Skip if already configured
      [ -f /sys/kernel/config/usb_gadget/g1/UDC ] && [ -s /sys/kernel/config/usb_gadget/g1/UDC ] && exit 0

      modprobe libcomposite 2>/dev/null || true
      sleep 1
      UDC=$(ls /sys/class/udc/ 2>/dev/null | head -1)
      [ -z "$UDC" ] && exit 0

      mkdir -p /sys/kernel/config/usb_gadget/g1
      cd /sys/kernel/config/usb_gadget/g1
      echo 0x1d6b > idVendor
      echo 0x0104 > idProduct
      mkdir -p strings/0x409
      echo "nixos-fp6" > strings/0x409/product
      # stable per install, but not the phone's real serial number. never
      # fail here: this gadget is the debugging lifeline
      sn=$(head -c 8 /etc/machine-id 2>/dev/null || true)
      echo "''${sn:-fp6nixos}" > strings/0x409/serialnumber
      mkdir -p configs/c.1/strings/0x409
      echo "Serial+Ethernet" > configs/c.1/strings/0x409/configuration
      echo 250 > configs/c.1/MaxPower

      mkdir -p functions/acm.usb0
      ln -sf functions/acm.usb0 configs/c.1/ 2>/dev/null
      mkdir -p functions/rndis.usb0
      ln -sf functions/rndis.usb0 configs/c.1/ 2>/dev/null

      echo "$UDC" > UDC 2>/dev/null
      sleep 2

      if ip link show usb0 >/dev/null 2>&1; then
        ip addr add 172.16.42.1/24 dev usb0
        ip link set usb0 up
        # metric 5000 - wifi (3003) wins when available
        ip route add default via 172.16.42.2 metric 5000
      fi
    '';
  };

  # (the wpa_supplicant.service BindPaths/rfkill override died with the NM
  # migration 2026-08-18 - NM runs wpa_supplicant internally, no unit)

  # NOTE: qbootctl is BANNED on this device (2026-07-18: its slot writes made
  # BOTH slots unbootable - bounced to fastboot, black screens, and fastboot
  # set_active / erase misc could not repair it). Slot ops = fastboot only.

  # WiFi watchdog - kick NetworkManager when wifi stops forwarding packets
  systemd.services.wifi-watchdog = {
    description = "WiFi watchdog (workaround for ath11k WCN6750 intermittent failures)";
    # DISABLED 2026-11-22: pings the hardcoded august-era gateway 192.168.2.1
    # via -I wlan0 - unfixable failures on the current 192.168.68.x wifi ->
    # "restart NetworkManager" fires ~3 min after every boot -> ALL interface
    # configs drop (incl. usb0 172.16.42.1) -> total network loss + sshd
    # unreachable. re-enable ONLY with a retargeted, interface-agnostic ping.
    # wantedBy = ["multi-user.target"];
    after = ["NetworkManager.service"];
    path = with pkgs; [iputils systemd iproute2];
    serviceConfig = {
      Restart = "always";
      RestartSec = "10";
    };
    script = ''
      sleep 60  # let boot finish
      FAILS=0
      RESTARTS=0
      while true; do
        # powersave sneaks back on after (re)association and costs ~570ms avg
        # latency (measured 2026-07-18); keep forcing it off
        iw dev wlan0 set power_save off 2>/dev/null || true
        if ping -c 1 -W 3 -I wlan0 192.168.2.1 >/dev/null 2>&1; then
          FAILS=0
          RESTARTS=0
        else
          FAILS=$((FAILS + 1))
          echo "wifi ping failed ($FAILS/3)"
          if [ "$FAILS" -ge 3 ]; then
            RESTARTS=$((RESTARTS + 1))
            if [ "$RESTARTS" -ge 2 ]; then
              # 2026-07-18: the ath11k stall survives wpa restarts - only an
              # interface bounce clears it (10min outage fixed in seconds)
              echo "escalating: interface bounce + wpa restart ($RESTARTS)"
              ip link set wlan0 down
              sleep 2
              ip link set wlan0 up
            else
              echo "restarting NetworkManager ($RESTARTS)"
            fi
            systemctl restart NetworkManager
            sleep 10
            FAILS=0
          fi
        fi
        sleep 30
      done
    '';
  };

  # Auto-login serial getty on USB gadget serial port
  systemd.services."serial-getty-usb" = {
    description = "Serial Getty on USB Gadget";
    after = ["usb-gadget.service" "dev-ttyGS0.device"];
    bindsTo = ["dev-ttyGS0.device"];
    wantedBy = ["multi-user.target"];
    serviceConfig = {
      ExecStart = "-${pkgs.util-linux}/bin/agetty --autologin root 115200 ttyGS0 linux";
      Type = "idle";
      Restart = "always";
      RestartSec = "0";
      TTYPath = "/dev/ttyGS0";
      TTYReset = "yes";
      TTYVHangup = "yes";
    };
  };

  users = {
    mutableUsers = true;
    users = {
      root.openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIF9kIDv3xlBRkk8nD0i+1y/z6nYbmD/jw9LgKPCvYj1 sph@sphFW16Nixos"
      ];
      sph = {
        isNormalUser = true;
        # yescrypt hash in secrets/sph-password.age. mutableUsers = true, so
        # it only applies when the user is first created; passwd works after
        hashedPasswordFile = config.age.secrets.sph-password.path;
        extraGroups = ["wheel" "networkmanager" "video" "audio" "input"];
        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIF9kIDv3xlBRkk8nD0i+1y/z6nYbmD/jw9LgKPCvYj1 sph@sphFW16Nixos"
        ];
      };
    };
  };

  # graphics: the a810 (gen80300) needs mesa >= 26.2 - the main pin's mesa
  # predates it (fd_pipe "unsupported GPU id"). take JUST the driver from
  # pkgs-unstable: glvnd routes GL through /run/opengl-driver, so apps stay
  # on the pinned libs and only the driver underneath changes (2026/08/18).
  # verify with `eglinfo -B` / kmscube: renderer must say FD810/Adreno, THEN
  # WLR_RENDERER=pixman can go (see environment.variables below).
  hardware.graphics = {
    enable = true;
    package = pkgs-unstable.mesa;
  };
  security.rtkit.enable = true;

  # bluetooth (WCN6755; fw qca/msbtfw12.mbn ships via firmware-fairphone-fp6)
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };

  # GPU rendering since the nixpkgs bump (mesa 26 freedreno on gen80300).
  # GALLIUM_DRIVER only steers the *software* fallback path: llvmpipe's
  # LLVM JIT SIGILLs on this SoC (mesa #13314), so softpipe like pmOS does.
  environment.variables = {
    GALLIUM_DRIVER = "softpipe";
    WLR_NO_HARDWARE_CURSORS = "1";
    # a810 UBWC produces rainbow artifacts on text (mesa 26.2, confirmed by
    # on-device A/B 2026-08-18: noubwc = clean, default = garbage). candidate
    # upstream mesa bug - re-test on each mesa bump and drop when fixed.
    FD_MESA_DEBUG = "noubwc";
    # 2026-08-18 evening: pkgs-unstable mesa 26.2 verified on-device -
    # eglinfo reports "Adreno (TM) 810" on gbm+surfaceless. explicit gles2
    # (NOT unset) so wlroots never wanders into the vulkan/turnip probe.
    # rollback if the session misbehaves: set back to "pixman".
    WLR_RENDERER = "gles2";
  };

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  # wayland compositors
  programs.sway = {
    enable = true;
    wrapperFeatures.gtk = true;
    extraPackages = with pkgs; [swaybg swaylock swayidle waybar];
  };

  # hyprland - the branch's namesake, finally possible since the a810 driver
  # landed (2026-08-18, mesa 26.2 via pkgs-unstable). GL-or-die: no software
  # fallback, so if it ever breaks, point greetd back at sway below.
  programs.hyprland.enable = true;

  # plasma mobile, take 4 (BRINGUP_TRACK C route b): plasma6 module with the
  # PIN's own kdePackages everywhere - the kdePackages graft to unstable
  # (take 3) silently didn't reach the module and produced a 6.6.3 shell
  # loading 6.7.4/qt6.11 plugins ("uses incompatible Qt library"). all-pin
  # means version consistency by construction. hyprland remains the greetd
  # default - plasma boots only via a test drop-in until kwin proves stable.
  services.desktopManager.plasma6 = {
    enable = true;
    enableQt5Integration = false;
  };
  # the plasma6 module turns fwupd on by default (mkDefault, plasma6.nix),
  # and Discover rides along with it. on this phone fwupd listed the UFS
  # (the disk holding android, the bootloaders and the partition tables) as
  # updatable and pulled LVFS metadata on every boot (~23 s). a UFS firmware
  # flash must never be one tap away. off since 2026-12-04, Discover with it.
  services.fwupd.enable = false;
  services.displayManager.sessionPackages = [pkgs.kdePackages.plasma-mobile];

  # phone-tuned config; hyprland has no /etc fallback so greetd passes it
  # via --config
  environment.etc."hypr/hyprland.conf".text = ''
    monitor = , preferred, auto, 2

    cursor {
      no_hardware_cursors = true
    }

    misc {
      disable_hyprland_logo = true
      vfr = true
    }

    # fresh driver: keep the GL load light until proven
    decoration {
      blur {
        enabled = false
      }
    }

    # workspace_swipe: flagged as a config error by this hyprland version
    # (gesture syntax changed upstream) - disabled 2026-08-18, revisit on bump
    # gestures {
    #   workspace_swipe = true
    # }

    exec-once = ${pkgs.foot}/bin/foot
    exec-once = ${pkgs.wvkbd}/bin/wvkbd-mobintl -L 280 --hidden

    # volume-up toggles the on-screen keyboard (speakers dead upstream anyway)
    bind = , XF86AudioRaiseVolume, exec, pkill -SIGRTMIN wvkbd-mobintl
    bind = SUPER, Q, exec, ${pkgs.foot}/bin/foot
    bind = SUPER, Return, exec, ${pkgs.foot}/bin/foot
    bind = SUPER, C, killactive
  '';

  # greetd must never give up: early-boot races (DRM/session not ready yet)
  # can kill the first sway attempts, and the default start-limit then leaves
  # the phone on a dead console until someone ssh/serials in (2026-08-18).
  systemd.services.greetd = {
    unitConfig.StartLimitIntervalSec = 0;
    serviceConfig = {
      Restart = lib.mkForce "always";
      RestartSec = 3;
    };
  };

  # greetd with autologin sph, start sway
  services.greetd = {
    enable = true;
    settings = {
      default_session = {
        # plasma mobile since 2026-08-18 late evening (the hyprland branch
        # outlived its own name within hours). fallbacks:
        #   "${pkgs.hyprland}/bin/Hyprland --config /etc/hypr/hyprland.conf"
        #   "${pkgs.sway}/bin/sway"
        command = "${pkgs.kdePackages.plasma-workspace}/libexec/plasma-dbus-run-session-if-needed ${pkgs.kdePackages.plasma-mobile}/bin/startplasmamobile";
        user = "sph";
      };
    };
  };

  # KWin's input method (the on-screen keyboard - lock screen included) is
  # picked in modules/ukb.nix: fp6-ukb, or maliit with
  # nixos-fairphone-fp6.ukb.inputMethod = false.

  # maliit-keyboard (the fallback input method) is launched by kwin with the
  # session environment; without QT_QPA_PLATFORM it defaults to the X11
  # plugin and aborts instantly on a
  # wayland-only session (coredump 2026-11-22, no keyboard on the lockscreen)
  environment.sessionVariables.QT_QPA_PLATFORM = "wayland";

  # minimal sway config at /etc/sway/config - floating windows, drag-to-move
  environment.etc."sway/config".text = ''
    set $mod Mod4
    set $term ${pkgs.foot}/bin/foot

    output * bg #1e3050 solid_color

    # make all new windows floating (not tiling)
    for_window [class=".*"] floating enable
    for_window [app_id=".*"] floating enable

    # default floating window size
    for_window [floating] resize set width 800 height 1000

    # only the startup terminal opens fullscreen (distinct app-id);
    # foot windows opened later behave like normal floating windows
    for_window [app_id="foot-startup"] fullscreen enable

    exec $term --app-id=foot-startup

    # on-screen keyboard: starts hidden, toggle with 3-finger swipe up
    # or the volume-up key (speakers are dead upstream anyway)
    exec ${pkgs.wvkbd}/bin/wvkbd-mobintl -L 280 --hidden
    bindgesture swipe:3:up exec pkill -SIGRTMIN wvkbd-mobintl
    bindsym XF86AudioRaiseVolume exec pkill -SIGRTMIN wvkbd-mobintl

    bindsym $mod+Return exec $term
    bindsym $mod+q kill
    bindsym $mod+Shift+e exit
    bindsym $mod+f fullscreen
    bindsym $mod+Shift+space floating toggle

    # mouse drag: mod+LMB move, mod+RMB resize (handled by floating_modifier)
    floating_modifier $mod normal

    input type:keyboard {
      xkb_layout us
    }

    font pango:monospace 12
  '';

  system.stateVersion = "25.11";
}
