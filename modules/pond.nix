# Pond desktop: niri (scrollable tiling) driven by Pond's Quickshell shell —
# sidebar, settings, notifications, media/volume/brightness — with Pond's lock
# screen, screenshot tool and the Vicinae launcher. Imported by
# desktop-base.nix so the option exists everywhere; desktop.nix enables it on
# the AMD hosts alongside Hyprland. The SDDM session is niri's own ("Niri"):
# the shell attaches through ~/.config/niri/config.kdl.
#
# On NixOS, Pond's Arch assumptions are bridged by the package (pkgs/
# pond-interface.nix) and this module:
#   - `qs` → pond-qs, a quickshell wrapper carrying the QML import path and
#     every helper binary on PATH (keybinds and autostart are patched).
#   - /etc/xdg/quickshell/pond-shell → the shell tree, so `pond-qs -c
#     pond-shell` (media keys, IPC) resolves like on Arch.
#   - ~/.config/niri/config.kdl and shell/ are store symlinks (immutable);
#     cfg/*.kdl are seeded once as writable files because the settings panels
#     rewrite them (display, input, keybinds).
#   - xwayland-satellite is on the system PATH: niri probes for it when it
#     starts and, finding it, creates the X11 socket, exports DISPLAY and
#     spawns it on demand for X11 apps (Steam). No niri config is involved.
#   - ~/.config/niri/local.kdl is the modules' own drop-in: config.kdl includes
#     it optionally, so binds for session services enabled here (hyprvoice)
#     need neither a Pond rebuild nor a touch of the user's cfg/.
#   - Pond Gramercy is proprietary and not redistributed; fontconfig maps it
#     to Onest, Pond's UI face.
{ config, pkgs, lib, ... }:

let
  cfg = config.programs.pond;
  hyprvoice = cfg.hyprvoice;
  niriDefaults = "${cfg.package}/share/pond-interface/config/niri";

  # SDDM entry, like Hyprland (Ambxst) in desktop.nix. Pond is niri with the
  # shell attached through ~/.config/niri/config.kdl, so the session runs
  # niri's own session wrapper; this one gives the entry its name and is the
  # place for Pond-only session environment.
  pondSession = pkgs.writeShellScriptBin "pond-session" ''
    exec ${config.programs.niri.package}/bin/niri-session
  '';

  pondSessionDesktop = (pkgs.writeTextDir "share/wayland-sessions/pond.desktop" ''
    [Desktop Entry]
    Name=Pond
    Comment=Pond desktop: niri with the Pond shell
    Exec=${pondSession}/bin/pond-session
    TryExec=${pondSession}/bin/pond-session
    DesktopNames=niri
    Type=Application
  '') // { providedSessions = [ "pond" ]; };

  # Seeded once; `hyprvoice configure` owns the file afterwards. Local
  # whisper.cpp keeps the first run key-free and offline. hyprvoice's own thread
  # default (NumCPU-1) is slower than a fixed pool on short clips for many-core
  # hosts.
  hyprvoiceConfig = pkgs.writeText "hyprvoice-config.toml" ''
    [recording]
    sample_rate = 16000
    channels = 1
    format = "s16"
    buffer_size = 8192
    channel_buffer_size = 30
    timeout = "5m"

    [transcription]
    provider = "whisper-cpp"
    model = "${hyprvoice.model}"
    language = "en"
    threads = 8

    [injection]
    backends = ["ydotool", "wtype", "clipboard"]
    ydotool_timeout = "5s"
    wtype_timeout = "5s"
    clipboard_timeout = "3s"

    [notifications]
    enabled = true
    type = "desktop"

    [llm]
    enabled = false
  '';

  # hyprvoice resolves `whisper-cli` on its own PATH, so the engine is whichever
  # package answers to that name. CrispASR takes whisper.cpp's command line
  # verbatim; its clean mode drops fillers and repetitions, the cleanup
  # hyprvoice would otherwise need an LLM pass for.
  #
  # It is also where the take is level-normalized: a webcam mic puts speech
  # near its own noise floor, and Cohere returns nothing below about -5 dB SNR
  # (measured against a -49 dBFS floor). dynaudnorm keeps it transcribing to
  # roughly -13 dB without touching clean audio; the afftdn denoiser did not
  # help, nor did CrispASR's --sensitivity presets.
  whisperCli =
    if hyprvoice.engine == "crispasr" then
      pkgs.writeShellScriptBin "whisper-cli" ''
        set -euo pipefail
        # hyprvoice runs: whisper-cli -m MODEL -l LANG -nt -np -f FILE [-t N]
        orig=("$@")
        input=
        args=()
        while [ $# -gt 0 ]; do
          case $1 in
            -f) input=$2; shift 2 ;;
            *) args+=("$1"); shift ;;
          esac
        done
        [ -n "$input" ] || exec ${pkgs.crispasr}/bin/crispasr --transcript-mode clean "''${orig[@]}"
        prepared="''${input%.wav}.norm.wav"
        trap '${pkgs.coreutils}/bin/rm -f "$prepared"' EXIT
        if ${pkgs.ffmpeg-headless}/bin/ffmpeg -nostdin -v error -y -i "$input" \
          -af dynaudnorm=f=100:g=7:m=20 -ar 16000 -ac 1 -c:a pcm_s16le "$prepared"; then
          input=$prepared
        else
          # Leave the take as recorded.
          ${pkgs.coreutils}/bin/rm -f "$prepared"
        fi
        status=0
        ${pkgs.crispasr}/bin/crispasr --transcript-mode clean "''${args[@]}" -f "$input" || status=$?
        exit $status
      ''
    else
      pkgs.whisper-cpp;

  hyprvoicePkg = hyprvoice.package.override { inherit whisperCli; };

  # hyprvoice manages models itself (`hyprvoice model download`, or the
  # configure TUI) under ~/.local/share, ignoring XDG_DATA_HOME; this only
  # bootstraps the one the seed names. No compgen: nixpkgs' bash 5.3 does not
  # provide it.
  hyprvoiceFetchModel = pkgs.writeShellScript "hyprvoice-fetch-model" ''
    set -euo pipefail
    for model in "$HOME"/.local/share/hyprvoice/models/whisper/ggml-*.bin "$HOME"/.local/share/hyprvoice/models/whisper/*.gguf; do
      [ -e "$model" ] && exit 0
    done
    exec ${hyprvoicePkg}/bin/hyprvoice model download ${hyprvoice.model}
  '';

  # Seeded once; Pond's settings panel (System → Lock & sleep) owns the file
  # from then on. Pond's own defaults are "never" for all three, so without
  # this the Pond session has no idle handling now that hypridle is
  # Hyprland-only (modules/desktop.nix). Battery mirrors config/hypr/
  # hypridle.conf; on AC nothing suspends.
  idleSeed = pkgs.writeText "pond-idle.json" (builtins.toJSON {
    pluggedIn.lock = 600;
    pluggedIn.display = 1200;
    pluggedIn.sleep = 0;
    battery.lock = 300;
    battery.display = 300;
    battery.sleep = 900;
  });
in
{
  options.programs.pond = {
    enable = lib.mkEnableOption "the Pond desktop session (niri + pond-interface)";
    package = lib.mkPackageOption pkgs "pond-interface" { };
    vicinaePackage = lib.mkPackageOption pkgs "vicinae" { };
    plymouthTheme = lib.mkEnableOption "Pond's Plymouth boot theme";

    # Voice typing on Mod+R: hyprvoice's daemon records through PipeWire,
    # transcribes and types the result into the focused window.
    hyprvoice = {
      enable = lib.mkEnableOption "hyprvoice voice typing (Mod+R) in the Pond session";
      package = lib.mkPackageOption pkgs "hyprvoice" { };
      engine = lib.mkOption {
        type = lib.types.enum [
          "whisper-cpp"
          "crispasr"
        ];
        default = "whisper-cpp";
        description = ''
          Engine hyprvoice runs as {command}`whisper-cli` for local
          transcription. {option}`"whisper-cpp"` is whisper.cpp on the CPU;
          {option}`"crispasr"` is CrispASR ({pkg}`crispasr`), which answers to
          the same command line, offloads through Vulkan and is the only way
          to run the Cohere Transcribe models. It transcribes in CrispASR's
          clean mode (no fillers or repetitions).
        '';
      };
      model = lib.mkOption {
        type = lib.types.enum [
          "tiny.en"
          "base.en"
          "small.en"
          "medium.en"
          "cohere-transcribe-2"
          "cohere-transcribe-2-nano"
        ];
        default = "small.en";
        description = ''
          Local model the seeded hyprvoice config starts with, fetched on
          first login. The Cohere Transcribe models need
          {option}`engine = "crispasr"`. Switch provider or model later with
          {command}`hyprvoice configure`, which owns the config from then on.
        '';
      };
    };
  };

  config = lib.mkMerge [
    (lib.mkIf cfg.enable {
      programs.niri.enable = true;

      # SDDM: "Pond" next to niri's own "Niri" entry, like Hyprland (Ambxst)
      # sits next to "Hyprland (uwsm)". Both read ~/.config/niri/config.kdl,
      # which Home Manager points at Pond's, so they start the same session;
      # the default session is unchanged.
      services.displayManager.sessionPackages = [ pondSessionDesktop ];

      environment.systemPackages = [
        cfg.package
        cfg.vicinaePackage
        pkgs.capitaine-cursors
        # niri looks this up on its PATH at startup (niri.service inherits the
        # system PATH); without it X11 support is disabled and DISPLAY stays unset.
        pkgs.xwayland-satellite
      ];

      environment.etc."xdg/quickshell/pond-shell".source = "${cfg.package}/share/pond-interface/shell";

      # The lock screen's password prompt authenticates through this service
      # (POND_PAM_SERVICE, set by pond-qs), password only like hyprlock above.
      # A fingerprint runs beside it, not through it: the lock screen starts
      # its own PAM service for the reader, which pam_fprintd here would fight
      # for the claim (NixOS defaults fprintAuth to services.fprintd.enablePam),
      # and immurok arrives as logind's Unlock signal instead
      # (pkgs/pond-interface-immurok.patch).
      security.pam.services.pond-lock = {
        fprintAuth = false;
      };

      # Battery widget and lock screen read UPower.
      services.upower.enable = lib.mkDefault true;

      # The display settings panel publishes the monitor layout here for Pond's
      # SDDM greeter (not ported); the directory just has to exist.
      systemd.tmpfiles.rules = [ "d /var/lib/pond-greeter 0777 root root -" ];

      fonts.packages = with pkgs; [
        onest
        advent-pro
        ibm-plex.mono
        jetbrains-mono
      ];
      fonts.fontconfig.localConf = ''
        <match target="pattern">
          <test name="family" qual="any"><string>Pond Gramercy</string></test>
          <edit name="family" mode="assign" binding="same"><string>Onest</string></edit>
        </match>
      '';

      boot.plymouth = lib.mkIf cfg.plymouthTheme {
        theme = "pond";
        themePackages = [ cfg.package ];
      };

      # The launcher daemon has no socket-activated start (vicinae toggle only
      # sends a deeplink), so run it — and a polkit agent, which niri lacks —
      # as part of the session, but only inside niri: the user manager carries
      # XDG_CURRENT_DESKTOP from the display manager.
      systemd.packages = [
        cfg.vicinaePackage
        pkgs.hyprpolkitagent
      ];
      systemd.user.services = {
        vicinae = {
          overrideStrategy = "asDropin";
          wantedBy = [ "graphical-session.target" ];
          unitConfig.ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=niri" ];
          # The generated drop-in would otherwise carry NixOS's minimal default
          # PATH, shadowing the session PATH the daemon launches apps with.
          enableDefaultPath = false;
        };
        hyprpolkitagent = {
          overrideStrategy = "asDropin";
          wantedBy = [ "graphical-session.target" ];
          unitConfig.ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=niri" ];
        };
      };

      # vicinae-file-indexer walks $HOME — the rclone FUSE mount included — and
      # a readdir it has pending on a FUSE daemon the sleep path then freezes
      # leaves it in D state: the user.slice freeze times out (60s), the kernel
      # refuses to suspend (2 x 20s) and resuspend-if-untouched tries again.
      # The unit is KillMode=process, so a stop leaves the sidecar behind.
      powerManagement.enable = lib.mkDefault true;
      powerManagement.powerDownCommands = ''
        ${pkgs.systemd}/bin/systemctl --user -M jay@ stop vicinae.service || true
        ${pkgs.procps}/bin/pkill -u jay -TERM -f vicinae-file-indexer || true
      '';
      powerManagement.resumeCommands = ''
        ${pkgs.systemd}/bin/systemctl --user -M jay@ start vicinae.service || true
      '';

      # niri resolves `include "./x.kdl"` relative to the including file's
      # directory even through a symlink, so the store config pulls in the
      # user's cfg/ and the immutable store shell/ side by side. Seeding is
      # only-if-absent: settings-panel edits win, delete a file + rebuild to
      # re-seed (same convention as home/hyprland.nix's Ambxst seeds).
      home-manager.users.jay =
        { lib, ... }:
        {
          xdg.configFile."niri/config.kdl".source = "${niriDefaults}/config.kdl";
          xdg.configFile."niri/shell".source = "${niriDefaults}/shell";

          home.activation.seedPondNiri = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            $DRY_RUN_CMD mkdir -p "$HOME/.config/niri/cfg"
            for f in ${niriDefaults}/cfg/*.kdl; do
              target="$HOME/.config/niri/cfg/$(basename "$f")"
              if [ ! -e "$target" ]; then
                $DRY_RUN_CMD cp "$f" "$target"
              fi
            done
          '';

          # Same convention: the panel rewrites the file, so the seed must be
          # a writable copy, not a store symlink.
          home.activation.seedPondIdle = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            target="$HOME/.config/pond-interface/idle.json"
            if [ ! -e "$target" ]; then
              $DRY_RUN_CMD install -D -m 644 ${idleSeed} "$target"
            fi
          '';
        };
    })

    (lib.mkIf hyprvoice.enable {
      environment.systemPackages = [ hyprvoicePkg ];

      assertions = [
        {
          assertion = hyprvoice.engine == "crispasr" || !lib.hasPrefix "cohere-" hyprvoice.model;
          message = "programs.pond.hyprvoice: model ${hyprvoice.model} needs engine = \"crispasr\"; whisper.cpp cannot load it.";
        }
      ];

      # ydotool is the first injection backend and the only one that reaches
      # Chromium/Electron windows (wtype is not reliable there); its daemon is
      # system-wide, addressed through YDOTOOL_SOCKET, and group-gated.
      programs.ydotool.enable = lib.mkDefault true;
      users.users.jay.extraGroups = lib.mkIf config.programs.ydotool.enable [
        config.programs.ydotool.group
      ];

      # Session services, gated to niri like vicinae above. The daemon hot-
      # reloads its config, so nothing else is needed after `hyprvoice
      # configure`; a laptop that logs in before its network is up gets a few
      # retries at the model fetch.
      systemd.user.services = {
        hyprvoice = {
          description = "Hyprvoice voice typing daemon";
          # After=graphical-session.target although the target wants this unit:
          # niri imports WAYLAND_DISPLAY and DISPLAY into the user manager just
          # before starting the target, so a unit with no ordering comes up
          # first and gets neither. ydotool needs none, but hyprvoice's wtype
          # and clipboard fallbacks are Wayland clients.
          after = [
            "pipewire.service"
            "graphical-session.target"
          ];
          wants = [ "pipewire.service" ];
          wantedBy = [ "graphical-session.target" ];
          unitConfig.ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=niri" ];
          serviceConfig = {
            ExecStart = "${hyprvoicePkg}/bin/hyprvoice serve";
            Restart = "on-failure";
            RestartSec = 5;
          };
        };
        hyprvoice-model = {
          description = "Fetch the whisper.cpp model hyprvoice starts with";
          wantedBy = [ "graphical-session.target" ];
          unitConfig = {
            ConditionEnvironment = [ "XDG_CURRENT_DESKTOP=niri" ];
            StartLimitIntervalSec = 600;
            StartLimitBurst = 5;
          };
          serviceConfig = {
            Type = "oneshot";
            ExecStart = hyprvoiceFetchModel;
            RemainAfterExit = true;
            Restart = "on-failure";
            RestartSec = 60;
            TimeoutStartSec = 900;
          };
        };
      };

      home-manager.users.jay =
        { lib, ... }:
        {
          # Toggle types into the focused window when pressed again; cancel
          # discards the take. repeat=false: niri binds repeat by default.
          xdg.configFile."niri/local.kdl".text = ''
            binds {
                Mod+R repeat=false hotkey-overlay-title="Voice Typing" { spawn "${hyprvoicePkg}/bin/hyprvoice" "toggle"; }
                Mod+Shift+R repeat=false hotkey-overlay-title="Voice Typing: Cancel" { spawn "${hyprvoicePkg}/bin/hyprvoice" "cancel"; }
            }
          '';

          # Same convention as seedPondNiri: seed once, the TUI's edits win.
          # hyprvoice saves in place (os.Create), so the seed must be writable —
          # unlike Pond's cfg/, which its panels rewrite by atomic rename.
          home.activation.seedHyprvoice = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
            target="$HOME/.config/hyprvoice/config.toml"
            if [ ! -e "$target" ]; then
              $DRY_RUN_CMD install -D -m 644 ${hyprvoiceConfig} "$target"
            fi
          '';
        };
    })
  ];
}
