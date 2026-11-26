{
  ccache,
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
        -e 's/# CONFIG_VL53L0X_I2C is not set/CONFIG_VL53L0X_I2C=m/' \
        $src > config

      # symbols that do not exist in the pmOS 6.19 base config (new in 7.x) -
      # sed can't flip a missing line, so append; olddefconfig keeps explicit
      # values and fills every other new symbol with its default
      cat >> config <<'EOF'
CONFIG_DRM_PANEL_NOVATEK_NT37705=y
CONFIG_BACKLIGHT_CLASS_DEVICE=y
CONFIG_VIDEO_OV13B10=m
CONFIG_VIDEO_DW9714=m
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
    # batch C1+C2 - Catcrafts combined-stable commits onto 7.1.2 (2026-11-26):
    # camera platform + FP6 ultra-wide (D-PHY path). the 6 conflicting
    # C-PHY patches are deferred in patches/c1-c2-deferred/ - needed for
    # the main camera later, resolved against 7.1.2 in a follow-up batch.
    kernelPatches = map (p: { patch = p; }) [
      ./patches/c1-c2/0001-media-qcom-camss-add-milos-SM7635-resources-and-comp.patch
      ./patches/c1-c2/0002-media-qcom-camss-add-TFE665-VFE-support-for-milos.patch
      ./patches/c1-c2/0003-media-qcom-camss-add-CSIPHY-v2.2.1-milos-lane-config.patch
      ./patches/c1-c2/0004-media-qcom-camss-csiphy-Introduce-PHY-configuration.patch
      ./patches/c1-c2/0005-media-qcom-camss-csiphy-3ph-Fix-lane-mask-calculatio.patch
      ./patches/c1-c2/0007-media-qcom-camss-Prepare-CSID-for-C-PHY-support.patch
      ./patches/c1-c2/0011-media-qcom-camss-Account-for-C-PHY-when-calculating-.patch
      ./patches/c1-c2/0012-media-qcom-camss-Enable-C-PHY-where-available.patch
      ./patches/c1-c2/0015-media-qcom-camss-csiphy-do-not-derive-the-timer-cloc.patch
      ./patches/c1-c2/0016-media-qcom-camss-csid-340-select-the-PHY-type-from-t.patch
      ./patches/c1-c2/0017-arm64-dts-qcom-milos-add-CAMSS-and-FP6-ultra-wide-ca.patch
      ./patches/c1-c2/0018-media-ov13b10-OF-match-selection-API-disable-broken-.patch
    ];
    modDirVersion = modDirVersion;
    src = kernelSrc;
    # Build with clang/LLVM as pmOS does - via ccache: the cache dir is
    # ccache via the ccwrap dispatcher (see overrideAttrs): the probe
    # problem is that ccache swallows the assembler banner STDOUT that
    # scripts/as-version.sh parses, so NO ccache invocation may serve a
    # kconfig probe. the wrapper bypasses ccache for probe-shaped
    # invocations and dispatches everything else through the cache.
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
    # ccache: hash source content, not directory paths, so the cache
    # survives nix store-hash changes.
    nativeBuildInputs = (oldAttrs.nativeBuildInputs or []) ++ [ ccache ];
    # note: CCACHE_* env attrs do NOT work here - __structuredAttrs makes
    # them non-exported. the real settings live inside the ccwrap script.
    # ccache cross-build hit test (2026-11-26): one appended comment line
    # to kernel/exit.c = exactly one changed compile unit; every other
    # object should come from the warm cache. the drv env change forces
    # the kernel to rebuild through ccache end-to-end.
    postPatch =
      (oldAttrs.postPatch or "")
      + ''
        echo "/* CCACHE-HIT-TEST-2 2026-11-26 */" >> kernel/exit.c
      '';
    postConfigure =
      (oldAttrs.postConfigure or "")
      + ''
        # pre-generate include/config/auto.conf on the plain compiler so
        # the build phase's implicit syncconfig never runs through ccache
        make "''${makeFlags[@]}" syncconfig
      '';
    preBuild =
      (oldAttrs.preBuild or "")
      + ''
        cat > "$NIX_BUILD_TOP/ccwrap" <<'CCWRAP'
#!/bin/sh
if [ ! -e /tmp/ccwrap-debug.txt ]; then
  {
    id
    echo "HOME=$HOME"
    echo "CCACHE_DIR=$CCACHE_DIR"
    umask
    ls -ldn /var/cache/ccache
    touch /var/cache/ccache/probe && echo probe-touch-ok || echo probe-touch-FAIL
  } > /tmp/ccwrap-debug.txt 2>&1
fi
export HOME="$NIX_BUILD_TOP/home"
mkdir -p "$HOME"
export CCACHE_DIR=/var/cache/ccache
# exported HERE, not as drv attrs: the kernel builder sets
# __structuredAttrs, so plain env attrs never become exported bash
# variables - hash_dir defaulted to true and put the unique per-build
# cwd into every cache key (0% cross-build hits). see
# lab-log/2026-11-26-gen13-ccache-bootimg.md
export CCACHE_NOHASHDIR=1
export CCACHE_MAXSIZE=10G
export CCACHE_COMPILERCHECK=content
export CCACHE_UMASK=002
export CCACHE_LOGFILE=/tmp/ccache-trace.log
for a in "$@"; do
  case "$a" in
    -Wa,--version|--version|/dev/null|-) exec gcc "$@" ;;
  esac
done
exec ccache gcc "$@"
CCWRAP
        chmod +x "$NIX_BUILD_TOP/ccwrap"
        export CCACHE_BASEDIR="$NIX_BUILD_TOP"
        makeFlagsArray+=(CC="$NIX_BUILD_TOP/ccwrap")
      '';
    postInstall =
      (oldAttrs.postInstall or "")
      + ''
        if [ -f "$out/Image.gz" ] && [ ! -f "$out/Image" ]; then
          ${lib.getExe' gzip "gunzip"} -c "$out/Image.gz" > "$out/Image"
        fi
      '';
  })
