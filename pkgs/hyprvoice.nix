# hyprvoice: toggle-key voice typing for Wayland. A small daemon records
# through pw-record, transcribes (whisper-cli locally, or a cloud provider)
# and types the result through ydotool → wtype → the clipboard. Every helper
# is a bare name on PATH (internal/recording, internal/injection,
# internal/notify), so, like pond-qs, the binary carries them itself and the
# session PATH stays untouched. The session unit and keybinds live in
# modules/pond.nix.
#
# Local transcription always execs `whisper-cli -m MODEL -l LANG -nt -np -f
# FILE`, so whisperCli is whatever package provides that name: whisper.cpp by
# default, or a whisper.cpp fork that answers to the same command line. The
# patch adds the models such a fork (CrispASR) runs and whisper.cpp cannot.
{
  lib,
  buildGoModule,
  makeWrapper,
  writeText,
  hyprvoice,
  pipewire,
  wtype,
  wl-clipboard,
  ydotool,
  libnotify,
  whisper-cpp,
  whisperCli ? whisper-cpp,
}:

let
  # Pond's notification center resolves a toast's icon through the desktop
  # entry named after the sending app (`notify-send -a Hyprvoice`).
  desktopEntry = writeText "hyprvoice.desktop" ''
    [Desktop Entry]
    Name=Hyprvoice
    Comment=Voice typing daemon
    Exec=@out@/bin/hyprvoice
    Icon=audio-input-microphone
    Type=Application
    NoDisplay=true
  '';
in
buildGoModule {
  pname = "hyprvoice";
  version = "1.0.2";

  src = hyprvoice;

  nativeBuildInputs = [ makeWrapper ];

  # Cohere Transcribe 2 (and Nano) as models of the local provider, each with
  # its own download URL and languages; upstream is archived, so this is the
  # only way they get in.
  patches = [ ./hyprvoice-cohere-transcribe.patch ];

  vendorHash = "sha256-b1IsFlhj+xTQT/4PzL97YjVjjS7TQtcIsbeK3dLOxR4=";

  ldflags = [
    "-s"
    "-w"
  ];

  # Upstream's integration tests record, type and notify on the live session;
  # like its CI, skip them with the same switch.
  CI = "true";

  postInstall = ''
    install -Dm644 ${desktopEntry} $out/share/applications/hyprvoice.desktop
    substituteInPlace $out/share/applications/hyprvoice.desktop --replace-fail '@out@' $out
  '';

  postFixup = ''
    wrapProgram $out/bin/hyprvoice --prefix PATH : ${
      lib.makeBinPath [
        pipewire
        wtype
        wl-clipboard
        ydotool
        libnotify
        whisperCli
      ]
    }
  '';

  meta = {
    description = "Voice-powered typing for Wayland: a daemon toggled by a keybind";
    homepage = "https://github.com/LeonardoTrapani/hyprvoice";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "hyprvoice";
  };
}
