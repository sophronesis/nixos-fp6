{
  gobject-introspection,
  gtk4,
  gtk4-layer-shell,
  lib,
  libxkbcommon,
  pango,
  python3,
  stdenvNoCC,
  wrapGAppsHook4,
}:
# fp6-ukb: Unexpected-Keyboard-style on-screen keyboard - KWin input method
# (input panel) or a plain layer-shell panel, uinput output (see fp6-ukb.py).
# layouts are Unexpected Keyboard's own XML (GPL-3.0,
# github.com/Julow/Unexpected-Keyboard).
let
  pyEnv = python3.withPackages (ps: [ps.pygobject3 ps.pycairo ps.evdev]);
in
  stdenvNoCC.mkDerivation {
    pname = "fp6-ukb";
    version = "0.1";

    src = ./.;

    nativeBuildInputs = [gobject-introspection wrapGAppsHook4];
    buildInputs = [gtk4 gtk4-layer-shell pango];

    dontConfigure = true;
    dontBuild = true;

    installPhase = ''
      runHook preInstall
      install -Dm644 layouts/*.xml -t "$out/share/fp6-ukb/layouts/"
      install -Dm755 fp6-ukb.py "$out/bin/fp6-ukb"
      substituteInPlace "$out/bin/fp6-ukb" \
        --replace-fail "#!/usr/bin/env python3" "#!${pyEnv}/bin/python3"
      install -Dm644 dev.fp6.ukb.desktop -t "$out/share/applications/"
      # the KWin input-method entry (modules/ukb.nix points kwinrc at it):
      # absolute Exec - KWin's session-start launch of a bare name failed
      # silently on 2026-11-24 - and hidden from the app grid
      substitute dev.fp6.ukb.im.desktop "$out/share/applications/dev.fp6.ukb.im.desktop" \
        --subst-var out
      runHook postInstall
    '';

    # gtk4-layer-shell must be loaded before libwayland-client, which a python
    # entry point can only guarantee through LD_PRELOAD
    preFixup = ''
      gappsWrapperArgs+=(
        --set LD_PRELOAD "${gtk4-layer-shell}/lib/libgtk4-layer-shell.so"
        --set-default FP6_UKB_LAYOUTS "$out/share/fp6-ukb/layouts"
        --set-default FP6_UKB_LIBXKBCOMMON "${libxkbcommon}/lib/libxkbcommon.so.0"
      )
    '';

    meta = {
      description = "Unexpected-Keyboard-style swipe keyboard for KWin (input method + uinput)";
      license = lib.licenses.gpl3Only;
      mainProgram = "fp6-ukb";
      platforms = lib.platforms.linux;
    };
  }
