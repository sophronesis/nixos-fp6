{pkgs, ...}:
# Fairphone 6 internal audio, userspace half of kernel batch A1 (speakers).
let
  # stock ucm2 + the FP6 card profile. alsa-lib's share/alsa/ucm2 is a symlink
  # into alsa-ucm-conf, so an alsa-ucm-conf override would rebuild alsa-lib and
  # everything linked against it. point ALSA_CONFIG_UCM2 at a merged tree
  # instead - only the processes that parse UCM need to see it.
  ucm2 = pkgs.symlinkJoin {
    name = "alsa-ucm2-fp6";
    paths = [
      "${pkgs.alsa-ucm-conf}/share/alsa/ucm2"
      "${pkgs.fp6-audio}/share/alsa/ucm2"
    ];
  };
in {
  # topology + amp profile. the amps fetch their profile once at card init,
  # so it must be present at boot (no retry path in the driver)
  hardware.firmware = [pkgs.fp6-audio];

  # wireplumber's alsa monitor runs ACP, which reads the UCM verbs; pipewire
  # opens the PCMs; the shell variable is for alsaucm / speaker-test
  environment.variables.ALSA_CONFIG_UCM2 = "${ucm2}";
  systemd.user.services.wireplumber.environment.ALSA_CONFIG_UCM2 = "${ucm2}";
  systemd.user.services.pipewire.environment.ALSA_CONFIG_UCM2 = "${ucm2}";

  # bluetooth headsets: A2DP (music) works - an SBC test tone reached an
  # HD 350BT at the full SBC rate, user heard it (2026-11-30). headset mode
  # (HSP/HFP, SCO) is silent: the WCN6750 has moved zero SCO packets over HCI
  # since boot (hciconfig sco:0) - it sends call audio out its PCM wire to
  # the audio DSP instead, which nothing here picks up yet. wireplumber's
  # default flips a headset into that mode whenever anything records from
  # its mic (the default source becomes the headset's), which turned the
  # headset silent under every codec the user tried. keep it on A2DP until
  # SCO works.
  services.pipewire.wireplumber.extraConfig."51-fp6-bluetooth" = {
    "wireplumber.settings" = {
      "bluetooth.autoswitch-to-headset-profile" = false;
    };
  };

  # speaker-test / amixer / alsaucm for bring-up checks
  environment.systemPackages = [pkgs.alsa-utils];
}
