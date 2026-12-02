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
        nativeBuildInputs = with pkgs; [android-tools dtc];
      } ''
        kernelPath="${nixosConfig.config.system.build.kernel}"
        initrdPath="${nixosConfig.config.system.build.initialRamdisk}/initrd"
        initPath="${builtins.unsafeDiscardStringContext nixosConfig.config.system.build.toplevel}/init"

        kernelParams="${builtins.toString nixosConfig.config.boot.kernelParams}"
        cmdline="$kernelParams init=$initPath"

        # front camera out of the booted dtb (2026-12-01). kernel patch
        # c3-camera/0020 wires the S5KKD1SP as a MIPI CCS device, but the
        # sensor is only partly CCS-compliant: the ccs driver probes it only
        # with a static-data override (ccs/ccs-module-0300-4841-a002.fw) that
        # catcrafts never published. without it the probe fails ("invalid
        # frame format model type 4"), and camss links no sensor at all until
        # every endpoint's subdev has bound - so the main and ultra-wide
        # cameras vanish with it. dropping camss port@3 and the camera@3d
        # node here keeps the kernel build (and its ccache) untouched; delete
        # these two paths once the override firmware exists.
        cp "$kernelPath/dtbs/qcom/milos-fairphone-fp6.dtb" fp6.dtb
        chmod u+w fp6.dtb
        fdtput -r fp6.dtb \
          /soc@0/camss@ac13000/ports/port@3 \
          /soc@0/cci@ac16000/i2c-bus@1/camera@3d
        fdtput -d fp6.dtb /__symbols__ csiphy3_ep s5kkd1sp_ep

        # Concatenate kernel with DTB (bootloader expects single file)
        cat "$kernelPath/Image.gz" fp6.dtb > Image-with-dtb.gz

        # Build Android boot image
        # header_version 2 works on FP6 with correct os_version
        # os_version must match device firmware to pass anti-rollback
        # bumped 2026-11-22: android 16.115 OTA raised the boot-image
        # patch floor above 2026-02 (old value rejected pre-kernel, 5s
        # fastboot return) - match the new security patch month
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
          --os_version 16.115.0 \
          --os_patch_level 2026-10 \
          --dtb fp6.dtb \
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

      # same pattern as the laptop flake: secondary channel package set passed
      # via specialArgs so modules can cherry-pick (here: mesa for the a810)
      pkgs-unstable = import nixpkgs-unstable {
        inherit system;
        config.allowUnfree = true;
      };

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
        pkgs = import nixpkgs {
          system = "aarch64-linux";
          config.allowUnfree = true;
        };
        pkgs-unstable = import nixpkgs-unstable {
          system = "aarch64-linux";
          config.allowUnfree = true;
        };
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
