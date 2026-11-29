{
  fetchFromGitLab,
  libqmi-fp6,
  modemmanager,
}:
# ModemManager with GPS for the Fairphone 6 (SM7635 "gnss8" LOC engine).
# stock MM cannot use that engine at all:
# - 0002: the engine only serves clients registered as AFW (android
#   framework). MM started LOC unidentified -> REG_EVENTS INVALID_ARGUMENT,
#   START GENERAL_FAILURE. the patch registers events before start as an AFW
#   client (needs libqmi >= 1.39.1 -> libqmi-fp6).
# - 0003: the engine never emits NMEA (Set NMEA Types = NotSupported) while MM
#   derives location only from NMEA; the patch synthesizes $GPGGA/$GPRMC from
#   POSITION_REPORT indications.
# both by Jorijn van der Graaf (catcrafts), verified on the FP6, carried in
# forgejo.catcrafts.net/Catcrafts/fp6-img aports/temp/modemmanager on top of
# MM git 7f0bf17ab5 (1.25.95) - the same base used here. not upstream as of
# 2026-11-27.
#
# wired ONLY through networking.modemmanager.package (modules/gnss.nix), so
# NetworkManager / modemmanager-qt keep the stock libmm-glib (the D-Bus API is
# backwards compatible) and nothing else rebuilds.
(modemmanager.override {libqmi = libqmi-fp6;}).overrideAttrs (old: {
  version = "1.25.95-unstable-2026-10-05";
  src = fetchFromGitLab {
    domain = "gitlab.freedesktop.org";
    owner = "mobile-broadband";
    repo = "ModemManager";
    rev = "7f0bf17ab518cd78925cf7e53cc0d5c42f88b41a";
    hash = "sha256-HXi6Bn445ZuPj0Dlp9BO4LPXHRnSjML+d6v67HDOvF0=";
  };
  patches =
    (old.patches or [])
    ++ [
      ./0002-shared-qmi-unlock-AFW-gated-GNSS-engines.patch
      ./0003-shared-qmi-derive-location-from-position-reports.patch
    ];
  # the meson test suite runs as an install check; skip it for the dev snapshot
  # (slow under emulation, and not what this package is about)
  doInstallCheck = false;
})
