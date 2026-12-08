# Framework 13 - Home Manager configuration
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

  # Framework 13 specific packages
  home.packages = with pkgs; [
    # Development
    zed-editor
    awscli2
    espup
    bruno

    # Media & productivity
    # cider
    heroic
    libreoffice
    obs-studio
    audacity
    lmstudio

    # Gaming
    ryubing
    bottles

    # Hardware tools
    system76-keyboard-configurator
    framework-tool
    via
    dualsensectl
    nvtop

    # Terminal
    warp-terminal
    nushell

    # Other
    gjs
    vte
    android-studio

    # Speech
    crispasr
    cohere-transcribe

    # Cosmic DE
    cosmic-term
    cosmic-edit
    cosmic-bg
    cosmic-osd
    cosmic-comp
    cosmic-randr
    cosmic-panel
    cosmic-icons
    cosmic-greeter
    cosmic-files
    cosmic-applets
    cosmic-settings
    cosmic-launcher
    cosmic-screenshot
    cosmic-app-library
    cosmic-design-demo
    cosmic-notifications
    cosmic-settings-daemon
    cosmic-workspaces-epoch
    postgresql
    elf2uf2-rs
  ];
}
