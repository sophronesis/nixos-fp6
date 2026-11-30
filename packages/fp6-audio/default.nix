{
  lib,
  stdenvNoCC,
}:
# Fairphone 6 speaker userspace (batch A1, 2026-11-27):
# - fp6-tplg.bin: AudioReach topology, built from Catcrafts/audioreach-topology
#   branch fp6, taken byte-identical from Catcrafts/fp6-img
#   soc-fairphone-fp6-audio pkgver 5 (sha512 51071c57... matches its APKBUILD).
#   the q6apm loader requests qcom/<driver>/<card model>-tplg.bin, and the dts
#   names the card MILOS-Fairphone-Gen6.
# - aw88261_acf.bin: Awinic smart-amp profile, proprietary. extracted from the
#   stock vendor_a partition (firmware/aw882xx_acf.bin), sha256 af723973...
#   = the blob Catcrafts' audio stack was tested with. the amps request it once
#   at card init and never retry, so it has to be in the firmware tree at boot.
# - ucm2: card profile (conf.d/milos/<model>.conf) + the HiFi verb: speakers
#   and, since batch A2 (2026-11-30), the handset mic (WCD9378 ADC1 -> TX macro).
#   consumed through ALSA_CONFIG_UCM2 (modules/audio.nix), not by overriding
#   alsa-ucm-conf, which alsa-lib symlinks - that would rebuild the audio stack.
stdenvNoCC.mkDerivation {
  pname = "fp6-audio";
  version = "2026-11-30";

  src = ./.;

  dontConfigure = true;
  dontBuild = true;

  installPhase = ''
    runHook preInstall

    install -Dm644 fp6-tplg.bin \
      "$out/lib/firmware/qcom/milos/MILOS-Fairphone-Gen6-tplg.bin"
    install -Dm644 aw88261_acf.bin \
      "$out/lib/firmware/qcom/milos/fairphone/fp6/aw88261_acf.bin"

    mkdir -p "$out/share/alsa"
    cp -r ucm2 "$out/share/alsa/ucm2"
    find "$out/share/alsa/ucm2" -type f -exec chmod 0644 {} +

    runHook postInstall
  '';

  meta = {
    description = "Fairphone 6 audio topology, amp profile and UCM (speakers + mic)";
    license = with lib.licenses; [bsd3 unfree];
    platforms = lib.platforms.linux;
  };
}
