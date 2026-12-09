# Desktop with AMD GPU (adds Hyprland session)
{ config, pkgs, lib, ambxst, ... }:

let
  # Launches Hyprland with HYPRLAND_CONFIG pointing at the Ambxst variant
  # (home/hyprland.nix): Ambxst's generated settings first, the regular
  # config layered on top as overrides
  hyprlandAmbxstSession = pkgs.writeShellScriptBin "hyprland-ambxst-session" ''
    export HYPRLAND_CONFIG="$HOME/.config/hypr/hyprland-ambxst.lua"
    exec ${pkgs.hyprland}/bin/start-hyprland
  '';

  ambxstSessionDesktop = (pkgs.writeTextDir "share/wayland-sessions/hyprland-ambxst.desktop" ''
    [Desktop Entry]
    Name=Hyprland (Ambxst)
    Comment=Hyprland with the Ambxst desktop shell
    Exec=${pkgs.uwsm}/bin/uwsm start -e -D Hyprland ${hyprlandAmbxstSession}/bin/hyprland-ambxst-session
    TryExec=${pkgs.uwsm}/bin/uwsm
    DesktopNames=Hyprland
    Type=Application
  '') // { providedSessions = [ "hyprland-ambxst" ]; };
in
{
  imports = [ ./desktop-base.nix ambxst.nixosModules.default ];

  # Ambxst 1.4.2's module defaults the package via `pkgs.system`, a deprecated
  # alias that warns on every eval; a plain definition outranks its mkDefault,
  # so the stale default is never forced.
  programs.ambxst.package = ambxst.packages.${pkgs.stdenv.hostPlatform.system}.default;

  # Pond desktop (niri + Quickshell shell) as a second session next to
  # Hyprland; the default session is unchanged. mkDefault so a host can opt
  # out.
  programs.pond.enable = lib.mkDefault true;
  # Voice typing in that session (Mod+R): daemon, keybinds and ydotool.
  programs.pond.hyprvoice.enable = lib.mkDefault true;

  services.xserver.videoDrivers = [ "amdgpu" ];

  programs.hyprland = {
    enable = true;
    withUWSM = true;
  };

  # SDDM preselects the alphabetically-first session when it has no
  # LastSession state (fresh install, or after clearing /var/lib/sddm), which
  # is cosmic.desktop — and cosmic-comp currently fails to take drm master
  # under SDDM, leaving a dead VT and a stuck graphical-session.target that
  # uwsm then refuses to log in over. Default to the uwsm-managed Hyprland
  # session instead.
  services.displayManager.defaultSession = "hyprland-uwsm";

  # Second SDDM entry: same compositor, but with the Ambxst shell's settings
  # preloaded (opt-in per login; the default session is unchanged). uwsm
  # manages this session identically to the default one.
  services.displayManager.sessionPackages = [ ambxstSessionDesktop ];

  # Bare (non-uwsm) Hyprland sessions need graphical-session.target up for
  # xdg-desktop-portal (Requisite=); config/hypr/hyprland.lua holds it with a
  # transient unit tied to Hyprland's lifetime. Leave the target's upstream
  # StopWhenUnneeded alone: one kept active after logout makes uwsm refuse the
  # next login ("already active"), which SDDM leaves as a dead, black VT.

  # Lock screen (also installs hyprlock + PAM policy)
  programs.hyprlock.enable = true;

  # nixpkgs' hyprlock module turns hypridle on with it, and the unit's only
  # condition is WAYLAND_DISPLAY, so it ran in every session on these hosts.
  # Under Pond (niri) it locked with hyprlock directly — logind's Lock signal,
  # which Pond's lock screen listens for, never fired — and its DPMS commands
  # go through hyprctl, a silent no-op outside Hyprland, so the monitors never
  # turned off. Pond has its own idle handling (System.Idle → lockscreen,
  # IdleFade → power-off-monitors), so keep hypridle in the Hyprland session,
  # gated like the niri-only units in pond.nix.
  systemd.user.services.hypridle = {
    overrideStrategy = "asDropin";
    unitConfig.ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=Hyprland" ];
  };

  # hyprlock drives fprintd natively (auth.fingerprint in hyprlock.conf)
  security.pam.services.hyprlock.fprintAuth = false;

  # Icon font for waybar/rofi configs (FiraCode Nerd Font)
  fonts.packages = [ pkgs.nerd-fonts.fira-code ];

  # Polkit authentication agent for the Hyprland session. 1Password's embedded
  # agent does not register under Hyprland, and without an agent polkit requests
  # that require auth (e.g. Bitwarden biometric unlock, GParted) fail silently.
  # The unit is started from hyprland.lua's autostart (needs WAYLAND_DISPLAY in
  # the user manager, which the dbus-update-activation-environment call sets).
  systemd.packages = [ pkgs.hyprpolkitagent ];

  environment.systemPackages = with pkgs; [
    pulseaudio
    pipewire
    # Hyprland session: bar, launcher, notifications, screenshots
    waybar
    rofi
    mako
    hyprpaper
    grim
    slurp
    networkmanagerapplet
    networkmanager_dmenu
    brightnessctl
    libnotify
    # Hyprland ecosystem: idle, system info, annotate, clipboard, recording
    hypridle
    hyprsysteminfo
    satty
    cliphist
    wl-screenrec
    gpu-screen-recorder
  ];
}
