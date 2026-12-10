{pkgs, ...}:
# Fairphone 6 cameras, userspace half of kernel batch C3 (2026-11-30).
#
# kernel: ultra-wide OV13B10 (D-PHY, batch C1/C2), main IMX896 (C-PHY) + DW9784
# OIS/AF, front S5KKD1SP as a MIPI CCS device. all three deliver raw Bayer;
# libcamera's simple pipeline + soft ISP turns that into images, which needs
# the sensor helpers/properties/tuning of packages/libcamera-fp6.
#
# libcamera-fp6 reaches the places that open cameras - pipewire's libcamera
# SPA plugin (what wireplumber exposes as camera nodes, and what portal apps
# like Snapshot use) and the cam/gstreamer tools - and nothing else: a global
# libcamera overlay would rebuild everything linking it.
let
  libcamera = pkgs.libcamera-fp6;
in {
  # pipewire 1.6.2's libcamera plugin predates libcamera 0.8 (renamed
  # Location* properties, libcamera::Span gone). three upstream pipewire
  # commits fix it: 7bc41112 (std::span), d7461789 (include), 54f2f51f (0.8
  # compatibility), plus 0004 including libcamera/version.h, which that
  # switch needs on 1.6.2. drop them once nixpkgs ships a pipewire that has them.
  services.pipewire.package = (pkgs.pipewire.override {inherit libcamera;}).overrideAttrs (old: {
    patches = (old.patches or []) ++ pkgs.lib.filesystem.listFilesRecursive ../packages/libcamera-fp6/pipewire;
  });

  environment.systemPackages = [
    # `cam -l`, `cam -c1 --capture=10 --file=...`, and the libcamerasrc
    # gstreamer element (lib/gstreamer-1.0) for gst-launch tests
    libcamera
    # GNOME Camera: GTK4/libadwaita, adapts to the phone screen, takes the
    # cameras from pipewire through the camera portal
    pkgs.snapshot
    # `fp6-record NAME`: accel + gyro + camera frames into
    # ./YYYYMMDD_HHMM_NAME/ until ctrl+c (navigation test datasets)
    pkgs.fp6-record
  ];
}
