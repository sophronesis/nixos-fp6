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
