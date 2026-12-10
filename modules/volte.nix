# VoLTE: catcrafts' imsd, the whole IMS client in userspace (2026-12-02).
#
# imsd brings up the "ims" PDN through ModemManager (ims-pdn-up.sh, a second
# multiplexed bearer next to the data one on rmnet_ipa0), registers over SIP
# with IPsec security associations it installs via `ip xfrm` - which is why
# kernel batch K1 turns on XFRM_USER + INET_ESP + INET6_ESP - and plays call
# audio through the session's pipewire (pw-play/pw-record). verified upstream
# on the FP6 at linux 7.1.2 with Telekom DE among others.
#
# calls in plasma mobile go through imsd-dialerd (autostarted in the session,
# in place of plasma-dialer's modem-daemon); see packages/imsd for why the
# daemon ships as release binaries with a bundled musl runtime.
{
  config,
  pkgs,
  ...
}: let
  imsd = pkgs.imsd-fp6;
in {
  # dbus policy (system bus name net.catcrafts.IMS1), polkit actions
  # (Voice/Messaging for the active local session) and the dialerd autostart
  environment.systemPackages = [imsd];
  services.dbus.packages = [imsd];

  # the P-CSCF, by hand. on nixos the ims PDN comes up but Telekom DE's PCO
  # carries no P-CSCF list ("pco-requested 0"), so imsd had nothing to
  # register to. android's IMS stack on the same SIM/APN gets two from the
  # network (`dumpsys connectivity`, ims network on rmnet_data1, 2026-12-04):
  #   PcscfAddresses: 2a01:598:401:3002::11, 2a01:598:408:3002::4
  #   DnsAddresses:   2a01:598:7ff:0:10:74:210:210, ...:211
  # imsd takes exactly one bare IPv6 address here (ims-pdn-up.sh rejects a
  # list); it wins over discovery and ims-pdn-up.sh routes it via the PDN.
  # if registration stops working, re-read the list on android - operators
  # do rotate these.
  environment.etc."imsd.env".text = ''
    PCSCF=2a01:598:401:3002::11
  '';

  # the imsd binary has this path compiled in
  systemd.tmpfiles.rules = [
    "L+ /usr/libexec/imsd-media - - - - ${imsd}/libexec/imsd/imsd-media"
  ];

  # upstream's imsd.service (packaging/imsd.service, 1.2.5), with store paths
  systemd.services.imsd = {
    description = "Userspace IMS/VoLTE daemon (SIP register + calls over the ims PDN)";
    after = ["ModemManager.service" "network.target"];
    wants = ["ModemManager.service"];
    wantedBy = ["multi-user.target"];
    # what the bring-up scripts and imsd itself run: ip/xfrm, mmcli, the
    # same qmicli build ModemManager uses, pw-play/pw-record for call audio
    path = with pkgs; [
      iproute2
      gnused
      gnugrep
      gawk
      coreutils
      nftables
      systemd
      pipewire
      libqmi-fp6
      config.networking.modemmanager.package
    ];
    serviceConfig = {
      Type = "simple";
      # the ims PDN first: waits for the modem + network registration and is
      # idempotent; worst case ~14 min, hence TimeoutStartSec
      ExecStartPre = [
        "${imsd}/libexec/imsd/ims-pdn-up.sh"
        "-${imsd}/libexec/imsd/imsd-handover.sh"
      ];
      TimeoutStartSec = 900;
      # /run/imsd.env: written by ims-pdn-up.sh (DEV, LOCAL, the P-CSCF list
      # from the PDN's PCO). /etc/imsd.env: optional overrides (PCSCF=, ...)
      EnvironmentFile = ["-/run/imsd.env" "-/etc/imsd.env"];
      StateDirectory = "imsd";
      StateDirectoryMode = "0700";
      ExecStart = "${imsd}/bin/imsd";
      Restart = "on-failure";
      RestartSec = 120;
      KillMode = "mixed";
      TimeoutStopSec = 10;
    };
  };
}
