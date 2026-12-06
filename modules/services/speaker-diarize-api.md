# Speaker Diarization API

Classic who-spoke-when diarization with optional speaker-attributed
transcription, exposed with the same jobs API shape as the
MOSS-Transcribe-Diarize and nemotron-diarize services (upload → poll →
speaker-labeled segments, JSON/RTTM/SRT export). The ROCm host's counterpart
of the CUDA-only nemotron-diarize: same port (7862), so clients only swap the
hostname.

- Base URL (Tailscale Serve, tailnet only — `speaker-diarize.serve = true`
binds loopback so all access goes through the HTTPS proxy):
  `https://nixos-ripper.tail69fe1.ts.net:7862`
  Raw `http://<host>:7862` works when serve is disabled. Physical-LAN access
  needs `speaker-diarize.openFirewall = true`
- Web UI: the same URL — upload (with transcribe toggle and speaker hint),
  watch jobs, browse the color-coded transcript, download artifacts
- Service: `systemctl status speaker-diarize`
- Models: `/home/jay/models/sherpa-diarization/` (ungated ONNX; see below)
- Storage: `/var/lib/speaker-diarize/runs/<job-id>/`

## Pipeline

Everything runs on CPU (16 threads) with models from
[k2-fsa/sherpa-onnx releases](https://github.com/k2-fsa/sherpa-onnx/releases)
— no HuggingFace auth, no VRAM, nothing else on the host contends with it.

| Stage | Model / method | Notes |
|---|---|---|
| Voice activity + segmentation | `pyannote/segmentation-3.0` ONNX export | 10 s windows every 1 s, per-frame powerset over 3 local speakers (overlap-aware) |
| Speaker embeddings | NeMo TitaNet-small (ONNX) | 3 s windows, 1 per second of single-speaker speech; overlapped frames are never embedded |
| Clustering | average-linkage agglomerative, cosine distance, threshold 0.6 | clusters under `minClusterSize` merge into their nearest neighbour; `num/min/max_speakers` hints steer the threshold |
| Assignment | per window, local speakers → clusters one-to-one (Hungarian on embedding votes) | a speaker never flickers between labels inside a window; unlabeled short interjections inherit the nearest speaker |
| Transcription (optional) | faster-whisper (CTranslate2, CPU int8) word timestamps | each word goes to the diarization turn with the largest overlap; consecutive same-speaker words form a segment (cut at pauses > 1 s or sentence ends after ~10 words) |

How this maps to the usual diarization pitfalls:

- **Overlapping speech**: the segmentation model predicts several active
  speakers per frame; overlapped frames are excluded from embedding so they
  do not pollute clusters, and in the exclusive output a word in an overlap
  goes to the turn it shares the most time with.
- **Short utterances**: a sub-second interjection gets no embedding (too
  little data) and inherits the adjacent speaker; anything with ≥ 1 s of
  speech is embedded, and clusters need ~6 embeddings (~6 s) to stand on
  their own, so a "yeah" never spawns a phantom speaker.
- **Acoustic variability**: embeddings are pooled per speaker across the
  whole recording before clustering (centroid-level decisions), and the
  threshold was tuned on this host's narrowband, low-SNR meeting recordings
  (Bluetooth/phone-grade audio, see measurements).

## Quickstart

```bash
BASE=https://nixos-ripper.tail69fe1.ts.net:7862

# 1. Upload — returns job JSON with the id
JOB=$(curl -s -F file=@meeting.mp3 $BASE/api/jobs)
ID=$(echo "$JOB" | jq -r .id)

# 2. Poll until status is done
watch -n5 "curl -s $BASE/api/jobs/$ID | jq .status,.progress,.stage"

# 3. Get speaker-attributed segments (text + speaker + times)
curl -s $BASE/api/jobs/$ID/segments | jq

# 4. Download subtitles / diarization
curl -sO "$BASE/api/jobs/$ID/download?kind=srt"
curl -sO "$BASE/api/jobs/$ID/download?kind=rttm"

# Diarization only (no text, ~40x faster than transcribing):
curl -s -F file=@meeting.mp3 -F transcribe=false $BASE/api/jobs

# Known participant count removes the clustering guesswork:
curl -s -F file=@standup.mp3 -F num_speakers=4 $BASE/api/jobs
```

## Endpoints

| Method | Path | Purpose |
|---|---|---|
| GET | `/api/runtime` | Server config: models, threshold, transcription, loaded state |
| GET | `/api/jobs` | List all jobs (newest first) |
| POST | `/api/jobs` | Upload file, queue diarization/transcription |
| GET | `/api/jobs/{id}` | Job status/progress/stage/metadata |
| DELETE | `/api/jobs/{id}` | Delete job + its files (rejected while running) |
| POST | `/api/jobs/{id}/rerun` | Re-run the same input (creates a NEW job) |
| GET | `/api/jobs/{id}/media` | Download the original input file |
| GET | `/api/jobs/{id}/segments` | Parsed segments (speaker/time/text) |
| PUT | `/api/jobs/{id}/segments` | Edit segments; rewrites JSON/RTTM/SRT |
| GET | `/api/jobs/{id}/download?kind=` | Download artifact (`json`, `rttm`, `srt`) |

### POST /api/jobs

Multipart upload. All fields except `file` are optional.

| Field | Type | Default | Notes |
|---|---|---|---|
| `file` | file | required | mp3, wav, m4a, flac, ogg, opus, mp4, mkv, webm, mov — anything ffmpeg decodes |
| `transcribe` | bool | true (when an ASR model is configured) | `false` = diarization-only speaker turns |
| `num_speakers` | int | — | exact speaker count; skips the threshold search |
| `min_speakers` / `max_speakers` | int | — | bounds for the threshold search |
| `language` | str | `auto` | ASR language code, e.g. `en`; `auto` detects and reports it on the job |

Job lifecycle: `queued` → `decoding` (ffmpeg → 16 kHz mono WAV) →
`loading_model` (first job after boot/idle-unload only) → `diarizing`
(segmentation → embeddings → clustering) → `transcribing` → `postprocessing`
→ `done`. Failures land in `failed` with `error` set. `stage` names the
step inside the current status.

### GET /api/jobs/{id}/segments

```json
{
  "segments": [
    {"id": "seg_0001", "start": 0.75, "end": 28.88, "speaker": "S01",
     "text": "Wrap my head around how you see us as being mistreated because..."},
    {"id": "seg_0002", "start": 36.89, "end": 41.65, "speaker": "S02",
     "text": "up the fact, I want to take it back. Yes, I want to continue talking about this."}
  ]
}
```

Times are seconds. Speakers are ordered by first appearance. Diarize-only
jobs carry speaker turns without `text`. Renaming speakers or fixing text is
just editing fields before `PUT /api/jobs/{id}/segments` (send the full
list; JSON/RTTM/SRT are rewritten) — e.g. `summarize-meeting.sh -f` accepts
the segments JSON as-is.

### Downloads

| `kind` | File |
|---|---|
| `json` / `segments` | segments.json |
| `rttm` | standard diarization RTTM (exclusive turns) |
| `srt` | SubRip subtitles, `[S01]`-prefixed (transcribed jobs) |

## Errors

`{"detail": {"code": ..., "detail": ...}}` shape, codes: `job_not_found`
(404), `job_running` (409), `media_missing` (404), `subtitles_unavailable`
(503, no segments yet), `file_not_ready` (404), `invalid_segments` /
`invalid_kind` / `invalid_speakers` (400).

## Measured on nixos-ripper (Threadripper 3970X, 16 threads, CPU only)

| | |
|---|---|
| Diarization | RTF ≈ 0.025 (45 min meeting: 67 s; 5 min: 7 s) |
| Transcription (large-v3 int8) | RTF ≈ 0.41 (medium 0.23, small 0.085) |
| 5 min slice, diarize + transcribe | 131 s end to end |
| 47 s clip, diarize only | 1.4 s including model load |
| RAM | models ~1 GB resident, unloaded after `idleUnloadMinutes` |
| VRAM | 0 — the GPU stays with Ollama and MOSS |

Speaker agreement with MOSS-Transcribe-Diarize (a GPU speech-LLM, a
completely different method), frame level after optimal speaker mapping on
three meeting windows: **0.995 / 0.998 / 0.989**, with identical speaker
counts and per-speaker talk time; transcript vocabulary overlap 0.99 on the
transcribed window.

## Versus the other diarizers

- **MOSS-Transcribe-Diarize (:7860)**: Mandarin-first, hotword prompting,
  one pass for up to ~2.9 h, GPU, RTF ≈ 0.6 and ~4 GB VRAM (it OOMs next to
  a resident Ollama model). Use this service for English/multilingual
  meetings, fast diarize-only passes, known speaker counts, and when the
  GPU is busy.
- **nemotron-diarize (nixos:7862)**: CUDA-only (NeMo), 8 speakers,
  overlap-masked ASR. Same API and port; this service is its AMD/CPU
  counterpart.
- **pyannote.audio 4 (`community-1`)** would be the natural GPU upgrade but
  its checkpoints are HF-gated (the old `speaker-diarization-3.1` cache is
  not loadable by pyannote 4, and 4.x ships usage telemetry that must be
  disabled) — this pipeline uses pyannote's segmentation model through the
  ungated ONNX export instead.

## Models (one-time fetch, per host)

```bash
./scripts/speaker-diarize-models.sh              # ONNX models + faster-whisper small
./scripts/speaker-diarize-models.sh large-v3    # any other Systran/faster-whisper-* variant
./scripts/speaker-diarize-models.sh --check      # report only; exit 1 if anything is missing
```

Idempotent: the ONNX files are pinned by sha256 and re-fetched only when
missing or corrupt, and faster-whisper snapshots are downloaded into the HF
cache (`speaker-diarize.hfHome`) only when absent. The service refuses to
start when a model file is missing, so run it before the first rebuild on a
host; `--check` doubles as a pre-rebuild assertion. It must run as `jay`.

What it does, manually:

```bash
mkdir -p /home/jay/models/sherpa-diarization && cd /home/jay/models/sherpa-diarization
B=https://github.com/k2-fsa/sherpa-onnx/releases/download
curl -sLO $B/speaker-segmentation-models/sherpa-onnx-pyannote-segmentation-3-0.tar.bz2
tar xjf sherpa-onnx-pyannote-segmentation-3-0.tar.bz2 && rm sherpa-onnx-pyannote-segmentation-3-0.tar.bz2
curl -sLO $B/speaker-recongition-models/nemo_en_titanet_small.onnx   # sic: the release tag is misspelled
nix shell nixpkgs#python3Packages.huggingface-hub -c hf download Systran/faster-whisper-small
```

Nothing downloads at run time (`HF_HUB_OFFLINE=1`).

## Streaming sessions (live)

For live captions while a recording is in progress: open a session, push
16 kHz mono s16le PCM in ~1 s chunks, and read speaker-attributed segments
as they are committed. The batch pipeline made causal, on a per-session
thread:

| Stage | Live behaviour |
|---|---|
| segmentation | each 1 s stripe is labelled from the 10 s window ending 2 s after it, then re-labelled from the window centred on it 3 s later (the batch geometry) — text is scheduled from the fast labels, speakers converge to the centred ones |
| embedding | TitaNet on 3 s windows inside single-speaker runs of the stripe, one per run |
| clustering | online nearest-centroid for immediacy; every 10 new embeddings the batch AHC re-clusters all of them and relabels frames, turns and already-emitted segments |
| turns | `turns_from_frames` over the last 60 s; a monotonic ASR cursor guarantees no audio is transcribed twice |
| ASR | a turn is transcribed once 0.8 s of non-speech follows it (long turns 12 s at a time), with `streamAsrModel` when configured (`base` on the laptops), on the session's ASR thread |

| Endpoint | |
|---|---|
| `POST /api/stream?language=&num_speakers=` | open → `{id, sample_rate: 16000, format: "pcm_s16le", chunk_secs: 1, lookahead_secs}` |
| `POST /api/stream/{id}/audio?since_seq=N` | body: raw PCM → snapshot (segments with `seq > N`) |
| `GET /api/stream/{id}/segments?since_seq=N` | snapshot |
| `POST /api/stream/{id}/finish` | label the tail, transcribe the open turns, name speakers by first appearance, merge adjacent same-speaker segments → every segment |
| `DELETE /api/stream/{id}` | abort and drop the session's files |

Snapshot: `{id, rev, received_secs, labelled_secs, speakers, language, finished,
error, segments: [{seq, start, end, speaker, text}]}`. `rev` increases whenever
past labels change (re-clustering): a client showing live segments replaces
its list with `since_seq=0` when it does. At most 2 concurrent sessions (503
beyond); a session with no audio for 2 min finishes itself; finished
sessions stay readable for an hour.

Latency on framework-16 (7940HS, 8 threads, `small` batch / `base` stream):
text appears a median ~6 s after the words were spoken (p90 ~9.5 s): 2 s
lookahead + up to 1 s chunk granularity + 0.8 s end-of-utterance + ~0.6 s
ASR + client polling. Smaller chunks and faster polling on the client shave
up to ~1 s. Live labels are only as good as the evidence so far — two
similar speakers may share a label until enough embeddings accumulate — so
the stream is for display; run the batch job on the finished recording for
the record.

Verified: the 2-min interview clip streamed in 1 s chunks ends with the same
2 speakers and 261 vs the batch job's 259 words; the batch output is
unchanged (byte-identical segments) by the refactoring it shares.

## Nix configuration

`modules/services/speaker-diarize.nix`, enabled in
`hosts/nixos-ripper/default.nix`:

```nix
speaker-diarize = {
  enable = true;
  serve = true;                 # Tailscale Serve HTTPS + loopback-only bind
  port = 7862;                  # default; same as nemotron-diarize on nixos
  enableTranscription = true;   # + faster-whisper (text on segments, SRT)
  asrModel = "large-v3";        # medium / small for ~2x / ~5x faster passes
  asrThreads = 16;
  threshold = 0.6;              # 0.55-0.7 is a plateau on real meetings
  minClusterSize = 6;
  threads = 16;                 # diarization threads
  idleUnloadMinutes = 30;
};
```

The Python environment pins `onnxruntime`, `sherpa-onnx` and `ctranslate2`
to their Hydra-built CPU variants because `rocm-dev.nix` sets
`config.rocmSupport = true` host-wide (see AGENTS.md); the heavy
derivations all substitute from cache (only the `ctranslate2` and
`faster-whisper` wheel wrappers, whose hashes the `doCheck = false` override
changes, build locally — under a minute).

Also enabled on both Framework laptops (`hosts/framework-16/default.nix`,
`hosts/framework-13/default.nix`) with laptop values: `asrModel = "small"`
(already in the local HF cache; `large-v3` would need a ~3 GB snapshot and
runs ~5x slower there) and `threads = 8` / `asrThreads = 8` (8C/16T on the
framework-16 instead of the 16-thread defaults tuned for the 3970X). Their
endpoints: `https://nixos-framework-1.tail69fe1.ts.net:7862` (framework-16)
and `https://nixos-framework-13.tail69fe1.ts.net:7862` (framework-13); the
same jobs API, so clients (crumpet's Speaker-Diarize mode) can list them all
as failover servers.
