{pkgs, ...}:
# Fairphone 6 GPS (modem GNSS, SM7635 "gnss8" LOC engine).
# stock ModemManager cannot start this engine - see packages/modemmanager-fp6
# for catcrafts' two patches (AFW client identity + NMEA synthesis from position
# reports). no kernel change: this is userspace only.
{
  # the patched daemon (+ mmcli, dbus/polkit/udev data). NetworkManager and
  # modemmanager-qt keep the stock libmm-glib - the D-Bus API is compatible.
  networking.modemmanager.package = pkgs.modemmanager-fp6;

  # catcrafts runs the same at boot (fp6-img modem-gnss.service): lock only
  # network-initiated (MT) sessions so mobile-initiated fixes are allowed. the
  # LOC service may not be up yet right after boot -> retry. (his unit also
  # sets the NMEA types, which this engine rejects as NotSupported - skipped.)
  systemd.services.fp6-gnss-unlock = {
    description = "FP6: allow mobile-initiated GNSS sessions (QMI LOC engine lock)";
    after = ["ModemManager.service" "modem-rproc-start.service"];
    wants = ["ModemManager.service"];
    wantedBy = ["multi-user.target"];
    startLimitIntervalSec = 900;
    startLimitBurst = 20;
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.libqmi-fp6}/bin/qmicli -d qrtr://0 --loc-set-engine-lock=mt";
      Restart = "on-failure";
      RestartSec = 30;
    };
  };

  # location for apps: geoclue's modem source asks ModemManager for gps-nmea
  # on demand (so the GNSS engine only runs while something wants a fix).
  # wifi/cell lookups need an online location service (Mozilla's is gone) - off.
  services.geoclue2 = {
    enable = true;
    enableModemGPS = true;
    enable3G = false;
    enableCDMA = false;
    enableWifi = false;
    enableNmea = false; # network NMEA (avahi) source, unrelated to the modem
  };
}
