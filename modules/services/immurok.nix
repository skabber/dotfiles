# immurok: BLE fingerprint authentication for sudo / polkit prompts
# (github.com/immurok/app-linux-rs).
#
# Upstream ships .deb/.rpm/.pacman packages and a `make install` that write
# into /usr/local, /etc/pam.d, /etc/systemd and /usr/share/polkit-1 — all
# store-managed on NixOS. This module packages the Rust workspace, the PAM
# module and the Python helpers instead, and declares the integration:
#
# - PAM lines are added via `pamServices` (declarative). The upstream
#   `immurok-pam-helper` pkexec workflow is NOT wired up (no polkit action is
#   shipped), so the GUI PAM page's install/remove buttons fail at the polkit
#   prompt — change `services.immurok.pamServices` in Nix instead. Status
#   detection still works (the generated /etc/pam.d files contain the rule).
# - The daemon runs as a dedicated `immurok` system user (pairing state in
#   /var/lib/immurok, sockets in /run/immurok), matching upstream.
# - Screen-unlock needs the locker to set logind's LockedHint (GNOME does;
#   niri does for Pond) and honor `loginctl unlock-session`, which Pond's
#   lock screen does through pkgs/pond-interface-immurok.patch; its
#   System → Lock & sleep → "Unlock with immurok" switch turns that off
#   without touching the PAM prompts.
# - Device setup: launch `immurok-gui` (or `immurok-cli tui`) once and follow
#   the wizard; pairing data survives rebuilds.

{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.services.immurok;

  version = "0.9.5-beta";

  pythonEnv = pkgs.python3.withPackages (ps: [
    ps.dbus-fast
    ps.pygobject3
  ]);

  immurok = pkgs.rustPlatform.buildRustPackage {
    pname = "immurok";
    inherit version;

    src = pkgs.fetchFromGitHub {
      owner = "immurok";
      repo = "app-linux-rs";
      rev = "v${version}";
      hash = "sha256-buFmAEOkUQ8gOHOJwMRnmAAgNamNCX3imtAZwvYiHqs=";
    };

    cargoHash = "sha256-n+nCB1Pux+iQvhalZI31DUH/iedX0fWLWRLCxtzH00w=";

    # The daemon never tears down a link BlueZ reports as Connected whose GATT
    # services never resolved (Connect() is a no-op on it), so a connect race
    # at boot leaves every retry on the same dead link and every sudo/polkit
    # AUTH denied NOT_CONNECTED until something else disconnects the device.
    # Drop once app-linux-rs handles it (patched: ble.rs run loop + tests).
    patches = [ ./immurok-drop-unresolved-link.patch ];

    nativeBuildInputs = with pkgs; [
      gobject-introspection
      pkg-config
      wrapGAppsHook4
    ];

    buildInputs = with pkgs; [
      dbus
      gsettings-desktop-schemas
      gtk4
      libadwaita
      pam
    ];

    # gobject-introspection's setup hook populates the build-env
    # GI_TYPELIB_PATH from buildInputs, and wrapGAppsHook prefixes it into
    # every wrapped program. Without it, PyGObject (immurok-auth-dialog)
    # only works where the NixOS session exports GI_TYPELIB_PATH — systemd
    # --user units (the session agent spawning the dialog) do not, and the
    # dialog dies with "Namespace Gtk not available", which the daemon
    # reads as a user cancel.

    doCheck = false;

    postPatch = ''
      substituteInPlace scripts/ble-notify-helper.py \
        --replace-fail "#!/usr/bin/env python3" "#!${pythonEnv}/bin/python3"
      substituteInPlace scripts/immurok-auth-dialog \
        --replace-fail "#!/usr/bin/python3" "#!${pythonEnv}/bin/python3"
    '';

    postInstall = ''
      # Raw script (not a $out/bin wrapper): the daemon spawns it as
      # `python3 <script>` from PATH, reached via IMMUROK_HELPER_DIR.
      install -Dm755 scripts/ble-notify-helper.py $out/share/immurok/ble-notify-helper.py
      install -Dm755 scripts/immurok-auth-dialog $out/bin/immurok-auth-dialog
      install -Dm755 scripts/immurok-pam-helper $out/bin/immurok-pam-helper

      mkdir -p $out/lib/security
      $CC -fPIC -shared pam/pam_immurok.c -o $out/lib/security/pam_immurok.so -lpam

      install -Dm644 packaging/com.immurok.Settings.desktop \
        $out/share/applications/com.immurok.Settings.desktop
      substituteInPlace packaging/com.immurok.Settings.service \
        --replace-fail "/usr/bin/" "$out/bin/"
      install -Dm644 packaging/com.immurok.Settings.service \
        $out/share/dbus-1/services/com.immurok.Settings.service
      install -Dm644 packaging/com.immurok.Settings.autostart.desktop \
        $out/share/immurok/autostart.desktop
      install -Dm644 packaging/dbus/immurok.conf \
        $out/share/dbus-1/system.d/immurok.conf
      install -Dm644 packaging/polkit/49-immurok.rules \
        $out/share/polkit-1/rules.d/49-immurok.rules
      for size in 16 24 32 48 64 128 256 512; do
        install -Dm644 "packaging/icons/hicolor/''${size}x''${size}/apps/com.immurok.Settings.png" \
          "$out/share/icons/hicolor/''${size}x''${size}/apps/com.immurok.Settings.png"
      done
    '';

    meta = {
      description = "immurok Linux companion app (BLE fingerprint authentication)";
      homepage = "https://github.com/immurok/app-linux-rs";
      license = lib.licenses.asl20;
      mainProgram = "immurok-cli";
      platforms = lib.platforms.linux;
    };
  };
in
{
  options.services.immurok = {
    enable = mkEnableOption "immurok BLE fingerprint authentication";

    package = mkOption {
      type = types.package;
      default = immurok;
      description = "immurok package to use.";
    };

    pamServices = mkOption {
      type = types.listOf types.str;
      default = [ "sudo" "polkit-1" ];
      description = ''
        PAM services that get the immurok fingerprint rule (auth sufficient,
        placed before pam_unix so the fingerprint is tried first). Upstream
        only supports sudo and polkit-1; the module returns PAM_IGNORE
        elsewhere (e.g. gdm-password — screen unlock goes through the
        daemon's loginctl channel, not PAM).
      '';
    };

    autostartGui = mkOption {
      type = types.bool;
      default = true;
      description = "Autostart the resident immurok-gui (quick-fill panel) at login.";
    };

    debug = mkOption {
      type = types.bool;
      default = false;
      description = "Run the daemon with --debug. Logs every BLE frame in hex, including key material — enable only while debugging.";
    };
  };

  config = mkIf cfg.enable {
    users.groups.immurok = { };
    users.users.immurok = {
      isSystemUser = true;
      group = "immurok";
      description = "immurok BLE daemon";
    };

    environment.systemPackages = [ cfg.package ];

    services.dbus.packages = [ cfg.package ];

    environment.etc = {
      "polkit-1/rules.d/49-immurok.rules".source =
        "${cfg.package}/share/polkit-1/rules.d/49-immurok.rules";
    } // optionalAttrs cfg.autostartGui {
      "xdg/autostart/com.immurok.Settings.desktop".source =
        "${cfg.package}/share/immurok/autostart.desktop";
    };

    security.pam.services = genAttrs cfg.pamServices (service: {
      rules.auth.immurok = {
        enable = true;
        control = "sufficient";
        modulePath = "${cfg.package}/lib/security/pam_immurok.so";
        order = config.security.pam.services.${service}.rules.auth.unix.order - 10;
      };
    });

    systemd.services.immurok-daemon = {
      description = "immurok BLE fingerprint authentication daemon";
      after = [ "bluetooth.target" "dbus.service" ];
      wants = [ "bluetooth.target" ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "simple";
        ExecStart = "${getExe' cfg.package "immurok-daemon"} ${optionalString cfg.debug "--debug"}";
        Environment = [
          "IMMUROK_HELPER_DIR=${cfg.package}/share/immurok"
          "PATH=${pythonEnv}/bin:${cfg.package}/bin:/run/current-system/sw/bin"
        ];
        User = "immurok";
        Group = "immurok";
        RuntimeDirectory = "immurok";
        RuntimeDirectoryMode = "0755";
        RuntimeDirectoryPreserve = true;
        StateDirectory = "immurok";
        StateDirectoryMode = "0700";
        LogsDirectory = "immurok";
        LogsDirectoryMode = "0750";
        Restart = "on-failure";
        RestartSec = "5";
        NoNewPrivileges = true;
        ProtectHome = true;
        ProtectSystem = "strict";
        PrivateTmp = true;
        ProtectControlGroups = true;
        ProtectKernelModules = true;
        ProtectKernelTunables = true;
        RestrictNamespaces = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        LockPersonality = true;
        RestrictAddressFamilies = [ "AF_UNIX" "AF_NETLINK" ];
      };
    };

    systemd.user.services.immurok-session-agent = {
      description = "immurok session agent (dialogs, notifications, ssh takeover)";
      wantedBy = [ "default.target" ];
      unitConfig.ConditionUser = [ "!sddm" "!gdm" ];
      serviceConfig = {
        ExecStart = "${getExe' cfg.package "immurok-session-agent"}";
        Environment = [ "PATH=${cfg.package}/bin:/run/current-system/sw/bin" ];
        Restart = "always";
        RestartSec = "2";
      };
    };
  };
}
