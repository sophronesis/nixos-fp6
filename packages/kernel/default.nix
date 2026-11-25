{
  ccacheStdenv,
  fetchFromGitHub,
  fetchFromGitLab,
  gzip,
  lib,
  linuxKernel,
  stdenv,
  ...
}: let
  # Kernel source from milos-mainline repository (SM7635 SoC support)
  # v7.1.2-milos: FP6 DTS now wires the full display + GPU stack (mdss/dsi0 +
  # panel "boe,bj631jhm-t71-d900" handled by the NT37705 driver, adreno 810 +
  # gmu + zap firmware-name at qcom/milos/fairphone/fp6/gen80300_zap.mbn).
  # history: v6.19.0 = simplefb only; v6.19.10 = dummy-panel, display broke.
  kernelSrc = fetchFromGitHub {
    owner = "milos-mainline";
    repo = "linux";
    rev = "v7.1.2-milos";
    hash = "sha256-AJwEmRcRjxn6r+xDMBTzptjTwZ/+q/JiX3D7gg2x3nM=";
  };

  # PostmarketOS pmaports for kernel config
  pmaportsSrc = fetchFromGitLab {
    domain = "gitlab.postmarketos.org";
    owner = "postmarketOS";
    repo = "pmaports";
    rev = "936675272d5e1444eb88af2e59038c7d5e6d9761";
    hash = "sha256-jG5qZQ3cS3xhMjMPoh7KdzwLVckljTbIxD96Fk+uNTw=";
  };

  # Use pmOS kernel config as base with NixOS-required tweaks
  configfile = stdenv.mkDerivation {
    name = "kernel-config";
    src = "${pmaportsSrc}/device/testing/linux-postmarketos-qcom-milos/config-postmarketos-qcom-milos.aarch64";
    dontUnpack = true;

    buildPhase = ''
      sed \
        -e 's/# CONFIG_DMIID is not set/CONFIG_DMIID=y/' \
        -e 's/# CONFIG_U_SERIAL_CONSOLE is not set/CONFIG_U_SERIAL_CONSOLE=y/' \
        -e 's/# CONFIG_USB_G_SERIAL is not set/CONFIG_USB_G_SERIAL=m/' \
        -e 's/# CONFIG_USB_ETH is not set/CONFIG_USB_ETH=m/' \
        -e 's/# CONFIG_USB_ETH_RNDIS is not set/CONFIG_USB_ETH_RNDIS=y/' \
        -e 's/# CONFIG_ANDROID_BINDERFS is not set/CONFIG_ANDROID_BINDERFS=y/' \
        -e 's/# CONFIG_NETFILTER_XT_MATCH_PKTTYPE is not set/CONFIG_NETFILTER_XT_MATCH_PKTTYPE=m/' \
        -e 's/# CONFIG_NETFILTER_XT_MATCH_LIMIT is not set/CONFIG_NETFILTER_XT_MATCH_LIMIT=m/' \
        -e 's/# CONFIG_NETFILTER_XT_MATCH_RECENT is not set/CONFIG_NETFILTER_XT_MATCH_RECENT=m/' \
        -e 's/# CONFIG_NETFILTER_XT_MATCH_STATE is not set/CONFIG_NETFILTER_XT_MATCH_STATE=m/' \
        -e 's/# CONFIG_NETFILTER_XT_TARGET_LOG is not set/CONFIG_NETFILTER_XT_TARGET_LOG=m/' \
        -e 's/# CONFIG_VIDEO_OV13B10 is not set/CONFIG_VIDEO_OV13B10=m/' \
        -e 's/# CONFIG_VIDEO_DW9714 is not set/CONFIG_VIDEO_DW9714=m/' \
        $src > config

      # symbols that do not exist in the pmOS 6.19 base config (new in 7.x) -
      # sed can't flip a missing line, so append; olddefconfig keeps explicit
      # values and fills every other new symbol with its default
      cat >> config <<'EOF'
CONFIG_DRM_PANEL_NOVATEK_NT37705=y
CONFIG_BACKLIGHT_CLASS_DEVICE=y
EOF
    '';

    installPhase = ''
      cp config $out
    '';
  };

  kernelVersion = rec {
    file = "${kernelSrc}/Makefile";
    version = lib.head (builtins.match ".*VERSION = ([0-9]+).*" (builtins.readFile file));
    patchlevel = lib.head (builtins.match ".*PATCHLEVEL = ([0-9]+).*" (builtins.readFile file));
    sublevel = lib.head (builtins.match ".*SUBLEVEL = ([0-9]+).*" (builtins.readFile file));
    string = "${version}.${patchlevel}.${sublevel}";
  };
  modDirVersion = kernelVersion.string;
in
  (linuxKernel.manualConfig {
    inherit lib;

    allowImportFromDerivation = true;
    configfile = configfile;
    kernelPatches = map (p: { patch = p; }) [
      # FP6 wide camera (OmniVision OV13B10) - nondescriptpointer's port:
      # CAMSS TFE665 ISP + CSIPHY v2.2.1 + SM7635 resources + OV13B10
      # supplies + milos DTS with the FP6 ultra-wide node. verified to
      # apply cleanly to v7.1.2-milos (patch --dry-run, 2026-11-25).
      # source: github.com/nondescriptpointer/fairphone6-wide-camera-linux
      ./patches/0001-media-qcom-camss-add-TFE665-VFE-support-for-milos.patch
      ./patches/0002-media-qcom-camss-add-CSIPHY-v2.2.1-milos-lane-config.patch
      ./patches/0003-media-qcom-camss-add-SM7635-resources-and-compatible.patch
      ./patches/0004-media-ov13b10-add-OF-match-selection-API-and-supplies.patch
      ./patches/0005-arm64-dts-qcom-milos-add-CAMSS-and-FP6-ultra-wide-ca.patch
    ];
    modDirVersion = modDirVersion;
    src = kernelSrc;
    # Build with clang/LLVM as pmOS does - via ccache: the cache dir is
    # shared into the sandbox (hosts/minimal: extra-sandbox-paths +
    # tmpfiles rule) and persists across generations on the SD rootfs.
    # first patched build compiles + fills (~normal time); every later
    # kernel change hits the cache and rebuilds in minutes.
    stdenv =
      ccacheStdenv.override {
        hostPlatform =
          ccacheStdenv.hostPlatform
          // {
            linux-kernel =
              ccacheStdenv.hostPlatform.linux-kernel
              // {
                target = "Image.gz";
                installTarget = "zinstall";
              };
          };
      };
    version = kernelVersion.string;
  }).overrideAttrs (oldAttrs: {
    # ccache: hash source content, not directory paths, so the cache
    # survives nix store-hash changes; base dir = the sandbox build root
    CCACHE_DIR = "/var/cache/ccache";
    CCACHE_NOHASHDIR = "1";
    CCACHE_BASEDIR = "/build";
    CCACHE_MAXSIZE = "10G";
    postInstall =
      (oldAttrs.postInstall or "")
      + ''
        if [ -f "$out/Image.gz" ] && [ ! -f "$out/Image" ]; then
          ${lib.getExe' gzip "gunzip"} -c "$out/Image.gz" > "$out/Image"
        fi
      '';
  })
