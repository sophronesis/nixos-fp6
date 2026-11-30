{
  config,
  lib,
  pkgs,
  ...
}: let
  # GPU microcode staged as a standalone cpio, prepended to the initrd.
  # DRM_MSM is built-in and requests these at ~t=1s, long before
  # /run/current-system/firmware exists; boot.initrd.extraFiles can't do
  # this on the scripted stage-1 (lib is a store symlink -> mkdir EPERM).
  gpuFwInitrd = pkgs.runCommand "gpu-fw-initrd-cpio" {
    nativeBuildInputs = [pkgs.cpio];
  } ''
    mkdir -p root/lib/firmware/qcom/milos/fairphone/fp6
    cp ${pkgs.firmware-fairphone-fp6}/lib/firmware/qcom/gen80300_sqe.fw root/lib/firmware/qcom/
    cp ${pkgs.firmware-fairphone-fp6}/lib/firmware/qcom/gen80300_gmu.bin root/lib/firmware/qcom/
    cp ${pkgs.firmware-fairphone-fp6}/lib/firmware/qcom/milos/fairphone/fp6/gen80300_zap.mbn root/lib/firmware/qcom/milos/fairphone/fp6/
    (cd root && find . -print | cpio -o -H newc --quiet) > $out
  '';
in {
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
        # the FP6's own WLAN board data (5 GHz, packages/fp6-wifi-board):
        # replaces linux-firmware's ath11k/WCN6750/hw1.0/board-2.bin, so it
        # has to win the firmware env's file collision
        (lib.hiPrio fp6-wifi-board)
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

        # see gpuFwInitrd above - GPU microcode available at t=1s
        prepend = ["${gpuFwInitrd}"];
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
