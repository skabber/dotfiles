
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.gitea;
in
{
  options.gitea.enable = mkEnableOption "Gitea";

  options.gitea.domain = mkOption {
    type = types.str;
    default = "localhost";
    description = "The domain name for Gitea.";
  };

  options.gitea.httpPort = mkOption {
    type = types.port;
    default = 3000;
    description = "The HTTP port for Gitea.";
  };

  options.gitea.httpAddr = mkOption {
    type = types.str;
    default = "127.0.0.1";
    description = ''
      Address Gitea binds to. Defaults to 127.0.0.1 so a reverse proxy
      (e.g. Tailscale Serve) handles external access without racing for
      the port on Gitea restarts.
    '';
  };

  options.gitea.rootUrl = mkOption {
    type = types.str;
    default = "http://${cfg.domain}:${toString cfg.httpPort}/";
    defaultText = literalExpression ''"http://\${cfg.domain}:\${toString cfg.httpPort}/"'';
    description = ''
      The public ROOT_URL Gitea uses to generate links. When Gitea sits behind
      a TLS-terminating reverse proxy (e.g. Tailscale Serve), set this to the
      https:// URL that users actually see.
    '';
  };

  options.gitea.openFirewall = mkOption {
    type = types.bool;
    default = false;
    description = "Whether to open firewall ports for Gitea.";
  };

  options.gitea.stateDir = mkOption {
    type = types.str;
    default = "/var/lib/gitea";
    description = "The state directory for Gitea.";
  };

  options.gitea.mailer = {
    enable = mkEnableOption "Gitea mailer";

    protocol = mkOption {
      type = types.enum [ "smtp" "smtps" "smtp+starttls" "smtp+unix" "sendmail" "dummy" ];
      default = "smtp+starttls";
      description = "The mailer protocol to use.";
    };

    smtpAddr = mkOption {
      type = types.str;
      default = "";
      description = "SMTP server address.";
    };

    smtpPort = mkOption {
      type = types.port;
      default = 587;
      description = "SMTP server port.";
    };

    from = mkOption {
      type = types.str;
      default = "";
      description = "Mail from address (e.g. 'Gitea <gitea@example.com>').";
    };

    user = mkOption {
      type = types.str;
      default = "";
      description = "SMTP username (usually the sender's email address).";
    };

    passwordFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Path to a file containing the SMTP password.";
    };
  };

  options.gitea.runner = {
    enable = mkEnableOption "Gitea Actions runner";

    name = mkOption {
      type = types.str;
      default = config.networking.hostName;
      description = "Name of the runner.";
    };

    url = mkOption {
      type = types.str;
      default = "http://${cfg.domain}:${toString cfg.httpPort}";
      description = "URL of the Gitea instance.";
    };

    token = mkOption {
      type = types.str;
      default = "";
      description = "Runner registration token (WARNING: stored in Nix store). Use tokenFile for better security.";
    };

    tokenFile = mkOption {
      type = types.nullOr types.path;
      default = null;
      description = "Path to a file containing the runner registration token.";
    };

    labels = mkOption {
      type = types.listOf types.str;
      default = [ "native:host" ];
      description = "Labels for the runner. Use 'native:host' for host execution or docker labels.";
    };

    cachePort = mkOption {
      type = types.port;
      default = 8088;
      description = "Fixed port for the runner's Actions cache server. Avoids random port assignment that gets blocked by the firewall.";
    };

    hostPackages = mkOption {
      type = types.listOf types.package;
      default = with pkgs; [
        bash
        coreutils
        curl
        gawk
        git
        gnused
        nodejs
        wget
      ];
      description = "Packages available to actions when using host execution.";
    };
  };

  options.gitea.mcp = {
    enable = mkEnableOption "Gitea MCP server";

    port = mkOption {
      type = types.port;
      default = 8090;
      description = "Public HTTPS port for the MCP server via Tailscale Serve (streamable HTTP at /mcp). 8080 is taken by paperless-gpt.";
    };

    listenPort = mkOption {
      type = types.port;
      default = 8091;
      description = ''
        Local port gitea-mcp binds (wildcard). Must differ from `port`:
        gitea-mcp has no bind-address flag, so a wildcard bind on the same
        port would collide with tailscaled's ts-ip listener (EADDRINUSE).
      '';
    };

    serveTarget = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = ''
        Backend address Tailscale Serve proxies to. Use the host's own
        tailnet IP (not 127.0.0.1) when proxying gitea-mcp: its MCP SDK
        (mcp-go) 403s requests whose connection is loopback but whose Host
        header is not, which is exactly what a serve proxy produces. Routing
        to the host's own ts-ip stays on `lo`, so the firewall stays closed.
      '';
    };

    giteaUrl = mkOption {
      type = types.str;
      default = "http://127.0.0.1:${toString cfg.httpPort}";
      description = "Gitea instance URL the MCP server talks to.";
    };

    tokenFile = mkOption {
      type = types.path;
      description = ''
        Path to a file containing a Gitea personal access token. Used as the
        default credential for MCP requests; clients sending their own
        Authorization header take precedence.
      '';
    };

    readOnly = mkOption {
      type = types.bool;
      default = false;
      description = "Expose only read-only tools.";
    };
  };

  config = mkIf cfg.enable {
    services.gitea = {
      enable = true;
      stateDir = cfg.stateDir;
      mailerPasswordFile = cfg.mailer.passwordFile;
      settings = {
        server = {
          # DOMAIN was removed upstream in favor of ROOT_URL
          HTTP_ADDR = cfg.httpAddr;
          HTTP_PORT = cfg.httpPort;
          ROOT_URL = cfg.rootUrl;
        };
        mailer = mkIf cfg.mailer.enable {
          ENABLED = true;
          PROTOCOL = cfg.mailer.protocol;
          SMTP_ADDR = cfg.mailer.smtpAddr;
          SMTP_PORT = cfg.mailer.smtpPort;
          FROM = cfg.mailer.from;
          USER = cfg.mailer.user;
        };
      };
    };

    networking.firewall.allowedTCPPorts = mkIf cfg.openFirewall (
      [ cfg.httpPort ]
      ++ optionals cfg.runner.enable [ cfg.runner.cachePort ]
    );

    services.gitea-actions-runner.instances.${cfg.runner.name} = mkIf cfg.runner.enable {
      enable = true;
      name = cfg.runner.name;
      url = cfg.runner.url;
      tokenFile =
        if cfg.runner.tokenFile != null then cfg.runner.tokenFile
        else pkgs.writeText "gitea-runner-token" "TOKEN=${cfg.runner.token}";
      labels = cfg.runner.labels;
      hostPackages = cfg.runner.hostPackages;
      settings = {
        runner.file = ".runner";
        runner.capacity = 10;
        cache = {
          dir = "cache";
          port = cfg.runner.cachePort;
        };
        container = {
          network = "host";  # host network so job containers can reach Gitea via 127.0.0.1
          options = "-m 32g --cpus 32";  # 32GB RAM, 32 CPUs
          valid_volumes = [ ];
        };
      };
    };

    # gitea-runner v6 clones the `uses:` actions (actions/checkout, ...) on the host, outside the
    # job container, so the service needs git on its PATH even for docker-only labels. nixpkgs only
    # adds hostPackages to the path when a `host` label exists; without this every job dies with
    # `exec: "git": executable file not found in $PATH` before its first step.
    systemd.services."gitea-runner-${cfg.runner.name}".path = mkIf cfg.runner.enable [ pkgs.gitMinimal ];

    systemd.services.gitea-mcp = mkIf cfg.mcp.enable {
      description = "Gitea MCP Server";
      after = [ "network-online.target" "gitea.service" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];

      # gitea-mcp writes its log to $HOME/.gitea-mcp/gitea-mcp.log
      environment = {
        HOME = "/var/lib/gitea-mcp";
        GITEA_ACCESS_TOKEN_FILE = "/run/credentials/gitea-mcp.service/gitea-token";
      } // optionalAttrs cfg.mcp.readOnly { GITEA_READONLY = "true"; };

      serviceConfig = {
        DynamicUser = true;
        StateDirectory = "gitea-mcp";
        LoadCredential = "gitea-token:${cfg.mcp.tokenFile}";
        ExecStart = concatStringsSep " " [
          "${pkgs.gitea-mcp-server}/bin/gitea-mcp"
          "-t" "http"
          "-H" cfg.mcp.giteaUrl
          "-p" (toString cfg.mcp.listenPort)
        ];
        Restart = "on-failure";
        RestartSec = "5s";
      };
    };

    # Tailscale Serve: HTTPS proxy for gitea-mcp (tailnet-only). The MCP
    # endpoint is https://<host>:${port}/mcp.
    systemd.services.tailscale-serve-gitea-mcp = mkIf cfg.mcp.enable {
      description = "Tailscale Serve for Gitea MCP";
      after = [ "tailscaled.service" "gitea-mcp.service" ];
      wants = [ "tailscaled.service" "gitea-mcp.service" ];
      wantedBy = [ "multi-user.target" ];
      path = [ pkgs.tailscale ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 90); do tailscale status >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'";
        ExecStart = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 5); do ${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString cfg.mcp.port} http://${cfg.mcp.serveTarget}:${toString cfg.mcp.listenPort} && exit 0; sleep 2; done; exit 1'";
        ExecStop = "${pkgs.tailscale}/bin/tailscale serve --https=${toString cfg.mcp.port} off";
      };
    };
  };
}
