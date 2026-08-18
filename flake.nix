{
  description = "NixOS on Fairphone 6";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # fresh unstable ONLY for mesa (a810/gen80300 needs >= 26.2; the main pin
    # predates it). drop again once the main pin gets bumped past mesa 26.2
    # (BRINGUP_PLAN.md track A). added 2026/08/18.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    # prebuilt nix-index db for comma (same setup as the laptop flake)
    nix-index-database = {
      url = "github:nix-community/nix-index-database";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    agenix = {
      url = "github:ryantm/agenix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    nixpkgs,
    nixpkgs-unstable,
    flake-utils,
    agenix,
    nix-index-database,
    ...
  }: let
    # Build Android boot.img from NixOS config
    mkBootImage = nixosConfig: pkgs:
      pkgs.runCommand "boot.img" {
        nativeBuildInputs = with pkgs; [android-tools];
      } ''
        kernelPath="${nixosConfig.config.system.build.kernel}"
        initrdPath="${nixosConfig.config.system.build.initialRamdisk}/initrd"
        initPath="${builtins.unsafeDiscardStringContext nixosConfig.config.system.build.toplevel}/init"

        kernelParams="${builtins.toString nixosConfig.config.boot.kernelParams}"
        cmdline="$kernelParams init=$initPath"

        # Concatenate kernel with DTB (bootloader expects single file)
        cat "$kernelPath/Image.gz" "$kernelPath/dtbs/qcom/milos-fairphone-fp6.dtb" > Image-with-dtb.gz

        # Build Android boot image
        # header_version 2 works on FP6 with correct os_version
        # os_version must match device firmware to pass anti-rollback
        mkbootimg \
          --header_version 2 \
          --kernel Image-with-dtb.gz \
          --ramdisk "$initrdPath" \
          --cmdline "$cmdline" \
          --base 0x00000000 \
          --kernel_offset 0x00008000 \
          --ramdisk_offset 0x01000000 \
          --dtb_offset 0x01f00000 \
          --tags_offset 0x00000100 \
          --pagesize 4096 \
          --os_version 15.0.0 \
          --os_patch_level 2026-02 \
          --dtb "$kernelPath/dtbs/qcom/milos-fairphone-fp6.dtb" \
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
      pkgs' = import nixpkgs {
        inherit system;
        config.allowUnfree = true;
      };

      # same pattern as the laptop flake: secondary channel package set passed
      # via specialArgs so modules can cherry-pick (here: mesa for the a810)
      pkgs-unstable = import nixpkgs-unstable {
        inherit system;
        config.allowUnfree = true;
      };

      # plasma 6.7 experiment: drive the pin's plasma6 module with unstable's
      # kdePackages so module + packages agree on one version (2026-08-18)
      pkgs = pkgs' // {inherit (pkgs-unstable) kdePackages;};

      nixosConfigurations = {
        minimal = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [./hosts/minimal agenix.nixosModules.default nix-index-database.nixosModules.nix-index];
          inherit pkgs;
          specialArgs = {inherit pkgs-unstable;};
        };
        qemu = nixpkgs.lib.nixosSystem {
          inherit system;
          modules = [./hosts/qemu];
          inherit pkgs;
          specialArgs = {inherit pkgs-unstable;};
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
        pkgs' = import nixpkgs {
          system = "aarch64-linux";
          config.allowUnfree = true;
        };
        pkgs-unstable = import nixpkgs-unstable {
          system = "aarch64-linux";
          config.allowUnfree = true;
        };
        # keep in sync with the eachSystem block: unstable kdePackages on the
        # pinned pkgs so the plasma6 module and plasma packages match versions
        pkgs = pkgs' // {inherit (pkgs-unstable) kdePackages;};
      in {
        minimal = nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          modules = [./hosts/minimal agenix.nixosModules.default nix-index-database.nixosModules.nix-index];
          inherit pkgs;
          specialArgs = {inherit pkgs-unstable;};
        };
        qemu = nixpkgs.lib.nixosSystem {
          system = "aarch64-linux";
          modules = [./hosts/qemu];
          inherit pkgs;
          specialArgs = {inherit pkgs-unstable;};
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
