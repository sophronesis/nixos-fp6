{
  fetchFromGitHub,
  findutils,
  lib,
  pil-squasher,
  stdenv,
}:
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

    # GPU firmware
    mkdir -p "$out/lib/firmware/qcom/milos/fairphone/fp6"
    install -Dm644 gen80300_zap.mbn -t "$out/lib/firmware/qcom/milos/fairphone/fp6/"

    # ADSP firmware
    install -Dm644 -t "$out/lib/firmware/qcom/milos/fairphone/fp6/" \
      adsp.mbn adspr.jsn adsps.jsn adspua.jsn battmgr.jsn

    # CDSP firmware
    install -Dm644 -t "$out/lib/firmware/qcom/milos/fairphone/fp6/" \
      cdsp.mbn cdspr.jsn

    # IPA firmware
    install -Dm644 ipa_fws.mbn -t "$out/lib/firmware/qcom/milos/fairphone/fp6/"

    # Modem firmware
    install -Dm644 -t "$out/lib/firmware/qcom/milos/fairphone/fp6/" \
      modem.mbn modemr.jsn
    cp -r modem_pr "$out/lib/firmware/qcom/milos/fairphone/fp6/"
    find "$out/lib/firmware/qcom/milos/fairphone/fp6/modem_pr" -type f -exec chmod 0644 {} \;

    # Venus video firmware
    install -Dm644 vpu20_2v.mbn \
      "$out/lib/firmware/qcom/milos/fairphone/fp6/venus.mbn"

    # WPSS firmware
    install -Dm644 wpss.mbn -t "$out/lib/firmware/qcom/milos/fairphone/fp6/"

    # Bluetooth firmware
    mkdir -p "$out/lib/firmware/qca"
    install -Dm644 -t "$out/lib/firmware/qca/" \
      msbtfw12.mbn msnv12.bin

    runHook postInstall
  '';
}
