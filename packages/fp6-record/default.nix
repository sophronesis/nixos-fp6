{
  coreutils,
  gobject-introspection,
  gst_all_1,
  lib,
  libcamera-fp6,
  libssc-0_4,
  makeWrapper,
  python3,
  stdenvNoCC,
}:
# fp6-record NAME: accelerometer + gyroscope (ssccli), gps (ModemManager) and the back cameras
# (libcamerasrc -> iris h264 -> mkv, or jpeg per frame) into
# ./YYYYMMDD_HHMM_NAME/ until ctrl+c,
# all on CLOCK_MONOTONIC - a dataset recorder for navigation/VIO tests.
let
  pyEnv = python3.withPackages (ps: [ps.pygobject3 ps.gst-python]);
  gstPlugins = [
    gst_all_1.gstreamer.out # coreelements: queue
    gst_all_1.gst-plugins-base # videoconvert, appsink
    gst_all_1.gst-plugins-good # v4l2h264enc, matroskamux, capssetter, jpegenc
    gst_all_1.gst-plugins-bad # h264parse
    libcamera-fp6 # libcamerasrc
  ];
  typelibs = [gst_all_1.gstreamer gst_all_1.gst-plugins-base];
in
  stdenvNoCC.mkDerivation {
    pname = "fp6-record";
    version = "0.3";

    src = ./.;

    nativeBuildInputs = [makeWrapper];

    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 fp6-record.py "$out/bin/fp6-record"
      substituteInPlace "$out/bin/fp6-record" \
        --replace-fail "#!/usr/bin/env python3" "#!${pyEnv}/bin/python3"
      wrapProgram "$out/bin/fp6-record" \
        --set FP6_RECORD_SSCCLI "${libssc-0_4}/bin/ssccli" \
        --prefix PATH : "${lib.makeBinPath [coreutils]}" \
        --prefix GI_TYPELIB_PATH : "${lib.makeSearchPathOutput "out" "lib/girepository-1.0" (typelibs ++ [gobject-introspection])}" \
        --set GST_PLUGIN_SYSTEM_PATH_1_0 "${lib.makeSearchPathOutput "lib" "lib/gstreamer-1.0" gstPlugins}"
      runHook postInstall
    '';

    meta = {
      description = "Record FP6 accel, gyro, camera video and gps on one clock until ctrl+c";
      license = lib.licenses.mit;
      mainProgram = "fp6-record";
      platforms = lib.platforms.linux;
    };
  }
