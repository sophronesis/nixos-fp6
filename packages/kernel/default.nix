{
  fetchFromGitLab,
  fetchgit,
  gzip,
  lib,
  linuxKernel,
  stdenv,
  ...
}: let
  # Kernel source: Catcrafts' milos-linux fork, branch combined-stable
  # (27825d9fd, 2026-11) - the FP6 daily-driver kernel by the dev who
  # brought up audio, mic, VoLTE calls, NFC, GPS, all sensors, the main
  # camera (IMX896 + C-PHY driver he wrote) AND the ultra-wide (building
  # on nondescriptpointer's work), plus the display/GPU stack we had on
  # v7.1.2-milos. his feature branches + docs: forgejo.catcrafts.net/
  # Catcrafts/milos-linux (branches: audio, camera-main, camera-front,
  # alsprox-dev, ...) and blog: catcrafts.net/posts. end-to-end tested:
  # working calls incl 112 emergency on the live network, fingerprint
  # enrollment, camera previews.
  kernelSrc = fetchgit {
    url = "https://forgejo.catcrafts.net/Catcrafts/milos-linux";
    rev = "27825d9fdbd75e7281e74b44149c8c19da129793";
    hash = "sha256-wc0SdApQkWmOAlYVHEMUlJ6eX2/dvLtWLrTX+49Ghq0=";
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
    modDirVersion = modDirVersion;
    src = kernelSrc;
    # Build with clang/LLVM as pmOS does.
    # NOTE: ccacheStdenv was tried here (2026-11-25) and BROKE the build:
    # the kernel's Kconfig assembler probe (scripts/Kconfig.include
    # as-instr) fails through the ccache wrapper with "unknown assembler
    # invoked". plain stdenv builds the kernel fine in ~20-30 min on the
    # mac M4. revisit ccache with CCACHEprefix or a kconfig-safe wrapper
    # if kernel iteration time becomes the bottleneck again.
    stdenv =
      stdenv.override {
        hostPlatform =
          stdenv.hostPlatform
          // {
            linux-kernel =
              stdenv.hostPlatform.linux-kernel
              // {
                target = "Image.gz";
                installTarget = "zinstall";
              };
          };
      };
    version = kernelVersion.string;
  }).overrideAttrs (oldAttrs: {
    postInstall =
      (oldAttrs.postInstall or "")
      + ''
        if [ -f "$out/Image.gz" ] && [ ! -f "$out/Image" ]; then
          ${lib.getExe' gzip "gunzip"} -c "$out/Image.gz" > "$out/Image"
        fi
      '';
  })
