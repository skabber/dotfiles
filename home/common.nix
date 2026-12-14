# Common Home Manager configuration shared across all machines
{
  config,
  pkgs,
  lib,
  delta,
  ...
}:

{
  home.stateVersion = "23.11";

  # Common packages for all machines
  home.packages = with pkgs; [
    # Core tools
    ghostty
    ghostty.terminfo
    lsof
    cemu
    rpcs3
    file-roller
    htop
    git
    bitwarden-desktop
    git-lfs
    gh
    tea
    hub
    tig
    ripgrep
    unzip
    zip
    jq
    tmux
    alsa-utils
    ffmpeg
    superfile
    proton-vpn
    vlc
    notion-electron

    # Development
    nodejs_24
    direnv
    starship
    vim
    neovim
    devenv
    nsz
    awscli2
    codegraph
    kiro
    (omp.overrideAttrs (old: {
      buildInputs = (old.buildInputs or [ ]) ++ [
        oniguruma
        zstd
      ];
    }))

    # Language servers
    vscode-langservers-extracted
    yaml-language-server
    nil
    nixd
    marksman
    markdown-oxide
    dockerfile-language-server
    docker-compose-language-service

    # Desktop apps
    vscode
    google-chrome
    slack
    discord
    obsidian
    delta.packages.${pkgs.stdenv.hostPlatform.system}.delta
    flatpak
    (appimage-run.override { extraPkgs = p: [ p.libgpg-error ]; })
    impression

    # Utilities (local packages)
    (pkgs.callPackage ../pkgs/proton-drive-cli.nix {})
    (pkgs.callPackage ../pkgs/hermes.nix { })
    (pkgs.callPackage ../pkgs/orca.nix { })
    (pkgs.callPackage ../pkgs/zcode.nix { })
    (pkgs.callPackage ../pkgs/eglantine.nix { })

    # Agent stuff
    t3code
    agent-browser
    herdr
    (pkgs.stdenvNoCC.mkDerivation rec {
      pname = "grayboard";
      version = "4.0.1";
      src = pkgs.fetchurl {
        url = "https://github.com/nolnoch/grayboard/releases/download/v${version}/grayboard-linux-x64";
        sha256 = "f14a7199af477d88d220973696767c7729afe40a82cabc39bc249c0dd966d986";
      };
      dontUnpack = true;
      dontFixup = true;
      nativeBuildInputs = [ pkgs.makeWrapper ];
      installPhase = ''
        install -Dm755 "$src" "$out/libexec/grayboard"
        makeWrapper ${pkgs.stdenv.cc.bintools.dynamicLinker} "$out/bin/grayboard" \
          --add-flags "$out/libexec/grayboard"
      '';
    })
    (pkgs.callPackage ../pkgs/ax.nix { })
    kubectl
    k9s

    # Utilities
    # trayscale  # FIXME: broken with Go 1.26 in nixpkgs (gvisor build tag conflict)
    yazi
    fastfetch
    fzf
    zoxide
    eza
    bat

    # GNOME extensions
    gnomeExtensions.tailscale-qs
    # gnomeExtensions.pano
    gnomeExtensions.gsconnect
  ];

  # Git configuration
  programs.git = {
    enable = true;
    signing.format = "openpgp";
    settings = {
      user.name = "Jay Graves";
      user.email = "jay@skabber.com";
      commit.gpgSign = true;
    };
    includes = [
      { path = "~/.gitconfig"; }
    ];
  };

  # Dotfiles
  home.file.".gitconfig".source = ../gitconfig;
  home.file.".zshrc".source = ../zshconfig;

  programs.ssh = {
    enable = true;
    enableDefaultConfig = false;
    settings = {
      "*" = {
        IdentityAgent = "${config.home.homeDirectory}/.bitwarden-ssh-agent.sock";
      };
      "nixos" = {
        HostName = "nixos.tail69fe1.ts.net";
        User = "jay";
      };
      "nixos-ripper" = {
        HostName = "nixos-ripper.tail69fe1.ts.net";
        User = "jay";
      };
    };
  };

  home.sessionVariables = {
    GRAYBOARD_SERVER = "https://nixos.tail69fe1.ts.net:8447";
    SSH_AUTH_SOCK = "${config.home.homeDirectory}/.bitwarden-ssh-agent.sock";
  };

  xdg.mimeApps = {
    enable = true;
    defaultApplications = {
      "x-scheme-handler/http" = [ "google-chrome.desktop" ];
      "x-scheme-handler/https" = [ "google-chrome.desktop" ];
      "text/html" = [ "google-chrome.desktop" ];
      "application/xhtml+xml" = [ "google-chrome.desktop" ];
    };
  };

  # Direnv
  programs.direnv = {
    enable = true;
    nix-direnv.enable = true;
  };

  # Starship prompt
  programs.starship = {
    enable = true;
    settings = {
      add_newline = false;
      scan_timeout = 2000;
      package.disabled = true;
    };
  };

  # GNOME — show Log Out in the system menu (hidden by default on single-user systems)
  dconf.settings = {
    "org/gnome/shell" = {
      always-show-log-out = true;
      enabled-extensions = [ "gsconnect@andyholmes.github.io" ];
    };
  };
}
