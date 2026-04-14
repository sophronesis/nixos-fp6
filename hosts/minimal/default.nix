{pkgs, ...}: {
  imports = [
    ../../modules/hardware.nix
    ../../modules/modem.nix
    ../../modules/bootmac.nix
  ];

  networking = {
    hostName = "fp6-nixos";
    wireless.iwd.enable = true;
  };

  nix.settings.experimental-features = ["nix-command" "flakes"];

  services.openssh = {
    enable = true;
    settings.PermitRootLogin = "yes";
  };

  services.tailscale.enable = true;

  environment.systemPackages = with pkgs; [
    iw
    tailscale
    htop
    vim
  ];

  users = {
    mutableUsers = true;
    users.sph = {
      isNormalUser = true;
      initialPassword = "changeme";
      extraGroups = ["wheel" "networkmanager"];
      openssh.authorizedKeys.keys = [
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIF9kIDv3xlBRkk8nD0i+1y/z6nYbmD/jw9LgKPCvYj1 sph@sphFW16Nixos"
      ];
    };
  };

  system.stateVersion = "25.11";
}
