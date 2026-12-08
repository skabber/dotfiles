# nixos-ripper (Threadripper 1) - Home Manager configuration
{
  config,
  pkgs,
  lib,
  ...
}:

let
  modelDir = "/home/jay/models/cohere-transcribe-2.0-GGUF";
  cohere-transcribe = pkgs.writeShellScriptBin "cohere-transcribe" ''
    model=${modelDir}/cohere-transcribe-2-q8_0.gguf
    if [ ! -f "$model" ]; then
      echo "cohere-transcribe: $model missing — fetch it once with:" >&2
      echo "  hf download cstr/cohere-transcribe-2.0-GGUF cohere-transcribe-2-q8_0.gguf --local-dir ${modelDir}" >&2
      exit 1
    fi
    exec ${lib.getExe pkgs.crispasr} -m "$model" "$@"
  '';
in
{
  imports = [
    ./common.nix
    ./hyprland.nix
  ];

  # nixos-ripper specific packages
  home.packages = with pkgs; [
    # Development
    libreoffice
    android-studio
    rustup
    go
    delve
    zig
    zig-shell-completions
    gopls
    taplo
    # openvscode-server  # broken in nixpkgs - network issue during build
    zed-editor
    postman
    bruno
    lmstudio

    # Media & productivity
    # cider
    # heroic  # broken in nixpkgs - electron-39 patch failure
    obs-studio

    calibre

    # Gaming
    ryubing
    moonlight-qt
    evdevhook2

    # Hardware tools
    system76-keyboard-configurator
    remmina
    rpi-imager
    via
    dualsensectl
    nvtopPackages.amd

    # Terminal & shell
    warp-terminal
    nushell
    fd
    eza
    dust
    dua

    # Utilities
    fermyon-spin
    gjs
    vte
    espup
    elf2uf2-rs
    # sunshine
    zoom-us

    # Speech
    crispasr
    cohere-transcribe

    # GNOME extensions
    # gnomeExtensions.pano
    gnomeExtensions.xremap
    xremap
  ];

  home.sessionVariables = {
    HSA_OVERRIDE_GFX_VERSION = "10.3.0";
  };
}
