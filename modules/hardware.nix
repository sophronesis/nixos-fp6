{
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [
    ./resize-rootfs.nix
  ];

  config = {
    nixpkgs.overlays = [
      (import ../overlays/fairphone-fp6)
    ];

    nixpkgs.hostPlatform = "aarch64-linux";

    hardware = {
      deviceTree = {
        enable = true;
        # FP6 uses milos DTB (SM7635)
        name = "qcom/milos-fairphone-fp6.dtb";
      };

      enableAllFirmware = true;
      firmware = with pkgs; [
        firmware-fairphone-fp6
      ];
      # Qualcomm firmware must be uncompressed
      firmwareCompression = "none";
    };

    boot = {
      kernelPackages = pkgs.linuxPackagesFor pkgs.kernel-fairphone-fp6;

      initrd = {
        enable = true;

        # pmOS kernel only has CONFIG_RD_GZIP=y
        compressor = "gzip";

        # from pmaports device-fairphone-fp6/modules-initfs
        availableKernelModules = [
          "spi-geni-qcom"
        ];

        includeDefaultModules = false;
        systemd.enable = false;
      };

      # no bootloader - we use Android boot.img format
      loader.grub.enable = false;

      # first-boot nix store registration
      postBootCommands = ''
        if [ -f /nix-path-registration ]; then
          set -euo pipefail
          set -x
          ${config.nix.package.out}/bin/nix-store --load-db < /nix-path-registration
          touch /etc/NIXOS
          ${config.nix.package.out}/bin/nix-env -p /nix/var/nix/profiles/system --set /run/current-system
          rm -f /nix-path-registration
        fi
      '';

      kernelParams = lib.mkAfter [
        "loglevel=4"
        "console=ttyMSM0,115200"
        "console=tty1"
      ];
    };

    fileSystems."/" = {
      device = "/dev/disk/by-label/nixos";
      fsType = "ext4";
    };

    console.earlySetup = true;

    systemd.services."serial-getty@ttyMSM0" = {
      enable = true;
      wantedBy = ["multi-user.target"];
      serviceConfig.Restart = "always";
    };
  };
}
