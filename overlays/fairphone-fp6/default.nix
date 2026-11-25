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
  hexagonrpcd = final.callPackage ../../packages/hexagonrpc {};
  libssc = final.callPackage ../../packages/libssc {};

  # iio-sensor-proxy 3.9 with the Qualcomm SSC backend (libssc) enabled:
  # this is how the FP6 sensors (accel/light/prox on the ADSP sensor core)
  # surface as IIO devices. ssc-support merged upstream in 3.9.
  iio-sensor-proxy = prev.iio-sensor-proxy.overrideAttrs (old: rec {
    version = "3.9";
    src = final.fetchzip {
      url = "https://gitlab.freedesktop.org/hadess/iio-sensor-proxy/-/archive/${version}/iio-sensor-proxy-${version}.tar.gz";
      hash = "sha256-2N/4Fp6QtAhgEzX9cHEDJhFtRsyrtZ80I2jdHdeEmxA=";
    };
    buildInputs = (old.buildInputs or []) ++ [final.libssc];
    mesonFlags = (old.mesonFlags or []) ++ ["-Dssc-support=enabled"];
  });
}
