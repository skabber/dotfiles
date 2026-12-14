{ config, lib, pkgs, ... }:
let
  orca = pkgs.callPackage ../../pkgs/orca.nix { };
  launcher = pkgs.writeShellScriptBin "orca-server" ''
    unset ELECTRON_RUN_AS_NODE
    export ORCA_USER_DATA_PATH="$HOME/.local/share/orca-server"
    exec ${orca}/bin/orca "$@"
  '';
in
{
  options.services.orca-server.enable = lib.mkEnableOption "headless Orca over Tailscale";

  config = lib.mkIf config.services.orca-server.enable {
    users.users.jay.linger = true;
    environment.systemPackages = [ launcher ];
    systemd.user.services.orca-server = {
      description = "Orca server on Tailscale";
      wantedBy = [ "default.target" ];
      unitConfig.ConditionUser = "jay";
      enableDefaultPath = false;
      serviceConfig = {
        ExecStart = pkgs.writeShellScript "start-orca-server" ''
          set -eu
          export PATH="$HOME/.local/bin:/etc/profiles/per-user/jay/bin:/run/current-system/sw/bin:$PATH"
          ip=$(${pkgs.tailscale}/bin/tailscale ip -4)
          test -n "$ip"
          exec ${launcher}/bin/orca-server serve --bind "$ip" --pairing-address "$ip" --port 6768 --no-pairing --refuse-public
        '';
        Restart = "always";
        RestartSec = 15;
      };
    };
  };
}
