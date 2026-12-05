# Advent Pro: used by Pond's calendar clock (shell/calendar/Clock.qml), fetched
# from the Google Fonts repo. Not in nixpkgs.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:

stdenvNoCC.mkDerivation {
  pname = "advent-pro";
  version = "0-unstable-2026-12-04";

  # google/fonts@4662aa00; the variable font with the wdth and wght axes.
  src = fetchurl {
    url = "https://raw.githubusercontent.com/google/fonts/4662aa00aa3cbe69de11428b65ead922c2ab9683/ofl/adventpro/AdventPro%5Bwdth%2Cwght%5D.ttf";
    name = "AdventPro[wdth,wght].ttf";
    hash = "sha256-tgqykguJvcS32t+ygsraxuA4M+eoCET56sCWNZsrl2Y=";
  };

  dontUnpack = true;

  installPhase = ''
    runHook preInstall
    install -Dm644 "$src" "$out/share/fonts/truetype/advent-pro/AdventPro[wdth,wght].ttf"
    runHook postInstall
  '';

  meta = {
    description = "Condensed sans-serif typeface used by the Pond calendar";
    homepage = "https://fonts.google.com/specimen/Advent+Pro";
    license = lib.licenses.ofl;
    platforms = lib.platforms.all;
  };
}
