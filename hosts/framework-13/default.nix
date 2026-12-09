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
  # LM Studio's runtime for qwen3.8-flash-next on port 1234 (~1.5x tok/s;
  # LM Studio's own server must stay stopped to avoid the port clash)
  llama-mtp = {
    enable = true;
    model = "/home/jay/.lmstudio/models/unsloth/Qwen3.8-Flash-Next-GGUF/Qwen3.8-Flash-Next-UD-Q3_K_XL-00001-of-00003.gguf";
    draftModel = "/home/jay/.lmstudio/mtp/mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf";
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

  # 7.3.4: 7.3.5+ never returns from s2idle on this board (journal ends at
  # "PM: suspend entry"); firmware from the same rev so the suspend path
  # matches the last good build. mkBefore wins file collisions over the
  # current snapshot that enableRedistributableFirmware still pulls in.
  boot.kernelPackages = pkgs.linuxPackagesPinned;
  hardware.firmware = lib.mkBefore [ pkgs.linuxFirmwarePinned ];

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
    # AX210 (under root port 0000:00:02.3) loses power in D3cold and comes
    # back unreadable; keep card and port out of D3cold. pcie_port_pm=off did
    # this for every root port — iGPU and USB4 included, pinned in D0 across
    # s2idle — and the machine hung on every suspend from kernel 7.3.5 on.
    SUBSYSTEM=="pci", ATTR{vendor}=="0x8086", ATTR{device}=="0x2725", ATTR{d3cold_allowed}="0"
    SUBSYSTEM=="pci", KERNEL=="0000:00:02.3", ATTR{d3cold_allowed}="0"
  '';

  # If the card still comes back with its link down (config space reads all
  # ones), re-enumerate its root port so iwlwifi probes it afresh.
  powerManagement.resumeCommands = ''
    id=$(${pkgs.coreutils}/bin/od -An -tx4 -N4 /sys/bus/pci/devices/0000:c0:00.0/config 2>/dev/null | ${pkgs.coreutils}/bin/tr -d ' \n' || true)
    if [ "$id" != "27258086" ]; then
      echo 1 > /sys/bus/pci/devices/0000:00:02.3/remove
      echo 1 > /sys/bus/pci/rescan
    fi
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
