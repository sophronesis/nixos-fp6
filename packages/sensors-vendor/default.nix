{
  lib,
  stdenvNoCC,
}:
# The ADSP sensor stack requests the ANDROID vendor sensor files by their
# absolute paths (hexagonrpcd resolves every requested path under its -R
# root, see hexagonrpc apps_std.c):
#   /vendor/etc/sensors/sns_reg_config   (registry config)
#   /vendor/etc/sensors/hals.conf
#   /vendor/etc/sensors/config/*.json    (per-sensor configs + json.lst)
#
# These are the authentic files from the FP6 android vendor image (super
# dynamic partition, vendor_a, android 16.115 QREL), extracted on-device
# 2026-11-25 via lpunpack + read-only mount. Several of the FairBlobs
# hexagonfs copies DIFFER in content - the running android uses THESE with
# working sensors, so they win.
#
# Note: oemconfig.so does NOT exist anywhere on the device (verified across
# vendor/odm/persist/dsp/system/product/system_ext + all CoW deltas,
# 2026-11-25). "Could not open oemconfig.so" is a non-fatal warning: the
# pre-parsed sensor registry on the persist partition replaces its
# functionality (confirmed by the working Surface-Pro-11 SSC port).
stdenvNoCC.mkDerivation {
  pname = "fp6-vendor-sensors";
  version = "16.115";

  src = ./files;
  dontUnpack = true;
  dontBuild = true;

  installPhase = ''
    mkdir -p $out/share/fp6-vendor-sensors
    cp -r $src/. $out/share/fp6-vendor-sensors/
  '';

  meta = {
    description = "FP6 android vendor sensor config files for the ADSP hexagonfs";
    platforms = lib.platforms.linux;
  };
}
