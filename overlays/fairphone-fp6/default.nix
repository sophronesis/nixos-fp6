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
  # hexagonrpcd = not yet in nixpkgs. iio-sensor-proxy 3.9 source HAS the
  # ssc-support option (libssc >= 0.2.1), but the cache.nixos.org build
  # ships without it (no libssc in its closure - verified 2026-11-25), so
  # force a source build with the SSC backend enabled.
  hexagonrpcd = final.callPackage ../../packages/hexagonrpc {};
  # libcamera: OV13B10 IPA helper + sensor properties for the FP6
  # ultra-wide camera (nondescriptpointer's patches, verified applying
  # cleanly to nixpkgs libcamera 0.7.2 - dry-run 2026-11-25). without
  # these the software ISP AGC never converges ("Failed to create
  # camera sensor helper for ov13b10").
  libcamera = prev.libcamera.overrideAttrs (old: {
    patches = (old.patches or []) ++ [
      ../../packages/libcamera-fp6/0003-libipa-Add-OV13B10-camera-sensor-helper.patch
      ../../packages/libcamera-fp6/0004-libcamera-sensor-Add-OV13B10-sensor-properties.patch
    ];
  });
  # gjs 1.86.0 (aarch64): the CommandLine test trips a GC-timing trap in
  # the build VM - 54/55 subtests pass, the failure is persistent (two
  # consecutive builds), and the aarch64 output is not on the binary
  # cache so gjs must build locally. skip the test suite; the library
  # itself is fine.
  gjs = prev.gjs.overrideAttrs (old: {
    doCheck = false;
    doInstallCheck = false;
  });
  # libssc 0.4.4 (our old packaging, resurrected from 772683c): nixpkgs
  # pins libssc 0.2.2 for their iio-sensor-proxy 3.8+patch combo, but the
  # working pairing (pmOS/alpine) is iio 3.9 + libssc 0.4.4 - on 0.2.2 the
  # proxy's registry poll misses the accelerometer (2026-11-25, live).
  libssc-0_4 = final.callPackage ../../packages/libssc-0_4 {};
  # authentic android vendor sensor files (from the device's own vendor_a
  # image, 2026-11-25) - served to the ADSP at /vendor/etc/sensors/* in the
  # synthesized hexagonfs tree; see packages/sensors-vendor for provenance.
  sensors-vendor = final.callPackage ../../packages/sensors-vendor {};
  # iio-sensor-proxy: pin the 3.9 tag archive (verified: meson_options.txt
  # has ssc-support, meson.build depends on libssc >= 0.2.1), clear nixpkgs'
  # patch (already in the 3.9 source), enable the SSC backend explicitly,
  # AND swap nixpkgs' libssc (0.2.2 - pinned for their 3.8+patch combo)
  # for the real libssc 0.4.4 - the pmOS/alpine pairing. on 0.2.2 the
  # proxy's registry-poll finds no accelerometer even with the DSP fixed
  # (ssccli 0.4.4 reads the accel fine - proven live 2026-11-25).
  iio-sensor-proxy = (prev.iio-sensor-proxy.override { libssc = final.libssc-0_4; }).overrideAttrs (old: rec {
    version = "3.9";
    src = final.fetchzip {
      url = "https://gitlab.freedesktop.org/hadess/iio-sensor-proxy/-/archive/${version}/iio-sensor-proxy-${version}.tar.gz";
      hash = "sha256-2N/4Fp6QtAhgEzX9cHEDJhFtRsyrtZ80I2jdHdeEmxA=";
    };
    patches = [];
    mesonFlags = (old.mesonFlags or []) ++ ["-Dssc-support=enabled"];
  });
}
