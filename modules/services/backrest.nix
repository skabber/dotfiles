# backrest: web UI + scheduler for the restic backup (backrest.co). It runs
# the job restic-backup.nix defines — same repository, paths, excludes,
# pre-backup DB dumps and retention — but from a browser: run history,
# browse snapshots, restore files, prune/check. restic-backup.nix keeps its
# systemd timer as the fallback; enable only one of the two, they share the
# staging dir and would race on the repository lock.
#
# Root is required (0700 service data, restores that keep ownership), so the
# UI binds loopback only and is published tailnet-only through Tailscale
# Serve behind Backrest's own login. Because it restores to arbitrary paths
# and runs hook commands, the usual ProtectSystem / ProtectHome / PrivateTmp
# sandboxing is deliberately NOT applied.
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.backrest;
  backup = config.restic-backup;
  stateDir = "/var/lib/backrest";

  # Seeded once on first start; afterwards Backrest owns config.json (it
  # rewrites the file on every UI change), so edits here only reach a fresh
  # install — delete the file to re-seed. Only the UI password is stored in
  # it, as a bcrypt hash injected at seed time so it never enters the store.
  # The restic password and B2 keys stay in the unit environment: Backrest
  # hands its whole environment to restic unless the repo config carries a
  # password of its own, which this one leaves empty.
  configTemplate = pkgs.writeText "backrest-config.json" (
    generators.toJSON { } {
      modno = 0;
      # Backrest 1.14 config format; it migrates forward on its own.
      version = 6;
      # Tags every snapshot it takes (created-by:<instance>).
      instance = config.networking.hostName;
      repos = [
        {
          id = cfg.repoId;
          uri = backup.repository;
          # `restic cat config --json` → id. Pins Backrest to the existing
          # repo instead of auto-initializing an empty one.
          guid = cfg.repoGuid;
          # `restic unlock` before each operation, as the timer job did.
          autoUnlock = true;
          prunePolicy = {
            # Weekly; restic itself skips work while unused data is under
            # the threshold, so a quiet week costs a few B2 requests.
            schedule = { maxFrequencyDays = 7; };
            maxUnusedPercent = 5;
          };
          # Monthly `restic check` of the repo structure (no pack data
          # download): an independent "are the backups intact" signal.
          checkPolicy = {
            schedule = { maxFrequencyDays = 30; };
            structureOnly = true;
          };
        }
      ];
      plans = [
        {
          id = cfg.planId;
          repo = cfg.repoId;
          paths = backup.paths;
          excludes = backup.excludes;
          schedule = { cron = cfg.schedule; };
          retention = { policyTimeBucketed = backup.retention; };
          hooks = [
            {
              # Same contract as backupPrepareCommand: no consistent dumps,
              # no backup.
              conditions = [ "CONDITION_SNAPSHOT_START" ];
              onError = "ON_ERROR_CANCEL";
              actionCommand.command = "${backup.dbDumps}";
            }
            {
              conditions = [ "CONDITION_SNAPSHOT_END" ];
              onError = "ON_ERROR_IGNORE";
              actionCommand.command = "${pkgs.coreutils}/bin/rm -rf ${backup.stagingDir}";
            }
          ];
        }
      ];
      auth = {
        disabled = false;
        users = [ { name = cfg.username; passwordBcrypt = "@@PASSWORD_BCRYPT@@"; } ];
      };
    }
  );

  seedConfig = pkgs.writeShellScript "backrest-seed-config" ''
    set -eu
    if [ -e "$BACKREST_CONFIG" ]; then
      exit 0
    fi
    hash="$(cat "$BACKREST_PASSWORD_HASH_FILE")"
    if [ -z "$hash" ]; then
      echo "backrest: $BACKREST_PASSWORD_HASH_FILE is empty" >&2
      exit 1
    fi
    install -d -m 700 "$(dirname "$BACKREST_CONFIG")"
    sed "s|@@PASSWORD_BCRYPT@@|$hash|" ${configTemplate} > "$BACKREST_CONFIG"
    chmod 0600 "$BACKREST_CONFIG"
  '';
in
{
  options.backrest = {
    enable = mkEnableOption "Backrest web UI for the restic backup";

    port = mkOption {
      type = types.port;
      default = 9898;
      description = "Loopback port for the UI; also the public Tailscale Serve HTTPS port.";
    };

    serve = mkOption {
      type = types.bool;
      default = true;
      description = "Expose the UI at https://<host>.ts.net:<port> via Tailscale Serve.";
    };

    username = mkOption {
      type = types.str;
      default = "jay";
      description = "UI login created on first start.";
    };

    passwordHashFile = mkOption {
      type = types.path;
      description = ''
        File (mode 0600) holding the UI password as base64 of its bcrypt
        hash — the form Backrest stores. Generate with:
          nix shell nixpkgs#apacheHttpTools -c htpasswd -B -C 10 -b - jay '<password>' | cut -d: -f2 | base64 -w0
      '';
    };

    repoId = mkOption {
      type = types.str;
      default = "nixos-b2";
      description = "Backrest id for the repository (tags its snapshots plan:<planId>).";
    };

    planId = mkOption {
      type = types.str;
      default = "nixos";
      description = "Backrest id for the backup plan.";
    };

    repoGuid = mkOption {
      type = types.str;
      description = "Id of the existing restic repository: restic cat config --json.";
    };

    schedule = mkOption {
      type = types.str;
      default = "0 0 * * *";
      description = ''
        Backup cron expression, local time. Unlike a Persistent systemd
        timer, a missed match (host down at midnight) waits for the next one.
      '';
    };
  };

  config = mkIf cfg.enable {
    assertions = [
      {
        assertion = !backup.enable;
        message = "backrest and restic-backup must not both be enabled: they share ${backup.stagingDir} and would race on the repository lock.";
      }
    ];

    # Backrest shells hooks and restic through `sh`, which needs a PATH.
    systemd.services.backrest = {
      description = "Backrest — restic web UI and scheduler";
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      path = with pkgs; [ coreutils gnused ];
      environment = {
        BACKREST_CONFIG = "${stateDir}/config.json";
        BACKREST_DATA = "${stateDir}/data";
        BACKREST_PORT = "127.0.0.1:${toString cfg.port}";
        BACKREST_PASSWORD_HASH_FILE = toString cfg.passwordHashFile;
        # restic keeps its cache under $HOME; Backrest passes it through.
        HOME = stateDir;
        # Read by restic itself, straight from the service environment.
        RESTIC_PASSWORD_FILE = toString backup.passwordFile;
      };
      serviceConfig = {
        Type = "simple";
        User = "root";
        StateDirectory = "backrest";
        StateDirectoryMode = "0700";
        EnvironmentFile = toString backup.environmentFile;
        ExecStartPre = seedConfig;
        ExecStart = "${pkgs.backrest}/bin/backrest";
        Restart = "on-failure";
        RestartSec = "5s";
        # Namespaces that cost a root service nothing; see the header for
        # why the filesystem ones are left off.
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectControlGroups = true;
        ProtectClock = true;
        ProtectHostname = true;
        RestrictRealtime = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
        ];
      };
    };

    # Tailscale Serve: HTTPS proxy for the UI. Backrest binds 127.0.0.1 so
    # this is the only listener (tailnet-only).
    systemd.services.tailscale-serve-backrest = mkIf cfg.serve {
      description = "Tailscale Serve for Backrest";
      after = [
        "tailscaled.service"
        "backrest.service"
      ];
      wants = [
        "tailscaled.service"
        "backrest.service"
      ];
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
