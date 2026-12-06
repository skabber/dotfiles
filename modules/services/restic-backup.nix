# restic-backup: nightly encrypted backups to Backblaze B2 (S3-compatible,
# restic native b2 backend). File-level copies of service data plus
# consistent database dumps staged before each run, so no backup captures a
# mid-write database. The service runs as root to read /var/lib state.
#
# This module is also the definition of WHAT gets backed up (repository,
# paths, excludes, DB dumps, retention): backrest.nix drives the same job
# through a web UI and reads those options from here. Enable only one of
# the two schedulers.
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.restic-backup;

  # Consistent snapshots of every DB-backed service into the staging dir.
  # Each dump is guarded so a disabled service or stopped MariaDB skips its
  # dump instead of failing the whole backup.
  dbDumps = pkgs.writeShellScript "restic-backup-dumps" ''
    set -euo pipefail
    rm -rf ${cfg.stagingDir}
    install -d -m 700 ${cfg.stagingDir}
    dump() {
      if [ -f "$1" ]; then
        ${pkgs.sqlite}/bin/sqlite3 "$1" ".backup '$2'"
      fi
    }
    dump /var/lib/bitwarden_rs/db.sqlite3 ${cfg.stagingDir}/vaultwarden.sqlite3
    dump /var/lib/wallabag/data/db/wallabag.sqlite ${cfg.stagingDir}/wallabag.sqlite
    dump /var/lib/gitea/data/gitea.db ${cfg.stagingDir}/gitea.sqlite3
    dump /var/lib/paperless/paperless.sqlite ${cfg.stagingDir}/paperless.sqlite3
    dump /var/lib/vikunja/vikunja.db ${cfg.stagingDir}/vikunja.sqlite3
    if ${pkgs.mariadb}/bin/mariadb-admin ping >/dev/null 2>&1; then
      ${pkgs.mariadb}/bin/mariadb-dump --single-transaction romm > ${cfg.stagingDir}/romm.sql
    fi
  '';

  retentionOpts = flatten (
    mapAttrsToList (period: count: [ "--keep-${period}" (toString count) ]) cfg.retention
  );
in
{
  options.restic-backup = {
    enable = mkEnableOption "Restic backups to Backblaze B2";

    repository = mkOption {
      type = types.str;
      default = "b2:skabber-nixos-backups:nixos/";
      description = "Restic repository URI: b2:<bucket>:<path>. One path per host.";
    };

    passwordFile = mkOption {
      type = types.path;
      default = "/home/jay/.secrets/restic-password";
      description = "File containing the restic repository encryption password. Losing it loses the backups.";
    };

    environmentFile = mkOption {
      type = types.path;
      default = "/home/jay/.secrets/restic-b2.env";
      description = "Env file (0600) with B2_ACCOUNT_ID and B2_ACCOUNT_KEY (Backblaze application key).";
    };

    paths = mkOption {
      type = types.listOf types.path;
      default = [
        "/var/backup/restic-staging"
        "/var/lib/bitwarden_rs"
        "/var/lib/gitea"
        "/var/lib/paperless"
        "/var/lib/wallabag"
        "/var/lib/vikunja"
        "/var/lib/romm"
        "/var/lib/roon-server"
        "/home/jay/.secrets"
        "/home/jay/.syncthing"
      ];
      description = "Paths to back up.";
    };

    excludes = mkOption {
      type = types.listOf types.str;
      default = [
        "**/.cache"
        "**/__pycache__"
      ];
      description = "Glob patterns to exclude from the backup.";
    };

    stagingDir = mkOption {
      type = types.path;
      default = "/var/backup/restic-staging";
      description = "Scratch dir for the pre-backup database dumps: wiped before each run, removed after.";
    };

    retention = mkOption {
      type = types.attrsOf types.ints.positive;
      default = {
        daily = 7;
        weekly = 4;
        monthly = 6;
      };
      description = "Snapshots to keep per period (restic --keep-<period>).";
    };

    timerConfig = mkOption {
      type = types.attrs;
      default = {
        OnCalendar = "daily";
        RandomizedDelaySec = "1h";
        Persistent = true;
      };
      description = "systemd timer config for the nightly run.";
    };

    dbDumps = mkOption {
      type = types.package;
      readOnly = true;
      default = dbDumps;
      description = "Store path of the pre-backup database dump script (shared with backrest.nix).";
    };
  };

  config = mkIf cfg.enable {
    services.restic.backups.nixos = {
      inherit (cfg) repository passwordFile environmentFile paths timerConfig;
      initialize = true;
      backupPrepareCommand = "${dbDumps}";
      backupCleanupCommand = "rm -rf ${cfg.stagingDir}";
      exclude = cfg.excludes;
      pruneOpts = retentionOpts;
    };
  };
}
