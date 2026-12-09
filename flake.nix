{
  description = "Multi-machine NixOS configuration";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    # Pinned so LibreOffice stops rebuilding from source on every --upgrade:
    # it must come from a nixpkgs instance free of the openldap override in
    # modules/common.nix (LibreOffice depends on openldap, and overriding it
    # invalidates the binary cache for both). The 26.05 release branch keeps
    # both libreoffice and dwarfs binary-cached (dwarfs is broken on
    # unstable; see lib/mkHost.nix). The previous pin (b5aa0fbd, unstable)
    # served a broken tarball — no root default.nix and a missing bison —
    # which broke every host build, so verify a rev actually evaluates
    # before pinning unstable again.
    nixpkgs-libreoffice.url = "github:NixOS/nixpkgs/nixos-26.05";
    # Pinned to the previous nixpkgs lock rev (the tree the running system was
    # built from) so calibre substitutes from cache: on current unstable its
    # chain is unbuildable — pyopenjtalk-plus (piper-tts dep) fails its test
    # suite under Cython 3.3 (fixed in master dfb035a64942 but not yet in a
    # channel rev), and speech-dispatcher 0.12.1 silently installs no python
    # bindings under python 3.14, breaking calibre's test_speech_dispatcher
    # and its speech-dispatcher TTS backend at runtime. Drop when unstable
    # builds calibre green again.
    nixpkgs-calibre.url = "github:NixOS/nixpkgs/698c6234852b85fc3ec2be1fc67eb0416eec0417";
    # opencode 2.2.5's node_modules FOD hash went stale on unstable (1d06008):
    # the npm/bun registry drifted from what was hashed at commit time, so every
    # build fails with a hash mismatch. Master fixed the hash in c399e1b
    # ("opencode: fix hash", 2026-11-04) but nixos-unstable hasn't advanced past
    # the stale rev yet. lib/mkHost.nix callPackages the fixed package.nix
    # against the main nixpkgs, so only opencode itself rebuilds. Drop this
    # input + overlay once unstable contains c399e1b.
    nixpkgs-opencode.url = "github:NixOS/nixpkgs/c399e1b7fb90789e3e032784ef8ad98ba9907169";
    # framework-13 (Ryzen AI 300) suspends reliably on linuxPackages_latest
    # 7.3.4 and hangs on every s2idle from 7.3.5 on: the journal stops at "PM:
    # suspend entry", nothing reaches pstore, and pcie_port_pm=off was ruled
    # out. The same bump moved linux-firmware 20261019 → 20261124, so both
    # come from this rev (lib/mkHost.nix). framework-16 shares the kernel.
    # Drop when a kernel that suspends on this board lands in unstable.
    nixpkgs-kernel.url = "github:NixOS/nixpkgs/1a08097fc1ed85575db39763b2c4a5d8970a37ba";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    kokoro-fastapi-nix = {
      url = "github:mndfcked/kokoro-fastapi-nix";
    };
    wallbag-rust = {
      url = "git+https://nixos.tail69fe1.ts.net:3000/skabber/wallbag-rust.git";
      flake = false;
    };
    gtk-flash = {
      url = "git+https://nixos.tail69fe1.ts.net:3000/skabber/gtk-flash.git";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    pain = {
      url = "github:skabber/pain";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    ambxst = {
      url = "github:Axenide/Ambxst/1.4.2";
    };
    delta = {
      url = "github:zed-industries/delta-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    grayboard = {
      # feat/nix-packaging (nolnoch/grayboard#629) until a release ships
      # nix/module.nix: feat/nix-flake and v3.2.0 carry the package only.
      url = "github:nolnoch/grayboard/feat/nix-packaging";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Source-only: packaged by pkgs/pond-interface.nix. Pinned to the rev the
    # pond-shell / pond-lockscreen / pond-wallpaper PKGBUILDs track.
    pond-interface = {
      url = "github:bflycomputer/pond-interface/f55da1332a490756dcf555d0c83fb3dea371be71";
      flake = false;
    };
    # Source-only: packaged by pkgs/hyprvoice.nix. v1.0.2, the release the AUR
    # package tracks. Upstream is archived (author moved to macOS), so expect
    # to bump this to a fork rather than a newer tag.
    hyprvoice = {
      url = "github:LeonardoTrapani/hyprvoice/2b1c94824585f37df260b522e2c343fc1d58ef93";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-libreoffice,
      nixpkgs-calibre,
      nixpkgs-opencode,
      nixpkgs-kernel,
      home-manager,
      kokoro-fastapi-nix,
      wallbag-rust,
      gtk-flash,
      pain,
      ambxst,
      delta,
      grayboard,
      pond-interface,
      hyprvoice,
      ...
    }:
    let
      system = "x86_64-linux";
      # import (not legacyPackages) so the unfree proton-drive-cli in `packages`
      # evaluates under `nix flake check`; system configs get allowUnfree from
      # modules/common.nix separately.
      pkgs = import nixpkgs { inherit system; config.allowUnfree = true; };

      inherit (import ./lib/mkHost.nix {
        inherit self nixpkgs nixpkgs-libreoffice nixpkgs-calibre nixpkgs-opencode nixpkgs-kernel home-manager system ambxst delta grayboard pond-interface hyprvoice;
      }) mkHost;
    in
    {
      packages.${system} = {
        proton-drive-cli = pkgs.callPackage ./pkgs/proton-drive-cli.nix { };
        default = pkgs.callPackage ./pkgs/proton-drive-cli.nix { };
        pond-interface = pkgs.callPackage ./pkgs/pond-interface.nix { inherit pond-interface; };
        hyprvoice = pkgs.callPackage ./pkgs/hyprvoice.nix { inherit hyprvoice; };
        vicinae-pond = pkgs.callPackage ./pkgs/vicinae-pond.nix { };
        crispasr = pkgs.callPackage ./pkgs/crispasr.nix { };
      };

      nixosConfigurations = {
        nixos-ripper = mkHost {
          hostname = "nixos-ripper";
          extraModules = [
            (_: { environment.systemPackages = [ pain.packages.${system}.default ]; })
          ];
        };
        framework-13 = mkHost {
          hostname = "framework-13";
          extraModules = [
            gtk-flash.nixosModules.default
          ];
        };
        framework-16 = mkHost {
          hostname = "framework-16";
          extraModules = [
            grayboard.nixosModules.default
          ];
        };
        nixos = mkHost {
          hostname = "nixos";
          extraSpecialArgs = { inherit wallbag-rust; };
          extraModules = [
            kokoro-fastapi-nix.nixosModules.default
            grayboard.nixosModules.default
          ];
        };
      };
    };
}
