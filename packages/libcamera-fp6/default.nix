{
  lib,
  libcamera,
  fetchgit,
  libyuv,
}:
# libcamera for the Fairphone 6 cameras (batch C3 userspace, 2026-11-30):
# catcrafts' fork as shipped in fp6-img (aports/temp/libcamera, pkgver
# 0.8.0-r110) = upstream v0.8.0 + 20 patches:
# - 0001/0002: pmOS' soft-ISP output size limit and quad-Bayer CFA layout
#   (the IMX896 main sensor is quad-Bayer)
# - 0003-0006: camera sensor helpers + sensor properties for OV13B10 (the
#   ultra-wide) and IMX896 (main) - without them the soft ISP refuses the
#   sensor ("Failed to create camera sensor helper for ov13b10")
# - 0007-0014: soft-ISP focus control + contrast autofocus (DW9714 on the
#   ultra-wide, DW9784 on the main camera)
# - 0015-0020: AWB/AGC fixes
# plus the IMX896 soft-ISP tuning file. every file matches the sha512 in the
# fork's APKBUILD.
#
# used only where cameras are consumed (pipewire/wireplumber, the cam tools),
# never as a global overlay: that would rebuild everything linking libcamera.
libcamera.overrideAttrs (old: {
  version = "0.8.0-fp6";

  src = fetchgit {
    url = "https://git.libcamera.org/libcamera/libcamera.git";
    rev = "v0.8.0";
    hash = "sha256-HPQZEzxH1QqmNpMVvKeYl2o7rxfNNP+npCyzYHYyFP8=";
  };

  patches = lib.filesystem.listFilesRecursive ./patches;

  # 0.8.0 builds the virtual pipeline by default, which needs libyuv - without
  # a system one meson tries to fetch it as a cmake subproject (no network in
  # the sandbox; the first build died on "Dependency libjpeg not found")
  buildInputs = (old.buildInputs or []) ++ [libyuv];

  # nixpkgs' meson hook builds with auto_features=enabled, which turns every
  # feature option 0.8.0 added into a hard dependency. keep the ones the
  # fork's own build (fp6-img APKBUILD, plain auto) ends up without: no libdw
  # backtraces, no DNG output in the apps, no GPU soft ISP (EGL/GLES - new in
  # 0.8.0, catcrafts tested the CPU path), no JPEG/SDL output in `cam`
  mesonFlags =
    (old.mesonFlags or [])
    ++ [
      "-Dlibdw=disabled"
      "-Dapps-output-dng=disabled"
      "-Dsoftisp-gpu=disabled"
      "-Dcam-jpeg=disabled"
      "-Dcam-output-sdl2=disabled"
    ];

  postInstall =
    (old.postInstall or "")
    + ''
      # same place the fork's APKBUILD puts it
      install -Dm644 ${./imx896.yaml} $out/share/libcamera/ipa/softisp/imx896.yaml
    '';
})
