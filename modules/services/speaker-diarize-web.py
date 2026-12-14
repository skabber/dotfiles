#!/usr/bin/env python3
"""speaker-diarize-web: jobs API + web UI for classic speaker diarization
with optional speaker-attributed transcription.

Mirrors the MOSS-Transcribe-Diarize / nemotron-diarize jobs APIs (upload ->
poll -> segments) on port 7862, so clients only swap the hostname. The
pipeline is the textbook one, entirely on CPU with ungated ONNX models:

  segmentation  pyannote/segmentation-3.0 (10 s windows, 1 s shift, powerset
                over 3 local speakers, overlap-aware) via onnxruntime
  embedding     NeMo TitaNet-small on 3 s windows (1 s hop) inside single-
                speaker runs, one embedding per audio second
  clustering    average-linkage agglomerative clustering on cosine distance,
                clusters below minClusterSize merged into their nearest
                neighbour; num/min/max speaker hints narrow the threshold
  assignment    each window maps its local speakers to clusters one-to-one
                (Hungarian on embedding votes), so a speaker never flickers
                between labels inside a window

When an ASR model is configured, jobs default to speaker-attributed
transcription: faster-whisper word timestamps go to the diarization turn
with the largest overlap, then are grouped into speaker runs (text on
segments, SRT export). transcribe=false gives diarize-only speaker turns
(RTTM export).

Models lazy-load on the first job (no VRAM: the GPU stays with Ollama and
MOSS) and unload after idleUnloadMinutes.

Streaming sessions (POST /api/stream) run the same pipeline causally on a
per-session thread as 16 kHz PCM arrives: the 10 s window ending
STREAM_LOOKAHEAD after each 1 s stripe is segmented, embeddings join online
speaker centroids, and a turn is transcribed once silence closes it. Labels
trail the audio by ~2 s and text by the transcription time of each
utterance; the batch job remains the authoritative transcript.
"""

import argparse
import bisect
import json
import logging
import queue
import shutil
import subprocess
import threading
import time
import uuid
import wave
from pathlib import Path

import numpy as np
from typing import Optional
from fastapi import FastAPI, File, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse
from pydantic import BaseModel

log = logging.getLogger("speaker-diarize")
logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")

ACTIVE = ("queued", "decoding", "loading_model", "diarizing", "transcribing",
          "postprocessing")
DONE = ("done", "failed")
MAX_SPEAKERS = 32
SENTENCE_END = (".", "?", "!", "。", "？", "！")
SAMPLE_RATE = 16000
WIN = 3.0          # embedding window, seconds
HOP = 1.0          # embedding hop within a speaker run, seconds
MIN_RUN = 1.0      # shorter runs get no embedding (inherit the nearest label)


class Args:
    pass


ARGS = Args()
JOBS = {}          # id -> job dict (also persisted to runs/<id>/job.json)
JOBS_LOCK = threading.Lock()
QUEUE = queue.Queue()
MODEL_LAST_USED = 0.0


def now():
    return time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime()) + "Z"


def job_dir(job_id):
    return Path(ARGS.runs_dir) / job_id


def persist(job):
    d = job_dir(job["id"])
    d.mkdir(parents=True, exist_ok=True)
    (d / "job.json").write_text(json.dumps(job, indent=2))


def public(job):
    return {k: job.get(k) for k in (
        "id", "status", "stage", "media_name", "progress", "created_at",
        "updated_at", "audio_sec", "speakers", "num_segments", "transcribe",
        "language", "elapsed_sec", "error")}


def set_status(job, status, progress=None, **extra):
    job["status"] = status
    job["updated_at"] = now()
    if progress is not None:
        job["progress"] = progress
    job.update(extra)
    persist(job)
    log.info("job %s -> %s", job["id"], status)


def set_progress(job, progress, stage=None):
    """In-place progress update for long stages; no status transition."""
    job["progress"] = max(job.get("progress", 0.0), min(progress, 0.99))
    if stage:
        job["stage"] = stage
    job["updated_at"] = now()


def err(code, status_code, detail):
    return HTTPException(status_code=status_code,
                         detail={"code": code, "detail": detail})


def get_job(job_id):
    with JOBS_LOCK:
        job = JOBS.get(job_id)
    if not job:
        raise err("job_not_found", 404, f"no job {job_id}")
    return job


# --- pipeline ----------------------------------------------------------------

_seg = None
_embedder = None
_asr_model = None
_asr_batched = None
_asr_stream = None
_model_lock = threading.Lock()


def resolve(path):
    p = Path(path)
    return p if p.is_absolute() else Path(ARGS.model_dir) / p


class Segmentation:
    """pyannote/segmentation-3.0 exported to ONNX: (N, 1, 160000) float32 in,
    (N, 589, 7) powerset logits out; 10 s windows, 270-sample frames."""

    def __init__(self, path, threads):
        import onnxruntime as ort
        so = ort.SessionOptions()
        so.intra_op_num_threads = threads
        so.inter_op_num_threads = 1
        self.sess = ort.InferenceSession(str(path), sess_options=so,
                                         providers=["CPUExecutionProvider"])
        meta = self.sess.get_modelmeta().custom_metadata_map
        self.window = int(meta["window_size"])
        self.shift = self.window // 10
        self.rf_shift = int(meta["receptive_field_shift"])
        k = int(meta["num_speakers"])
        mapping = np.zeros((int(meta["num_classes"]), k), dtype=np.float32)
        c = 1
        for j in range(k):
            mapping[c, j] = 1
            c += 1
        for j in range(k):
            for m in range(j + 1, k):
                mapping[c, j] = 1
                mapping[c, m] = 1
                c += 1
        self.mapping = mapping
        self.in_name = self.sess.get_inputs()[0].name
        self.num_speakers = k

    def infer_windows(self, x):
        """(N, 1, window) float32 -> (speaker activity (N, 589, k), speaker
        probabilities (N, 589, k)): powerset softmax mapped to local speakers."""
        logits = self.sess.run(None, {self.in_name: x})[0].astype(np.float32)
        z = logits - logits.max(-1, keepdims=True)
        p = np.exp(z) / np.exp(z).sum(-1, keepdims=True)
        return self.mapping[logits.argmax(-1)] > 0.5, p @ self.mapping

    def __call__(self, samples, batch_size=32):
        n = len(samples)
        w, s = self.window, self.shift
        if n < w:
            samples = np.pad(samples, (0, w - n))
            n = w
        num = (n - w) // s + 1
        view = np.lib.stride_tricks.as_strided(
            samples, shape=(num, w), strides=(s * samples.strides[0], samples.strides[0]))
        out = []
        for i in range(0, num, batch_size):
            x = np.ascontiguousarray(view[i:i + batch_size])[:, None, :]
            out.append(self.infer_windows(x))
        tail = samples[num * s:]
        if 0 < len(tail) < w:
            last = np.pad(tail, (0, w - len(tail)))[None, None, :]
            out.append(self.infer_windows(last))
            num += 1
        labels = np.vstack([o[0] for o in out])
        probs = np.vstack([o[1] for o in out])
        return labels, probs


class Embedder:
    """sherpa-onnx speaker embedding extractor (fbank + model in C++)."""

    def __init__(self, path, threads):
        import sherpa_onnx
        cfg = sherpa_onnx.SpeakerEmbeddingExtractorConfig(
            model=str(path), num_threads=threads, provider="cpu")
        self.ex = sherpa_onnx.SpeakerEmbeddingExtractor(cfg)

    def __call__(self, chunk):
        st = self.ex.create_stream()
        st.accept_waveform(SAMPLE_RATE, np.ascontiguousarray(chunk, dtype=np.float32))
        e = np.asarray(self.ex.compute(st), dtype=np.float32)
        return e / (np.linalg.norm(e) + 1e-9)


def load_models(with_asr):
    global _seg, _embedder, _asr_model
    with _model_lock:
        if _seg is None:
            _seg = Segmentation(resolve(ARGS.segmentation_model), ARGS.threads)
            log.info("segmentation model loaded (%s)", ARGS.segmentation_model)
        if _embedder is None:
            _embedder = Embedder(resolve(ARGS.embedding_model), ARGS.threads)
            log.info("embedding model loaded (%s)", ARGS.embedding_model)
        if with_asr and _asr_model is None:
            from faster_whisper import WhisperModel
            _asr_model = WhisperModel(
                ARGS.asr_model, device="cpu", compute_type=ARGS.asr_compute_type,
                cpu_threads=ARGS.asr_threads, num_workers=1)
            log.info("faster-whisper model loaded (%s, %s)",
                     ARGS.asr_model, ARGS.asr_compute_type)
        return _seg, _embedder


def unload_models():
    global _seg, _embedder, _asr_model, _asr_batched, _asr_stream
    with _model_lock:
        if _seg is None and _asr_model is None and _asr_stream is None:
            return
        idle = (time.time() - MODEL_LAST_USED) / 60
        _seg = None
        _embedder = None
        _asr_model = None
        _asr_batched = None
        _asr_stream = None
        import gc
        gc.collect()
        log.info("models unloaded (idle %.0fm)", idle)


def stream_asr():
    """The model live sessions transcribe with: streamAsrModel when set
    (a smaller, faster whisper for low latency), else the batch model."""
    global _asr_stream
    if not ARGS.stream_asr_model or ARGS.stream_asr_model == ARGS.asr_model:
        load_models(with_asr=True)
        return _asr_model
    with _model_lock:
        if _asr_stream is None:
            from faster_whisper import WhisperModel
            _asr_stream = WhisperModel(
                ARGS.stream_asr_model, device="cpu", compute_type=ARGS.asr_compute_type,
                cpu_threads=ARGS.asr_threads, num_workers=1)
            log.info("streaming ASR model loaded (%s, %s)",
                     ARGS.stream_asr_model, ARGS.asr_compute_type)
        return _asr_stream


def runs_of(mask):
    """Contiguous True runs in a 1-D boolean array -> [(start, end)]."""
    m = np.concatenate(([False], mask, [False])).astype(np.int8)
    d = np.diff(m)
    return zip(np.flatnonzero(d == 1).tolist(), np.flatnonzero(d == -1).tolist())


def embed_runs(seg, labels, samples, embedder, job):
    """One embedding per audio second: chunk c owns the frames whose centers
    fall in the 1 s stripe around the chunk center, and only single-speaker
    runs inside that stripe are embedded. Each window takes up to WIN of
    context from the same run (a local speaker index is only meaningful
    inside its chunk). Returns (embeddings, (chunk, local speaker) pairs)."""
    w, s, rf = seg.window, seg.shift, seg.rf_shift
    chunks, frames, k = labels.shape
    n = len(samples)
    win, hop, min_run = int(WIN * SAMPLE_RATE), int(HOP * SAMPLE_RATE), int(MIN_RUN * SAMPLE_RATE)
    embs, owners = [], []
    for c in range(chunks):
        c0 = c * s
        a = max(c0 + w // 2 - s // 2, 0)
        b = a + s if c < chunks - 1 else n
        if b > a:
            for j in range(k):
                for f0, f1 in runs_of(labels[c, :, j]):
                    s0, s1 = c0 + f0 * rf, c0 + f1 * rf + rf
                    lo, hi = max(s0, a), min(s1, b)
                    if hi - lo < min_run:
                        continue
                    for ct in range(lo, hi, hop):
                        ws = max(ct - win // 2, s0)
                        we = min(ws + win, s1)
                        embs.append(embedder(samples[max(ws, 0):min(we, n)]))
                        owners.append((c, j))
        if c % 200 == 0:
            set_progress(job, 0.2 + 0.35 * c / max(chunks, 1), "diarizing: embeddings")
    return np.array(embs), np.array(owners, dtype=np.int64).reshape(-1, 2)


def cluster(x, job):
    """Cosine AHC with a distance threshold; speaker hints steer the search."""
    from sklearn.cluster import AgglomerativeClustering
    num = job.get("num_speakers")
    lo_hint, hi_hint = job.get("min_speakers"), job.get("max_speakers")
    if len(x) < 2:
        return np.zeros(len(x), dtype=np.int64)
    if num:
        lab = AgglomerativeClustering(n_clusters=int(num), metric="cosine",
                                      linkage="average").fit_predict(x)
    else:
        lo, hi, th = 0.15, 0.95, ARGS.threshold
        for _ in range(12):
            lab = AgglomerativeClustering(n_clusters=None, distance_threshold=th,
                                          metric="cosine", linkage="average").fit_predict(x)
            k = lab.max() + 1
            if (lo_hint is None or k >= lo_hint) and (hi_hint is None or k <= hi_hint):
                break
            if lo_hint is not None and k < lo_hint:
                hi = th
            else:
                lo = th
            th = (lo + hi) / 2
    lab = merge_small(x, lab, ARGS.min_cluster_size)
    _, lab = np.unique(lab, return_inverse=True)
    return lab


def merge_small(x, lab, min_size):
    """Clusters with fewer than min_size embeddings join their nearest
    (centroid cosine) cluster, smallest first."""
    k = lab.max() + 1
    counts = np.bincount(lab, minlength=k)

    def centroid(i):
        c = x[lab == i].mean(0)
        return c / (np.linalg.norm(c) + 1e-9)
    cents = np.vstack([centroid(i) for i in range(k)])
    for i in np.argsort(counts):
        if counts[i] >= min_size:
            continue
        sim = cents @ cents[i]
        sim[counts < min_size] = -np.inf
        sim[i] = -np.inf
        tgt = int(np.argmax(sim))
        if tgt == i or not np.isfinite(sim[tgt]):
            continue
        lab[lab == i] = tgt
        counts[tgt] += counts[i]
        counts[i] = 0
        cents[tgt] = centroid(tgt)
    return lab


def assign_frames(seg, labels, probs, owners, clab, n):
    """Per chunk, local speakers map to clusters one-to-one by embedding
    votes; frames take the label of the chunk owning their center. Returns
    (speech mask, labels with -1 where a speaker has no embedding)."""
    from scipy.optimize import linear_sum_assignment
    w, s, rf = seg.window, seg.shift, seg.rf_shift
    chunks, frames, k = labels.shape
    nclu = int(clab.max()) + 1 if len(clab) else 0
    frame_t = (np.arange(frames) * rf + rf / 2) / SAMPLE_RATE
    total = int(np.ceil(n / rf)) + 2
    speech = np.zeros(total, dtype=bool)
    fl = np.full(total, -1, dtype=np.int64)
    for c in range(chunks):
        t_abs = c * s / SAMPLE_RATE + frame_t
        a = c * s / SAMPLE_RATE + w / 2 / SAMPLE_RATE - s / 2 / SAMPLE_RATE
        b = a + s / SAMPLE_RATE if c < chunks - 1 else n / SAMPLE_RATE + 1
        sel = owners[:, 0] == c
        votes = np.zeros((k, max(nclu, 1)))
        if sel.any():
            np.add.at(votes, (owners[sel, 1], clab[sel]), 1)
        mapping = np.full(k, -1, dtype=np.int64)
        if nclu:
            r, col = linear_sum_assignment(-votes[:, :nclu])
            for i, j in zip(r, col):
                if votes[i, j] > 0:
                    mapping[i] = j
        act = labels[c].any(-1)
        js = probs[c].argmax(-1)
        idx = np.floor(t_abs / (rf / SAMPLE_RATE)).astype(np.int64)
        in_stripe = (t_abs >= a) & (t_abs < b) & (idx >= 0) & (idx < total)
        ii = idx[in_stripe & act]
        speech[ii] = True
        fl[ii] = mapping[js[in_stripe & act]]
    return speech, fl


def turns_from_frames(speech, fl, step, min_off=0.3, min_on=0.25, name_for=None):
    """Frame labels -> turns. Unlabeled speech (short interjections) inherits
    the nearest labeled frame; same-speaker turns merge across gaps shorter
    than min_off; turns shorter than min_on are absorbed by a neighbour.
    Speakers are named in order of first appearance, or by `name_for(label)`
    when the labels are global (streaming)."""
    labeled = speech & (fl >= 0)
    fl = fl.copy()
    if labeled.any():
        idx = np.arange(len(fl))
        prev = np.maximum.accumulate(np.where(labeled, idx, -1))
        nxt = np.minimum.accumulate(np.where(labeled, idx, len(fl))[::-1])[::-1]
        near = np.where(np.abs(idx - prev) <= np.abs(nxt - idx), prev, nxt)
        near = np.clip(np.where(near < 0, nxt, near), 0, len(fl) - 1)
        fill = speech & (fl < 0)
        fl[fill] = fl[near[fill]]
    state = np.where(speech & (fl >= 0), fl, -1)
    turns, start, lab = [], None, -1
    for i, v in enumerate(state):
        if start is None:
            if v >= 0:
                start, lab = i, v
        elif v != lab:
            turns.append([start * step, i * step, int(lab)])
            start, lab = (i, v) if v >= 0 else (None, -1)
    if start is not None:
        turns.append([start * step, len(state) * step, int(lab)])
    merged = []
    for t in turns:
        if merged and merged[-1][2] == t[2] and t[0] - merged[-1][1] < min_off:
            merged[-1][1] = t[1]
        else:
            merged.append(t)
    i = 0
    while i < len(merged):
        if merged[i][1] - merged[i][0] < min_on:
            if i + 1 < len(merged):
                merged[i + 1][0] = merged[i][0]
            elif merged:
                merged[i - 1][1] = merged[i][1]
            merged.pop(i)
        else:
            i += 1
    order = {}
    out = []
    for s_, e_, l in merged:
        if name_for is not None:
            name = name_for(l)
        else:
            if l not in order:
                order[l] = f"S{len(order) + 1:02d}"
            name = order[l]
        out.append({"start": round(s_, 3), "end": round(e_, 3), "speaker": name})
    return out


def run_diarization(job, wav):
    seg, embedder = load_models(with_asr=False)
    with wave.open(str(wav), "rb") as w:
        samples = np.frombuffer(w.readframes(w.getnframes()), dtype=np.int16).astype(np.float32) / 32768.0
    set_progress(job, 0.2, "diarizing: segmentation")
    labels, probs = seg(samples)
    if not labels.any():
        return []
    x, owners = embed_runs(seg, labels, samples, embedder, job)
    if not len(x):
        log.info("job %s: speech frames but no run >= %.1fs to embed; no turns",
                 job["id"], MIN_RUN)
        return []
    set_progress(job, 0.56, "diarizing: clustering")
    clab = cluster(x, job)
    speech, fl = assign_frames(seg, labels, probs, owners, clab, len(samples))
    turns = turns_from_frames(speech, fl, seg.rf_shift / SAMPLE_RATE)
    job["overlap_ratio"] = round(float((labels.sum(-1) > 1).mean()), 4)
    return turns


def transcribe_words(job, wav, duration):
    """faster-whisper word timestamps over the whole file (a list, so the
    worker can report progress while segments stream)."""
    global _asr_batched
    load_models(with_asr=True)
    lang = job.get("language") or "auto"
    lang = None if lang in ("auto", "", None) else lang
    common = dict(language=lang, word_timestamps=True, vad_filter=True,
                  vad_parameters=dict(min_silence_duration_ms=500),
                  condition_on_previous_text=False)
    try:
        from faster_whisper import BatchedInferencePipeline
        if _asr_batched is None:
            _asr_batched = BatchedInferencePipeline(model=_asr_model)
        segments, info = _asr_batched.transcribe(str(wav), batch_size=ARGS.asr_batch_size, **common)
    except Exception as e:  # noqa: BLE001 - batched path is an optimization
        log.warning("batched transcription unavailable (%s); using sequential", str(e)[:200])
        segments, info = _asr_model.transcribe(str(wav), beam_size=5, **common)
    job["language"] = getattr(info, "language", lang or "auto")
    words = []
    for seg in segments:
        for w in (seg.words or []):
            words.append({"word": w.word, "start": float(w.start), "end": float(w.end)})
        if duration:
            set_progress(job, 0.6 + 0.3 * min(seg.end / duration, 1.0), "transcribing")
    return words


def assign_speakers(words, turns):
    """Each word goes to the diarization turn with the largest temporal
    overlap (turns are sorted and non-overlapping, so a two-pointer scan
    suffices); a word in a gap between turns inherits the previous speaker,
    or the nearest turn at the start of the file."""
    if not turns:
        for w in words:
            w["speaker"] = "S01"
        return
    prev = None
    i = 0
    for w in words:
        while i < len(turns) - 1 and turns[i][1] < w["start"]:
            i += 1
        best, best_ov = None, 0.0
        for s, e, spk in turns[i:i + 2]:
            if s > w["end"]:
                break
            ov = min(w["end"], e) - max(w["start"], s)
            if ov > best_ov:
                best, best_ov = spk, ov
        if best is None:
            if prev is not None:
                best = prev
            else:
                best = min(turns, key=lambda t: abs(t[0] - w["start"]))[2]
        w["speaker"] = best
        prev = best


def group_segments(words, max_gap=1.0, sentence_words=10):
    """Speaker runs -> segments. A run is also cut at a pause longer than
    max_gap, or at sentence-final punctuation once it has sentence_words
    words, so long monologues stay readable and subtitle-sized."""
    segs, cur = [], None
    for w in words:
        cut = False
        if cur is not None and w["speaker"] == cur["speaker"]:
            if w["start"] - cur["end"] > max_gap:
                cut = True
            elif len(cur["words"]) >= sentence_words and cur["words"][-1].strip().endswith(SENTENCE_END):
                cut = True
        if cur is None or w["speaker"] != cur["speaker"] or cut:
            if cur is not None:
                segs.append(cur)
            cur = {"speaker": w["speaker"], "start": w["start"], "end": w["end"],
                   "words": [w["word"]]}
        else:
            cur["words"].append(w["word"])
            cur["end"] = w["end"]
    if cur is not None:
        segs.append(cur)
    out = []
    for i, s in enumerate(segs):
        text = "".join(s["words"]).strip()
        if text:
            out.append({"id": f"seg_{i+1:04d}", "start": round(s["start"], 3),
                        "end": round(s["end"], 3), "speaker": s["speaker"],
                        "text": text})
    return out


def write_rttm(job, segments):
    name = Path(job["media_name"]).stem
    lines = []
    for s in segments:
        dur = max(0.0, s["end"] - s["start"])
        lines.append(f"SPEAKER {name} 1 {s['start']:.3f} {dur:.3f} "
                     f"<NA> <NA> {s['speaker']} <NA> <NA>")
    (job_dir(job["id"]) / "diarization.rttm").write_text("\n".join(lines) + "\n")


def fmt_ts(sec):
    ms = int(round(sec * 1000))
    h, ms = divmod(ms, 3600000)
    m, ms = divmod(ms, 60000)
    s, ms = divmod(ms, 1000)
    return f"{h:02d}:{m:02d}:{s:02d},{ms:03d}"


def write_srt(job, segments):
    blocks = []
    for i, s in enumerate(segments, 1):
        text = s.get("text", "").strip()
        if not text:
            continue
        blocks.append(f"{i}\n{fmt_ts(s['start'])} --> {fmt_ts(s['end'])}\n"
                      f"[{s['speaker']}] {text}\n")
    (job_dir(job["id"]) / "transcript.srt").write_text("\n".join(blocks))


def write_segments(job, segments):
    (job_dir(job["id"]) / "segments.json").write_text(
        json.dumps({"segments": segments}, indent=2))
    write_rttm(job, segments)
    if any(s.get("text") for s in segments):
        write_srt(job, segments)
    job["num_segments"] = len(segments)
    job["speakers"] = len({s["speaker"] for s in segments})


def decode_audio(src, dst):
    r = subprocess.run(
        ["ffmpeg", "-y", "-loglevel", "error", "-i", str(src),
         "-ac", "1", "-ar", str(SAMPLE_RATE), "-c:a", "pcm_s16le", str(dst)],
        capture_output=True, text=True)
    if r.returncode != 0:
        raise RuntimeError(f"ffmpeg decode failed: {r.stderr.strip()[:500]}")


def audio_seconds(wav):
    r = subprocess.run(
        ["ffprobe", "-v", "error", "-show_entries", "format=duration",
         "-of", "csv=p=0", str(wav)],
        capture_output=True, text=True)
    try:
        return round(float(r.stdout.strip()), 3)
    except ValueError:
        return None


def worker():
    global MODEL_LAST_USED
    while True:
        job_id = QUEUE.get()
        with JOBS_LOCK:
            job = JOBS.get(job_id)
        if not job or job.get("status") not in ACTIVE:
            continue
        started = time.time()
        try:
            d = job_dir(job_id)
            media = d / job["media_name"]
            if not media.exists():
                raise RuntimeError("input file vanished")
            set_status(job, "decoding", 0.05, stage="decoding")
            wav = d / "audio16k.wav"
            decode_audio(media, wav)
            job["audio_sec"] = audio_seconds(wav)

            want_text = job.get("transcribe", True) and bool(ARGS.asr_model)
            set_status(job, "loading_model", 0.15, stage="loading_model")
            load_models(with_asr=want_text)
            MODEL_LAST_USED = time.time()

            set_status(job, "diarizing", 0.2, stage="diarizing")
            turns = run_diarization(job, wav)
            MODEL_LAST_USED = time.time()
            if not turns:
                raise RuntimeError("diarization found no speech")
            turns_keyed = [(t["start"], t["end"], t["speaker"]) for t in turns]

            if want_text:
                set_status(job, "transcribing", 0.6, stage="transcribing")
                words = transcribe_words(job, wav, job.get("audio_sec"))
                MODEL_LAST_USED = time.time()
                assign_speakers(words, turns_keyed)
                segments = group_segments(words) or turns
            else:
                segments = turns

            set_status(job, "postprocessing", 0.95, stage="postprocessing")
            write_segments(job, segments)
            job["elapsed_sec"] = round(time.time() - started, 1)
            set_status(job, "done", 1.0, stage="done")
        except Exception as e:  # noqa: BLE001 - job isolation
            log.exception("job %s failed", job_id)
            set_status(job, "failed", 0.0, error=str(e)[:500])


def idle_watchdog():
    if ARGS.idle_unload_minutes <= 0:
        return
    while True:
        time.sleep(60)
        if (_seg is not None or _asr_model is not None) and \
                time.time() - MODEL_LAST_USED > ARGS.idle_unload_minutes * 60:
            unload_models()


# --- streaming ---------------------------------------------------------------
#
# Live sessions: a client pushes 16 kHz mono s16le PCM in ~1 s chunks and
# pulls speaker-attributed segments as they are committed. The batch pipeline
# made causal, run once per second of new audio on a per-session thread:
#
#   segmentation  the 10 s window ending STREAM_LOOKAHEAD after the stripe;
#                 only that last second is labelled (the batch code labels
#                 the window's central second, so edge accuracy is traded
#                 for latency)
#   embedding     TitaNet on 3 s windows inside single-speaker runs of the
#                 stripe, one per run (embed_runs' rule)
#   clustering    online: each embedding joins the nearest speaker centroid
#                 within the cosine threshold or starts a new speaker
#   assignment    the window's local speakers map to speakers by embedding
#                 votes (Hungarian), as assign_frames does
#   turns         turns_from_frames over the committed frames
#   asr           a turn is transcribed once STREAM_SILENCE_SECS of
#                 non-speech follows it (or STREAM_MAX_UTTERANCE at a time
#                 while it is still open); its words take its speaker
#
# Labels trail the audio by STREAM_LOOKAHEAD; text trails the end of an
# utterance by its transcription time (~0.3x its length with small). Online
# clustering is less stable than the batch AHC, so a stream is for live
# display and the batch job for the record.

STREAM_LOOKAHEAD = 2.0      # s between the newest labelled audio and "now"
STREAM_KEEP_SECS = 30.0     # s of audio kept in memory behind the frontier
STREAM_TURN_WINDOW = 60.0   # s of turns recomputed per hop (earlier ones are committed)
STREAM_SILENCE_SECS = 0.8   # s of non-speech after a turn that closes it for ASR
STREAM_MAX_UTTERANCE = 12.0 # s: longer turns are transcribed in pieces
STREAM_PAD_SECS = 0.3       # s of context either side of an ASR slice
STREAM_IDLE_SECS = 120      # s without audio before a session finishes itself
STREAM_RETAIN_SECS = 3600   # s a finished session stays readable
RECLUSTER_EVERY = 10        # new embeddings between batch-AHC re-clusterings
RECLUSTER_MAX = 3000        # embeddings fitted directly; beyond that a subsample
MAX_STREAMS = 2             # concurrent sessions (CPU bound)
STREAM_MAX_BODY = 32 * 1024 * 1024

STREAMS = {}
STREAMS_LOCK = threading.Lock()


def ahc_labels(x, num_speakers=None):
    """The batch clustering (`cluster`) over a set of embeddings."""
    from sklearn.cluster import AgglomerativeClustering
    if num_speakers:
        lab = AgglomerativeClustering(n_clusters=int(num_speakers), metric="cosine",
                                      linkage="average").fit_predict(x)
    else:
        lab = AgglomerativeClustering(n_clusters=None, distance_threshold=ARGS.threshold,
                                      metric="cosine", linkage="average").fit_predict(x)
    return merge_small(x, lab, ARGS.min_cluster_size)


class OnlineSpeakers:
    """Immediacy counterpart of the batch clustering: one running cosine
    centroid per speaker. An embedding joins the nearest centroid within the
    cosine threshold or starts a new speaker; with `num_speakers` set, no new
    speaker starts once that count is reached. The session periodically
    re-clusters every embedding with the batch AHC and rebuilds these
    centroids from the result, so early noise does not persist."""

    def __init__(self, threshold, min_size, max_speakers, num_speakers=None):
        self.threshold = threshold
        self.limit = num_speakers or max_speakers
        self.sums = []        # (D,) float32 sums of member embeddings
        self.counts = []

    def _centroid(self, i):
        c = self.sums[i]
        return c / (np.linalg.norm(c) + 1e-9)

    def assign(self, e):
        if self.sums:
            sims = np.stack([self._centroid(i) for i in range(len(self.sums))]) @ e
            best = int(np.argmax(sims))
            if 1.0 - sims[best] <= self.threshold or len(self.sums) >= self.limit:
                self.sums[best] += e
                self.counts[best] += 1
                return best
        self.sums.append(e.copy())
        self.counts.append(1)
        return len(self.sums) - 1


class StreamSession:
    def __init__(self, sid, language=None, num_speakers=None):
        self.id = sid
        self.dir = Path(ARGS.runs_dir) / f"stream-{sid}"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.wav = wave.open(str(self.dir / "audio16k.wav"), "wb")
        self.wav.setnchannels(1)
        self.wav.setsampwidth(2)
        self.wav.setframerate(SAMPLE_RATE)
        self.lock = threading.Condition()
        self.finished = False
        self.done = False
        self.error = None
        self.created = time.time()
        self.last_audio = time.time()
        self.total = 0                      # samples received
        self.base = 0                       # first sample still in pcm
        self.pcm = bytearray()
        self.k = 0                          # 1 s stripes labelled
        self.hop, self.rf = SAMPLE_RATE, 270  # refined once models are loaded
        self.speech = np.zeros(0, bool)     # per-frame speech flag
        self.fl = np.zeros(0, np.int64)     # per-frame speaker index (-1: none)
        self.fl_owner = np.zeros(0, np.int64)  # frame -> embedding that labelled it
        self.embs = []                      # embeddings in arrival order
        self.emb_label = np.zeros(0, np.int64)
        self.emb_stripe = []                # stripe each embedding came from
        self.k_centred = 0                  # next stripe to re-label from its centred window
        self.centre_lag = 3                 # stripes between edge and centred labelling
        self.online = OnlineSpeakers(ARGS.threshold, ARGS.min_cluster_size,
                                     MAX_SPEAKERS, num_speakers)
        self.num_speakers = num_speakers
        self.reclustered_at = 0
        self.names = {}                     # speaker index -> "Sxx"
        self.rev = 0                        # bumps when past labels change
        self.turns = []                     # [{start, end, speaker}] in seconds
        self.asr_upto = 0.0                 # seconds handed to ASR (monotonic)
        self.segments = []                  # [{seq, start, end, speaker, text}]
        self.next_seq = 1
        self.language = None if language in (None, "", "auto") else language
        self.asr_q = queue.Queue()
        self.asr_thread = None
        self.thread = threading.Thread(target=self._run, daemon=True, name=f"stream-{sid}")
        self.thread.start()

    # -- audio in -------------------------------------------------------------
    def append(self, body):
        with self.lock:
            if self.finished:
                raise RuntimeError("stream is finished")
            self.pcm.extend(body)
            self.total += len(body) // 2
            self.last_audio = time.time()
            self.wav.writeframes(body)
            self.lock.notify_all()

    def samples(self, a, b):
        """Absolute sample range [a, b) as int16; zero outside what is kept."""
        a, b = max(int(a), 0), int(b)
        out = np.zeros(max(b - a, 0), dtype=np.int16)
        lo, hi = max(a, self.base), min(b, self.total)
        if hi > lo:
            out[lo - a:hi - a] = np.frombuffer(
                self.pcm, np.int16, count=hi - lo, offset=(lo - self.base) * 2)
        return out

    def _trim(self):
        """Drop audio the pipeline can no longer need: everything more than
        STREAM_KEEP_SECS behind the labelled frontier (a closing turn's ASR
        slice reaches back at most STREAM_MAX_UTTERANCE + silence + lookahead)."""
        keep = int(STREAM_KEEP_SECS * SAMPLE_RATE)
        cutoff = self.k * self.hop - keep
        drop = min(cutoff - self.base, self.total - self.base)
        if drop > 0:
            del self.pcm[:drop * 2]
            self.base += drop

    def name_for(self, c):
        return self.names.setdefault(int(c), f"S{len(self.names) + 1:02d}")

    def _ensure_frames(self, n):
        if n > len(self.speech):
            cap = max(n, 2 * len(self.speech), int(600 * SAMPLE_RATE / self.rf))
            for name, fill in (("speech", 0), ("fl", -1), ("fl_owner", -1)):
                old = getattr(self, name)
                new = np.full(cap, fill, dtype=old.dtype)
                new[:len(old)] = old
                setattr(self, name, new)

    def _frame_of(self, t):
        """First labelled frame at or after time `t` (within a second), else -1."""
        step = self.rf / SAMPLE_RATE
        i0 = max(0, int(t / step))
        for i in range(i0, min(i0 + int(1.0 / step), len(self.fl))):
            if self.fl_owner[i] >= 0:
                return i
        return -1

    @staticmethod
    def _merge_adjacent(segments, max_gap=1.0):
        """Join consecutive same-speaker segments separated by less than
        `max_gap` (the batch transcript's grouping rule)."""
        out = []
        for s in sorted(segments, key=lambda s: (s["start"], s["seq"])):
            if out and out[-1]["speaker"] == s["speaker"] and s["start"] - out[-1]["end"] < max_gap:
                out[-1]["text"] = f'{out[-1]["text"]} {s["text"]}'.strip()
                out[-1]["end"] = max(out[-1]["end"], s["end"])
            else:
                out.append(dict(s))
        for i, s in enumerate(out, 1):
            s["seq"] = i
        return out

    # -- lifecycle ------------------------------------------------------------
    def finish(self, wait=True):
        with self.lock:
            self.finished = True
            self.lock.notify_all()
        if wait:
            self.thread.join(timeout=600)
        return self.snapshot(0)

    def snapshot(self, since_seq=0):
        with self.lock:
            return {
                "id": self.id,
                "rev": self.rev,
                "received_secs": round(self.total / SAMPLE_RATE, 2),
                "labelled_secs": round(self.k * self.hop / SAMPLE_RATE, 2),
                "speakers": len(self.names),
                "language": self.language or "auto",
                "finished": self.done,
                "error": self.error,
                "segments": [dict(s) for s in self.segments if s["seq"] > since_seq],
            }

    # -- pipeline thread ------------------------------------------------------
    def _run(self):
        global MODEL_LAST_USED
        try:
            seg, embedder = load_models(with_asr=False)
            if ARGS.asr_model or ARGS.stream_asr_model:
                stream_asr()
                self.asr_thread = threading.Thread(
                    target=self._asr_loop, daemon=True, name=f"stream-{self.id}-asr")
                self.asr_thread.start()
            self.hop, self.rf = seg.shift, seg.rf_shift
            self.centre_lag = int(seg.window // (2 * seg.shift)
                                  - int(STREAM_LOOKAHEAD * SAMPLE_RATE) // seg.shift)
            look = int(STREAM_LOOKAHEAD * SAMPLE_RATE)
            while True:
                with self.lock:
                    while not self.finished and self.total < (self.k + 1) * self.hop + look:
                        self.lock.wait(timeout=10)
                        if not self.finished and time.time() - self.last_audio > STREAM_IDLE_SECS:
                            log.info("stream %s idle %ds, finishing", self.id, STREAM_IDLE_SECS)
                            self.finished = True
                    if self.finished and self.k * self.hop >= self.total:
                        break
                    if self.error:
                        break
                self._step(seg, embedder)
                MODEL_LAST_USED = time.time()
            self._finalize()
            log.info("stream %s finished: %d segments, %d speakers, %.1fs audio",
                     self.id, len(self.segments), len(self.names), self.total / SAMPLE_RATE)
        except Exception as e:  # noqa: BLE001 - session isolation
            log.exception("stream %s failed", self.id)
            with self.lock:
                self.error, self.finished = str(e)[:500], True
                self.lock.notify_all()
            if self.asr_thread is not None:
                self.asr_q.put(None)

    def _step(self, seg, embedder):
        """Label every stripe whose lookahead window has arrived, then refresh
        the stripe whose centred window has just become available."""
        look = int(STREAM_LOOKAHEAD * SAMPLE_RATE)
        while True:
            with self.lock:
                k, hop = self.k, self.hop
                start, end = k * hop, (k + 1) * hop
                if start >= self.total or (not self.finished and end + look > self.total):
                    return
                w0 = end + look - seg.window
                x = self.samples(w0, w0 + seg.window).astype(np.float32) / 32768.0
            labels, probs = seg.infer_windows(x[None, None, :])
            self._label_stripe(seg, embedder, k, w0, labels[0], probs[0], x)
            with self.lock:
                self.k = k + 1
                frontier = self.k * hop
                self._trim()
            self._centre_pass(seg, embedder, k - self.centre_lag)
            self._update_turns(frontier)
            self._recluster()

    def _centre_pass(self, seg, embedder, m):
        """Re-label stripe m from the window centred on it (the batch geometry),
        replacing the edge labels and embeddings it got for immediacy
        `centre_lag` stripes earlier."""
        if m < self.k_centred:
            return
        hop, w = self.hop, seg.window
        w0 = m * hop - w // 2 + hop // 2
        with self.lock:
            x = self.samples(w0, w0 + w).astype(np.float32) / 32768.0
        labels, probs = seg.infer_windows(x[None, None, :])
        self._label_stripe(seg, embedder, m, w0, labels[0], probs[0], x, replace=True)
        self.k_centred = m + 1
        with self.lock:
            if self._relabel_items():
                self.rev += 1

    def _drop_stripe_embeddings(self, k):
        """Forget stripe k's embeddings (its centred pass replaces them) and
        remap the frames that point at them."""
        keep = [i for i, s in enumerate(self.emb_stripe) if s != k]
        if len(keep) == len(self.emb_stripe):
            return
        lut = np.full(len(self.emb_stripe), -1, np.int64)
        lut[keep] = np.arange(len(keep))
        self.fl_owner = np.where(self.fl_owner >= 0, lut[self.fl_owner], -1)
        self.embs = [self.embs[i] for i in keep]
        self.emb_label = self.emb_label[keep]
        self.emb_stripe = [self.emb_stripe[i] for i in keep]
        self._rebuild_online()

    def _rebuild_online(self):
        self.online = OnlineSpeakers(ARGS.threshold, ARGS.min_cluster_size,
                                     MAX_SPEAKERS, self.num_speakers)
        for e, lab_i in zip(self.embs, self.emb_label):
            while len(self.online.sums) <= lab_i:
                self.online.sums.append(np.zeros_like(e))
                self.online.counts.append(0)
            self.online.sums[lab_i] += e
            self.online.counts[lab_i] += 1

    def _relabel_items(self):
        """With the lock held: give every emitted segment and turn the speaker
        most of its owned frames carry (labels may have been refined since),
        falling back to the turn covering a segment's midpoint. Returns
        whether any changed."""
        owned = np.flatnonzero((self.fl_owner >= 0) & (self.fl >= 0))
        changed = False
        for t in self.turns:
            name = self._speaker_between(t["start"], t["end"], owned)
            if name:
                changed |= name != t["speaker"]
                t["speaker"] = name
        starts = [t["start"] for t in self.turns]
        for s in self.segments:
            mid = (s["start"] + s["end"]) / 2
            i = bisect.bisect_right(starts, mid) - 1
            covering = self.turns[i] if i >= 0 and self.turns[i]["end"] >= mid else None
            name = (covering["speaker"] if covering else None) \
                or self._speaker_between(s["start"], s["end"], owned)
            if name:
                changed |= name != s["speaker"]
                s["speaker"] = name
        return changed

    def _speaker_between(self, start, end, owned=None):
        """With the lock held: name of the speaker most owned frames in
        [start, end] carry, or None when the span has no owned frame."""
        lab = self._cluster_between(start, end, owned)
        return None if lab is None else self.name_for(lab)

    def _cluster_between(self, start, end, owned=None):
        """With the lock held: the speaker most owned frames in [start, end]
        carry; with none inside (short interjections, rapid exchanges), the
        speaker of the nearest owned frame on either side, as
        turns_from_frames fills them."""
        if owned is None:
            owned = np.flatnonzero((self.fl_owner >= 0) & (self.fl >= 0))
        step = self.rf / SAMPLE_RATE
        i0, i1 = max(0, int(start / step)), min(len(self.fl), int(end / step) + 1)
        inside = owned[(owned >= i0) & (owned < i1)]
        if len(inside):
            return int(np.bincount(self.fl[inside]).argmax())
        pos = int(np.searchsorted(owned, i0))
        cands = [int(owned[p]) for p in (pos - 1, pos) if 0 <= p < len(owned)]
        if not cands:
            return None
        nearest = min(cands, key=lambda j: min(abs(j - i0), abs(j - (i1 - 1))))
        return int(self.fl[nearest])

    def _label_stripe(self, seg, embedder, k, w0, labels, probs, x, replace=False):
        """One window: embed single-speaker runs of stripe k, assign them to
        speakers online, then label the stripe's frames by local-speaker votes.
        With `replace`, the stripe's previous embeddings and frame labels are
        dropped first (the centred pass over the edge pass)."""
        from scipy.optimize import linear_sum_assignment
        rf, hop = self.rf, self.hop
        a, b = k * hop, (k + 1) * hop
        frames, k_local = labels.shape
        win, min_run = int(WIN * SAMPLE_RATE), int(MIN_RUN * SAMPLE_RATE)
        if replace:
            with self.lock:
                self._drop_stripe_embeddings(k)
                i0, i1 = (int(np.ceil((t - rf / 2) / rf)) for t in (a, b))
                self._ensure_frames(i1)
                self.speech[i0:i1] = False
                self.fl[i0:i1] = -1
                self.fl_owner[i0:i1] = -1
        owners = []                        # (local speaker, embedding index)
        for j in range(k_local):
            for f0, f1 in runs_of(labels[:, j]):
                s0, s1 = w0 + f0 * rf, w0 + f1 * rf + rf
                lo, hi = max(s0, a), min(s1, b)
                if hi - lo < min_run:
                    continue
                ws = max(lo - win // 2, s0)
                we = min(ws + win, s1)
                e = embedder(x[ws - w0:we - w0])
                with self.lock:
                    self.embs.append(e)
                    self.emb_stripe.append(k)
                    self.emb_label = np.append(self.emb_label, self.online.assign(e))
                    owners.append((j, len(self.embs) - 1))
        centers = w0 + np.arange(frames) * rf + rf / 2
        idx = np.floor(centers / rf).astype(np.int64)
        sel = (centers >= a) & (centers < b) & labels.any(-1) & (idx >= 0)
        js = probs.argmax(-1)
        with self.lock:
            # local speaker -> speaker index by embedding votes; the first
            # owner embedding of the winning speaker labels the frames, so a
            # later re-clustering can relabel them through the embedding
            labs = sorted({int(self.emb_label[i]) for _, i in owners})
            pos = {lab: p for p, lab in enumerate(labs)}
            votes = np.zeros((k_local, max(len(labs), 1)))
            for j, i in owners:
                votes[j, pos[int(self.emb_label[i])]] += 1
            mapping = np.full(k_local, -1, np.int64)
            owner = np.full(k_local, -1, np.int64)
            if labs:
                r, c = linear_sum_assignment(-votes[:, :len(labs)])
                for i, cj in zip(r, c):
                    if votes[i, cj] > 0:
                        mapping[i] = labs[cj]
                        owner[i] = next(ei for j, ei in owners
                                        if j == i and int(self.emb_label[ei]) == labs[cj])
            if sel.any():
                self._ensure_frames(int(idx[sel].max()) + 1)
                self.speech[idx[sel]] = True
                self.fl[idx[sel]] = mapping[js[sel]]
                self.fl_owner[idx[sel]] = owner[js[sel]]
            for c in mapping[mapping >= 0]:
                self.name_for(c)

    def _recluster(self, force=False):
        """Re-cluster every embedding with the batch AHC and relabel frames,
        turns and emitted segments: the online assignment buys immediacy,
        this converges the live labels to what the batch job would decide."""
        from scipy.optimize import linear_sum_assignment
        with self.lock:
            n = len(self.embs)
            if n < 3 or (not force and n < self.reclustered_at + RECLUSTER_EVERY):
                return
            x = np.stack(self.embs)
        if len(x) > RECLUSTER_MAX:
            sample = np.sort(np.random.default_rng(0).choice(len(x), RECLUSTER_MAX, replace=False))
            lab = np.full(len(x), -1, np.int64)
            lab[sample] = ahc_labels(x[sample], self.num_speakers)
            cents = np.stack([x[sample][lab[sample] == c].mean(0)
                              for c in range(int(lab.max()) + 1)])
            cents /= np.linalg.norm(cents, axis=1, keepdims=True) + 1e-9
            rest = np.flatnonzero(lab < 0)
            if len(rest):
                lab[rest] = (x[rest] @ cents.T).argmax(1)
        else:
            lab = ahc_labels(x, self.num_speakers)
        _, lab = np.unique(lab, return_inverse=True)
        with self.lock:
            old = self.emb_label
            k_old, k_new = int(old.max()) + 1, int(lab.max()) + 1
            overlap = np.zeros((k_old, k_new), np.int64)
            np.add.at(overlap, (old, lab), 1)
            r, c = linear_sum_assignment(-overlap)
            remap, nxt = {}, k_old       # keep indices where the overlap allows
            for cj in range(k_new):
                hits = [ri for ri, c2 in zip(r, c) if c2 == cj and overlap[ri, cj] > 0]
                if hits:
                    remap[cj] = hits[0]
                else:
                    remap[cj] = nxt
                    nxt += 1
            self.emb_label = np.array([remap[int(l)] for l in lab], np.int64)
            self._rebuild_online()
            has = self.fl_owner >= 0
            self.fl[has] = self.emb_label[self.fl_owner[has]]
            self._relabel_items()
            for lab_i in self.emb_label:
                self.name_for(int(lab_i))
            self.rev += 1
            self.reclustered_at = n
            log.info("stream %s: %d embeddings -> %d speakers", self.id, n, k_new)

    def _update_turns(self, frontier, final=False):
        """Recompute turns over the last STREAM_TURN_WINDOW of labelled frames
        (earlier ones stay committed) and hand every closed piece of speech
        beyond the ASR cursor to the transcription thread. The cursor is a
        time, not a turn identity: turns near the frontier reshape as labels
        settle, but no audio is ever transcribed twice."""
        rf, step = self.rf, self.rf / SAMPLE_RATE
        with self.lock:
            n = max(0, int(np.ceil((frontier - rf / 2) / rf)))
            if n <= 0:
                return
            w0 = max(0, n - int(STREAM_TURN_WINDOW * SAMPLE_RATE / rf))
            turns = turns_from_frames(self.speech[w0:n], self.fl[w0:n], step,
                                      name_for=self.name_for)
            off = w0 * step
            for t in turns:
                t["start"] += off
                t["end"] += off
            committed = [t for t in self.turns if t["end"] <= off + 1e-6]
            if (turns and committed
                    and turns[0]["speaker"] == committed[-1]["speaker"]
                    and turns[0]["start"] - committed[-1]["end"] < 0.3):
                committed[-1]["end"] = turns[0]["end"]
                turns = turns[1:]
            self.turns = committed + turns

            frontier_secs = frontier / SAMPLE_RATE
            cursor, pieces, turn_only = self.asr_upto, [], []
            for t in self.turns:
                cursor = max(cursor, t["start"])
                closed = final or frontier_secs - t["end"] >= STREAM_SILENCE_SECS
                while t["end"] - cursor > 0.05 and (
                        closed or t["end"] - cursor >= STREAM_MAX_UTTERANCE):
                    end = t["end"] if closed else cursor + STREAM_MAX_UTTERANCE
                    pieces.append((cursor, end, t["speaker"]))
                    cursor = end
            self.asr_upto = cursor
            items = []
            for s_, e_, spk in pieces:
                if ARGS.asr_model or ARGS.stream_asr_model:
                    s0 = max(int((s_ - STREAM_PAD_SECS) * SAMPLE_RATE), 0)
                    e0 = int((e_ + STREAM_PAD_SECS) * SAMPLE_RATE)
                    items.append((s_, e_, spk, s0 / SAMPLE_RATE, self.samples(s0, e0)))
                else:
                    turn_only.append({"seq": self.next_seq, "start": round(s_, 3),
                                      "end": round(e_, 3), "speaker": spk, "text": ""})
                    self.next_seq += 1
            if turn_only:
                self.segments.extend(turn_only)
        for item in items:
            self.asr_q.put(item)

    def _asr_loop(self):
        while True:
            item = self.asr_q.get()
            if item is None:
                return
            try:
                self._transcribe(*item)
            except Exception:  # noqa: BLE001 - keep the session alive
                log.exception("stream %s: transcribing a turn failed", self.id)

    def _transcribe(self, start, end, speaker, slice_start, pcm):
        load_models(with_asr=False)
        path = self.dir / f"span-{uuid.uuid4().hex[:8]}.wav"
        with wave.open(str(path), "wb") as w:
            w.setnchannels(1)
            w.setsampwidth(2)
            w.setframerate(SAMPLE_RATE)
            w.writeframes(pcm.tobytes())
        try:
            segments, info = stream_asr().transcribe(
                str(path), language=self.language, word_timestamps=True, vad_filter=False,
                beam_size=5, condition_on_previous_text=False)
            words = []
            for s in segments:
                for w in (s.words or []):
                    ws, we = slice_start + float(w.start), slice_start + float(w.end)
                    if start <= (ws + we) / 2 <= end:
                        words.append({"word": w.word, "start": ws, "end": we,
                                      "speaker": speaker})
            out = group_segments(words)
        finally:
            path.unlink(missing_ok=True)
        with self.lock:
            if self.language is None:
                self.language = getattr(info, "language", None)
            for s in out:
                del s["id"]
                s["seq"] = self.next_seq
                self.next_seq += 1
            self.segments.extend(out)

    def _finalize(self):
        seg, embedder = load_models(with_asr=False)
        for m in range(self.k_centred, self.k):
            self._centre_pass(seg, embedder, m)
        self._recluster(force=True)
        self._update_turns(self.total, final=True)
        if self.asr_thread is not None:
            self.asr_q.put(None)
            self.asr_thread.join()
        with self.lock:
            self._relabel_items()
            order = list(dict.fromkeys(int(l) for l in self.fl[self.fl_owner >= 0]))
            final_name = {lab: f"S{i + 1:02d}" for i, lab in enumerate(order)}
            owned = np.flatnonzero((self.fl_owner >= 0) & (self.fl >= 0))
            for s in self.segments:
                lab = self._cluster_between(s["start"], s["end"], owned)
                if lab in final_name:
                    s["speaker"] = final_name[lab]
            self.names = final_name or self.names
            self.rev += 1
            self.segments = self._merge_adjacent(self.segments)
            self.next_seq = len(self.segments) + 1
            self.segments.sort(key=lambda s: (s["start"], s["seq"]))
            (self.dir / "segments.json").write_text(
                json.dumps({"segments": self.segments}, indent=2))
            self.wav.close()
            self.done = True
            self.lock.notify_all()


def get_stream(sid):
    with STREAMS_LOCK:
        s = STREAMS.get(sid)
    if not s:
        raise err("stream_not_found", 404, f"no stream {sid}")
    return s


# --- API ----------------------------------------------------------------------

app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)


class SegmentsBody(BaseModel):
    segments: list[dict]


@app.get("/api/runtime")
def runtime():
    return {
        "service": "speaker-diarize",
        "backend": "onnx",
        "model": str(resolve(ARGS.segmentation_model)),
        "model_name": Path(ARGS.segmentation_model).parent.name,
        "embedding_model": Path(ARGS.embedding_model).stem,
        "asr_model": ARGS.asr_model,
        "asr_model_name": ARGS.asr_model,
        "stream_asr_model_name": ARGS.stream_asr_model or ARGS.asr_model,
        "transcription": bool(ARGS.asr_model),
        "asr_device": "cpu",
        "device": "cpu",
        "threshold": ARGS.threshold,
        "max_speakers": MAX_SPEAKERS,
        "sample_rate": SAMPLE_RATE,
        "model_loaded": _seg is not None,
        "asr_loaded": _asr_model is not None,
        "idle_unload_minutes": ARGS.idle_unload_minutes,
        "stream_lookahead_secs": STREAM_LOOKAHEAD,
        "active_streams": sum(not s.finished for s in STREAMS.values()),
    }


@app.get("/api/jobs")
def list_jobs():
    with JOBS_LOCK:
        jobs = sorted(JOBS.values(), key=lambda j: j["created_at"], reverse=True)
    return {"jobs": [public(j) for j in jobs]}


def parse_int(value, name):
    if value in (None, ""):
        return None
    try:
        n = int(value)
    except (TypeError, ValueError):
        raise err("invalid_speakers", 400, f"{name} must be an integer")
    if not 1 <= n <= MAX_SPEAKERS:
        raise err("invalid_speakers", 400, f"{name} must be 1..{MAX_SPEAKERS}")
    return n


@app.post("/api/jobs")
def create_job(file: UploadFile = File(...),
               transcribe: Optional[bool] = Form(None),
               num_speakers: Optional[str] = Form(None),
               min_speakers: Optional[str] = Form(None),
               max_speakers: Optional[str] = Form(None),
               language: Optional[str] = Form(None)):
    num = parse_int(num_speakers, "num_speakers")
    lo = parse_int(min_speakers, "min_speakers")
    hi = parse_int(max_speakers, "max_speakers")
    if lo is not None and hi is not None and lo > hi:
        raise err("invalid_speakers", 400, "min_speakers must be <= max_speakers")
    if num is not None and ((lo is not None and num < lo) or (hi is not None and num > hi)):
        raise err("invalid_speakers", 400, "num_speakers must be within [min_speakers, max_speakers]")
    job_id = uuid.uuid4().hex[:12]
    d = job_dir(job_id)
    d.mkdir(parents=True, exist_ok=True)
    safe = Path(file.filename or "input").name
    dest = d / safe
    with dest.open("wb") as f:
        shutil.copyfileobj(file.file, f)
    job = {"id": job_id, "status": "queued", "stage": "queued", "media_name": safe,
           "progress": 0.0, "created_at": now(), "updated_at": now(),
           "num_segments": 0, "speakers": 0,
           "transcribe": bool(ARGS.asr_model) if transcribe is None else transcribe,
           "language": language or "auto",
           "num_speakers": num, "min_speakers": lo, "max_speakers": hi}
    with JOBS_LOCK:
        JOBS[job_id] = job
    persist(job)
    QUEUE.put(job_id)
    log.info("job %s queued (%s, %d bytes, transcribe=%s, speakers=%s/%s/%s)",
             job_id, safe, dest.stat().st_size, job["transcribe"], num, lo, hi)
    return public(job)


@app.get("/api/jobs/{job_id}")
def job_status(job_id: str):
    return public(get_job(job_id))


@app.delete("/api/jobs/{job_id}")
def delete_job(job_id: str):
    job = get_job(job_id)
    if job["status"] in ACTIVE:
        raise err("job_running", 409, "cannot delete a running job")
    with JOBS_LOCK:
        JOBS.pop(job_id, None)
    shutil.rmtree(job_dir(job_id), ignore_errors=True)
    return {"deleted": job_id}


@app.post("/api/jobs/{job_id}/rerun")
def rerun_job(job_id: str):
    """New job from the same input, MOSS rerun semantics (original untouched)."""
    job = get_job(job_id)
    src = job_dir(job_id) / job["media_name"]
    if not src.exists():
        raise err("media_missing", 404, "input file vanished from the runs dir")
    new_id = uuid.uuid4().hex[:12]
    d = job_dir(new_id)
    d.mkdir(parents=True, exist_ok=True)
    shutil.copy2(src, d / job["media_name"])
    new = {"id": new_id, "status": "queued", "stage": "queued",
           "media_name": job["media_name"],
           "progress": 0.0, "created_at": now(), "updated_at": now(),
           "num_segments": 0, "speakers": 0,
           "transcribe": job.get("transcribe", bool(ARGS.asr_model)),
           "language": job.get("language", "auto"),
           "num_speakers": job.get("num_speakers"),
           "min_speakers": job.get("min_speakers"),
           "max_speakers": job.get("max_speakers")}
    with JOBS_LOCK:
        JOBS[new_id] = new
    persist(new)
    QUEUE.put(new_id)
    return public(new)


@app.get("/api/jobs/{job_id}/media")
def job_media(job_id: str):
    job = get_job(job_id)
    media = job_dir(job_id) / job["media_name"]
    if not media.exists():
        raise err("media_missing", 404, "input file vanished from the runs dir")
    return FileResponse(media, filename=job["media_name"])


@app.get("/api/jobs/{job_id}/segments")
def job_segments(job_id: str):
    job = get_job(job_id)
    seg = job_dir(job_id) / "segments.json"
    if not seg.exists():
        raise err("subtitles_unavailable", 503, "no segments yet")
    return json.loads(seg.read_text())


@app.put("/api/jobs/{job_id}/segments")
def put_segments(job_id: str, body: SegmentsBody):
    job = get_job(job_id)
    segs = []
    for s in body.segments:
        try:
            segs.append({"id": str(s.get("id", f"seg_{len(segs)+1:04d}")),
                         "start": round(float(s["start"]), 3),
                         "end": round(float(s["end"]), 3),
                         "speaker": str(s["speaker"]),
                         "text": str(s.get("text", "")).strip()})
        except (KeyError, TypeError, ValueError):
            raise err("invalid_segments", 400, "segments need start/end/speaker")
    segs.sort(key=lambda x: x["start"])
    with JOBS_LOCK:
        write_segments(job, segs)
        set_status(job, job["status"], job["progress"])
    return {"segments": len(segs)}


@app.get("/api/jobs/{job_id}/download")
def download(job_id: str, kind: str = "json"):
    job = get_job(job_id)
    d = job_dir(job_id)
    files = {"json": "segments.json", "segments": "segments.json",
             "rttm": "diarization.rttm", "srt": "transcript.srt"}
    name = files.get(kind)
    if not name:
        raise err("invalid_kind", 400, f"kind must be one of {sorted(files)}")
    f = d / name
    if not f.exists():
        raise err("file_not_ready", 404, f"{kind} not generated yet")
    return FileResponse(f, filename=f"{job['media_name'].rsplit('.', 1)[0]}.{kind}")


@app.post("/api/stream")
def open_stream(language: Optional[str] = None, num_speakers: Optional[int] = None):
    """Open a live session: push 16 kHz mono s16le PCM to /audio in ~1 s
    chunks, pull speaker-attributed segments as they are committed, finish
    to flush."""
    with STREAMS_LOCK:
        for old_id, old in list(STREAMS.items()):
            if old.done and time.time() - old.last_audio > STREAM_RETAIN_SECS:
                shutil.rmtree(old.dir, ignore_errors=True)
                del STREAMS[old_id]
        if sum(not s.finished for s in STREAMS.values()) >= MAX_STREAMS:
            raise err("too_many_streams", 503, f"{MAX_STREAMS} streams are already active")
        if num_speakers is not None and not 1 <= num_speakers <= MAX_SPEAKERS:
            raise err("invalid_speakers", 400, f"num_speakers must be 1..{MAX_SPEAKERS}")
        sid = uuid.uuid4().hex[:12]
        STREAMS[sid] = StreamSession(sid, language, num_speakers)
    log.info("stream %s opened (language=%s, num_speakers=%s)", sid, language, num_speakers)
    return {"id": sid, "sample_rate": SAMPLE_RATE, "channels": 1, "format": "pcm_s16le",
            "chunk_secs": 1.0, "lookahead_secs": STREAM_LOOKAHEAD}


@app.post("/api/stream/{sid}/audio")
async def stream_audio(sid: str, request: Request, since_seq: int = 0):
    """Append raw s16le PCM (any even number of bytes); returns the segments
    committed since `since_seq`."""
    s = get_stream(sid)
    body = await request.body()
    if len(body) % 2:
        raise err("bad_audio", 400, "PCM body must be a whole number of int16 samples")
    if len(body) > STREAM_MAX_BODY:
        raise err("too_large", 413, "audio chunk over 32 MB")
    if s.error:
        raise err("stream_failed", 500, s.error)
    if s.finished:
        raise err("stream_finished", 409, "stream is finished")
    s.append(body)
    return s.snapshot(since_seq)


@app.get("/api/stream/{sid}/segments")
def stream_segments(sid: str, since_seq: int = 0):
    return get_stream(sid).snapshot(since_seq)


@app.post("/api/stream/{sid}/finish")
def stream_finish(sid: str):
    """End the audio: labels the tail, transcribes the open turns and
    returns every segment."""
    return get_stream(sid).finish()


@app.delete("/api/stream/{sid}")
def stream_delete(sid: str):
    with STREAMS_LOCK:
        s = STREAMS.pop(sid, None)
    if not s:
        raise err("stream_not_found", 404, f"no stream {sid}")
    s.finish()
    shutil.rmtree(s.dir, ignore_errors=True)
    return {"deleted": sid}


@app.get("/", response_class=HTMLResponse)
def index():
    return UI_HTML


UI_HTML = """<!doctype html>
<html lang="en"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Speaker Diarization</title>
<style>
  :root { color-scheme: dark; }
  body { margin:0; padding:24px; font:14px/1.5 ui-monospace,Menlo,monospace;
         background:#0e1116; color:#c9d1d9; }
  .wrap { max-width:880px; margin:0 auto; }
  h1 { font-size:16px; color:#e6edf3; margin:0 0 2px; }
  .sub { color:#768390; font-size:12px; margin-bottom:18px; }
  .up { display:flex; gap:8px; margin-bottom:8px; }
  input[type=file] { flex:1; background:#161b22; border:1px solid #21262d;
                     border-radius:6px; color:#c9d1d9; padding:8px; }
  button { background:#1f6f3f; color:#d8ffe3; border:0; border-radius:6px;
           padding:8px 18px; font-weight:600; cursor:pointer; }
  button:disabled { opacity:.5; cursor:default; }
  .opts { color:#768390; font-size:12px; margin-bottom:18px; display:flex; gap:16px; align-items:center; flex-wrap:wrap; }
  .opts input[type=number] { width:70px; background:#161b22; border:1px solid #21262d; border-radius:6px; color:#c9d1d9; padding:4px 6px; }
  .opts input[type=text] { width:70px; background:#161b22; border:1px solid #21262d; border-radius:6px; color:#c9d1d9; padding:4px 6px; }
  .job { background:#161b22; border:1px solid #21262d; border-radius:8px;
         padding:12px 14px; margin-bottom:10px; }
  .job h3 { margin:0 0 6px; font-size:13px; color:#e6edf3; display:flex;
            justify-content:space-between; gap:8px; }
  .chip { font-size:11px; padding:2px 8px; border-radius:10px; font-weight:600; }
  .chip.done { background:#1f6f3f; color:#d8ffe3; }
  .chip.failed { background:#7a1f1f; color:#ffd6d6; }
  .chip.run { background:#5a3a00; color:#ffe0a3; }
  .meta { color:#768390; font-size:12px; margin-bottom:6px; }
  .turns { margin:4px 0 6px; max-height:420px; overflow:auto; }
  .turns div { padding:2px 0 2px 10px; border-left:2px solid #30363d;
              font-size:12px; }
  .links a { color:#58a6ff; text-decoration:none; margin-right:12px; font-size:12px; }
  .err { color:#ff7b72; font-size:12px; }
</style></head><body><div class="wrap">
<h1>Speaker Diarization</h1>
<div class="sub" id="sub">who spoke when — segmentation · embeddings · clustering — jobs API at /api/jobs</div>
<div class="up">
  <input type="file" id="f">
  <button id="go" onclick="up()">Run</button>
</div>
<div class="opts">
  <label><input type="checkbox" id="tr" checked> transcribe (speaker-attributed text)</label>
  <label>speakers <input type="number" id="ns" min="1" max="32" placeholder="auto" title="exact number of speakers (optional)"></label>
  <label>language <input type="text" id="lg" placeholder="auto" title="ASR language code, e.g. en (optional)"></label>
</div>
<div id="jobs"></div>
</div>
<script>
const S = {queued:"run", decoding:"run", loading_model:"run", diarizing:"run",
           transcribing:"run", postprocessing:"run", done:"done", failed:"failed"};
const C = ["#58a6ff","#3fb950","#d29922","#bc8cff","#ff7b72","#39c5cf","#e3b341","#f778ba"];
async function up() {
  const f = document.getElementById("f").files[0];
  if (!f) return;
  document.getElementById("go").disabled = true;
  try {
    const fd = new FormData();
    fd.append("file", f);
    fd.append("transcribe", document.getElementById("tr").checked);
    const ns = document.getElementById("ns").value;
    const lg = document.getElementById("lg").value.trim();
    if (ns) fd.append("num_speakers", ns);
    if (lg) fd.append("language", lg);
    const r = await fetch("/api/jobs", {method:"POST", body: fd});
    await r.json(); document.getElementById("f").value = "";
  } finally { document.getElementById("go").disabled = false; refresh(); }
}
async function refresh() {
  let jobs, rt;
  try {
    jobs = (await (await fetch("/api/jobs")).json()).jobs;
    rt = await (await fetch("/api/runtime")).json();
  } catch (e) { return; }
  document.getElementById("sub").textContent =
    (rt.transcription ? "speaker-attributed transcription" : "who spoke when") +
    " — " + rt.model_name + " + " + rt.embedding_model + " on " + rt.device +
    " — jobs API at /api/jobs";
  document.getElementById("tr").disabled = !rt.transcription;
  document.getElementById("jobs").innerHTML = jobs.slice(0, 12).map(j => {
    let body = "";
    if (j.status === "done") {
      body = '<div class="links"><a href="/api/jobs/' + j.id + '/segments">segments JSON</a>' +
        '<a href="/api/jobs/' + j.id + '/download?kind=rttm">RTTM</a>' +
        (j.transcribe && rt.transcription ?
          '<a href="/api/jobs/' + j.id + '/download?kind=srt">SRT</a>' : "") +
        '<a href="/api/jobs/' + j.id + '/media">source</a></div>' +
        '<div class="turns" id="t-' + j.id + '"></div>';
    }
    if (j.status === "failed") body = '<div class="err">' + (j.error || "") + "</div>";
    return '<div class="job"><h3><span>' + j.media_name + "</span>" +
      '<span class="chip ' + S[j.status] + '">' + j.status +
      (j.status === "failed" ? "" : " " + Math.round(100 * (j.progress || 0)) + "%") +
      "</span></h3>" +
      '<div class="meta">' + (j.audio_sec ? j.audio_sec.toFixed(1) + "s audio · " : "") +
      (j.speakers ? j.speakers + " speakers · " + j.num_segments + " segments" : "") +
      (j.elapsed_sec ? " · " + j.elapsed_sec + "s" : "") +
      (j.stage && S[j.status] === "run" ? " · " + j.stage : "") + "</div>" + body + "</div>";
  }).join("");
  for (const j of jobs.slice(0, 12)) {
    if (j.status !== "done") continue;
    fetch("/api/jobs/" + j.id + "/segments").then(r => r.json()).then(d => {
      const el = document.getElementById("t-" + j.id);
      if (!el) return;
      el.innerHTML = d.segments.slice(0, 60).map(s => {
        const n = (parseInt(s.speaker.slice(1)) || 1) - 1;
        return '<div style="border-color:' + C[n % 8] + '"><b style="color:' +
          C[n % 8] + '">' + s.speaker + "</b> " + s.start.toFixed(1) + "s " +
          (s.text || "") + "</div>";
      }).join("");
    }).catch(() => {});
  }
}
refresh(); setInterval(refresh, 3000);
</script></body></html>
"""


def load_persisted_jobs():
    """Readopt run dirs; anything that was mid-flight when the service died is
    marked failed so polls don't hang."""
    runs = Path(ARGS.runs_dir)
    runs.mkdir(parents=True, exist_ok=True)
    with JOBS_LOCK:
        for d in runs.iterdir():
            f = d / "job.json"
            if not f.is_file():
                continue
            try:
                job = json.loads(f.read_text())
            except ValueError:
                continue
            if job.get("status") in ACTIVE:
                job["status"] = "failed"
                job["error"] = "service restarted during job"
                job["updated_at"] = now()
                f.write_text(json.dumps(job, indent=2))
            JOBS[job["id"]] = job


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--model-dir", required=True,
                   help="directory holding the ONNX segmentation and embedding models")
    p.add_argument("--segmentation-model", default="sherpa-onnx-pyannote-segmentation-3-0/model.onnx",
                   help="segmentation model, relative to --model-dir or absolute")
    p.add_argument("--embedding-model", default="nemo_en_titanet_small.onnx",
                   help="speaker embedding model, relative to --model-dir or absolute")
    p.add_argument("--threshold", type=float, default=0.6,
                   help="cosine distance threshold for merging embeddings into speakers")
    p.add_argument("--min-cluster-size", type=int, default=6,
                   help="clusters with fewer embeddings join their nearest neighbour")
    p.add_argument("--asr-model", default=None,
                   help="optional faster-whisper model (e.g. large-v3); enables "
                        "speaker-attributed transcription (text on segments)")
    p.add_argument("--asr-compute-type", default="int8")
    p.add_argument("--asr-threads", type=int, default=16)
    p.add_argument("--asr-batch-size", type=int, default=8)
    p.add_argument("--stream-asr-model", default=None,
                   help="optional smaller faster-whisper model for live sessions (e.g. base); "
                        "default: the batch --asr-model")
    p.add_argument("--threads", type=int, default=16,
                   help="CPU threads for the diarization models")
    p.add_argument("--runs-dir", required=True)
    p.add_argument("--host", default="127.0.0.1")
    p.add_argument("--port", type=int, default=7862)
    p.add_argument("--idle-unload-minutes", type=int, default=30,
                   help="unload resident models after this many idle minutes "
                        "(0 disables)")
    p.parse_args(namespace=ARGS)
    ARGS.runs_dir = str(Path(ARGS.runs_dir).resolve())
    for what, path in (("segmentation model", resolve(ARGS.segmentation_model)),
                       ("embedding model", resolve(ARGS.embedding_model))):
        if not Path(path).is_file():
            log.error("%s not found at %s", what, path)
            raise SystemExit(1)

    load_persisted_jobs()
    threading.Thread(target=worker, daemon=True, name="worker").start()
    threading.Thread(target=idle_watchdog, daemon=True, name="idle-unload").start()

    import uvicorn
    uvicorn.run(app, host=ARGS.host, port=ARGS.port, log_level="info",
                access_log=False)


if __name__ == "__main__":
    main()
