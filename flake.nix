{
  description = "NixOS on Fairphone 6";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
  };

  outputs = {
    nixpkgs,
    flake-utils,
    ...
  }: let
    # Build Android boot.img from NixOS config (header v4 for FP6)
    mkBootImage = nixosConfig: pkgs:
      pkgs.runCommand "boot.img" {
        nativeBuildInputs = with pkgs; [android-tools];
      } ''
        kernelPath="${nixosConfig.config.system.build.kernel}"
        initrdPath="${nixosConfig.config.system.build.initialRamdisk}/initrd"
        initPath="${builtins.unsafeDiscardStringContext nixosConfig.config.system.build.toplevel}/init"

        kernelParams="${builtins.toString nixosConfig.config.boot.kernelParams}"
        cmdline="$kernelParams init=$initPath"

        # Concatenate kernel with DTB
        cat "$kernelPath/Image.gz" "$kernelPath/dtbs/qcom/milos-fairphone-fp6.dtb" > Image-with-dtb.gz

        # Build Android boot image - header v4 required by FP6 bootloader
        mkbootimg \
          --header_version 4 \
          --kernel Image-with-dtb.gz \
          --ramdisk "$initrdPath" \
          --cmdline "$cmdline" \
          --os_version 15.0.0 \
          --os_patch_level 2026-02 \
          --pagesize 4096 \
          -o "$out"

        echo "Boot image created: $(stat -c%s "$out") bytes"
      '';

    # Build ext4 rootfs image
    mkRootfsImage = nixosConfig: pkgs:
      pkgs.callPackage "${pkgs.path}/nixos/lib/make-ext4-fs.nix" {
        storePaths = [nixosConfig.config.system.build.toplevel];
        compressImage = false;
        volumeLabel = "nixos";
        populateImageCommands = ''
          mkdir -p ./files/nix/var/nix/profiles
          ln -s ${nixosConfig.config.system.build.toplevel} ./files/nix/var/nix/profiles/system-1-link
          ln -s system-1-link ./files/nix/var/nix/profiles/system

          # Android bootloader appends init=/init, so create the symlink it expects
          ln -s /nix/var/nix/profiles/system/init ./files/init
        '';
      };
  in
    flake-utils.lib.eachSystem ["aarch64-linux"] (system: let
      pkgs = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

      nixosConfigurations = {
        minimal = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [./hosts/minimal];
          inherit pkgs;
        };
        qemu = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [./hosts/qemu];
          inherit pkgs;
        };
      };
    in {
      packages = nixpkgs.lib.foldlAttrs
        (acc: name: nixosConfig:
          acc
          // {
            "boot-image-${name}" = mkBootImage nixosConfig pkgs;
            "rootfs-image-${name}" = mkRootfsImage nixosConfig pkgs;
          }
          // (nixpkgs.lib.optionalAttrs (name == "qemu") {
            "vm-${name}" = nixosConfig.config.system.build.vm;
          }))
        {}
        nixosConfigurations;
    })
    // {
      nixosConfigurations = let
        pkgs = import nixpkgs {
          system = "aarch64-linux";
          config.allowUnfree = true;
        };
      in {
        minimal = nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          modules = [./hosts/minimal];
          inherit pkgs;
        };
        qemu = nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          modules = [./hosts/qemu];
          inherit pkgs;
        };
      };

      lib = {
        inherit mkBootImage mkRootfsImage;
      };

      nixosModules = {
        minimal = {
          imports = [
            ./modules/hardware.nix
            ./modules/modem.nix
            ./modules/bootmac.nix
          ];
        };
        default = {
          imports = [
            ./modules/hardware.nix
            ./modules/modem.nix
            ./modules/bootmac.nix
          ];
        };
      };

      overlays = {
        fairphone-fp6 = import ./overlays/fairphone-fp6;
        default = import ./overlays/fairphone-fp6;
      };
    };
}
