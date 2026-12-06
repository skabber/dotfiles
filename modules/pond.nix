# Pond desktop: niri (scrollable tiling) driven by Pond's Quickshell shell —
# sidebar, settings, notifications, media/volume/brightness — with Pond's lock
# screen, screenshot tool and the Vicinae launcher. Imported by
# desktop-base.nix so the option exists everywhere; desktop.nix enables it on
# the AMD hosts alongside Hyprland. The SDDM session is niri's own ("Niri"):
# the shell attaches through ~/.config/niri/config.kdl.
#
# On NixOS, Pond's Arch assumptions are bridged by the package (pkgs/
# pond-interface.nix) and this module:
#   - `qs` → pond-qs, a quickshell wrapper carrying the QML import path and
#     every helper binary on PATH (keybinds and autostart are patched).
#   - /etc/xdg/quickshell/pond-shell → the shell tree, so `pond-qs -c
#     pond-shell` (media keys, IPC) resolves like on Arch.
#   - ~/.config/niri/config.kdl and shell/ are store symlinks (immutable);
#     cfg/*.kdl are seeded once as writable files because the settings panels
#     rewrite them (display, input, keybinds).
#   - xwayland-satellite is on the system PATH: niri probes for it when it
#     starts and, finding it, creates the X11 socket, exports DISPLAY and
#     spawns it on demand for X11 apps (Steam). No niri config is involved.
#   - Pond Gramercy is proprietary and not redistributed; fontconfig maps it
#     to Onest, Pond's UI face.
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.pond;
  niriDefaults = "${cfg.package}/share/pond-interface/config/niri";

  # SDDM entry, like Hyprland (Ambxst) in desktop.nix. Pond is niri with the
  # shell attached through ~/.config/niri/config.kdl, so the session runs
  # niri's own session wrapper; this one gives the entry its name and is the
  # place for Pond-only session environment.
  pondSession = pkgs.writeShellScriptBin "pond-session" ''
    exec ${config.programs.niri.package}/bin/niri-session
  '';

  pondSessionDesktop = (pkgs.writeTextDir "share/wayland-sessions/pond.desktop" ''
    [Desktop Entry]
    Name=Pond
    Comment=Pond desktop: niri with the Pond shell
    Exec=${pondSession}/bin/pond-session
    TryExec=${pondSession}/bin/pond-session
    DesktopNames=niri
    Type=Application
  '') // { providedSessions = [ "pond" ]; };
in
{
  options.programs.pond = {
    enable = lib.mkEnableOption "the Pond desktop session (niri + pond-interface)";
    package = lib.mkPackageOption pkgs "pond-interface" { };
    vicinaePackage = lib.mkPackageOption pkgs "vicinae" { };
    plymouthTheme = lib.mkEnableOption "Pond's Plymouth boot theme";
  };

  config = lib.mkIf cfg.enable {
    programs.niri.enable = true;

    # SDDM: "Pond" next to niri's own "Niri" entry, like Hyprland (Ambxst)
    # sits next to "Hyprland (uwsm)". Both read ~/.config/niri/config.kdl,
    # which Home Manager points at Pond's, so they start the same session;
    # the default session is unchanged.
    services.displayManager.sessionPackages = [ pondSessionDesktop ];

    environment.systemPackages = [
      cfg.package
      cfg.vicinaePackage
      pkgs.capitaine-cursors
      # niri looks this up on its PATH at startup (niri.service inherits the
      # system PATH); without it X11 support is disabled and DISPLAY stays unset.
      pkgs.xwayland-satellite
    ];

    environment.etc."xdg/quickshell/pond-shell".source = "${cfg.package}/share/pond-interface/shell";

    # The lock screen authenticates through this service (POND_PAM_SERVICE,
    # set by pond-qs). Password only, like hyprlock above.
    security.pam.services.pond-lock = {
      fprintAuth = false;
    };

    # Battery widget and lock screen read UPower.
    services.upower.enable = lib.mkDefault true;

    # The display settings panel publishes the monitor layout here for Pond's
    # SDDM greeter (not ported); the directory just has to exist.
    systemd.tmpfiles.rules = [ "d /var/lib/pond-greeter 0777 root root -" ];

    fonts.packages = with pkgs; [
      onest
      advent-pro
      ibm-plex.mono
      jetbrains-mono
    ];
    fonts.fontconfig.localConf = ''
      <match target="pattern">
        <test name="family" qual="any"><string>Pond Gramercy</string></test>
        <edit name="family" mode="assign" binding="same"><string>Onest</string></edit>
      </match>
    '';

    boot.plymouth = lib.mkIf cfg.plymouthTheme {
      theme = "pond";
      themePackages = [ cfg.package ];
    };

    # The launcher daemon has no socket-activated start (vicinae toggle only
    # sends a deeplink), so run it — and a polkit agent, which niri lacks —
    # as part of the session, but only inside niri: the user manager carries
    # XDG_CURRENT_DESKTOP from the display manager.
    systemd.packages = [
      cfg.vicinaePackage
      pkgs.hyprpolkitagent
    ];
    systemd.user.services = {
      vicinae = {
        overrideStrategy = "asDropin";
        wantedBy = [ "graphical-session.target" ];
        unitConfig.ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=niri" ];
        # The generated drop-in would otherwise carry NixOS's minimal default
        # PATH, shadowing the session PATH the daemon launches apps with.
        enableDefaultPath = false;
      };
      hyprpolkitagent = {
        overrideStrategy = "asDropin";
        wantedBy = [ "graphical-session.target" ];
        unitConfig.ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=niri" ];
      };
    };

    # niri resolves `include "./x.kdl"` relative to the including file's
    # directory even through a symlink, so the store config pulls in the
    # user's cfg/ and the immutable store shell/ side by side. Seeding is
    # only-if-absent: settings-panel edits win, delete a file + rebuild to
    # re-seed (same convention as home/hyprland.nix's Ambxst seeds).
    home-manager.users.jay =
      { lib, ... }:
      {
        xdg.configFile."niri/config.kdl".source = "${niriDefaults}/config.kdl";
        xdg.configFile."niri/shell".source = "${niriDefaults}/shell";

        home.activation.seedPondNiri = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          $DRY_RUN_CMD mkdir -p "$HOME/.config/niri/cfg"
          for f in ${niriDefaults}/cfg/*.kdl; do
            target="$HOME/.config/niri/cfg/$(basename "$f")"
            if [ ! -e "$target" ]; then
              $DRY_RUN_CMD cp "$f" "$target"
            fi
          done
        '';
      };
  };
}
