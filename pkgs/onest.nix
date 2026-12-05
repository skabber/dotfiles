# Onest: Pond's UI typeface (Theme.qml fontFamily), fetched from the Google
# Fonts repo. Not in nixpkgs.
{
  lib,
  stdenvNoCC,
  fetchurl,
}:

stdenvNoCC.mkDerivation {
  pname = "onest";
  version = "0-unstable-2026-12-04";

  # google/fonts@4662aa00; the variable font with the wght axis.
  src = fetchurl {
    url = "https://raw.githubusercontent.com/google/fonts/4662aa00aa3cbe69de11428b65ead922c2ab9683/ofl/onest/Onest%5Bwght%5D.ttf";
    name = "Onest[wght].ttf";
    hash = "sha256-lmxcKbR1XahLaFTVwh3U6qJCAiXQ6YdN5gLeF21KnzE=";
  };

  dontUnpack = true;

  installPhase = ''
    runHook preInstall
    install -Dm644 "$src" "$out/share/fonts/truetype/onest/Onest[wght].ttf"
    runHook postInstall
  '';

  meta = {
    description = "Geometric sans-serif typeface used by the Pond desktop";
    homepage = "https://fonts.google.com/specimen/Onest";
    license = lib.licenses.ofl;
    platforms = lib.platforms.all;
  };
}
