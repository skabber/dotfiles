# dotfiles

NixOS declarative configuration using **Nix Flakes** and **Home Manager** to manage four machines — two Threadripper workstations and two Framework laptops.

## Hosts

| Host | Hardware | GPU | Role |
|------|----------|-----|------|
| [nixos-ripper](hosts/nixos-ripper/) | AMD Threadripper | AMD RDNA 2 (ROCm) | AI/LLM workstation, emulation |
| [nixos](hosts/nixos/) | AMD Threadripper | NVIDIA | Server — Gitea, Wallabag, OpenClaw |
| [framework-16](hosts/framework-16/) | Framework Laptop 16 | AMD RDNA 3.5 | Portable dev machine |
| [framework-13](hosts/framework-13/) | Framework Laptop 13 | AMD RDNA 3.5 (ROCm) | Portable dev machine |

## Repository Structure

```
flake.nix                  # Flake entry — inputs and all host configs
hosts/
  nixos-ripper/            # Threadripper + AMD GPU workstation
  nixos/                   # Threadripper + NVIDIA server
  framework-16/            # Framework 16 laptop
  framework-13/            # Framework 13 laptop
modules/
  common.nix               # Base config shared by all hosts
  desktop.nix              # GNOME + AMD GPU desktop
  desktop-nvidia.nix       # GNOME + NVIDIA desktop
  rocm-dev.nix             # Optional ROCm/HIP development toolchain
  services/                # Reusable NixOS service modules
    gitea.nix              # Self-hosted git + Actions runner
    wallabag.nix           # Read-it-later service (nginx + PHP-FPM)
    wallabag-tts.nix       # Wallabag text-to-speech podcast generation
    syncthing.nix          # File synchronization
    ollama.nix             # LLM inference with ROCm
    vllm.nix               # vLLM quantized inference
    whisperx.nix           # Speech recognition service
    comfyui.nix            # Stable Diffusion node-based UI with ROCm
    sunshine.nix           # Remote streaming
    retroarch.nix          # Emulation (GBA, PSX, NDS, Saturn, NES, SNES)
    proton-drive.nix       # rclone Proton Drive mount (template)
home/
  common.nix               # Shared Home Manager config — editors, LSPs, dotfiles
  nixos.nix                # nixos (server) home — user services, Playwright MCP
  nixos-ripper.nix         # nixos-ripper home — dev tools, emulation, gaming
  framework-16.nix         # Framework 16 home — Cosmic DE, dev tools, gaming
  framework-13.nix         # Framework 13 home — media, dev tools, gaming
zshconfig                  # Zsh config sourced by Home Manager
bashconfig                 # Bash config for server host
gitconfig                  # Git config (SSH signing, GPG)
bin/                       # Utility scripts
scripts/                   # Deploy/rebuild/rollback helpers
config/                    # Desktop app configs shipped to ~/.config via HM
                           #   (hypr, waybar, rofi, mako — see home/hyprland.nix)
docs/                      # Guides (see [docs/hyprland.md](docs/hyprland.md) for the Hyprland desktop)
```

## Guides

- **[Hyprland desktop](docs/hyprland.md)** — how to use and customize the Hyprland
  session (ghostty + waybar + rofi) shipped on AMD desktop hosts

## Shared Modules

### `modules/common.nix`
Base configuration applied to every host:
- Nix Flakes and `nix-command` experimental features
- systemd-boot, Plymouth, latest kernel
- Core packages: helix, jq, gcc, cmake, docker-compose, tailscale, mosh
- PipeWire audio with GStreamer plugins
- Services: OpenSSH, Tailscale, fwupd, CUPS printing, geoclue2
- Firewall: mosh UDP ports 60000–61000 opened; `tailscale0` is a trusted interface
- User `jay` in wheel, docker, video, render groups
- 1Password (GUI + CLI), Steam, Docker, nix-ld

### `modules/desktop.nix` (AMD)
GNOME desktop with X11 amdgpu driver, GDM, PipeWire, Wayland support.

### `modules/desktop-nvidia.nix`
GNOME desktop with NVIDIA proprietary drivers, beta Vulkan, hardware cursor workaround.

### `modules/rocm-dev.nix`
Optional module — ROCm/HIP toolchain with configurable GPU architecture target.

## Service Modules

All under `modules/services/`, each with `enable` and configuration options:

- **gitea** — Actions runner with Docker containers, cache server, resource limits
- **wallabag** — Read-it-later with SQLite/PostgreSQL, Redis caching, nginx subpath routing, PHP-FPM
- **wallabag-tts** — Text-to-speech podcast generation from Wallabag articles (Kokoro TTS)
- **syncthing** — File sync with configurable user and data directory
- **ollama** — LLM server with ROCm GPU acceleration, Open-WebUI
- **vllm** — Quantized LLM inference with ROCm
- **llama-mtp** — unsloth llama.cpp (Vulkan) serving a GGUF with MTP speculative decoding; on nixos-ripper as a shared unit and a fast unit with a GPU expert cache
- **whisperx** — Speech recognition/transcription service with CUDA/ROCm support
- **freetoken** — Edge-native MoE LLM serving engine (NVIDIA/CUDA 13, uv-managed venv, JIT kernels) with OpenAI/Anthropic-compatible APIs
- **comfyui** — Stable Diffusion node-based UI with ROCm GPU acceleration
- **sunshine** — Remote desktop streaming
- **retroarch** — Emulation platform with pre-configured cores
- **proton-drive** — rclone-based Proton Drive FUSE mount (template)
- **inkread** — InkReader web reader: a JVM service over the repo's shared sync rules (`pkgs/inkread-server.nix` pins the CI artefact), loopback + Tailscale Serve :8449, Google Drive sign-in in the browser

## Home Manager

All hosts share `home/common.nix` which provides:
- Development: Node.js 22, direnv, starship prompt, vim, neovim
- Language servers: TypeScript, JSON, YAML, Nix (nil, nixd), Markdown, Dockerfile
- Desktop apps: VS Code, Chrome, Slack, Discord, Obsidian
- GNOME extensions: Tailscale quick settings, Pano clipboard manager
- Git config with SSH commit signing
- Dotfiles: `.zshrc` (zshconfig), `.gitconfig` (gitconfig)

Per-host home configs layer on additional packages and services. See each host's README for details.

## Usage

### Rebuild and switch
```bash
# From the repo root
sudo nixos-rebuild switch --flake .#<hostname>
```

### Deploy script
```bash
./scripts/deploy.sh
```

### Speaker diarization models (once per host that runs speaker-diarize)
```bash
./scripts/speaker-diarize-models.sh          # ONNX models + faster-whisper small
./scripts/speaker-diarize-models.sh --check  # verify only
```

### Switch Qwen4 between fast and shared mode (nixos-ripper)
`llama-mtp` serves Qwen4-35B-A3B on port 1234 as two units that never run at the
same time: starting one stops the other, and the fast unit also stops Ollama.

| Unit | VRAM (model) | Generation | Prefill | Leaves room for |
|------|--------------|------------|---------|-----------------|
| `llama-mtp.service` | ~6 GB | ~31 tok/s | ~340 tok/s | Ollama and other GPU services |
| `llama-mtp-cached.service` | ~13.5 GB | ~40 tok/s | ~340 tok/s | nothing — the card is full |

```bash
sudo systemctl start llama-mtp-cached   # fast: 8 GB GPU expert cache, stops Ollama
sudo systemctl start llama-mtp          # shared: experts stay on the CPU
sudo systemctl start ollama             # stops the fast unit
```

Either unit can also be started from the service panel. Both serve the same
model on the same port, so Pi's `lmstudio` provider needs no change.

### Clean old generations
```bash
./bin/trim-generations.sh
```

### Set up Tailscale Serve
```bash
./bin/setup-tailscale-serve.sh
```

## Networking

All services are exposed via **Tailscale Serve** for zero-config HTTPS:

| Port | Service |
|------|---------|
| 443 | nginx (static site + Wallabag) |
| 3000 | Gitea |
| 3001 | Wallabag TTS Podcast |
| 8000 | WhisperX transcription |
| 8182 | Playwright MCP |
| 8443 | OpenClaw gateway |
| 8449 | InkReader web reader (off until its CI artefact is published) |
| 8444 | IronClaw |
| 8880 | Kokoro TTS |
| 9000 | RustFS (S3 API) |

## Flake Inputs

- `nixpkgs` — NixOS unstable
- `home-manager` — follows nixpkgs
- `nix-openclaw` — AI agent gateway (self-hosted Gitea)
- `google-workspace-cli` — Google Workspace CLI tool
- `kokoro-fastapi-nix` — Kokoro text-to-speech service (Docker-based)
- `wallbag-rust` — Custom Wallabag implementation (self-hosted Gitea)
