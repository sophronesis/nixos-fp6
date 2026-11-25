{
  fetchFromCodeberg,
  glib,
  lib,
  libgudev,
  libqmi,
  meson,
  ninja,
  pkg-config,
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

  nativeBuildInputs = [meson ninja pkg-config];
  buildInputs = [glib libgudev libqmi protobufc];

  meta = {
    description = "Library to expose Qualcomm Sensor Core sensors";
    homepage = "https://codeberg.org/DylanVanAssche/libssc";
    license = lib.licenses.gpl3Plus;
    platforms = lib.platforms.linux;
  };
}
