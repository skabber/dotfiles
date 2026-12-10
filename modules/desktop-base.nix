# Shared desktop base: SDDM greeter (astronaut theme), GNOME + COSMIC sessions, PipeWire, Wayland
{ config, pkgs, lib, ... }:

let
  # GNOME's module (below) turns IBus on for every host, and nixpkgs' XDG
  # autostart entry for it is exempted from GNOME and KDE only. Every other
  # Wayland session offered here (Pond's niri, Hyprland, COSMIC) therefore
  # starts ibus-daemon with its GTK panel, which outside GNOME/KDE greets
  # every login with an "IBus Notification — IBus should be called from the
  # desktop session" (ibus 1.5.34 ui/gtk3/panel.vala check_wayland: it wants
  # the input-method-v2 frontend instead). XIM plus the GTK/Qt IM modules
  # over D-Bus is the setup that works in those sessions, so keep the daemon
  # but run it without the panel, which is all the message is about.
  imcfg = config.i18n.inputMethod;
  ibusEnabled = imcfg.enable && imcfg.type == "ibus";
  imDesktops = lib.concatStringsSep ":" [
    "niri"
    "Hyprland"
    "COSMIC"
  ];
  # systemd-xdg-autostart-condition ONLY_SHOW_IN NOT_SHOW_IN: exits 1 when
  # XDG_CURRENT_DESKTOP (exported to the user manager by niri-session, uwsm,
  # hyprland.lua and start-cosmic alike) matches either list.
  imCondition = "${config.systemd.package}/lib/systemd/systemd-xdg-autostart-condition";
in
{
  imports = [ ./pond.nix ];

  programs.gdk-pixbuf.modulePackages = [
    pkgs.librsvg
    pkgs.webp-pixbuf-loader
    pkgs.libheif.lib
  ];

  # programs.gdk-pixbuf.modulePackages generates a merged loaders.cache and
  # exposes it via environment.sessionVariables, but wrapGAppsHook bakes
  # GDK_PIXBUF_MODULE_FILE into each app's binary wrapper at build time —
  # using whichever cache the gdk-pixbuf setup-hook finds longest (librsvg's
  # internal cache wins, which lacks webp/heif). Override sushi so its build
  # sees the full merged cache and bakes the correct path into the wrapper.
  nixpkgs.overlays = [
    (final: prev: {
      gdkPixbufLoadersCache = prev.gnome._gdkPixbufCacheBuilder_DO_NOT_USE {
        extraLoaders = [ prev.librsvg prev.webp-pixbuf-loader prev.libheif.lib ];
      };

      sushi = prev.sushi.overrideAttrs (_: {
        GDK_PIXBUF_MODULE_FILE = final.gdkPixbufLoadersCache;
      });
    })
  ];

  # GNOME Shell creates its Power Mode quick-settings toggle once at session
  # start with no retry. ppd 0.30 is dbus-activated only and ordered after
  # multi-user/display-manager, so on slow boots the activation times out and
  # the toggle never appears. Start it eagerly at boot instead.
  systemd.services.power-profiles-daemon = {
    after = lib.mkForce [ "dbus.socket" ];
    wantedBy = [ "multi-user.target" ];
  };

  services.xserver.enable = true;

  # chili is Qt Quick Controls 1 (Qt5-only); nixpkgs' sddm is Qt6 now, so use
  # astronaut — the closest actively-maintained equivalent. Its QML deps must
  # go in extraPackages so the greeter wrapper can resolve them.
  services.displayManager.sddm = {
    enable = true;
    theme = "sddm-astronaut-theme";
    extraPackages = with pkgs.kdePackages; [
      qtmultimedia
      qtvirtualkeyboard
    ];
  };

  # Either password or fingerprint at the greeter, without pam_fprintd's
  # ~30s finger-wait blocking password logins: NixOS orders pam_fprintd before
  # pam_unix, so override sddm's auth stack to check the password first and
  # only fall back to a swipe on empty/wrong password. Swipe by logging in
  # with an empty password; a typo falls to the swipe as well and pays one
  # fprintd timeout before the retry. TTY logins stay password-only.
  # pam_gnome_keyring must only be handed a password pam_unix has verified. It
  # passes every password it is given to gnome-keyring, which keeps the one
  # that failed to unlock the login keyring for its "fixed login keyring
  # password to match login password" heuristic: the next manual keyring
  # unlock re-keys the keyring to it. With the keyring line ahead of the
  # biometrics, a typo followed by a fingerprint login re-keyed the keyring to
  # the typo, locking the real password out. So pam_unix prompts first: its
  # success jumps over the biometric lines to the keyring, its failure is
  # ignored and falls through to them, and the requisite deny ends the stack
  # there. pam_gnome_keyring's auth phase always returns PAM_SERVICE_ERR (it
  # only stashes the password for open session), and libpam's verdict is the
  # last module's status, so a pam_permit closes the jump target.
  # immurok (hosts with the module enabled) takes the swipe slot ahead of
  # fprintd: empty-password submit → device blinks 30s → touch to log in.
  # timeout=30 matches the firmware gate; the module fails fast (falls
  # through to password) when the daemon is unreachable at boot.
  security.pam.services.login.fprintAuth = false;
  security.pam.services.sddm.text = lib.mkForce (
    let
      immurok = config.services ? immurok && config.services.immurok.enable;
      biometrics = lib.optionalString immurok ''
        auth      sufficient  ${config.services.immurok.package}/lib/security/pam_immurok.so timeout=30
      '' + ''
        auth      sufficient  ${pkgs.fprintd}/lib/security/pam_fprintd.so
      '';
    in
    ''
      auth      [success=${if immurok then "3" else "2"} default=ignore] ${pkgs.pam}/lib/security/pam_unix.so nullok
    '' + biometrics + ''
      auth      requisite   ${pkgs.pam}/lib/security/pam_deny.so
      auth      optional    ${pkgs.gnome-keyring}/lib/security/pam_gnome_keyring.so
      auth      required    ${pkgs.pam}/lib/security/pam_permit.so
      account   include     login
      password  substack    login
      session   include     login
    ''
  );

  # fprintd keeps the reader marked open when a close is caught by the suspend
  # (the Goodix driver's USB transaction never completes, and libfprint only
  # clears the flag once a close finishes), after which every Claim fails with
  # "The device has already been opened" until the daemon restarts: Pond's lock
  # screen gives up with "Fingerprint reader unavailable". Stop it before
  # sleeping; D-Bus starts a fresh one on the next use. Pond's lock screen does
  # its own part and no longer cancels or closes across a suspend.
  systemd.services.fprintd = lib.mkIf config.services.fprintd.enable {
    unitConfig = {
      Conflicts = [ "sleep.target" ];
      Before = [ "sleep.target" ];
    };
    serviceConfig.TimeoutStopSec = 3;
  };

  services.desktopManager.gnome.enable = true;
  services.desktopManager.cosmic.enable = true;

  # Swap nixpkgs' autostart unit (systemd-xdg-autostart-generator turns
  # ibus-daemon.desktop into app-ibus\x2ddaemon@autostart.service) for a
  # panel-less daemon in the non-GNOME sessions. Both hook into
  # graphical-session.target, which each of those sessions brings up.
  systemd.user.services = lib.optionalAttrs ibusEnabled {
    "app-ibus\\x2ddaemon@autostart" = {
      overrideStrategy = "asDropin";
      # Keep the autostart unit's environment as the generator wrote it: the
      # generated drop-in would otherwise pin NixOS's minimal default PATH.
      enableDefaultPath = false;
      serviceConfig.ExecCondition = "${imCondition} \"\" \"${imDesktops}\"";
    };
    ibus = {
      description = "IBus daemon (panel-less outside GNOME)";
      wantedBy = [ "graphical-session.target" ];
      partOf = [ "graphical-session.target" ];
      serviceConfig = {
        ExecCondition = "${imCondition} \"${imDesktops}\" \"\"";
        ExecStart = "${imcfg.package}/bin/ibus-daemon --replace --xim --panel disable";
        Restart = "on-abnormal";
        TimeoutStopSec = 5;
      };
    };
  };

  services.xserver = {
    xkb.layout = "us";
    xkb.variant = "";
  };

  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
    wireplumber.enable = true;
  };

  environment.systemPackages = with pkgs; [
    (sddm-astronaut.override {
      themeConfig.Background = "${pond-interface}/share/pond-interface/wallpaper/included/patrick shaun.jpg";
    })
    xwayland
    wayland-protocols
    wayland-utils
    wl-clipboard
    wlroots
    glycin-thumbnailer
    libheif
  ];
}
