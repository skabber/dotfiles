# Threadripper 1 (nixos-ripper) - NixOS Configuration
{ config, pkgs, lib, ... }:

{
  services.orca-server.enable = true;

  imports = [
    ./hardware-configuration.nix
    ../../modules/common.nix
    ../../modules/desktop.nix
    ../../modules/services/orca-server.nix
    ../../modules/rocm-dev.nix
    ../../modules/services/ollama.nix
    ../../modules/services/gpu-status.nix
    ../../modules/services/sunshine.nix
    ../../modules/services/nixnews.nix
    ../../modules/services/flatpak.nix
    ../../modules/services/crucial-x8.nix
    ../../modules/services/immurok.nix
    ../../modules/services/llama-mtp.nix
    ../../modules/services/moss-transcribe.nix
    ../../modules/services/speaker-diarize.nix
    ../../modules/services/minidlna.nix
    ../../modules/services/service-panel.nix
    ../../modules/services/vault-sync.nix
  ];

  # Hostname
  networking.hostName = "nixos-ripper";

  # ROCm development environment (RDNA 2). gfx1030 is the real hardware; gfx90a
  # is included so composable_kernel (pulled in by vLLM/torch rocmSupport) stays
  # evaluable — CK only builds for gfx9-class MFMA targets.
  rocm-dev = {
    enable = true;
    architecture = [ "gfx1030" "gfx90a" ];
  };

  # Flatpak support
  flatpak.enable = true;

  # Zram swap (fast, compressed RAM, priority 5) is used first; the disk swap
  # file below is a lower-priority overflow net for ROCm build spikes that
  # exceed physical RAM. On root (separate NVMe from /nix -> no I/O contention).
  zramSwap = {
    enable = true;
    memoryPercent = 50;
  };
  swapDevices = [
    { device = "/swapfile"; size = 32 * 1024; priority = 1; }
  ];

  # Kernel settings
  boot.kernel.sysctl = {
    "fs.inotify.max_user_watches" = 2048576;
  };

  # WiFi kernel modules (Intel AX200 + Qualcomm WCN785x)
  # snd-aloop: ALSA loopback for system audio capture
  boot.kernelModules = [ "iwlwifi" "ath12k" "snd-aloop" ];

  # DO NOT enable services.hardware.openrgb or load i2c-dev on this host.
  # OpenRGB's SMBus scan (RAM/GPU RGB on the TRX40 piix4 aux bus) hard-freezes
  # the board — reproduced twice on 2026-09-24 (gen 371 boot + interactive
  # scan), each requiring a hard reset. USB devices are safe without i2c-dev;
  # see scripts/lights-off.sh.

  # Hardware firmware
  hardware.enableRedistributableFirmware = true;
  hardware.firmware = with pkgs; [ linux-firmware ];

  # Razer peripherals — disabled: openrazer 3.12.2 fails to build against Linux 7.x (hid_report_raw_event API change)
  # hardware.openrazer.enable = true;
  users.users.jay.extraGroups = lib.mkAfter [ "roon-server" "input" ];

  # Mount points
  systemd.tmpfiles.rules = [
    "d /mnt/external 0777 root root - -"
    # Jellyfin (via "users" group) needs traversal into /home/jay to reach ~/Videos
    "d /home/jay 0750 jay users -"
  ];

  # Crucial X8 CIFS share (served by nixos)
  crucial-x8.enable = true;

  # LACT (AMD GPU control)
  systemd.packages = with pkgs; [ lact ];
  systemd.services.lactd.wantedBy = [ "multi-user.target" ];

  # U2F and Yubikey auth
  services.pcscd.enable = true;
  services.udev.packages = [
    pkgs.yubikey-personalization
    pkgs.via
    # Zuuned (Zune media manager): needs these exact rule bytes installed as
    # BOTH 68-zuuned.rules and 72-zuuned.rules. 68 runs before 69-libmtp
    # (suppresses the MTP probe), 72 reapplies the exclusions after generic
    # rules; both run before 73-seat-late so TAG+="uaccess" turns into a
    # logind ACL. extraRules won't work: it lands at 99-local.rules, too late.
    (pkgs.runCommand "zuuned-udev-rules" { } ''
      mkdir -p $out/etc/udev/rules.d
      cat > $out/etc/udev/rules.d/68-zuuned.rules <<'EOF'
      # Zuuned: exclusive media-manager access for the active desktop user.
      # Install these same bytes as BOTH 68-zuuned.rules and 72-zuuned.rules.
      # 68 suppresses libmtp's 69 probe; 72 reapplies exclusions after generic rules.
      # Both run before systemd's 73-seat-late ACL setup. ENV does not support :=.
      # Install into /etc/udev/rules.d or /usr/lib/udev/rules.d, reload, then replug.

      ACTION=="remove", GOTO="zuuned_end"
      SUBSYSTEM!="usb", GOTO="zuuned_end"
      ENV{DEVTYPE}!="usb_device", GOTO="zuuned_end"

      # Zune 4/8/16/30/80/120 and Zune HD; never change unrelated USB devices.
      ATTR{idVendor}=="045e", ATTR{idProduct}=="0710|063e", TAG+="uaccess", ENV{MTP_NO_PROBE}="1", ENV{ID_MTP_DEVICE}="", ENV{ID_GPHOTO2}="", ENV{ID_GPHOTO}=""

      LABEL="zuuned_end"
      EOF
      cp $out/etc/udev/rules.d/68-zuuned.rules $out/etc/udev/rules.d/72-zuuned.rules
    '')
  ];

  security.pam.services = {
    login.u2fAuth = true;
    sudo.u2fAuth = true;
    sudo.yubicoAuth = false;
  };

  security.pam.yubico = {
    enable = true;
    mode = "challenge-response";
    id = [ "31141322" ];
  };

  # udev rules
  services.udev.extraRules = ''
    # Nintendo Pro Controller
    SUBSYSTEM=="input", ATTRS{idVendor}=="057e", ATTRS{idProduct}=="2009", MODE="0660", GROUP="input"
    # Framework Laptop 16 - LED Matrix
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="32ac", ATTRS{idProduct}=="0020", MODE="0660", TAG+="uaccess"
  '';

  # Fonts
  fonts.packages = with pkgs; [
    fira-code
    fira-code-symbols
    nerd-fonts.fira-code
    nerd-fonts.droid-sans-mono
  ];

  # Android SDK
  environment.variables = {
    NIXPKGS_ACCEPT_ANDROID_SDK_LICENSE = "1";
  };

  # GPG agent
  programs.gnupg.agent = {
    enable = true;
    enableSSHSupport = true;
  };

  # Disk/mount services
  services.udisks2.enable = true;
  services.devmon.enable = true;
  services.gvfs.enable = true;

  # Roon Server
  services.roon-server = {
    enable = true;
    openFirewall = true;
  };

  # Obsidian vault git sync -> private Gitea mirrors consumed by IronClaw
  vault-sync = {
    enable = true;
    vaults = [
      {
        name = "skabber";
        path = "/home/jay/Documents/Skabber";
        remote = "ssh://git@nixos.tail69fe1.ts.net/skabber/vault-skabber.git";
      }
      {
        name = "stablekernel";
        path = "/home/jay/Documents/StableKernel";
        remote = "ssh://git@nixos.tail69fe1.ts.net/skabber/vault-stablekernel.git";
      }
    ];
  };

  # immurok BLE fingerprint auth (sudo / polkit prompts)
  services.immurok.enable = true;

  # Voice typing on the GPU: CrispASR runs Cohere Transcribe 2 through Vulkan
  # (RADV), about a second per utterance including the model load.
  programs.pond.hyprvoice = {
    engine = "crispasr";
    model = "cohere-transcribe-2";
  };

  # Service toggles
  ollama.enable = true;
  # Re-enabled 2026-08-24 (Ollama 0.32): FA was disabled in Feb (b0ecfd0) over
  # a gfx1030 bug; it is required for q8_0 KV cache, which halves the 32k
  # context footprint so the 14B meeting summarizer fits alongside the
  # desktop. Verify output sanity on a known transcript after upgrades.
  ollama.flashAttention = true;
  ollama.kvCacheType = "q8_0";
  # llama.cpp (unsloth fork) with MTP speculative decoding: Qwen4-35B-A3B on
  # port 1234, same build and flags as framework-13 except the experts stay
  # on the CPU: the 16 GB card holds only ~22 of 40 whole layers (~25 tok/s,
  # card full), while experts-on-CPU does ~31 tok/s generation and ~340 tok/s
  # prefill in 6 GB of VRAM. On-demand like MOSS so the card stays free for
  # Ollama/MOSS. llama-mtp-cached.service is the same server with an 8 GB GPU
  # expert cache (~40 tok/s, same prefill) that takes the whole card instead:
  # it stops Ollama and the plain unit, and starting either of those stops it.
  llama-mtp = {
    enable = true;
    autoStart = false;
    model = "/home/jay/.lmstudio/models/unsloth/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf";
    gpuLayers = 999;
    cpuMoe = true;
    cachedVariantMiB = 8000;
    threads = 32;
    extraArgs = [
      "--load-mode" "mmap"
      "--lazy-mode" "on"
      "-ot" "per_layer_token_embd=CPU"
      "-ub" "2048"
    ];
  };

  # Read-only VRAM endpoint for crumpet's GPU steward (remote/tailnet use)
  gpu-status.enable = true;
  sunshine.enable = true;
  sunshine.settings = {
    capture = "wlr";
    back_button_timeout = 0;
    output_name = 0;
  };

  nixnews.enable = true;
  nixnews.serve = true;

  # MOSS-Transcribe-Diarize (speaker-diarized transcription, ROCm)
  moss-transcribe = {
    enable = true;
    serve = true;
    autoStart = false;
  };

  # Classic speaker diarization (pyannote segmentation -> TitaNet embeddings
  # -> clustering) + faster-whisper word alignment, all on CPU so the GPU
  # stays with Ollama/MOSS; the counterpart of nemotron-diarize on nixos,
  # same port (7862) and jobs API.
  speaker-diarize = {
    enable = true;
    serve = true;
    enableTranscription = true;
  };

  # Video streaming (VLC/UPnP) — superseded by Jellyfin below
  minidlna.enable = false;

  # Jellyfin media server (password auth, web/app clients on the LAN)
  services.jellyfin = {
    enable = true;
    openFirewall = true;
  };
  users.users.jellyfin.extraGroups = [ "users" ];

  # Admin panel for the GPU/media services on this host (same UI as nixos)
  service-panel = {
    enable = true;
    units = [
      "moss-transcribe.service"
      "tailscale-serve-moss-transcribe.service"
      "speaker-diarize.service"
      "tailscale-serve-speaker-diarize.service"
      "ollama.service"
      "llama-mtp.service"
      "llama-mtp-cached.service"
      "sunshine.service"
      "jellyfin.service"
    ];
  };

  # Permitted insecure packages
  nixpkgs.config.permittedInsecurePackages = [
    "electron-25.9.0"
  ];

  # vLLM with ROCm + outlines-core version fix, scoped to avoid breaking other python3 packages (e.g. calibre)
  nixpkgs.overlays = [
    (final: prev: {
      vllm-rocm = let
        python3 = prev.python3.override {
          packageOverrides = pyFinal: pyPrev: {
            outlines = pyPrev.outlines.overridePythonAttrs (old: {
              postPatch = (old.postPatch or "") + ''
                substituteInPlace pyproject.toml \
                  --replace-fail 'outlines_core==0.2.11' 'outlines_core>=0.2.11,<0.3.0'
              '';
            });
            vllm = (pyPrev.vllm.override { rocmSupport = true; }).overridePythonAttrs (old: {
              env = (old.env or {}) // { VLLM_TARGET_DEVICE = "rocm"; };
              postPatch = (old.postPatch or "") + ''
                sed -i 's/raise RuntimeError("Unknown runtime environment")/return "0.13.0"/' setup.py; sed -i 's/ValueError("Unsupported platform, please use CUDA, ROCm, or CPU.")/["rocm"]/' setup.py || true
              '';
            });
          };
        };
      in python3.pkgs.vllm;
    })
  ];

  # Threadripper-specific packages
  environment.systemPackages = with pkgs; [
    (btop.override { rocmSupport = true; })
    wirelesstools
    iw
    wlr-randr
    gnome-randr
    # openrazer-daemon  # disabled with hardware.openrazer above
    # polychromatic
    onedrive
    cryptsetup
    tmux
    spice-gtk
    lact
    docker-credential-gcr
    pciutils
    joycond-cemuhook
    proton-vpn
    ffmpeg
    squashfsTools
    fuse
    linuxConsoleTools
    snyk
    openrgb
  ];

  system.stateVersion = "23.11";
}
