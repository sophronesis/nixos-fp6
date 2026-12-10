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
        -e 's/# CONFIG_XFRM_USER is not set/CONFIG_XFRM_USER=y/' \
        -e 's/# CONFIG_INET_ESP is not set/CONFIG_INET_ESP=y/' \
        -e 's/# CONFIG_INET6_ESP is not set/CONFIG_INET6_ESP=y/' \
        -e 's/# CONFIG_NFC is not set/CONFIG_NFC=m/' \
        -e 's/# CONFIG_RESET_GPIO is not set/CONFIG_RESET_GPIO=y/' \
        -e 's/# CONFIG_PSTORE is not set/CONFIG_PSTORE=y/' \
        $src > config

      # symbols that do not exist in the pmOS 6.19 base config (new in 7.x) -
      # sed can't flip a missing line, so append; olddefconfig keeps explicit
      # values and fills every other new symbol with its default.
      # QCOMTEE (fingerprint, modules/fingerprint.nix): /dev/tee0 for the
      # focal64 trustlet. its Kconfig "selects" QCOM_TZMEM_MODE_SHMBRIDGE, but
      # that is a choice member and the base config's explicit
      # QCOM_TZMEM_MODE_GENERIC=y wins - checked with olddefconfig on the
      # 7.1.2 source (2026-11-30): TZMEM stays GENERIC. that is exactly
      # catcrafts' shipping milos config (fp6-img, 7.3.0: QCOMTEE=m + GENERIC),
      # where the fingerprint works.
      # mic (batch A2, packages/kernel/patches/a2-mic): the WCD9378 codec on
      # SoundWire + the LPASS TX/RX/VA macros. milos.dtsi already has the macro
      # and soundwire nodes; the a2 dts patches enable swr1/swr2 and add the
      # codec + capture dai-link. checked with olddefconfig on the phone's
      # /proc/config.gz (2026-11-30): all five stick, WCD_COMMON,
      # LPASS_MACRO_COMMON and REGMAP_SOUNDWIRE come in by select.
      # batch K1 (packages/kernel/patches/k1-volte-nfc-tof-pm, 2026-12-02):
      # VoLTE: imsd installs its IMS security associations with `ip xfrm`,
      #   so the kernel needs XFRM_USER + ESP for IPv4 and IPv6 (the sed
      #   flips above; XFRM_ESP selects aes/cbc/hmac/sha, md5/sha1/des/null
      #   are already in the base).
      # NFC: the S3NRN4V on i2c1 - NFC core + NCI + the s3fwrn5 i2c driver.
      # ToF: the VL53L3 on i2c7 via the mainline vl53l1x driver, which takes
      #   XSHUT as a reset line (reset-gpios -> RESET_GPIO, sed above).
      # ramoops: pstore in the 4 MiB region the K1 dts reserves, so a crash
      #   or a failed resume leaves its console in /sys/fs/pstore.
      # camera + media (batch C3, packages/kernel/patches/c3-camera): main
      # camera sensor (IMX896) + its OIS/AF controller (DW9784), the front
      # camera as a MIPI CCS device, and the Iris video decoder (the dts
      # already enabled &iris; only the driver was off).
      cat >> config <<'EOF'
CONFIG_VIDEO_IMX896=m
CONFIG_VIDEO_DW9784=m
CONFIG_VIDEO_CCS=m
CONFIG_VIDEO_QCOM_IRIS=m
CONFIG_SOUNDWIRE_QCOM=m
CONFIG_SND_SOC_LPASS_VA_MACRO=m
CONFIG_SND_SOC_LPASS_RX_MACRO=m
CONFIG_SND_SOC_LPASS_TX_MACRO=m
CONFIG_SND_SOC_WCD9378_SDW=m
CONFIG_QCOMTEE=m
CONFIG_DRM_PANEL_NOVATEK_NT37705=y
CONFIG_BACKLIGHT_CLASS_DEVICE=y
CONFIG_VIDEO_OV13B10=m
CONFIG_VIDEO_DW9714=m
CONFIG_SND_SOC_SC8280XP=m
CONFIG_SND_SOC_QDSP6=m
CONFIG_SND_SOC_AW88261=m
CONFIG_PINCTRL_MILOS_LPASS_LPI=m
CONFIG_NFC_NCI=m
CONFIG_NFC_S3FWRN5_I2C=m
CONFIG_VL53L1X_I2C=m
CONFIG_PSTORE_RAM=y
CONFIG_PSTORE_CONSOLE=y
CONFIG_PSTORE_PMSG=y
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
    # batch C1+C2 - Catcrafts commits REBASED onto the 7.1.2 source with git
    # (2026-11-26): camera platform + FP6 ultra-wide (D-PHY path). the 7
    # patches apply at fuzz 0 - they were regenerated from a resolved
    # git series (0003's version-switch case re-anchored to the 7.1.2
    # switch - our file lacks the sm6350 case the original assumed).
    # the C-PHY patches deferred here then landed with batch C3 (c3-camera).
    kernelPatches = map (p: { patch = p; }) [
      ./patches/c1-c2/0001-camss-milos-resources-compatibles.patch
      ./patches/c1-c2/0002-camss-tfe665-vfe.patch
      ./patches/c1-c2/0003-camss-csiphy-v2.2.1-milos-lane-config.patch
      # 0004 timer-clock fix deferred - uses the cphy flag from the C-PHY series
      # 0005 (csid PHY-type-from-endpoint) dropped: it needs the phy_sel
      # field from "Prepare CSID for C-PHY support" - deferred C-PHY batch
      ./patches/c1-c2/0006-arm64-dts-milos-camss-ultra-wide.patch
      ./patches/c1-c2/0007-media-ov13b10-of-match-fix.patch
    ]
    # batch A1 - speakers (2026-11-27): 2x AW88261 on Senary MI2S. the pmOS
    # base config had the whole qcom audio stack off (QDSP6, the sc8280xp
    # machine driver, AW88261, the milos LPI pinctrl - appended above) and
    # the 7.1.2 dts kept the speaker dai-link commented out. series = the
    # state Catcrafts had playing on 2026-07-05: Val Packett's aw88261
    # series (sync start, rate/width, volume), the SYSST power-up fix,
    # q6apm graph start at prepare + start-count sync, the aw88395 profile
    # count and lpass-clocks drvdata crash fixes, the dts dai-link enable
    # (card model MILOS-Fairphone-Gen6 = the topology/UCM name), plus a
    # 1-line Senary MI2S DAI-format case for the 7.1.2 machine driver.
    # all 14 apply at fuzz 0 on top of c1-c2 and cross-compile clean (W=1).
    # userspace half: packages/fp6-audio + modules/audio.nix.
    ++ map (p: { patch = p; }) (lib.filesystem.listFilesRecursive ./patches/a1-speakers)
    # batch A2 - handset mic (2026-11-30): catcrafts' `mic` branch (13 commits,
    # 2026-10-31) = the WCD9378 SoundWire codec driver (skeleton -> TX/capture
    # -> mainline v1/v2 syncs -> TX clock-stop, 1.5 dB gain TLV, reset on
    # re-probe) + fp6 dts: swr1 (RX) / swr2 (TX) with the codec's two slaves,
    # the codec node (reset gpio162) and a "WCD Capture" dai-link on
    # TX_CODEC_DMA_TX_3. exported with git format-patch after `git am` on top
    # of c1-c2 + a1: all 13 apply clean, and the codec, macros, soundwire
    # and fp6 dtb cross-compile clean (gcc 16.2, W=1). userspace half: the Mic
    # device in packages/fp6-audio's UCM.
    # 0014-0017: the soundwire/qcom.c commits from combined-stable that 7.1.2
    # lacks. first boot without them (2026-11-30): card + both WCD9378 slaves
    # up, capture path powered, but digital silence (-92 dBFS) and "no bus
    # MCLK ... Slave initialization failed: -22". the codec's whole register
    # map is SDCA-paged and the controller never programmed SCP_AddrPage, so
    # every access landed in page 0 (0016), and the bus never reported its
    # mclk (0017). 0014/0015 = the sruntime/port-exhaustion fixes they sit on.
    # all four apply clean after 0013, qcom.o cross-compiles clean (W=1).
    ++ map (p: { patch = p; }) (lib.filesystem.listFilesRecursive ./patches/a2-mic)
    # batch C3 - main + front camera (2026-11-30), on top of a2: catcrafts'
    # camera-main branch (the 9-commit C-PHY camss series, milos C-PHY init,
    # csid PHY type from the endpoint, the 2.5 Gsps bucket, the csiphy timer
    # clock fix, IMX896 sensor + DW9784 OIS/AF drivers, main camera dts incl.
    # rotation + AF) and camera-front (S5KKD1SP as a CCS device + the camss
    # s_stream-walk fix). supersedes the old c1-c2-deferred set. three hand
    # ports to 7.1.2: 0004 csid lane_assign context, 0005 csiphy_init (7.1.2
    # has no sm6350 csiphy table, so that case is dropped) and the 0012
    # IMX896 Kconfig/Makefile anchors. all 20 apply in order; camss, imx896,
    # dw9784, ccs, iris and the fp6 dtb cross-compile clean (gcc 16.2, W=1).
    ++ map (p: { patch = p; }) (lib.filesystem.listFilesRecursive ./patches/c3-camera)
    # batch K1 - VoLTE/NFC/ToF/suspend (2026-12-02), on top of c3, from
    # catcrafts' combined-stable unless noted:
    #   suspend (P1): ufs-qcom power-down on system suspend (9f4cad694),
    #     geni serial irq clear while suspending (179a1c4b1), pmic_glink
    #     fails sends while the remoteproc is down (9169881dc)
    #   dts singles (S1): ramoops region (1a9fbedd8), BT uart wake level
    #     (28b0a6b7a), QCE node off (c35fa276b)
    #   NFC (N1): 1426ed422 + the s3fwrn5 driver files as of 27825d9fdbd
    #     (S3NRN4V support, v4/v5 as sent) - the step commits were made on a
    #     7.3 base; plus the v4 NFC dts node, applied by hand
    #   ToF: our own dts node for the VL53L3 (st,vl53l1x)
    #   0011 (2026-12-04): the q6v5 handover irq goes one-shot (upstream
    #     bb7c5d6f5b4, rproc-v7.3). the FP6 ADSP re-signals ready+handover
    #     every ~240 ms forever, and each one logged "Handover signaled, but
    #     it already happened" at err level (4.4/s, ~4 % CPU in the irq
    #     thread, ~380k journal lines a day). the cause of the toggling is
    #     still open (TODO.md watchlist).
    # not taken: the qrtr HELLO replay (4c53a9499) fixes a 7.3 change our
    #   base does not have; q6v5_pas don't-enable-handover-on-attach
    #   (34b8b2d78b6) fixes qcom_pas_attach(), which 7.1.2 doesn't have.
    ++ map (p: { patch = p; }) (lib.filesystem.listFilesRecursive ./patches/k1-volte-nfc-tof-pm);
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
# no CCACHE_LOGFILE: the shared /tmp trace log is created 0644 by whichever
# nixbld user builds first, and ccache aborts the compile when it cannot
# append to it - the 2026-11-27 A1 build died on scripts/mod/empty.o with
# "Failed to write to /tmp/ccache-trace.log: Permission denied"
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
