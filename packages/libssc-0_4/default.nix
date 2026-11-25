{
  fetchFromCodeberg,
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

  src = fetchFromCodeberg {
    owner = "DylanVanAssche";
    repo = "libssc";
    rev = "v0.4.4";
    hash = "sha256-C9A0NtkGztSJQIkv4diGAPhZMUiIUszRNYif2yZL8nI=";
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
