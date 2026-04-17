{pkgs, ...}: {
  imports = [
    ../../modules/hardware.nix
    # modem disabled - rmtfs enters D-state and blocks shutdown
    # ../../modules/modem.nix
    ../../modules/bootmac.nix
  ];

  networking = {
    hostName = "fp6-nixos";
    nameservers = ["1.1.1.1" "8.8.8.8" "9.9.9.9"];
    # use wpa_supplicant instead of iwd - more stable with ath11k
    wireless = {
      enable = true;
      networks."REDACTED_SSID".psk = "REDACTED_WIFI_PSK";
      extraConfig = ''
        country=DE
      '';
    };
    networkmanager.enable = false;
  };

  nix.settings = {
    experimental-features = ["nix-command" "flakes"];
    max-jobs = 4;
    cores = 8;
  };

  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
  };

  services.tailscale.enable = true;
  services.logind.settings.Login.KillUserProcesses = true;
  systemd.settings.Manager.DefaultTimeoutStopSec = "15s";

  environment.systemPackages = with pkgs; [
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
  ];

  # WiFi fixes for ath11k WCN6750
  systemd.services.wifi-fix = {
    description = "WiFi regulatory domain and power save fix";
    before = ["wpa_supplicant.service"];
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
      echo "fp6nixos" > strings/0x409/serialnumber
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

  # WiFi watchdog - restart wpa_supplicant when wifi stops forwarding packets
  systemd.services.wifi-watchdog = {
    description = "WiFi watchdog (workaround for ath11k WCN6750 intermittent failures)";
    wantedBy = ["multi-user.target"];
    after = ["wpa_supplicant.service"];
    path = with pkgs; [iputils systemd iproute2];
    serviceConfig = {
      Restart = "always";
      RestartSec = "10";
    };
    script = ''
      sleep 60  # let boot finish
      FAILS=0
      while true; do
        if ping -c 1 -W 3 -I wlan0 192.168.2.1 >/dev/null 2>&1; then
          FAILS=0
        else
          FAILS=$((FAILS + 1))
          echo "wifi ping failed ($FAILS/3)"
          if [ "$FAILS" -ge 3 ]; then
            echo "restarting wpa_supplicant + dhcpcd"
            systemctl restart wpa_supplicant dhcpcd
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
        initialPassword = "changeme";
        extraGroups = ["wheel" "networkmanager" "video" "audio" "input"];
        openssh.authorizedKeys.keys = [
          "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIF9kIDv3xlBRkk8nD0i+1y/z6nYbmD/jw9LgKPCvYj1 sph@sphFW16Nixos"
        ];
      };
    };
  };

  # graphics + software rendering (mesa doesn't support this adreno chip yet)
  hardware.graphics.enable = true;
  security.rtkit.enable = true;

  # mesa LLVM JIT SIGILLs on this adreno (mesa #13314) - use softpipe like pmOS does
  environment.variables = {
    LIBGL_ALWAYS_SOFTWARE = "1";
    MESA_LOADER_DRIVER_OVERRIDE = "softpipe";
    GALLIUM_DRIVER = "softpipe";
    WLR_RENDERER = "pixman";
    WLR_NO_HARDWARE_CURSORS = "1";
  };

  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  # wayland compositors: hyprland, cage, weston available
  programs.hyprland = {
    enable = true;
    xwayland.enable = true;
  };

  # greetd with autologin sph, start cage running foot as first test
  services.greetd = {
    enable = true;
    settings = {
      default_session = {
        command = "${pkgs.cage}/bin/cage -s -- ${pkgs.foot}/bin/foot";
        user = "sph";
      };
    };
  };

  system.stateVersion = "25.11";
}
