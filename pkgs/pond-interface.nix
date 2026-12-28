# Pond desktop shell: the Quickshell QML trees (sidebar shell, lock screen,
# screenshot tool, wallpaper manager), the native Pond.System and
# Pond.Screenshot.Native QML plugins, and Pond's niri integration files.
#
# Installed in upstream's layout (share/pond-interface/… plus lib/qt-6/qml/
# Pond/*, which is where the pond-pkgbuilds split puts them) behind the
# pond-qs launcher. Everything Pond shells out to by bare name — its Python
# helpers and their PyQt6/pygobject deps, nmcli, iw, niri, vicinae, ddcutil… —
# is resolved on PATH inside that wrapper only, so the session PATH is untouched.
# A `qs` wrapper would collide with any other quickshell on PATH (Ambxst ships
# one), hence the dedicated name.
{
  lib,
  stdenv,
  pond-interface,
  bash,
  cmake,
  ninja,
  pkg-config,
  makeWrapper,
  kdePackages,
  wayland,
  xkeyboard_config,
  tzdata,
  quickshell,
  niri,
  vicinae,
  python3,
  glibc,
  networkmanager,
  iw,
  pulseaudio,
  fastfetch,
  wl-clipboard,
  zenity,
  udev,
  systemd,
  ddcutil,
  brightnessctl,
  coreutils,
  gnugrep,
  glib,
  libxkbcommon,
  fprintd,
}:

let
  pythonEnv = python3.withPackages (ps: with ps; [ pyqt6 pygobject3 kdl-py ]);
  qmlDir = "${kdePackages.qtbase.qtQmlPrefix}/Pond";
  pond = "$out/share/pond-interface";
  lockscreen = "${pond}/lockscreen";
  runtimePath = lib.makeBinPath [
    pythonEnv
    niri
    vicinae
    networkmanager
    iw
    pulseaudio
    fastfetch
    wl-clipboard
    zenity
    udev
    systemd
    ddcutil
    brightnessctl
    coreutils
    gnugrep
    bash
    glib
    glibc.getent
    fprintd
  ];
in
stdenv.mkDerivation {
  pname = "pond-interface";
  version = "unstable-2026-12-23";
  src = pond-interface;

  # Touch-to-unlock with immurok (services.immurok), for hosts with no reader.
  # Upstream's fingerprint unlock ships as is: a second PamContext over
  # lockscreen/session/pam.d/fingerprint (pam_fprintd, one try, no timeout)
  # that starts as soon as the lock is held, the reader found through
  # fprintd-list and prints enrolled in Settings → System → Password &
  # Fingerprints. immurok's daemon offers a locker neither PAM nor a socket;
  # its contract is logind's — on a touch while the session's LockedHint is
  # set it has logind unlock the session — so the patch teaches Logind the
  # session's Unlock signal (and a session lookup that works under NixOS),
  # takes it as a match and adds the "Unlock with immurok" switch. A match
  # powers the displays on too: niri wakes them for input only, and a finger
  # is none, so upstream's own path needs it as much.
  patches = [ ./pond-interface-immurok.patch ];

  nativeBuildInputs = [
    cmake
    ninja
    pkg-config
    makeWrapper
    kdePackages.qtshadertools
  ];
  # KF6NetworkManagerQt's CMake config pkg-config-probes libnm and gio-2.0 in
  # the consumer, so NetworkManager and glib are needed at configure time too.
  buildInputs = [
    kdePackages.qtbase
    kdePackages.qtdeclarative
    kdePackages.networkmanager-qt
    networkmanager
    glib
    wayland
  ];

  # Two independent CMake trees (the lock screen's Pond.System plugin and the
  # screenshot drag plugin); neither has install rules, so both are configured
  # and built by hand and their outputs copied into the store layout below.
  dontUseCmakeConfigure = true;
  dontWrapQtApps = true;

  postPatch = ''
    # FHS binaries become bare names resolved on pond-qs's PATH. The helpers'
    # `#!/usr/bin/env` shebangs are not binaries to look up, so they stay.
    for f in $(grep -rl '/usr/bin/' --include='*.qml' --include='*.py' --include='*.kdl' --include='*.desktop' shell lockscreen config screenshot wallpaper) lockscreen/greeter/compositor; do
      sed -i -e 's#/usr/bin/env#@POND_ENV@#g' -e 's#/usr/bin/##g' -e 's#@POND_ENV@#/usr/bin/env#g' "$f"
    done

    # The install prefix is baked into a handful of places.
    for f in shell/shell.qml shell/settings/session.py config/niri/shell/config.kdl config/niri/cfg/keybinds.kdl config/applications/pond-manual.desktop lockscreen/greeter/compositor lockscreen/greeter/sddm.conf; do
      substituteInPlace "$f" --replace-fail '/usr/share/pond-interface' "$out/share/pond-interface"
    done
    substituteInPlace shell/settings/system/keybinds.py \
      --replace-fail '/etc/skel/.config/niri/cfg/keybinds.kdl' "$out/share/pond-interface/config/niri/cfg/keybinds.kdl"
    # Pond's defaults spawn kitty, which is not installed here; ghostty is
    # (home/common.nix), so the Mod+Return bind, the kitty window rule and
    # the keybinds panel's reset-to-defaults all point at it.
    substituteInPlace config/niri/cfg/keybinds.kdl \
      --replace-fail '"Open Terminal: Kitty" { spawn "kitty"; }' '"Open Terminal: Ghostty" { spawn "ghostty"; }'
    substituteInPlace config/niri/cfg/rules.kdl \
      --replace-fail 'app-id="kitty"' 'app-id="com.mitchellh.ghostty"'
    # Pond names screenshot files by a 12-hour clock; keep niri's default, the
    # format the grim binds on Hyprland save under.
    substituteInPlace config/niri/cfg/misc.kdl \
      --replace-fail 'screenshot-path "~/Pictures/Screenshots/Screenshot %Y-%m-%d %-I.%M.%S %p.png"' 'screenshot-path "~/Pictures/Screenshots/Screenshot from %Y-%m-%d %H-%M-%S.png"'
    substituteInPlace shell/settings/system/control.py \
      --replace-fail '/usr/share/X11/xkb/rules/' '${xkeyboard_config}/share/X11/xkb/rules/' \
      --replace-fail '/usr/share/zoneinfo/zone.tab' '${tzdata}/share/zoneinfo/zone.tab'
    # niri itself spawns this helper, outside pond-qs's PATH.
    substituteInPlace config/niri/shell/config.kdl \
      --replace-fail '"python3"' '"${pythonEnv}/bin/python3"'
    # Optional drop-in for binds that NixOS modules add for session services on
    # a host (programs.pond.hyprvoice): Home Manager links ~/.config/niri/
    # local.kdl, and niri only warns while it is absent. cfg/ stays the user's.
    substituteInPlace config/niri/config.kdl \
      --replace-fail 'include "./shell/config.kdl"' 'include "./shell/config.kdl"

// Host integration drop-in (written by the NixOS modules; may be absent)
include "./local.kdl" optional=true'
    substituteInPlace plymouth/pond.plymouth \
      --replace-fail '/usr/share/plymouth/themes/pond' "$out/share/plymouth/themes/pond"
    # libpam finds a bare module name in its own module dir only.
    substituteInPlace lockscreen/session/pam.d/fingerprint \
      --replace-fail 'pam_fprintd.so' '${fprintd}/lib/security/pam_fprintd.so'

    # Upstream invokes quickshell as `qs`; route every call through pond-qs so
    # the QML import path and helper PATH are always in place.
    grep -rlw 'qs' --include='*.qml' --include='*.py' --include='*.kdl' --include='*.desktop' shell lockscreen config screenshot wallpaper \
      | xargs -r sed -i -E 's/\bqs\b/pond-qs/g'
  '';

  buildPhase = ''
    runHook preBuild
    cmake -S . -B build/system -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
    cmake --build build/system
    cmake -S screenshot/native -B build/screenshot -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON
    cmake --build build/screenshot
    # Upstream's wallpaper package compiles this one at build time; the other
    # .qsb blobs ship prebuilt in the repo.
    qsb --qt6 -o wallpaper/daylight/sky.frag.qsb wallpaper/daylight/sky.frag
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    # QML modules. The C++ plugins carry $ORIGIN (plugin -> backing library)
    # plus the store rpaths ld-wrapper appends for Qt/KF6/wayland.
    install -Dm644 build/system/libpond_system.so build/system/Pond/System/libpond_systemplugin.so \
      build/system/Pond/System/qmldir build/system/Pond/System/pond_system.qmltypes -t "$out/${qmlDir}/System"
    install -Dm644 build/screenshot/libpond_screenshot_drag.so build/screenshot/Pond/Screenshot/Native/libpond_screenshot_dragplugin.so \
      build/screenshot/Pond/Screenshot/Native/qmldir build/screenshot/Pond/Screenshot/Native/pond_screenshot_drag.qmltypes \
      -t "$out/${qmlDir}/Screenshot/Native"
    install -Dm644 screenshot/qmldir screenshot/State.qml screenshot/Preview.qml screenshot/clipboard.py -t "$out/${qmlDir}/Screenshot"
    install -Dm644 screenshot/assets/*.svg -t "$out/${qmlDir}/Screenshot/assets"
    install -Dm644 wallpaper/daylight/{Sky.qml,SkyState.js,qmldir,sky.frag.qsb} -t "$out/${qmlDir}/Daylight"
    install -Dm644 wallpaper/desktop/{qmldir,Window.qml,Content.qml,Reveal.qml,dither.frag.qsb} -t "$out/${qmlDir}/Wallpaper"

    # Shell trees, same file whitelist as pond-pkgbuilds.
    find shell -type f \( -name '*.qml' -o -name '*.js' -o -name 'qmldir' -o -name '*.svg' -o -name '*.png' -o -name '*.py' -o -name '*.qsb' \) \
      -exec install -Dm644 '{}' "$out/share/pond-interface/{}" \;
    find lockscreen -type f \( -name '*.qml' -o -name '*.js' -o -name '*.png' -o -name '*.svg' \) \
      -exec install -Dm644 '{}' "$out/share/pond-interface/{}" \;
    install -Dm644 lockscreen/greeter/metadata.desktop lockscreen/greeter/niri.kdl -t "$out/share/pond-interface/lockscreen/greeter"
    install -Dm755 lockscreen/greeter/compositor -t "$out/share/pond-interface/lockscreen/greeter"
    # The lock screen's own PAM services. Quickshell resolves a PamContext's
    # relative configDirectory against the QML file's directory.
    install -Dm644 lockscreen/session/pam.d/fingerprint lockscreen/session/pam.d/other \
      -t "$out/share/pond-interface/lockscreen/session/pam.d"

    install -Dm755 wallpaper/control.py -t "$out/share/pond-interface/wallpaper"
    install -Dm644 wallpaper/catalog.json -t "$out/share/pond-interface/wallpaper"
    install -Dm644 wallpaper/included/*.jpg -t "$out/share/pond-interface/wallpaper/included"

    # niri defaults: shell/ is immutable (symlinked into ~/.config/niri),
    # cfg/ is seeded as writable user files by modules/pond.nix.
    install -Dm644 config/niri/config.kdl -t "$out/share/pond-interface/config/niri"
    install -Dm644 config/niri/cfg/*.kdl -t "$out/share/pond-interface/config/niri/cfg"
    install -Dm644 config/niri/shell/*.kdl -t "$out/share/pond-interface/config/niri/shell"

    install -Dm644 config/applications/pond-manual.desktop -t "$out/share/applications"

    install -Dm644 plymouth/pond.plymouth plymouth/pond.script -t "$out/share/plymouth/themes/pond"
    install -Dm644 plymouth/assets/*.png -t "$out/share/plymouth/themes/pond/assets"

    # Pond's package manager is Arch-only. Its only shell integration polls
    # `pm -a` for pending updates; answer "none" so the updates widget stays
    # quiet and refuse anything else.
    install -d "$out/libexec/pond/bin"
    cat > "$out/libexec/pond/bin/pm" <<'EOF'
    #!/bin/sh
    case "''${1:-}" in
      -a) echo false ;;
      *) echo "pm: Pond's package manager is not available on NixOS" >&2; exit 1 ;;
    esac
    EOF
    chmod 755 "$out/libexec/pond/bin/pm"

    # keybinds.py dlopen()s libxkbcommon by soname to translate key names.
    # Qt reads QML2_IMPORT_PATH before QML_IMPORT_PATH, and NixOS lists every
    # system package's qml dir there — the system-path copy of this package
    # included — so the package's own plugins have to lead both.
    makeWrapper ${quickshell}/bin/quickshell "$out/bin/pond-qs" \
      --set POND_PAM_SERVICE pond-lock \
      --set PYTHONDONTWRITEBYTECODE 1 \
      --prefix PATH : "$out/libexec/pond/bin" \
      --prefix PATH : "${runtimePath}" \
      --prefix QML2_IMPORT_PATH : "$out/${kdePackages.qtbase.qtQmlPrefix}" \
      --prefix QML_IMPORT_PATH : "$out/${kdePackages.qtbase.qtQmlPrefix}" \
      --prefix NIXPKGS_QT6_QML_IMPORT_PATH : "$out/${kdePackages.qtbase.qtQmlPrefix}" \
      --prefix LD_LIBRARY_PATH : "${libxkbcommon}/lib"

    # Lock through the running shell's lock screen, starting one if needed —
    # the same command Pond binds to Mod+L.
    install -d "$out/bin"
    cat > "$out/bin/pond-lock" <<EOF
    #!/bin/sh
    "$out/bin/pond-qs" -p "${lockscreen}" ipc call lockscreen lock 2>/dev/null || exec "$out/bin/pond-qs" -d -p "${lockscreen}"
    EOF
    chmod 755 "$out/bin/pond-lock"

    runHook postInstall
  '';

  meta = {
    description = "Interface for Pond: Quickshell shell, lock screen and niri integration";
    homepage = "https://github.com/bflycomputer/pond-interface";
    license = lib.licenses.bsd3;
    platforms = lib.platforms.linux;
    mainProgram = "pond-qs";
  };
}
