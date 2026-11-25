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

  # write-capable branch: the ADSP sensors PD re-parses its registry at
  # attach and NEEDS to write it; stock 0.4.0 refuses -> PD aborts -> zero
  # sensors (upstream linux-msm/hexagonrpc issues #19 [Milos, our SoC] and
  # #29). this branch (z3ntu, alpine maintainer) adds apps_std_fwrite +
  # extended-method dispatch, and predates the interp4-only rework so it
  # stays protocol-compatible with our firmware.
  src = fetchFromGitHub {
    owner = "z3ntu";
    repo = "hexagonrpc";
    rev = "9f987970f9bc3e72081b7966a1f4e766ce6af6f7";
    hash = "sha256-7WJ1PdD/qVatXKwogro3ZoD4cJlwyL1HtJ6a62RuTBQ=";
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
