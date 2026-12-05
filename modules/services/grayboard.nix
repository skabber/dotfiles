# grayboard: team server (grayboard flake's NixOS module) with OIDC sign-in
# via tsidp instead of Google. Binds loopback only through the module; the
# public URL is the Tailscale Serve HTTPS endpoint, so only tailnet devices
# reach it. GRAYBOARD_DEV_AUTH stays unset: the server refuses it beside any
# OIDC config and with a non-loopback public URL.
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.grayboard;
  publicUrl = "https://${cfg.domain}" + optionalString (cfg.port != 443) ":${toString cfg.port}";
in
{
  options.grayboard = {
    enable = mkEnableOption "grayboard team server";

    domain = mkOption {
      type = types.str;
      description = "Public domain (Tailscale Serve hostname) the server is reachable at.";
      example = "nixos.tail69fe1.ts.net";
    };

    port = mkOption {
      type = types.port;
      default = 8080;
      description = "Loopback port for the server; also the public Tailscale Serve HTTPS port.";
    };

    oidcIssuer = mkOption {
      type = types.str;
      description = "OIDC issuer URL, exactly as discovery's issuer.";
      example = "https://tsidp.tail69fe1.ts.net";
    };

    oidcClientId = mkOption {
      type = types.str;
      description = "OIDC client ID registered with the provider.";
    };

    allowedDomains = mkOption {
      type = types.listOf types.str;
      description = "Email domains the OIDC provider may sign in (GRAYBOARD_OIDC_ALLOWED_DOMAINS).";
      example = [ "example.com" ];
    };

    admins = mkOption {
      type = types.listOf types.str;
      description = "Emails that are always admins (GRAYBOARD_ADMINS); can't be revoked without a restart.";
      example = [ "you@example.com" ];
    };

    environmentFile = mkOption {
      type = types.path;
      description = ''
        Env file (mode 0600) with the OIDC client secret:
          GRAYBOARD_OIDC_CLIENT_SECRET=<secret>
      '';
    };

    serve = mkOption {
      type = types.bool;
      default = true;
      description = "Expose at https://<host>.ts.net:<port> via Tailscale Serve.";
    };
  };

  config = mkIf cfg.enable {
    services.grayboard-server = {
      enable = true;
      inherit (cfg) environmentFile;
      environment = {
        GRAYBOARD_DB_PATH = "/var/lib/grayboard/bus.db";
        GRAYBOARD_HTTP_PORT = toString cfg.port;
        GRAYBOARD_PUBLIC_URL = publicUrl;
        GRAYBOARD_IDPS = "oidc";
        GRAYBOARD_OIDC_ISSUER = cfg.oidcIssuer;
        GRAYBOARD_OIDC_CLIENT_ID = cfg.oidcClientId;
        GRAYBOARD_OIDC_ALLOWED_DOMAINS = concatStringsSep "," cfg.allowedDomains;
        GRAYBOARD_OIDC_LABEL = "Tailscale sign-in";
        GRAYBOARD_ADMINS = concatStringsSep "," cfg.admins;
        GRAYBOARD_TEAM_CREATE = "admins";
      };
    };

    # The server binds every interface; keep it off the LAN and the tailnet.
    # Tailscale Serve proxies from loopback, which GRAYBOARD_TRUSTED_PROXIES
    # trusts by default.
    systemd.services.grayboard.serviceConfig = {
      IPAddressAllow = [ "localhost" ];
      IPAddressDeny = [ "any" ];
    };

    # Tailscale Serve: HTTPS proxy for grayboard (tailnet-only listener).
    systemd.services.tailscale-serve-grayboard = mkIf cfg.serve {
      description = "Tailscale Serve for grayboard";
      after = [ "tailscaled.service" "grayboard.service" ];
      wants = [ "tailscaled.service" "grayboard.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.tailscale ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 90); do tailscale status >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'";
        ExecStart = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 5); do ${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString cfg.port} http://127.0.0.1:${toString cfg.port} && exit 0; sleep 2; done; exit 1'";
        ExecStop = "${pkgs.tailscale}/bin/tailscale serve --https=${toString cfg.port} off";
      };
    };
  };
}
