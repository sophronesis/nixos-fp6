# FP6 hardware bring-up packages. The sensor stack below (hexagonrpcd +
# libssc + the SSC-enabled iio-sensor-proxy) is the nixos port of the
# postmarketOS sensor enablement for this device:
#   - provenance: nura wiki https://wiki.nura.eco/wiki/Fairphone_(Gen._6)_(fairphone-fp6)
#     ("Sensors enablement in progress") and the packaging MRs
#     https://gitlab.nura.eco/nura/pmaports/-/merge_requests/7405 (fp6 sensors,
#     userspace + hexagonfs firmware) and 9988 (hexagonrpc sensor support)
#   - the FP6 sensors live on the Qualcomm ADSP sensor core; the open stack
#     is libssc/hexagonrpcd over fastrpc - no I2C sensor drivers involved
#   - alpine packaging reference: community/hexagonrpcd, community/libssc,
#     community/iio-sensor-proxy (built with libssc-dev) in alpine aports
final: prev: {
  pil-squasher = final.callPackage ../../packages/pil-squasher {};
  firmware-fairphone-fp6 = final.callPackage ../../packages/firmware {};
  kernel-fairphone-fp6 = final.callPackage ../../packages/kernel {};
  pd-mapper = final.callPackage ../../packages/qrtr/pd-mapper.nix {};
  qmic = final.callPackage ../../packages/qrtr/qmic.nix {};
  qrtr = final.callPackage ../../packages/qrtr/qrtr.nix {};
  rmtfs = final.callPackage ../../packages/qrtr/rmtfs.nix {};
  tqftpserv = final.callPackage ../../packages/qrtr/tqftpserv.nix {};
  bootmac = final.callPackage ../../packages/bootmac {};
  # hexagonrpcd = not yet in nixpkgs; libssc + iio-sensor-proxy (3.9,
  # SSC-enabled) already ship in nixpkgs - see the sensor provenance above
  hexagonrpcd = final.callPackage ../../packages/hexagonrpc {};
}
