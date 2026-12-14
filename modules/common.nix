# Common NixOS configuration shared across all machines
{ config, pkgs, lib, ... }:

{
  # Nix settings
  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    substituters = [
      "https://cache.nixos.org"
      "https://nix-community.cachix.org"
      "https://cache.nixos-cuda.org"
    ];
    trusted-public-keys = [
      "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
      "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
      "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M="
    ];
    # Per-build core cap. The Nix default (cores = 0) lets each build use ALL
    # cores, so a single ROCm kernel build (rocblas/miopen) OOMs the machine
    # regardless of max-jobs. 8 bounds peak RAM per build (~24 GB heaviest)
    # without starving the big ROCm builds of parallelism.
    cores = 8;
  };
  nix.optimise.automatic = true;
  nix.gc = { automatic = true; dates = "weekly"; options = "--delete-older-than 7d"; };

  # Bootloader
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.configurationLimit = 10;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelPackages = lib.mkDefault pkgs.linuxPackages_latest;

  # Graphical boot splash
  boot.plymouth.enable = true;
  boot.consoleLogLevel = 0;
  boot.kernelParams = [ "quiet" "splash" "loglevel=3" ];

  # Networking
  networking.networkmanager.enable = true;

  # Internationalization
  i18n.defaultLocale = "en_US.UTF-8";
  i18n.extraLocaleSettings = {
    LC_ADDRESS = "en_US.UTF-8";
    LC_IDENTIFICATION = "en_US.UTF-8";
    LC_MEASUREMENT = "en_US.UTF-8";
    LC_MONETARY = "en_US.UTF-8";
    LC_NAME = "en_US.UTF-8";
    LC_NUMERIC = "en_US.UTF-8";
    LC_PAPER = "en_US.UTF-8";
    LC_TELEPHONE = "en_US.UTF-8";
    LC_TIME = "en_US.UTF-8";
  };

  # Allow unfree packages
  nixpkgs.config.allowUnfree = true;

  # Packages pinned to a pristine import of the same nixpkgs tree so their
  # derivations stay byte-identical to Hydra's builds and substitute from
  # cache.nixos.org. Global overlays/config poison them transitively:
  # - rocmPackages: python package overrides leak into hipblaslt (nanobind)
  #   and tensile -> rocblas/hipblas/miopen, hours of Tensile compilation.
  # (calibre used to be pinned here for the same reason; since the 2026-10
  # lock it comes from a separate rev-pinned input — see lib/mkHost.nix.)
  # (The python test-skip overrides that used to live here — patool, scipy,
  # python-gnupg, anyio, twisted — were dropped 2026-10-13: Hydra is green
  # on all of them, and scipy's flaky test is deselected upstream on py3.12.)
  nixpkgs.overlays = [
    (final: prev: {
      rocmPackages = (import prev.path { system = prev.stdenv.hostPlatform.system; }).rocmPackages;
    })
    # btop resolves its libs via DT_RPATH rather than RUNPATH: dev shells that
    # export an older stdenv.cc.cc.lib on LD_LIBRARY_PATH (crumpet-app,
    # whisperx-rocm, ...) shadow RUNPATH and btop dies with "version
    # `GLIBCXX_3.4.35' not found"; RPATH is searched before LD_LIBRARY_PATH.
    # Runs in postPatchelf because upstream's --add-rpath (rocmSupport) flips
    # an existing RPATH back to RUNPATH.
    (final: prev: {
      btop = prev.btop.overrideAttrs (old: {
        postPhases = lib.unique ((old.postPhases or [ ]) ++ [ "postPatchelf" ]);
        postPatchelf = (old.postPatchelf or "") + ''
          patchelf --force-rpath --set-rpath "$(patchelf --print-rpath "$out/bin/btop")" "$out/bin/btop"
        '';
      });
    })
    # python312 remains only as the interpreter for runtime venvs (moss's
    # vllm, freetoken's uv) — nothing consumes python312Packages anymore, so
    # the override below is dormant insurance: Hydra doesn't build the 3.12
    # set, so any future python312 package compiles locally WITH tests, where
    # anyio 4.14.2's TLS/BlockingPortal tests fail (they pass on 3.14, which
    # Hydra builds). Scoped to the 3.12 interpreter only; a global
    # pythonPackagesExtensions override would re-poison calibre/ROCm out of
    # the binary cache.
    (final: prev: {
      python312 = prev.python312.override {
        packageOverrides = _pyFinal: pyPrev: {
          anyio = pyPrev.anyio.overridePythonAttrs (old: {
            disabledTests = (old.disabledTests or [ ]) ++ [
              "test_tls_connectable"
              "test_start_crash_before_started_call"
              "test_start_crash_after_started_call"
              "test_cancel_portal_future"
              "test_run_sync_worker_cyclic_references"
            ];
          });
        };
      };
    })
  ];

  # Common system packages
  environment.systemPackages = with pkgs; [
    systemd
    zsh
    openssl
    wget
    helix
    jq
    file
    lshw
    usbutils
    gnumake
    gcc
    cmake
    openssl.dev
    mosh
    docker-compose
    tailscale
    pavucontrol
    pipewire
    networkmanagerapplet
    gnome-tweaks
    opencode

    # GStreamer for audio playback (respects system volume)
    gst_all_1.gstreamer
    gst_all_1.gstreamer.dev
    gst_all_1.gst-plugins-base
    gst_all_1.gst-plugins-good
    gst_all_1.gst-plugins-bad
    gst_all_1.gst-plugins-ugly

    python3Packages.huggingface-hub
    (appimage-run.override { extraPkgs = p: [ p.libgpg-error ]; })
  ];

  # GStreamer environment setup for NixOS
  environment.variables = {
    GST_PLUGIN_PATH = lib.makeSearchPath "lib/gstreamer-1.0" [
      pkgs.gst_all_1.gstreamer.out
      pkgs.gst_all_1.gst-plugins-base
      pkgs.gst_all_1.gst-plugins-good
      pkgs.gst_all_1.gst-plugins-bad
      pkgs.gst_all_1.gst-plugins-ugly
    ];
    GST_PLUGIN_SYSTEM_PATH_1_0 = lib.makeSearchPath "lib/gstreamer-1.0" [
      pkgs.gst_all_1.gstreamer.out
      pkgs.gst_all_1.gst-plugins-base
      pkgs.gst_all_1.gst-plugins-good
      pkgs.gst_all_1.gst-plugins-bad
      pkgs.gst_all_1.gst-plugins-ugly
    ];
  };

  # User account
  users.users.jay = {
    isNormalUser = true;
    description = "Jay Graves";
    extraGroups = [ "networkmanager" "wheel" "docker" "video" "render" "tty" "dialout" "nginx" "systemd-journal" "scanner" "input" ];
    packages = [ ];
    shell = pkgs.zsh;
  };

  # Common services
  services.openssh.enable = true;
  services.dbus.enable = true;
  services.tailscale.enable = true;
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.allowedUDPPortRanges = [
    { from = 60000; to = 61000; }
  ];
  services.fwupd.enable = true;
  services.printing.enable = true;
  hardware.sane.enable = true;
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
  };
  services.geoclue2.enable = true;
  services.automatic-timezoned.enable = true;

  # Programs
  programs.zsh = {
    enable = true;
    syntaxHighlighting.enable = true;
    interactiveShellInit = ''
      source $(fzf-share)/key-bindings.zsh
      source $(fzf-share)/completion.zsh
    '';
    loginShellInit = ''
      cd ~/dotfiles
    '';
  };
  programs._1password.enable = true;
  programs._1password-gui = {
    enable = true;
    polkitPolicyOwners = [ "jay" ];
  };
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    dedicatedServer.openFirewall = true;
  };

  # Docker
  virtualisation.docker.enable = true;

  # Security
  security.rtkit.enable = true;

  # Bitwarden "Unlock with system authentication": the app's auto-setup writes to
  # /usr (impossible on NixOS), so register its polkit action ourselves. Bitwarden
  # itself is installed via Home Manager, so this action isn't picked up otherwise.
  environment.etc."polkit-1/actions/com.bitwarden.Bitwarden.policy".source =
    "${pkgs.bitwarden-desktop}/share/polkit-1/actions/com.bitwarden.Bitwarden.policy";

  # nix-ld for dynamically linked binaries (e.g., cargo-installed tools)
  programs.nix-ld.enable = true;
  programs.nix-ld.libraries = with pkgs; [
    openssl
    # TotK decomp (~/ROMS/Switch/decomp): the setup AppImage compiles a
    # dynamically linked `totk` whose bundled SDL3 hard-depends on the host
    # X11/Wayland/Vulkan stack. The setup's "Preparing the shaders" step runs
    # `totk` itself, which failed with `libdecor-0.so.0: cannot open shared
    # object file` (exit 127) because nix-ld provided none of these. With them
    # here, `totk` also runs bare (`./totk`) — no steam-run needed.
    libdecor
    alsa-lib
    libpulseaudio
    vulkan-loader
    wayland
    libxkbcommon
    fribidi
    libx11
    libxext
    libxcursor
    libxi
    libxfixes
    libxrandr
    libxscrnsaver
    libxtst
  ];
}
