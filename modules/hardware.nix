{
  config,
  lib,
  pkgs,
  ...
}: {
  imports = [];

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

        availableKernelModules = [
          "spi-geni-qcom"
        ];

        includeDefaultModules = false;
        systemd.enable = false;
      };

      # no bootloader - we use Android boot.img format
      loader.grub.enable = false;

      kernelParams = lib.mkAfter [
        "loglevel=4"
        "console=ttyMSM0,115200"
        "console=tty1"
        "systemd.watchdog-device=/dev/watchdog"
      ];
    };

    # SD card rootfs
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
