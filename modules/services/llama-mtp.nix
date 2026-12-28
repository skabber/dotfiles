# llama-mtp: unsloth llama.cpp fork serving a GGUF model with MTP speculative
# decoding via an OpenAI-compatible API. Prebuilt Vulkan binaries from the
# unslothai/llama.cpp releases run inside steam-run's FHS env.
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.llama-mtp;

  version = "b13121-mix-284758d";

  dist = pkgs.runCommand "llama-mtp-${version}"
    {
      # flat tarball, no top-level directory
      source = pkgs.fetchurl {
        url = "https://github.com/unslothai/llama.cpp/releases/download/${version}/app-${version}-linux-x64-vulkan.tar.gz";
        hash = "sha256-vkCKXY8q3MdBgRdlDcTvkNMZnt5q8h5xmbxoDANksb0=";
      };
    }
    ''
      mkdir -p $out/opt/llama-mtp
      tar -xzf $source -C $out/opt/llama-mtp
    '';
in
{
  options.llama-mtp = {
    enable = mkEnableOption "unsloth llama.cpp fork with MTP speculative decoding (Vulkan)";

    model = mkOption {
      type = types.str;
      example = "/home/jay/.lmstudio/models/unsloth/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf";
      description = "Path to the main GGUF (first shard for multi-file splits).";
    };

    draftModel = mkOption {
      type = types.nullOr types.str;
      default = null;
      description = "Path to a separate MTP draft head GGUF; leave null when the main GGUF already embeds the MTP head.";
    };

    host = mkOption {
      type = types.str;
      default = "127.0.0.1";
      description = "API bind address.";
    };

    port = mkOption {
      type = types.port;
      default = 1234;
      description = "API port.";
    };

    contextLength = mkOption {
      type = types.ints.positive;
      default = 65536;
      description = "Context length per request slot.";
    };

    gpuLayers = mkOption {
      type = types.ints.unsigned;
      default = 23;
      description = "Layers offloaded to the GPU.";
    };

    threads = mkOption {
      type = types.ints.positive;
      default = 12;
      description = "CPU threads for generation.";
    };

    specDraftMax = mkOption {
      type = types.ints.positive;
      default = 2;
      description = "Maximum draft tokens per speculative step.";
    };

    cpuMoe = mkEnableOption "keeping all Mixture-of-Experts weights on the CPU while the rest of each layer stays on the GPU";

    cachedVariantMiB = mkOption {
      type = types.nullOr types.ints.unsigned;
      default = null;
      description = "When set, also define llama-mtp-cached.service: the same server with a GPU cache of this size in MiB for the experts cpuMoe keeps on the CPU, meant to take the whole card.";
    };

    user = mkOption {
      type = types.str;
      default = "jay";
      description = "User to run the service as; model files must be readable by this user.";
    };

    autoStart = mkOption {
      type = types.bool;
      default = true;
      description = "Start the service automatically at boot.";
    };

    stopOnSleep = mkEnableOption "stopping the server before the system sleeps and starting it again after resume";

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Open the API port on all interfaces.";
    };

    extraArgs = mkOption {
      type = types.listOf types.str;
      default = [ ];
      example = [ "--no-reasoning-preserve" ];
      description = "Extra llama-server flags.";
    };

    environment = mkOption {
      type = types.attrsOf types.str;
      default = { };
      description = "Extra environment variables for the server process.";
    };
  };

  config = mkIf cfg.enable (
    let
      hasCachedVariant = cfg.cachedVariantMiB != null;

      serverArgs = moeCacheMiB: concatStringsSep " " ([
        "${pkgs.steam-run}/bin/steam-run"
        "${dist}/opt/llama-mtp/llama-server"
        "-m"
        cfg.model
      ]
      ++ optionals (cfg.draftModel != null) [
        "-md"
        cfg.draftModel
      ]
      ++ [
        "--spec-type"
        "draft-mtp"
        "--spec-draft-n-max"
        (toString cfg.specDraftMax)
        "-c"
        (toString cfg.contextLength)
        "-np"
        "1"
        "-ngl"
        (toString cfg.gpuLayers)
        "-t"
        (toString cfg.threads)
      ]
      ++ optionals cfg.cpuMoe [ "-cmoe" ]
      ++ optionals (moeCacheMiB != null) [
        "--moe-cache-mib"
        (toString moeCacheMiB)
      ]
      ++ [
        "-fa"
        "on"
        "--jinja"
        "--host"
        cfg.host
        "--port"
        (toString cfg.port)
      ] ++ cfg.extraArgs);

      commonServiceConfig = {
        Type = "exec";
        User = cfg.user;
        SupplementaryGroups = [ "video" "render" ];
        ExecStop = [
          "-+${pkgs.iproute2}/bin/ss -K state established state fin-wait-1 state fin-wait-2 \"( sport = :${toString cfg.port} )\""
        ];
        ExecStartPre = pkgs.writeShellScript "llama-mtp-wait-port" ''
          for _ in $(${pkgs.coreutils}/bin/seq 1 70); do
            ${pkgs.iproute2}/bin/ss -H -tan state time-wait "( sport = :${toString cfg.port} )" | ${pkgs.gnugrep}/bin/grep -q . || exit 0
            ${pkgs.coreutils}/bin/sleep 1
          done
        '';
        Restart = "on-failure";
        RestartSec = "10s";
        # First start may page in the model's mmap'd weights from a cold cache
        TimeoutStartSec = "15min";
        TimeoutStopSec = "60s";
      };
    in
    {
      systemd.services.llama-mtp = {
        description = "llama.cpp (unsloth fork) MTP speculative server";
        after = [ "network-online.target" ] ++ optionals hasCachedVariant [ "llama-mtp-cached.service" ];
        wants = [ "network-online.target" ];
        wantedBy = optionals cfg.autoStart [ "multi-user.target" ];
        inherit (cfg) environment;
        serviceConfig = commonServiceConfig // {
          ExecStart = serverArgs null;
        };
        unitConfig.Conflicts = optionals hasCachedVariant [ "llama-mtp-cached.service" ];
      };

      # The cache wants the whole card, so this unit, llama-mtp.service and
      # ollama.service never run together: starting one stops the others.
      systemd.services.llama-mtp-cached = mkIf hasCachedVariant {
        description = "llama.cpp (unsloth fork) MTP speculative server with a GPU MoE expert cache";
        after = [
          "network-online.target"
          "llama-mtp.service"
          "ollama.service"
        ];
        wants = [ "network-online.target" ];
        unitConfig.Conflicts = [
          "llama-mtp.service"
          "ollama.service"
        ];
        inherit (cfg) environment;
        serviceConfig = commonServiceConfig // {
          ExecStart = serverArgs cfg.cachedVariantMiB;
        };
      };

      powerManagement = mkIf cfg.stopOnSleep {
        powerDownCommands = ''
          state=$(${pkgs.systemd}/bin/systemctl is-active llama-mtp.service || true)
          case "$state" in
            active | activating)
              ${pkgs.coreutils}/bin/touch /run/llama-mtp-resume
              ${pkgs.systemd}/bin/systemctl stop llama-mtp.service || true
              ;;
          esac
        '';
        resumeCommands = ''
          if [ -e /run/llama-mtp-resume ]; then
            ${pkgs.coreutils}/bin/rm -f /run/llama-mtp-resume
            ${pkgs.systemd}/bin/systemctl start llama-mtp.service || true
          fi
        '';
      };

      networking.firewall = mkIf cfg.openFirewall {
        allowedTCPPorts = [ cfg.port ];
      };
    }
  );
}
