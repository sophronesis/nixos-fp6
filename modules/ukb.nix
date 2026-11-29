{
  config,
  lib,
  pkgs,
  ...
}:
# fp6-ukb: Unexpected-Keyboard-style on-screen keyboard with Ctrl/Alt/Meta and
# EN/UA/RU layouts (packages/fp6-ukb). by default it is KWin's input method,
# the slot maliit had: KWin starts it and shows its panel for every focused
# text field, the lock screen included. inputMethod = false brings maliit back,
# with fp6-ukb as an extra keyboard toggled from its launcher.
let
  cfg = config.nixos-fairphone-fp6.ukb;

  # the logged-in user may create uinput devices - fp6-ukb types through one
  # (KWin has no zwp_virtual_keyboard_v1). uaccess = a logind ACL for whoever
  # holds the seat, no group or re-login needed. must sort before
  # 73-seat-late.rules, which is where uaccess turns into the ACL.
  uinputRule = pkgs.writeTextFile {
    name = "fp6-ukb-uinput-udev-rule";
    destination = "/etc/udev/rules.d/70-fp6-ukb-uinput.rules";
    text = ''
      KERNEL=="uinput", SUBSYSTEM=="misc", TAG+="uaccess", OPTIONS+="static_node=uinput"
    '';
  };

  # maliit's own desktop file says a bare "Exec=maliit-keyboard", and KWin's
  # session-start launch of that failed silently on 2026-11-24 even with the
  # binary in PATH - KWin needs an absolute Exec
  maliitDesktop = pkgs.writeText "maliit-keyboard-absolute.desktop" ''
    [Desktop Entry]
    Exec=${pkgs.maliit-keyboard}/bin/maliit-keyboard
    Name=Maliit Keyboard
    Type=Application
  '';
in {
  options.nixos-fairphone-fp6.ukb = {
    inputMethod = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Make fp6-ukb KWin's input method (the on-screen keyboard KWin starts,
        docks and shows for focused text fields, on the lock screen too).
        false = maliit, and fp6-ukb is an extra keyboard behind its launcher.
      '';
    };
    vibrateMs = lib.mkOption {
      type = lib.types.ints.unsigned;
      default = 25;
      description = ''
        Tactile feedback: length in ms of the buzz on every key press, on the
        haptics motor (FP6: AW86938 via the aw86927 driver). 0 = off. a
        ~/.config/fp6-ukb/config.ini ([fp6-ukb] vibrate_ms = ...) overrides it
        per user without a rebuild; the keyboard reads it when it starts.
      '';
    };
    vibrateStrength = lib.mkOption {
      type = lib.types.ints.between 1 100;
      default = 100;
      description = "Tactile feedback strength, percent of the motor's maximum.";
    };
  };

  config = {
    environment.systemPackages = [pkgs.fp6-ukb];
    services.udev.packages = [uinputRule];

    # KWin keyboard layouts the swipe keyboard switches between: its key codes
    # only mean ЙЦУКЕН letters while KWin's active layout is ua / ru. system-wide
    # default; a ~/.config/kxkbrc written by the keyboard KCM overrides it.
    environment.etc."xdg/kxkbrc".text = ''
      [Layout]
      LayoutList=us,ua,ru
      Use=true
    '';

    # system-wide keyboard settings (read at start, see fp6-ukb.py setting())
    environment.etc."xdg/fp6-ukb/config.ini".text = ''
      [fp6-ukb]
      vibrate_ms = ${toString cfg.vibrateMs}
      vibrate_strength = ${toString cfg.vibrateStrength}
    '';

    # the input method. immutable ([$i]): plasma-mobile's envmanager writes its
    # own InputMethod (org.kde.plasma.keyboard, not in nixpkgs) into
    # ~/.config/plasma-mobile/kwinrc, an XDG_CONFIG_DIRS entry that outranks
    # /etc/xdg, and any ~/.config/kwinrc line beats both (a hand-made
    # maliit-abs.desktop override sat there 2026-11-24..28). only an
    # immutable system key holds against all of them. without a working input
    # method there is no keyboard on the lock screen at all.
    environment.etc."xdg/kwinrc".text = ''
      [Wayland]
      InputMethod[$i]=${
        if cfg.inputMethod
        then "${pkgs.fp6-ukb}/share/applications/dev.fp6.ukb.im.desktop"
        else maliitDesktop
      }
    '';

    # maliit mode only: fp6-ukb idles hidden in the session and its launcher
    # toggles it (as input method, KWin starts and restarts it instead)
    systemd.user.services.fp6-ukb = lib.mkIf (!cfg.inputMethod) {
      description = "fp6-ukb swipe keyboard (hidden until toggled)";
      wantedBy = ["graphical-session.target"];
      partOf = ["graphical-session.target"];
      after = ["graphical-session.target"];
      environment.FP6_UKB_START_HIDDEN = "1";
      serviceConfig = {
        ExecStart = "${pkgs.fp6-ukb}/bin/fp6-ukb";
        Restart = "on-failure";
        RestartSec = 3;
      };
    };
  };
}
