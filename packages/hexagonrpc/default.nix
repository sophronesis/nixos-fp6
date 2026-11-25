{
  fetchFromGitHub,
  glib,
  lib,
  meson,
  ninja,
  stdenv,
}:
stdenv.mkDerivation {
  pname = "hexagonrpcd";
  version = "0.4.0";

  src = fetchFromGitHub {
    owner = "linux-msm";
    repo = "hexagonrpc";
    rev = "v0.4.0";
    hash = "sha256-OC6wXBCIW4XznWG0zzxRK3BzWMVK2Jq/gTL36sJV1PE=";
  };

  nativeBuildInputs = [meson ninja];
  buildInputs = [glib];

  meta = {
    description = "Qualcomm HexagonFS daemon";
    homepage = "https://github.com/linux-msm/hexagonrpc";
    license = lib.licenses.gpl3Plus;
    platforms = lib.platforms.linux;
  };
}
