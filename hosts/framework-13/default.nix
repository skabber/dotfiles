# Framework 13 AMD - NixOS Configuration
{ config, pkgs, lib, ... }:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/common.nix
    ../../modules/desktop.nix
    ../../modules/rocm-dev.nix
    ../../modules/services/ollama.nix
    ../../modules/services/rclone-s3.nix
    ../../modules/services/flatpak.nix
    ../../modules/services/crucial-x8.nix
    ../../modules/services/moss-transcribe.nix
    ../../modules/services/speaker-diarize.nix
    ../../modules/services/llama-mtp.nix
  ];

  # Hostname
  networking.hostName = "nixos-framework-13";

  # ROCm development environment (RDNA 3.5). gfx90a is included so
  # composable_kernel (pulled in by torch rocmSupport via moss-transcribe)
  # stays evaluable — CK only builds for gfx9-class MFMA targets.
  rocm-dev = {
    enable = true;
    architecture = [ "gfx1150" "gfx90a" ];
  };

  # S3 bucket mount via rclone
  rclone-s3 = {
    enable = true;
    bucket = "crumpet-jay";
  };

  # Ollama + Open WebUI
  ollama.enable = true;
  ollama.igpuEnable = true;  # Radeon 890M (gfx1150) is an iGPU; ollama drops it by default
  ollama.autoStart = false;  # on-demand only: systemctl start ollama

  # llama.cpp (unsloth fork) with MTP speculative decoding — replaces
  # LM Studio's runtime for Qwen4-35B-A3B on port 1234 (LM Studio's own
  # server must stay stopped to avoid the port clash)
  llama-mtp = {
    enable = true;
    stopOnSleep = true;
    model = "/home/jay/.lmstudio/models/unsloth/Qwen4-35B-A3B-GGUF/UD-Q4_K_XL/Qwen4-35B-A3B-UD-Q4_K_XL-00001-of-00002.gguf";
    gpuLayers = 999;
    extraArgs = [
      "--load-mode" "mmap"
      "--lazy-mode" "on"
      "-ot" "per_layer_token_embd=CPU"
    ];
  };

  # MOSS-Transcribe-Diarize (speaker-diarized transcription, ROCm)
  # stock ROCm builds include native gfx1150 kernels, so no HSA masquerade needed
  moss-transcribe = {
    enable = true;
    serve = true;
    gfxVersion = null;
  };

  # Classic speaker diarization + faster-whisper on CPU — the counterpart of
  # MOSS above for when the iGPU is busy (same jobs API as nixos-ripper,
  # port 7862). Laptop values: 8 threads, the small ASR model from the local
  # HF cache for batch jobs and base for live sessions; the ONNX models are
  # fetched once per host (see speaker-diarize-api.md).
  speaker-diarize = {
    enable = true;
    serve = true;
    enableTranscription = true;
    asrModel = "small";
    streamAsrModel = "base";
    threads = 8;
    asrThreads = 8;
  };

  # Voice typing on the GPU: CrispASR runs Cohere Transcribe 2 through Vulkan
  # (RADV).
  programs.pond.hyprvoice = {
    engine = "crispasr";
    model = "cohere-transcribe-2";
  };

  # Built-in mics: analog inputs on the ALC285 codec (card pci-0000:c1:00.6).
  # The SoC's ACP DMIC card (acp-pdm-mach) enumerates but its capture is stuck
  # at -FS, and the generic HDA UCM assumes the opposite: it makes the dead DMIC
  # the default Mic1 and ranks the codec's phantom headset jack above its own
  # internal mic. The legacy ACP profile set gets both right (internal mic 89
  # > headset 88). Route volume 35% = Capture +30 dB, Boost 0; 100% is +60 dB
  # and clips room tone (WirePlumber remembers the route volume in its state).
  services.pipewire.wireplumber.extraConfig."50-framework13-internal-mic"."monitor.alsa.rules" = [
    {
      matches = [ { "device.name" = "alsa_card.pci-0000_c1_00.6"; } ];
      actions."update-props"."api.alsa.use-ucm" = false;
    }
  ];

  # Flatpak support
  flatpak.enable = true;

  # Image Flasher — GNOME disk-image flasher (USB sticks). The module
  # enables udisks2 + polkit via mkDefault; polkit is already enabled
  # explicitly below, so only udisks2 will be newly turned on.
  programs.gtk-flash.enable = true;

  programs.kdeconnect = {
    enable = true;
    package = null;
  };

  # Framework 13 specific kernel params
  boot.kernelParams = [
    "ttm.pages_limit=23068672"
    "button.lid_init_state=open"
    "resume=UUID=e04ba30f-d12b-46a9-9a10-de2e44f627a8"  # swap partition, for hibernate
  ];

  # Magic SysRq for recovery from GPU/sleep lockups (Alt+SysRq+REISUB)
  boot.kernel.sysctl."kernel.sysrq" = 1;

  # Custom geolocation provider
  services.geoclue2.geoProviderUrl = "https://api.beacondb.net/v1/geolocate";

  # Power management for laptop
  powerManagement.enable = true;

  # Disable WiFi power save (AX210: latency spikes + throughput fix)
  networking.networkmanager.wifi.powersave = false;

  # Lid switch behavior
  services.logind.settings.Login = {
    HandleLidSwitch = "suspend";
  };

  # The lid ACPI device on this unit is dead (never reports state or events),
  # so a bag wake cannot be detected from lid state. Instead: after resume,
  # watch /dev/input/event* — on battery with no input at all, go back to sleep.
  systemd.services.resuspend-if-untouched =
    let
      script = pkgs.writeShellScript "resuspend-if-untouched" ''
        set -euo pipefail
        if ${pkgs.systemd}/bin/systemd-ac-power; then exit 0; fi
        # settle: the wake path itself may emit spurious input events
        ${pkgs.coreutils}/bin/sleep 5
        # timeout kills cat at 30s (exit 124); with pipefail that would
        # abort the script before the suspend decision — force success
        activity=$(${pkgs.coreutils}/bin/timeout 30 ${pkgs.coreutils}/bin/cat /dev/input/event* 2>/dev/null | ${pkgs.coreutils}/bin/wc -c || true)
        if [ "$activity" -eq 0 ]; then
          echo "no input within 35s of wake on battery, suspending again"
          ${pkgs.systemd}/bin/systemctl suspend
        fi
      '';
    in
    {
      description = "Re-suspend when woken with no input on battery";
      after = [ "suspend.target" ];
      wantedBy = [ "suspend.target" ];
      serviceConfig = {
        Type = "oneshot";
        ExecStart = script;
      };
    };

  # Framework udev rules
  services.udev.packages = [ pkgs.via ];
  services.udev.extraRules = ''
    # Framework Laptop 13 - LED Matrix
    SUBSYSTEMS=="usb", ATTRS{idVendor}=="32ac", ATTRS{idProduct}=="0020", MODE="0660", TAG+="uaccess"
  '';

  # The AX210 under root port 0000:00:02.3 must be allowed to reach D3cold at
  # suspend: the SoC's s0i3 entry hangs whenever that slot stays powered. Every
  # suspend hung with pcie_port_pm=off (port pinned in D0) and with
  # d3cold_allowed=0 (D3hot), on kernels 7.3.4–7.3.6 alike; every suspend
  # resumed without them. Older iwlwifi firmware (89.b20dcd1f, linux-firmware
  # 20261019) came back with the card's PHY down ("retraining failed", config
  # space all ones, a plain rescan finds nothing); 89.a67023b2 survives it.
  # This is the safety net should a future firmware regress: hot-reset the
  # slot and re-enumerate it until it answers. Async so resume never blocks.
  powerManagement.resumeCommands = ''
    ${pkgs.systemd}/bin/systemd-run --collect --no-block --unit=ax210-recover ${
      pkgs.writeShellScript "ax210-recover" ''
        set -u
        port=/sys/bus/pci/devices/0000:00:02.3
        card=/sys/bus/pci/devices/0000:c0:00.0
        alive() { [ "$( ${pkgs.coreutils}/bin/od -An -tx4 -N4 $card/config 2>/dev/null | ${pkgs.coreutils}/bin/tr -d ' \n')" = "27258086" ]; }
        for attempt in 1 2 3 4 5 6; do
          alive && exit 0
          echo 1 > $port/reset_subordinate 2>/dev/null || true
          ${pkgs.coreutils}/bin/sleep 1
          [ -e $card ] && echo 1 > $port/remove
          echo 1 > /sys/bus/pci/rescan
          alive && { echo "AX210 back on attempt $attempt"; exit 0; }
          ${pkgs.coreutils}/bin/sleep 2
        done
        echo "AX210 still dead after reset + rescan; needs a reboot"
        exit 1
      ''
    } || true
  '';

  # Fingerprint
  services.fprintd.enable = true;

  # Crucial X8 CIFS share (served by nixos)
  crucial-x8.enable = true;

  # Security
  security.polkit.enable = true;
  security.sudo.enable = true;

  # libvirt for VMs
  virtualisation.libvirtd.enable = true;

  # Workaround: upstream virt-secret-init-encryption.service hardcodes /usr/bin/sh
  # which doesn't exist on NixOS. Override ExecStart with Nix store paths.
  # https://github.com/NixOS/nixpkgs/issues/496836
  systemd.services.virt-secret-init-encryption.serviceConfig.ExecStart = let
    dd = "${pkgs.coreutils}/bin/dd";
    systemd-creds = "${pkgs.systemd}/bin/systemd-creds";
  in lib.mkForce [
    ""
    "${pkgs.bash}/bin/bash -c 'umask 0077 && (${dd} if=/dev/random status=none bs=32 count=1 | ${systemd-creds} encrypt --name=secrets-encryption-key - /var/lib/libvirt/secrets/secrets-encryption-key)'"
  ];

  # Framework-specific packages
  environment.systemPackages = with pkgs; [
    (btop.override { rocmSupport = true; })
    pulseaudio
    dwarfs
    meson
    fprintd
    inputmodule-control
    proton-vpn
    libnotify
    ffmpeg
  ];

  # Permitted insecure packages
  nixpkgs.config.permittedInsecurePackages = [
    "electron-25.9.0"
    "freeimage-3.18.0-unstable-2024-04-18"
  ];

  system.stateVersion = "25.05";
}
