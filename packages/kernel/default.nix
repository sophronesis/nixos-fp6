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
    # ccache CANNOT serve the kernel's kconfig probes - root-caused for
    # real (2026-11-26, after a phone build disproved the earlier
    # ccacheStdenv-wrapper theory): scripts/as-version.sh elicits the
    # assembler banner via `$(CC) -Wa,--version -c -x assembler-with-cpp
    # /dev/null -o /dev/null 2>/dev/null` and parses it from STDOUT, and
    # ccache intercepts the compiler chain and swallows stdout, so the
    # banner never arrives ("unknown assembler invoked"). no ccache
    # invocation may ever serve a kconfig probe. the probes therefore run
    # in the configure phase on the plain stdenv compiler, and
    # postConfigure (see overrideAttrs) pre-generates
    # include/config/auto.conf there as well - the build phase's implicit
    # syncconfig never happens and compilation goes through ccache with
    # zero kconfig work left.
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
    CCACHE_MAXSIZE = "10G";
    postConfigure =
      (oldAttrs.postConfigure or "")
      + ''
        # runs at the end of configurePhase, STILL on the plain stdenv
        # compiler (preBuild has not run yet): generates
        # include/config/auto.conf so the build phase's `make all` finds
        # it fresh and skips its implicit syncconfig - the kconfig pass
        # that dies through ccache (see the stdenv NOTE above). the
        # builder's own configurePhase only runs oldconfig, which never
        # creates auto.conf; without this, the first build-phase make
        # re-ran syncconfig with CC="ccache gcc" and the as-version probe
        # killed the build (seen on the phone, 2026-11-26).
        make "''${makeFlags[@]}" syncconfig
      '';
    preBuild =
      (oldAttrs.preBuild or "")
      + ''
        # runs AFTER configurePhase (probes already done, plain compiler)
        # and BEFORE buildPhase (whose default implementation expands
        # makeFlagsArray on the make command line)
        #
        # ccache dispatcher with probe passthrough: the kernel's kconfig
        # probes (scripts/as-version.sh, cc-version.sh, as-instr) parse
        # the STDOUT of $(CC) invocations shaped like -Wa,--version /
        # --version / -o /dev/null / stdin-assembler, and ccache
        # intercepts the compiler chain and swallows stdout - the probes
        # die ("unknown assembler invoked") no matter which build phase
        # re-runs syncconfig. real compilation never uses any of those
        # shapes, so the wrapper bypasses ccache ONLY for probe-shaped
        # invocations and routes everything else through the cache. this
        # holds regardless of how many times make decides to re-run its
        # kconfig passes (observed: syncconfig re-ran in the build phase
        # even with auto.conf pre-generated in postConfigure).
        #
        # the wrapper lives in $NIX_BUILD_TOP, NOT /build: with
        # --option sandbox false (used while the running gen-12 daemon
        # lacks extra-sandbox-paths) there is no /build mount - the real
        # build dir is /nix/var/nix/builds/nix-NNN. NIX_BUILD_TOP points
        # at the actual build dir in every mode.
        cat > "$NIX_BUILD_TOP/ccwrap" <<'CCWRAP'
#!/bin/sh
if [ ! -e /tmp/ccwrap-debug.txt ]; then
  {
    id
    echo "HOME=$HOME"
    echo "CCACHE_DIR=$CCACHE_DIR"
    echo "CCACHE_UMASK=$CCACHE_UMASK"
    umask
    ls -ldn /var/cache/ccache
    touch /var/cache/ccache/probe && echo probe-touch-ok || echo probe-touch-FAIL
  } > /tmp/ccwrap-debug.txt 2>&1
fi
export HOME="$NIX_BUILD_TOP/home"
mkdir -p "$HOME"
export CCACHE_DIR=/var/cache/ccache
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
        # basedir at runtime too (the /build attr variant is sandbox-only)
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
