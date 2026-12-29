# nixos (Threadripper with NVIDIA GPU) - NixOS Configuration
{ config, pkgs, lib, ... }:

{
  services.orca-server.enable = true;

  imports = [
    ./hardware-configuration.nix
    ../../modules/common.nix
    ../../modules/desktop-nvidia.nix
    ../../modules/services/orca-server.nix
    # ../../modules/services/aixle-flow.nix
    ../../modules/services/k3s.nix
    ../../modules/services/sunshine.nix
    ../../modules/services/gnome-remote-desktop.nix
    ../../modules/services/backrest.nix
    ../../modules/services/gitea.nix
    ../../modules/services/wallabag.nix
    ../../modules/services/syncthing.nix
    ../../modules/services/moss-transcribe.nix
    ../../modules/services/nemotron-diarize.nix
    ../../modules/services/wallabag-tts.nix
    ../../modules/services/defuddle.nix
    ../../modules/services/freetoken.nix
    ../../modules/services/service-panel.nix
    ../../modules/services/pi-chat.nix
    ../../modules/services/gpu-gateway.nix
    ../../modules/services/paperless.nix
    ../../modules/services/paperless-ai.nix
    ../../modules/services/paperless-gpt.nix
    ../../modules/services/romm.nix
    ../../modules/services/restic-backup.nix
    ../../modules/services/show-friends-preview.nix
    ../../modules/services/samba.nix
    ../../modules/services/flatpak.nix
    ../../modules/services/vaultwarden.nix
    ../../modules/services/vikunja.nix
    ../../modules/services/openhands.nix
    ../../modules/services/grayboard.nix
    ../../modules/services/tsidp.nix
    ../../modules/services/inkread.nix
  ];

  # Hostname
  networking.hostName = "nixos";

  # Timezone
  time.timeZone = "America/Denver";
  services.automatic-timezoned.enable = lib.mkForce false;

  # NTFS + exFAT support
  boot.supportedFilesystems = [ "ntfs" "exfat" ];

  # External ROM library drive (Crucial X8)
  fileSystems."/run/media/jay/Crucial X8" = {
    device = "/dev/disk/by-uuid/A89B-F756";
    fsType = "exfat";
    options = [ "nofail" "noauto" "x-systemd.automount" "x-systemd.idle-timeout=600" "uid=1000" "gid=100" "iocharset=utf8" "errors=remount-ro" ];
  };

  # Flatpak support
  flatpak.enable = true;
  xdg.portal.enable = true;

  # Prevent GDM from suspending before user login
  services.displayManager.gdm.autoSuspend = false;

  # Server host — suspend takes every service offline and resuming wedges
  # the NVIDIA driver (Nov 17 Xid 13 postmortem). Mask the sleep targets so
  # nothing (cosmic-idle, GNOME, logind) can suspend, hibernate, or hybrid-sleep.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # Enable services
  sunshine.enable = false;

  k3s = {
    enable = true;
    tlsSans = [ "nixos.tail69fe1.ts.net" ];
    registries = {
      "127.0.0.1:5000".endpoint = "http://registry.k3s-registry.svc.cluster.local:5000";
      "127.0.0.1:3000".endpoint = "http://127.0.0.1:3000";
    };
  };

  # Pod-to-host traffic (e.g. substrate snapshots into the rustfs user
  # service) arrives on the k3s CNI bridge; the default INPUT policy would
  # reject it.
  networking.firewall.interfaces.cni0.allowedTCPPorts = [ 9000 ];

  # aixle-flow = {
  #   enable = true;
  #   environmentFile = "/home/jay/.secrets/aixle-flow.env";
  # };

  gnome-remote-desktop = {
    enable = true;
    credentialsFile = "/home/jay/.secrets/grd-rdp.env";
  };

  gitea = {
    enable = true;
    openFirewall = true;
    domain = "nixos.tail69fe1.ts.net";
    rootUrl = "https://nixos.tail69fe1.ts.net:3000/";
    mailer = {
      enable = true;
      protocol = "dummy";
    };
    runner = {
      enable = true;
      url = "http://127.0.0.1:3000";
      token = "07XSNFqRI37Y91ikvcJ8eUjT3F5z4G3NKSZdatfm";
      labels = [ "ubuntu-latest:docker://catthehacker/ubuntu:act-latest" ];
    };
    mcp = {
      enable = true;
      tokenFile = "/home/jay/.secrets/gitea-mcp-token";
      # Own ts-ip, not 127.0.0.1: mcp-go 403s loopback connections carrying a
      # proxied non-loopback Host header.
      serveTarget = "100.98.134.56";
    };
  };

  # Registration must stay disabled: Gitea is exposed publicly via Tailscale
  # Funnel (:8443) for the IronClaw vault sync — open signup would be internet-wide.
  services.gitea.settings.service.DISABLE_REGISTRATION = true;

  wallabag = {
    enable = true;
    hostname = "nixos.tail69fe1.ts.net";
    basePath = "/wallabag";
    useSSL = true;
    database.type = "sqlite";
    secret = "iWIjQIh9roEBVbTm1ZpZRgjn9jd3CZbuO3YuRQ7IQ4";
  };

  # Static homepage at root, served from the flake (store path) via nginx
  # (Tailscale Serve handles HTTPS). /panel/<host>/ proxies the service panels
  # same-origin so the page can read real unit states + GPU stats.
  services.nginx.virtualHosts."nixos.tail69fe1.ts.net" = {
    root = "${./www}";
    locations = {
      "/" = {
        index = "index.html index.htm";
        tryFiles = "$uri $uri/ =404";
      };
      "/panel/nixos/" = {
        proxyPass = "http://127.0.0.1:7980/";
        extraConfig = "proxy_connect_timeout 5s; proxy_read_timeout 10s;";
      };
      # Ripper's panel binds loopback on that host; its only tailnet
      # listener is the Tailscale Serve HTTPS endpoint (hostname SNI
      # required). proxy_pass via a variable + MagicDNS resolver resolves at
      # request time — nginx startup never blocks on DNS, and a missing host
      # only 502s the panel (the homepage falls back to pings). Its
      # Let's Encrypt cert is verified against the system CA bundle.
      "/panel/ripper/" = {
        extraConfig = ''
          resolver 100.100.100.100 valid=30s ipv6=off;
          set $ripper_panel https://nixos-ripper.tail69fe1.ts.net:7980;
          rewrite ^/panel/ripper/(.*)$ /$1 break;
          proxy_pass $ripper_panel;
          proxy_ssl_server_name on;
          proxy_ssl_name nixos-ripper.tail69fe1.ts.net;
          proxy_ssl_verify on;
          # nginx's default depth of 1 rejects the 4-cert chain Tailscale Serve
          # presents since Let's Encrypt moved to the YE intermediates (leaf ←
          # YE1 ← ISRG Root YE ← X2): "unable to get local issuer certificate".
          proxy_ssl_verify_depth 4;
          proxy_ssl_trusted_certificate ${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt;
          proxy_connect_timeout 5s;
          proxy_read_timeout 10s;
        '';
      };
    };
  };

  # NVIDIA Container Toolkit for GPU access in Docker
  # enableNvidia is deprecated but still required — it creates config.toml
  # and registers the nvidia runtime with Docker for legacy --gpus/driver:nvidia support.
  # hardware.nvidia-container-toolkit.enable alone only sets up CDI specs.
  hardware.nvidia-container-toolkit.enable = true;
  virtualisation.docker.enableNvidia = true;

  services.kokoro-fastapi = {
    enable = true;
    # CPU mode: kokoro CUDA init/inference while the resident moss vLLM engine
    # holds the GPU hard-locked the NVIDIA driver (Nov 23 crash-loop: no Xid,
    # no panic, instant total freeze requiring hard boots every ~15 min when
    # wallabag-tts's poll re-tried a stuck article).
    useGpu = false;
    port = 8881;
    openFirewall = true;
  };

  # Override kokoro-fastapi to use docker compose v2 (has buildx support)
  # The upstream Dockerfile uses --platform=$BUILDPLATFORM which requires buildx
  systemd.services.kokoro-fastapi.serviceConfig = let
    dataDir = "/var/lib/kokoro-fastapi";
    dockerDir = "${dataDir}/Kokoro-FastAPI/docker/cpu";
  in lib.mkForce {
    Type = "exec";
    User = "kokoro-fastapi";
    Group = "kokoro-fastapi";
    WorkingDirectory = dataDir;
    Restart = "always";
    RestartSec = "10";
    TimeoutStartSec = "300";
    TimeoutStopSec = "60";
    ExecStartPre = [
      "${pkgs.coreutils}/bin/mkdir -p ${dataDir}"
      "${pkgs.coreutils}/bin/chown kokoro-fastapi:kokoro-fastapi ${dataDir}"
      "${pkgs.bash}/bin/bash -c 'cd ${dataDir} && if [ ! -d Kokoro-FastAPI ]; then ${pkgs.git}/bin/git clone https://github.com/remsky/Kokoro-FastAPI.git; else cd Kokoro-FastAPI && ${pkgs.git}/bin/git fetch origin && ${pkgs.git}/bin/git reset --hard origin/master; fi'"
      # chown what we can (Docker-created files may be owned by container UID)
      "${pkgs.bash}/bin/bash -c '${pkgs.coreutils}/bin/chown -R kokoro-fastapi:kokoro-fastapi ${dataDir}/Kokoro-FastAPI || true'"
      # Make api dir writable by container's appuser (UID 1001)
      "${pkgs.bash}/bin/bash -c '${pkgs.coreutils}/bin/chmod -R a+w ${dataDir}/Kokoro-FastAPI/api || true'"
      # Patch port mapping (upstream hardcodes 8880:8880, we use 8881 to avoid Tailscale Serve conflict)
      "${pkgs.gnused}/bin/sed -i 's/8880:8880/8881:8880/' ${dockerDir}/docker-compose.yml"
      "${pkgs.bash}/bin/bash -c 'cd ${dockerDir} && ${pkgs.docker}/bin/docker compose down || true'"
    ];
    ExecStart = "${pkgs.bash}/bin/bash -c 'cd ${dockerDir} && ${pkgs.docker}/bin/docker compose up --build'";
    ExecStop = "${pkgs.bash}/bin/bash -c 'cd ${dockerDir} && ${pkgs.docker}/bin/docker compose down'";
  };

  syncthing = {
    enable = true;
    dataDir = /home/jay/.syncthing;
    guiAddress = "0.0.0.0:8384";
  };

  # MOSS-Transcribe-Diarize: same jobs API as the AMD hosts backed by a
  # loopback vLLM engine. gpu-gateway is OFF (2026-09-30 driver lockup
  # postmortem): freetoken stays disabled, the engine starts at boot and
  # keeps the GPU, and tailscale serve publishes 7860 directly. Re-enable
  # the gateway later by setting serve back to false.
  moss-transcribe = {
    enable = true;
    backend = "vllm";
    host = "127.0.0.1";
    openFirewall = false;
    serve = true;
    autoStart = true;
    # 24576-token batch budget grows the encoder cache; the remaining 3.37 GiB
    # KV cache can't fit the 32768 default (needs 3.5 GiB). 30720 ≈ 41 min
    # audio, still above the ~33 min single-pass window.
    maxModelLen = 30720;
    maxBatchedTokens = 24576;
  };

  # FreeToken: MoE serving engine on the RTX 3080. FP8 35B (~35 GB of experts
  # in host RAM via the offload backend) fits the 62 GiB; BF16 would not.
  freetoken = {
    enable = false;
    model = "Qwen/Qwen3.6-35B-A3B-FP8";
    host = "127.0.0.1";
    autoStart = false;
    # 10 GB card, ~9.1 GiB free: ~2.9 weights + 3.1 expert cache (0.10 of the
    # 31.4G bank) + ~1.1 GDN pool (bf16 SSM halves the fp32 default) — engine
    # self-fits the KV pool into the rest, keeping ~0.9 GiB (memory_ratio)
    # for the FlashInfer workspace and CUDA graphs. --num-tokens overrides
    # skip the memory-fit solver and OOM. 4096-token prefill chunks
    # (--max-prefill-length) keep the transient GDN/MoE activation peak under
    # the ~0.6 GiB post-init headroom (8192 OOM'd mid-prefill); drop to 2048
    # if it recurs.
    extraArgs = [
      "--moe-cache-rate 0.10"
      "--max-prefill-length 4096"
    ];
    extraEnvironment.FREETOKEN_MAMBA_SSM_DTYPE = "bfloat16";
  };

  # Nemotron 3 Diarization + Nemotron 3.5 ASR: speaker-attributed
  # transcription jobs API (same shape as the MOSS jobs API; transcribe=0
  # gives diarization-only speaker turns). ~1.9 GB VRAM combined, lazy-loaded,
  # co-resident with the moss engine; idle-unloads after 30 min. gpu-gateway
  # (when re-enabled) fronts it as a sidecar — set serve=false then.
  nemotron-diarize = {
    enable = true;
    enableTranscription = true;
    serve = true;
  };

  # Time-share the GPU between the two engines: moss is the preferred tenant,
  # freetoken runs on demand once moss is idle. Publishes both APIs on the
  # tailnet under their original port numbers (7860 moss, 1919 freetoken),
  # plus the nemotron-diarize sidecar front under its port (7862).
  gpu-gateway.enable = false;

  service-panel = {
    enable = true;
    units = [
      "vaultwarden.service"
      "tailscale-serve-vaultwarden.service"
      "vikunja.service"
      "tailscale-serve-vikunja.service"
      "gpu-gateway.service"
      "moss-transcribe-web.service"
      "nemotron-diarize.service"
      "tailscale-serve-nemotron-diarize.service"
      "kokoro-fastapi.service"
      "docker-openhands.service"
      "tailscale-serve-openhands.service"
      "gitea-mcp.service"
      "tailscale-serve-gitea-mcp.service"
      "backrest.service"
      "tailscale-serve-backrest.service"
      "inkread.service"
      "tailscale-serve-inkread.service"
    ];
  };

  pi-chat = {
    enable = true;
    tokenFile = "/home/jay/.secrets/pi-chat.env";
  };

  defuddle = {
    enable = true;
    openFirewall = true;
  };

  wallabag-tts = {
    enable = true;
    openFirewall = true;
    environmentFile = "/home/jay/.secrets/wallabag-tts.env";
    podcastBaseUrl = "https://nixos.tail69fe1.ts.net:3001";
    pullInterval = 15;
    ttsVoice = "af_bella";
  };

  paperless = {
    enable = true;
    openFirewall = true;
    domain = "nixos.tail69fe1.ts.net";
    # Serve owns <ts-ip>:28981 externally; paperless must not wildcard-bind the
    # same port or it races tailscaled at boot and dies with EADDRINUSE (Aug 23).
    # Containers reach it via host.docker.internal:28982 below.
    port = 28982;
    passwordFile = "/home/jay/.secrets/paperless-admin-password";
  };

  # Use docker (already enabled below) as the backend for oci-containers
  # so we don't bring up a parallel podman stack.
  virtualisation.oci-containers.backend = "docker";

  paperless-ai = {
    enable = true;
    openFirewall = true;
    paperlessApiUrl = "http://host.docker.internal:28982/api";
    environmentFile = "/home/jay/.secrets/paperless-ai.env";
  };

  paperless-gpt = {
    enable = true;
    openFirewall = true;
    paperlessBaseUrl = "http://host.docker.internal:28982";
    enableLlmOcr = true;
    environmentFile = "/home/jay/.secrets/paperless-gpt.env";
  };

  romm = {
    enable = true;
    port = 8070;
    image = "rommapp/romm:5.4.1";
    libraryPath = "/run/media/jay/Crucial X8";
    environmentFile = "/home/jay/.secrets/romm.env";
  };

  samba-share = {
    enable = true;
    shares."Crucial X8" = {
      path = "/run/media/jay/Crucial X8";
      comment = "Crucial X8 external drive";
    };
  };

  # Backups: Backrest owns the nightly run (web UI for run history,
  # browsing snapshots and restores). It executes the job restic-backup.nix
  # defines — same repo, paths, DB dumps and retention — so flip these two
  # together to roll back to the plain systemd timer.
  restic-backup.enable = false;
  backrest = {
    enable = true;
    repoGuid = "d2bc90e29546a863a345d1ea11a5431fe7cdcb2fe2a0625213a997e083fb8e2f";
    passwordHashFile = "/home/jay/.secrets/backrest-password.bcrypt";
  };

  vaultwarden = {
    enable = true;
    domain = "nixos.tail69fe1.ts.net";
    adminTokenFile = "/home/jay/.secrets/vaultwarden.env";
    backupDir = "/var/backup/vaultwarden";
  };

  vikunja = {
    enable = true;
    domain = "nixos.tail69fe1.ts.net";
    environmentFile = "/home/jay/.secrets/vikunja.env";
  };

  openhands = {
    enable = true;
    serve = true;
    enableOpencode = true;
  };

  # grayboard team server: tsidp (Tailscale OIDC) sign-in instead of Google,
  # tailnet-only via Tailscale Serve, admined by jay@skabber.com. The client
  # secret lives in the env file: GRAYBOARD_OIDC_CLIENT_SECRET=<secret>.
  systemd.services.grayboard.serviceConfig.IPAddressAllow = [
    "100.100.100.100" "fd7a:115c:a1e0::53"
    "100.91.96.116" "fd7a:115c:a1e0::4c38:6075"
  ];

  systemd.services.tailscale-serve-paperless-gpt = {
    wantedBy = [ "multi-user.target" ];
    after = [ "tailscaled.service" "tailscale-serve-grayboard.service" ];
    wants = [ "tailscaled.service" ];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
      ExecStart = "${pkgs.tailscale}/bin/tailscale serve --bg --https=8080 http://127.0.0.1:8080";
      ExecStop = "${pkgs.tailscale}/bin/tailscale serve --https=8080 off";
    };
  };

  grayboard = {
    enable = true;
    domain = "nixos.tail69fe1.ts.net";
    oidcIssuer = "https://tsidp.tail69fe1.ts.net";
    oidcClientId = "9469d04b52ebf9b9e01a0c242a0fed75";
    allowedDomains = [ "skabber.com" ];
    admins = [ "jay@skabber.com" ];
    environmentFile = "/home/jay/.secrets/grayboard.env";
  };

  # tsidp: the OIDC provider grayboard signs in through.
  tsidp = {
    enable = true;
    authKeyFile = "/home/jay/.secrets/tsidp.env";
  };

  # inkread: the InkReader web reader (InkReader/WEB-PLAN.md), loopback + Tailscale Serve
  # :8449. Off until CI has published InkReader-server-latest.zip to the repo's rolling
  # `latest` release and its hash is in pkgs/inkread-server.nix; then set enable = true.
  # First run signs in to Google Drive at https://nixos.tail69fe1.ts.net:8449/ (the console
  # needs a Web-application OAuth client with the redirect URI the page shows).
  services.inkread = {
    enable = false;
    domain = "nixos.tail69fe1.ts.net";
    port = 18090;
    servePort = 8449;
  };

  show-friends-preview = {
    enable = true;
    domain = "nixos.tail69fe1.ts.net";
    tokenFile = "/home/jay/.secrets/show-friends-preview.env";
  };

  # Enable linger so systemd --user starts at boot (needed for user services over SSH)
  users.users.jay.linger = true;

  # Russell user account
  users.users.russell = {
    isNormalUser = true;
    description = "Russell";
    extraGroups = [ "networkmanager" "wheel" "docker" ];
    shell = pkgs.zsh;
  };

  # GNOME Keyring PAM (unlock keyring at login, including SSH sessions)
  security.pam.services.gdm.enableGnomeKeyring = true;
  security.pam.services.sshd.enableGnomeKeyring = true;

  # YubiKey / U2F authentication
  security.pam.services = {
    login.u2fAuth = true;
    sudo.u2fAuth = true;
  };

  # GnuPG agent with SSH support
  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
  };

  # Swap file
  swapDevices = [
    {
      device = "/swapfile";
      size = 32384; # 32GB
    }
  ];

  # Docker insecure registry for local Gitea
  virtualisation.docker.daemon.settings = {
    insecure-registries = [ "nixos.tail69fe1.ts.net:3000" ];
  };

  # Spice USB redirection (for VMs)
  virtualisation.spiceUSBRedirection.enable = true;

  # Symlink Chrome to standard path for tools like Playwright that expect it
  system.activationScripts.chromeSymlink.text = ''
    mkdir -p /opt/google/chrome
    ln -sf ${pkgs.google-chrome}/bin/google-chrome-stable /opt/google/chrome/chrome
  '';

  # Additional system packages
  environment.systemPackages = with pkgs; [
    (btop.override { cudaSupport = true; })
    meson
    gnome-randr
  ];

  # Permitted insecure packages
  nixpkgs.config.permittedInsecurePackages = [
    "electron-19.1.9"
    "electron-25.9.0"
  ];

  system.stateVersion = "23.11";
}
