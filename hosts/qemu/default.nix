# QEMU aarch64 test config - uses generic kernel, tests NixOS userspace
# that will eventually run on FP6
{
  pkgs,
  lib,
  ...
}: {
  imports = [
    ../../modules/modem.nix
    ../../modules/bootmac.nix
  ];

  # Override modem - won't work in QEMU
  nixos-fairphone-fp6.modem.enable = false;
  nixos-fairphone-fp6.bootmac.enable = lib.mkDefault false;

  nixpkgs.hostPlatform = "aarch64-linux";

  # Use generic QEMU kernel instead of FP6 milos kernel
  boot = {
    loader.grub.enable = false;
    loader.systemd-boot.enable = false;
    initrd.availableKernelModules = ["virtio_pci" "virtio_blk" "virtio_net" "virtio_gpu" "9p" "9pnet_virtio"];
    kernelParams = ["console=ttyAMA0,115200" "console=tty1"];
  };

  fileSystems."/" = {
    device = "/dev/vda";
    fsType = "ext4";
  };

  networking = {
    hostName = "fp6-qemu";
    wireless.iwd.enable = true;
    useDHCP = true;
  };

  nix.settings.experimental-features = ["nix-command" "flakes"];

  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
  };

  users = {
    mutableUsers = true;
    users.sph = {
      isNormalUser = true;
      initialPassword = "changeme";
      extraGroups = ["wheel"];
    };
  };

  # Packages we want to test on the phone
  environment.systemPackages = with pkgs; [
    neovim
    htop
    iwd
  ];

  # QEMU VM runner support
  virtualisation.vmVariant = {
    virtualisation = {
      memorySize = 2048;
      cores = 4;
      graphics = false;
      qemu.options = ["-serial" "mon:stdio"];
    };
  };

  system.stateVersion = "25.11";
}
