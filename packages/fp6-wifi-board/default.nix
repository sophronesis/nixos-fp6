{
  lib,
  stdenvNoCC,
  linux-firmware,
  python3,
}:
# WCN6750 WLAN board data (calibration) for the Fairphone 6 - the 5 GHz fix.
#
# the FP6 dts asks ath11k for `variant=Fairphone_Gen_6`. linux-firmware's
# board-2.bin has no such entry, so the driver silently fell back to the
# generic board-id 255 data, and on that the radio barely hears 5 GHz: our
# own AP's 5 GHz BSS at -71 dBm next to -52 on 2.4, the neighbours' at -85..-102,
# so NetworkManager always picked 2.4 GHz. with the phone's own data (live
# test 2026-11-30, bind-mounted over the store file + ath11k rebind) the same
# BSS reads -54 dBm, NetworkManager joins it by itself (160 MHz, HE-MCS 6,
# 1297 Mbit/s rx rate) and a download ran at ~21 MB/s.
#
# bdwlan.elf: the stock modem partition's image/qca6750/bdwlan.elf
# (FP6.QREL.16.115, modem_a, sha256 def4230e...), proprietary - same file
# catcrafts' fp6-vendor-blobs extracts on-device (30-ath11k-board-data).
# board-2.bin = linux-firmware's container with every entry kept byte for
# byte + one BOARD entry under the name the driver asks for (mkbdf.py).
# installed hiPrio over linux-firmware's copy (modules/hardware.nix).
stdenvNoCC.mkDerivation {
  pname = "fp6-wifi-board";
  version = "2026-11-30";

  src = ./.;

  strictDeps = true;
  __structuredAttrs = true;
  nativeBuildInputs = [python3];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild
    python3 mkbdf.py add \
      ${linux-firmware}/lib/firmware/ath11k/WCN6750/hw1.0/board-2.bin \
      bdwlan.elf \
      "bus=ahb,qmi-chip-id=1,qmi-board-id=255,variant=Fairphone_Gen_6" \
      board-2.bin
    python3 mkbdf.py list board-2.bin | tail -1
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm644 board-2.bin -t "$out/lib/firmware/ath11k/WCN6750/hw1.0"
    runHook postInstall
  '';

  meta = {
    description = "Fairphone 6 WCN6750 WLAN board data (5 GHz)";
    license = lib.licenses.unfree;
    platforms = lib.platforms.linux;
  };
}
