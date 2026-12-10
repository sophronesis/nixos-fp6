{
  fetchFromGitHub,
  findutils,
  lib,
  pil-squasher,
  stdenv,
}:
let
  # newer firmware commit that adds the hexagonfs (ADSP sensor filesystem
  # used by hexagonrpcd-adsp-sensorspd / libssc) - see the sensors entry in
  # the lab log, 2026-11-25. source of the recipe: nura/pmaports MR 7405
  # ("device-fairphone-fp6: add sensors support"), hexagonfs() function:
  # https://gitlab.nura.eco/nura/pmaports/-/merge_requests/7405
  hexagonfsSrc = fetchFromGitHub {
    owner = "FairBlobs";
    repo = "FP6-firmware";
    rev = "63962e04b68cdba034b778c97878b97d5e1d8498";
    hash = "sha256-lIj/VosIXrL6KFd1zwIFbpAEDru2vMAU6oOQMW2G6QQ=";
  };
in
stdenv.mkDerivation {
  pname = "fp6-firmware";
  version = "cb1e77ced667a95ee637964124ff83bb0373838b";

  src = fetchFromGitHub {
    owner = "FairBlobs";
    repo = "FP6-firmware";
    rev = "cb1e77ced667a95ee637964124ff83bb0373838b";
    hash = "sha256-fs7OeGkxLDPcuR75NTw+r00XLP1NYqpP9/TFmP7U6jM=";
  };

  meta = {
    description = "Firmware files for Fairphone 6";
    homepage = "https://github.com/FairBlobs/FP6-firmware";
    license = lib.licenses.unfree;
    platforms = lib.platforms.linux;
  };

  nativeBuildInputs = [pil-squasher findutils];

  buildPhase = ''
    runHook preBuild

    find . -name "*.mdt" -type f | while read -r mdtfile; do
      echo "Processing: $mdtfile"
      pil-squasher "''${mdtfile%.mdt}.mbn" "$mdtfile"
    done

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    dst="$out/lib/firmware/qcom/milos/fairphone/fp6"
    mkdir -p "$dst"

    # GPU firmware (zap shader, device-specific path)
    install -Dm644 gen80300_zap.mbn -t "$dst/"

    # GPU microcode (sqe) + GMU - adreno driver loads these from qcom/ (not device-specific)
    install -Dm644 gen80300_sqe.fw gen80300_gmu.bin -t "$out/lib/firmware/qcom/"

    # ADSP (includes adsp_dtb.mbn produced by pil-squasher)
    install -Dm644 -t "$dst/" adsp*.mbn adsp*.jsn battmgr.jsn

    # CDSP (includes cdsp_dtb.mbn produced by pil-squasher)
    install -Dm644 -t "$dst/" cdsp*.mbn cdsp*.jsn

    # IPA firmware
    install -Dm644 ipa_fws.mbn -t "$dst/"

    # Modem firmware
    install -Dm644 -t "$dst/" modem*.mbn modem*.jsn
    cp -r modem_pr "$dst/"
    find "$dst/modem_pr" -type f -exec chmod 0644 {} \;

    # Venus video firmware (renamed to venus.mbn)
    install -Dm644 vpu20_2v.mbn "$dst/venus.mbn"
    # ...and under its own name: the fp6 dts' &iris node asks for
    # qcom/milos/fairphone/fp6/vpu20_2v.mbn (iris driver, 2026-11-30)
    ln -s venus.mbn "$dst/vpu20_2v.mbn"

    # WPSS firmware
    install -Dm644 wpss.mbn -t "$dst/"

    # Bluetooth firmware
    mkdir -p "$out/lib/firmware/qca"
    install -Dm644 -t "$out/lib/firmware/qca/" msbtfw12.mbn msnv12.bin

    # NOTE: factory EPH86XX_fw.bin (kept next to this file) is deliberately
    # NOT installed - the eswin driver's SPI fw-update path chokes on it
    # ("length greater than buffer size", fails -12, error storm at boot).
    # The controller runs its factory-flashed fw fine; the quiet "load
    # failed -2" probe message is the better tradeoff. 2026-07-18

    # hexagonfs (ADSP sensor filesystem) from the newer firmware commit -
    # consumed by hexagonrpcd-adsp-sensorspd / libssc for the sensors.
    # the "/." suffix copies the CONTENTS (GNU cp would nest the dir
    # otherwise since dsth is pre-created by mkdir)
    dsth="$out/share/qcom/milos/Fairphone/fp6"
    mkdir -p "$dsth"
    cp -r ${hexagonfsSrc}/hexagonfs/. "$dsth"
    find "$dsth" -type f -exec chmod 0644 {} \;

    runHook postInstall
  '';
}
