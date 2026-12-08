# CrispASR: a whisper.cpp fork that grew full C++/ggml runtimes for the
# open-weight ASR architectures, including the cohere_v2 backend Cohere
# Transcribe 2 ships in. Built with ggml's Vulkan backend so the encoder
# offloads through RADV on the AMD hosts — no ROCm stack at run time — and
# with libcurl so `-m <url>` downloads work without curl on PATH. Static
# build; the executables are copied from build/bin because upstream's
# install() rules target the shared-library layout.
{
  lib,
  stdenv,
  fetchFromGitHub,
  cmake,
  ninja,
  git,
  pkg-config,
  curl,
  openblas,
  shaderc,
  spirv-headers,
  vulkan-headers,
  vulkan-loader,
}:

stdenv.mkDerivation (finalAttrs: {
  pname = "crispasr";
  version = "0.8.57";

  src = fetchFromGitHub {
    owner = "CrispStrobe";
    repo = "CrispASR";
    tag = "v${finalAttrs.version}";
    fetchSubmodules = true;
    hash = "sha256-oLoODrYX80yViPujVvO5YZ5iKJaBG/ZHIRChHhwAEKA=";
  };

  nativeBuildInputs = [
    cmake
    ninja
    git
    pkg-config
    shaderc
  ];

  buildInputs = [
    curl
    openblas
    spirv-headers
    vulkan-headers
    vulkan-loader
  ];

  # The top-level CMakeLists configure_file()s into the source tree.
  postPatch = ''
    chmod -R u+w .
  '';

  cmakeFlags = [
    (lib.cmakeBool "BUILD_SHARED_LIBS" false)
    (lib.cmakeBool "GGML_NATIVE" false)
    (lib.cmakeBool "GGML_VULKAN" true)
    (lib.cmakeBool "CRISPASR_BUILD_TESTS" false)
    (lib.cmakeBool "CRISPASR_CURL" true)
  ];

  dontUseCmakeInstall = true;

  # configure leaves the cwd inside $cmakeBuildDir (the ninja hook relies on
  # the same), so install runs from there too.
  installPhase = ''
    runHook preInstall
    for tool in \
      crispasr crispasr-server crispasr-quantize crispasr-diff crispasr-lid \
      crispasr-chat crispasr-bench crispasr-vad-speech-segments cohere-align
    do
      install -Dm755 "bin/$tool" -t "$out/bin"
    done
    runHook postInstall
  '';

  meta = {
    description = "C++/ggml speech engine for open-weight ASR (Cohere Transcribe 2, Parakeet, Whisper, …) and TTS, with Vulkan offload";
    homepage = "https://github.com/CrispStrobe/CrispASR";
    license = lib.licenses.mit;
    platforms = lib.platforms.linux;
    mainProgram = "crispasr";
  };
})
