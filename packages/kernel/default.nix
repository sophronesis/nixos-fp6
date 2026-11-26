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
  # FETCHED FROM OUR SINGLE-BRANCH MIRROR (2026-11-26): upstream lives on
  # his forgejo and fetchgit pulls the whole branch zoo (multi-GB over the
  # phone's 2.4G wifi); github.com/sophronesis/milos-linux holds ONE
  # branch (combined-stable) squash-imported from the upstream rev -
  # tree verified byte-identical to the fetchgit checkout (same nar
  # hash, hence the same hash attr). to bump to a newer upstream rev:
  # tarball the rev from the forgejo, squash-import, push to the mirror,
  # swap rev (+ new hash if the tree changed).
  kernelSrc = fetchFromGitHub {
    owner = "sophronesis";
    repo = "milos-linux";
    rev = "ee6841b07a2aa09243d29f90a5e23021a36e140d";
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
    # ccacheStdenv was tried here (2026-11-25) and BROKE the build: the
    # kernel's Kconfig assembler probe (scripts/as-version.sh) parses the
    # FIRST LINE of the assembler banner it elicits via $(CC)
    # -Wa,--version; through the ccacheStdenv wrapper that banner broke
    # and Kconfig hard-errored ("unknown assembler invoked"). ROOT-CAUSED
    # later the same day: plain `ccache gcc` (ccache dispatching to the
    # stdenv cc-wrapper) passes the probe fine - the failure was specific
    # to ccacheStdenv's wrapper structure. So: configurePhase (oldconfig +
    # probes) keeps the plain stdenv compiler via makeFlags, and ccache is
    # injected ONLY for the build phase through makeFlagsArray, which the
    # default buildPhase honors and this builder's configurePhase ignores.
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
    # ccache: compile-phase only (see the stdenv NOTE above). the cache
    # dir lives on the SD rootfs and survives reboots; CCACHE_NOHASHDIR
    # makes it content-addressed so it survives nix store-hash changes
    # across generations. config flips rebuild in minutes after the first
    # full build fills the cache.
    nativeBuildInputs = (oldAttrs.nativeBuildInputs or []) ++ [ ccache ];
    CCACHE_DIR = "/var/cache/ccache";
    CCACHE_NOHASHDIR = "1";
    CCACHE_BASEDIR = "/build";
    CCACHE_MAXSIZE = "10G";
    preBuild =
      (oldAttrs.preBuild or "")
      + ''
        # runs AFTER configurePhase (probes already done, plain compiler)
        # and BEFORE buildPhase (whose default implementation expands
        # makeFlagsArray on the make command line)
        makeFlagsArray+=(CC="ccache gcc")
      '';
    postInstall =
      (oldAttrs.postInstall or "")
      + ''
        if [ -f "$out/Image.gz" ] && [ ! -f "$out/Image" ]; then
          ${lib.getExe' gzip "gunzip"} -c "$out/Image.gz" > "$out/Image"
        fi
      '';
  })
