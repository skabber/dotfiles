# inkread: the hosted web reader for InkReader (InkReader/WEB-PLAN.md). A JVM service on
# loopback that holds a Google Drive refresh token for the app's hidden folder, keeps its
# state in /var/lib/inkread and serves the static site plus a JSON API; published tailnet-only
# through Tailscale Serve. Sign-in happens once in the browser; nothing secret is in the flake.
# The server must reach Google, so it is the loopback bind, not an IPAddressDeny, that keeps it
# off the LAN and the tailnet (unlike grayboard, which only talks to tsidp).
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.services.inkread;
  publicUrl = "https://${cfg.domain}:${toString cfg.servePort}";
in
{
  options.services.inkread = {
    enable = mkEnableOption "inkread: the InkReader web reader";

    domain = mkOption {
      type = types.str;
      default = "nixos.tail69fe1.ts.net";
      description = "Tailscale Serve hostname; the public URL is https://<domain>:<servePort>.";
    };

    port = mkOption {
      type = types.port;
      default = 18090;
      description = "Loopback port the server binds.";
    };

    servePort = mkOption {
      type = types.port;
      default = 8449;
      description = "Tailscale Serve HTTPS port. The Google OAuth redirect URI to register in the console is https://<domain>:<servePort>/api/connect/callback.";
    };

    package = mkOption {
      type = types.package;
      default = pkgs.callPackage ../../pkgs/inkread-server.nix { };
      description = "The server package (pkgs/inkread-server.nix pins the CI artefact's hash).";
    };

    stateDir = mkOption {
      type = types.path;
      default = /var/lib/inkread;
      description = "state.json, auth.json (0600), cached books and covers.";
    };

    serve = mkOption {
      type = types.bool;
      default = true;
      description = "Expose at https://<domain>.ts.net:<servePort> via Tailscale Serve.";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the loopback port on the firewall. Off: Tailscale Serve proxies from 127.0.0.1.";
    };
  };

  config = mkIf cfg.enable {
    users.users.inkread = {
      isSystemUser = true;
      group = "inkread";
      home = toString cfg.stateDir;
    };
    users.groups.inkread = { };

    systemd.services.inkread = {
      description = "InkReader web reader";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      environment = {
        INKREAD_HOST = "127.0.0.1";
        INKREAD_PORT = toString cfg.port;
        INKREAD_PUBLIC_URL = publicUrl;
        INKREAD_STATE_DIR = toString cfg.stateDir;
        HOME = toString cfg.stateDir;
      };
      serviceConfig = {
        Type = "simple";
        User = "inkread";
        Group = "inkread";
        StateDirectory = "inkread";
        ExecStart = "${cfg.package}/bin/inkread-server";
        Restart = "on-failure";
        RestartSec = 5;
        NoNewPrivileges = true;
        PrivateTmp = true;
        ProtectSystem = "strict";
        ProtectHome = true;
        ProtectKernelTunables = true;
        ProtectControlGroups = true;
        RestrictAddressFamilies = [ "AF_INET" "AF_INET6" "AF_UNIX" ];
        CapabilityBoundingSet = "";
        MemoryMax = "1G";
      };
    };

    systemd.services.tailscale-serve-inkread = mkIf cfg.serve {
      description = "Tailscale Serve for inkread";
      after = [ "tailscaled.service" "inkread.service" ];
      wants = [ "tailscaled.service" "inkread.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.tailscale ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 90); do tailscale status >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'";
        # Retry: concurrent serve units racing one config write get an etag mismatch.
        ExecStart = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 5); do ${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString cfg.servePort} http://127.0.0.1:${toString cfg.port} && exit 0; sleep 2; done; exit 1'";
        ExecStop = "${pkgs.tailscale}/bin/tailscale serve --https=${toString cfg.servePort} off";
      };
    };

    networking.firewall.allowedTCPPorts = mkIf cfg.openFirewall [ cfg.port ];
  };
}
