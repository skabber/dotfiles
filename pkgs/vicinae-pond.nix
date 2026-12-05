# bflycomputer's vicinae fork: the launcher Pond is designed around (Pond
# themes, the Gramercy display font, the install-progress UI the sidebar
# mirrors). The fork is based on upstream v0.29.2 and touches neither CMake
# setup nor the npm lockfiles, so nixpkgs' npm deps hashes carry over; but
# nixpkgs' derivation has since moved to 0.30.0's build (JKQtPlotter math
# text, local-AI whisper, `src.tag`), so the 0.29.2-era flags are restored
# here. Opt in with programs.pond.vicinaePackage.
{
  lib,
  fetchFromGitHub,
  npmHooks,
  vicinae,
}:

(vicinae.override { withLocalAI = false; }).overrideAttrs (finalAttrs: _prev: {
  pname = "vicinae-pond";
  version = "0.29.2";
  src = fetchFromGitHub {
    owner = "bflycomputer";
    repo = "vicinae";
    rev = "cb8313cb98edaac8de2b7123ea06b111445b876d";
    hash = "sha256-ctmcRu7TF4CI/Bx/MAsiGl8iLXlLeHfQPTPfVw9E8JQ=";
  };
  # Passed as plain derivation attributes (hence inputs) by nixpkgs; the fork
  # has neither the 0.30 math-text patches nor the Darwin media adapter.
  mathText = null;
  mediaRemoteAdapter = null;
  # nixpkgs' postPatch also flips the telemetry default from opt-out to
  # opt-in; the fork already ships it opt-in, so the --replace-fail misses.
  postPatch = ''
    local postPatchHooks=()
    source ${npmHooks.npmConfigHook}/nix-support/setup-hook
    npmRoot=src/typescript/api npmDeps=${finalAttrs.apiDeps} npmConfigHook
    npmRoot=src/typescript/extension-manager npmDeps=${finalAttrs.extensionManagerDeps} npmConfigHook
  '';
  cmakeFlags = lib.mapAttrsToList lib.cmakeFeature {
    "VICINAE_GIT_TAG" = "v0.29.2-pond-cb8313c";
    "VICINAE_PROVENANCE" = "nix";
    "INSTALL_NODE_MODULES" = "OFF";
    "USE_SYSTEM_CMARK_GFM" = "ON";
    "USE_SYSTEM_GLAZE" = "ON";
    "USE_SYSTEM_NUMEN" = "ON";
    "USE_SYSTEM_KF6" = "ON";
    "USE_SYSTEM_QT_KEYCHAIN" = "ON";
    "BUNDLE_SOULVER_CORE" = "OFF";
    "CMAKE_INSTALL_PREFIX" = placeholder "out";
    "CMAKE_INSTALL_DATAROOTDIR" = "share";
    "CMAKE_INSTALL_BINDIR" = "bin";
    "CMAKE_INSTALL_LIBDIR" = "lib";
  };
  meta = _prev.meta // {
    description = "Vicinae launcher, Butterfly Interaction's Pond fork";
  };
})
