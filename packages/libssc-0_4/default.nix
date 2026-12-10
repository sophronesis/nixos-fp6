{
  fetchFromGitHub,
  glib,
  lib,
  libgudev,
  libqmi,
  meson,
  ninja,
  pkg-config,
  protobuf,
  protobufc,
  stdenv,
}:
stdenv.mkDerivation {
  pname = "libssc";
  version = "0.4.4";

  # patched with pressure sensor support (the FP6's LPS22DF barometer:
  # DSP registers + factory-calibrates it, but libssc had no pressure
  # client - verified live 2026-11-25, streams ~1000 hPa). branch
  # 'pressure' @ 73405a9 on top of upstream master 033e2a3; upstream
  # contribution pending (codeberg MR to DylanVanAssche/libssc).
  src = fetchFromGitHub {
    owner = "sophronesis";
    repo = "libssc";
    rev = "73405a9937983398df699d4407daf8c0a68eef56";
    hash = "sha256-NFF4qqkq1KhA5TGN8LjSmL1yhki2NBMTZTgA/pBvjSQ=";
  };

  # gyroscope (2026-12-01): the TDK icm4x6xx gyro already streams through
  # the gyroscope class, but every sensor ran at the first rate it
  # advertises (12.5 Hz on the icm4x6xx accel + gyro, which offer 12.5-500
  # Hz). 0001 makes the sample-rate property writable (picks the
  # nearest advertised rate at or above the request), 0002 adds
  # `ssccli --rate`, lists the gyroscope in --help and labels it rad/s.
  # local commits on top of the 'pressure' branch, not pushed to the fork.
  patches = [
    ./patches/0001-sensor-keep-the-advertised-sample-rates-and-let-clie.patch
    ./patches/0002-cli-add-rate-list-the-gyroscope-report-it-in-rad-s.patch
  ];

  # protoc: libssc generates SSC protocol code from its .proto files at build
  nativeBuildInputs = [meson ninja pkg-config protobuf];
  buildInputs = [glib libgudev protobufc];
  # libssc.pc Requires qmi-glib - consumers (iio-sensor-proxy) need it on
  # their pkg-config path or meson dies with "Package 'qmi-glib' not found"
  propagatedBuildInputs = [libqmi];

  meta = {
    description = "Library to expose Qualcomm Sensor Core sensors";
    homepage = "https://codeberg.org/DylanVanAssche/libssc";
    license = lib.licenses.gpl3Plus;
    platforms = lib.platforms.linux;
  };
}
