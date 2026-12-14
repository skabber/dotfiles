# tsidp: Tailscale-native OIDC identity provider (ghcr.io/tailscale/tsidp),
# the sign-in provider for grayboard (GRAYBOARD_IDPS=oidc). Runs userspace
# (tsnet) with its own tailnet IP listening on 443 — no host port mapping,
# no Tailscale Serve. State volume holds the node key AND registered OIDC
# clients; losing it invalidates every client and session. Requires ACL
# grants for tailscale.com/cap/tsidp (admin UI + extraClaims email_verified
# for grayboard) and a reusable auth key tagged tag:tsidp.
{ config, lib, ... }:

with lib;

let
  cfg = config.tsidp;
in
{
  options.tsidp = {
    enable = mkEnableOption "tsidp Tailscale OIDC identity provider";

    hostname = mkOption {
      type = types.str;
      default = "tsidp";
      description = "Hostname on the tailnet; becomes <hostname>.<tailnet>.ts.net.";
    };

    image = mkOption {
      type = types.str;
      default = "ghcr.io/tailscale/tsidp:v0.0.21";
      description = "tsidp image; pinned, latest is mutable.";
    };

    authKeyFile = mkOption {
      type = types.path;
      description = ''
        Env file (mode 0600) with the reusable, non-ephemeral auth key tagged tag:tsidp:
          TS_AUTHKEY=tskey-auth-...
      '';
    };
  };

  config = mkIf cfg.enable {
    systemd.tmpfiles.rules = [ "d /var/lib/tsidp 0700 1001 65533 -" ];

    virtualisation.oci-containers.containers.tsidp = {
      inherit (cfg) image;
      volumes = [ "/var/lib/tsidp:/data" ];
      environment = {
        TAILSCALE_USE_WIP_CODE = "1"; # required while tsidp is <1.0
        TS_STATE_DIR = "/data";
        TS_HOSTNAME = cfg.hostname;
      };
      environmentFiles = [ cfg.authKeyFile ];
    };
  };
}
