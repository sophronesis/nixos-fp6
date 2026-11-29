{
  fetchFromGitLab,
  libqmi,
}:
# libqmi git main for the FP6 GPS fix. catcrafts' ModemManager patch for the
# SM7635 gnss8 engine (packages/modemmanager-fp6) needs the LOC Register
# Events "client identification" TLVs, added upstream in 532de37e84da
# (2026-07-28, 1.39.1-dev). no release has them yet (latest 1.38.0) and the
# pinned nixpkgs ships 1.36.0.
#
# a NEW attribute on purpose: overriding the global libqmi would rebuild
# libssc-0_4 (qmi-glib), ModemManager's consumers, fwupd, ... - this one is
# only used by modemmanager-fp6 and the gnss unlock oneshot (modules/gnss.nix).
libqmi.overrideAttrs (old: {
  version = "1.39.1-unstable-2026-11-14";
  src = fetchFromGitLab {
    domain = "gitlab.freedesktop.org";
    owner = "mobile-broadband";
    repo = "libqmi";
    rev = "1cad48593c8335b9b18992f97bf5320b110a112a"; # main, 36 commits past 532de37
    hash = "sha256-sa4+h6JrjLn4BsOaQ5FHeTAxx9eWjvdwPLx0Ly3o8fc=";
  };
  # main moved its API docs from gtk-doc to gi-docgen, so nixpkgs' -Dgtk_doc=true
  # (tied to introspection there) now fails at configure ("gi-docgen not found").
  # no docs needed on the phone: switch them off and drop the devdoc output.
  mesonFlags = map (f:
    if f == "-Dgtk_doc=true"
    then "-Dgtk_doc=false"
    else f)
  old.mesonFlags;
  outputs = builtins.filter (o: o != "devdoc") old.outputs;
})
