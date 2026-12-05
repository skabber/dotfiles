#!/usr/bin/env bash
set -euo pipefail

# Fetch everything the speaker-diarize service needs on this host. The unit
# exits at startup when a model file is missing, so run this once per host
# before the first rebuild that enables it (and again to add whisper models).
# Idempotent: present and intact files are left alone. See --help.

usage() {
  cat <<'EOF'
Fetch everything the speaker-diarize service needs on this host:

  1. ONNX models from the ungated k2-fsa/sherpa-onnx GitHub releases into
     MODEL_DIR — pinned by sha256, re-fetched only when missing or corrupt
  2. faster-whisper snapshots (Systran/faster-whisper-<name>) into the HF
     cache the service reads offline (HF_HUB_OFFLINE=1)

Usage:
  scripts/speaker-diarize-models.sh             # ONNX models + whisper "small"
  scripts/speaker-diarize-models.sh large-v3    # other variants: tiny base medium large-v3-turbo ...
  scripts/speaker-diarize-models.sh --check     # report only; exit 1 if anything is missing

MODEL_DIR (default /home/jay/models/sherpa-diarization) and HF_HOME
(default ~/.cache/huggingface) must match services.speaker-diarize.modelDir
and .hfHome in the host config.
EOF
}

CHECK=false
WHISPER=()
for arg in "$@"; do
  case "$arg" in
    --check) CHECK=true ;;
    -h|--help) usage; exit 0 ;;
    --*) echo "error: unknown option '$arg'" >&2; exit 1 ;;
    *) WHISPER+=("$arg") ;;
  esac
done
[ ${#WHISPER[@]} -gt 0 ] || WHISPER=(small)
for w in "${WHISPER[@]}"; do
  [[ "$w" =~ ^[A-Za-z0-9._-]+$ ]] || { echo "error: not a model name: '$w'" >&2; exit 1; }
done

if [ "$(id -u)" -eq 0 ]; then
  echo "error: run as the service's user, not root — the service reads /home/jay" >&2
  exit 1
fi

MODEL_DIR="${MODEL_DIR:-/home/jay/models/sherpa-diarization}"
export HF_HOME="${HF_HOME:-$HOME/.cache/huggingface}"
RELEASES=https://github.com/k2-fsa/sherpa-onnx/releases/download
# sha256 of the release assets (fetched 2026-12-05). The titanet release tag
# is misspelled upstream.
PYANNOTE_SHA=220ad67ca923bef2fa91f2390c786097bf305bceb5e261d4af67b38e938e1079
TITANET_SHA=ad4a1802485d8b34c722d2a9d04249662f2ece5d28a7a039063ca22f515a789e

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
missing=0
note() { printf '  %-8s %s\n' "$1" "$2"; }
sha_ok() { [ -f "$1" ] && [ "$(sha256sum "$1" | cut -d' ' -f1)" = "$2" ]; }

ensure_titanet() {
  local dest="$MODEL_DIR/nemo_en_titanet_small.onnx"
  if sha_ok "$dest" "$TITANET_SHA"; then
    note ok "nemo_en_titanet_small.onnx ($(du -h "$dest" | cut -f1))"
    return
  fi
  if $CHECK; then note MISSING "$dest"; missing=1; return; fi
  mkdir -p "$MODEL_DIR"
  curl -fsSL --retry 3 -o "$dest.part" "$RELEASES/speaker-recongition-models/nemo_en_titanet_small.onnx"
  if ! sha_ok "$dest.part" "$TITANET_SHA"; then
    rm -f "$dest.part"
    echo "error: nemo_en_titanet_small.onnx failed sha256 verification" >&2
    exit 1
  fi
  mv "$dest.part" "$dest"
  note fetched "nemo_en_titanet_small.onnx"
}

ensure_pyannote() {
  local name=sherpa-onnx-pyannote-segmentation-3-0
  if sha_ok "$MODEL_DIR/$name/model.onnx" "$PYANNOTE_SHA"; then
    note ok "$name/model.onnx ($(du -h "$MODEL_DIR/$name/model.onnx" | cut -f1))"
    return
  fi
  if $CHECK; then note MISSING "$MODEL_DIR/$name/model.onnx"; missing=1; return; fi
  mkdir -p "$MODEL_DIR"
  curl -fsSL --retry 3 -o "$WORK/$name.tar.bz2" "$RELEASES/speaker-segmentation-models/$name.tar.bz2"
  tar -xjf "$WORK/$name.tar.bz2" -C "$WORK"
  if ! sha_ok "$WORK/$name/model.onnx" "$PYANNOTE_SHA"; then
    echo "error: $name/model.onnx failed sha256 verification" >&2
    exit 1
  fi
  rm -rf "${MODEL_DIR:?}/$name"
  mv "$WORK/$name" "$MODEL_DIR/$name"
  note fetched "$name/"
}

ensure_whisper() {
  local name=$1 repo="Systran/faster-whisper-$1"
  local dir="$HF_HOME/hub/models--Systran--faster-whisper-$1"
  if compgen -G "$dir/snapshots/*/model.bin" >/dev/null; then
    note ok "$repo (cached, $(du -shL "$dir" | cut -f1))"
    return
  fi
  if $CHECK; then note MISSING "$repo -> $dir"; missing=1; return; fi
  echo "  downloading $repo into the HF cache ..."
  "${HF[@]}" download "$repo" --cache-dir "$HF_HOME/hub" | tail -1 | sed 's/^/  snapshot /'
  note fetched "$repo"
}

if command -v hf >/dev/null 2>&1; then
  HF=(hf)
else
  HF=(nix shell nixpkgs#python3Packages.huggingface-hub -c hf)
fi

echo "speaker-diarize models ($([ $CHECK = true ] && echo check || echo fetch)):"
echo "  model dir: $MODEL_DIR"
echo "  hf cache:  $HF_HOME/hub"
ensure_titanet
ensure_pyannote
for w in "${WHISPER[@]}"; do ensure_whisper "$w"; done

if [ "$missing" -ne 0 ]; then
  echo "incomplete — run again without --check to fetch" >&2
  exit 1
fi
if [ $CHECK = false ]; then
  echo "done — rebuild if the host config changed (./scripts/rebuild.sh), else: sudo systemctl restart speaker-diarize"
fi
