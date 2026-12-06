# speaker-diarize: who-spoke-when jobs API (classic pipeline: pyannote
# segmentation-3.0 ONNX -> NeMo TitaNet-small speaker embeddings -> cosine
# agglomerative clustering) with the same surface as the nemotron-diarize and
# MOSS-Transcribe-Diarize jobs APIs, plus optional speaker-attributed
# transcription (faster-whisper word timestamps assigned to diarization turns
# by overlap): POST /api/jobs upload -> poll -> GET segments (speaker turns,
# with text + SRT when transcription is on, RTTM always).
# Same port as nemotron-diarize (7862), so clients only swap the hostname.
# Also serves live sessions (POST /api/stream: push PCM, pull segments) for
# realtime captions; streamAsrModel picks a smaller whisper for them.
# Runs entirely on CPU with ungated ONNX models: the GPU stays with Ollama
# and MOSS. Models lazy-load on the first job and unload when idle.
{ config, pkgs, lib, ... }:

with lib;

let
  cfg = config.speaker-diarize;

  # rocm-dev.nix sets config.rocmSupport globally, which also flips
  # onnxruntime and ctranslate2 (pulled in by sherpa-onnx / faster-whisper)
  # into ROCm variants Hydra never builds. Pin all three to the CPU builds
  # so the whole environment substitutes from cache.nixos.org.
  cpuOnnxruntime = pkgs.onnxruntime.override { rocmSupport = false; cudaSupport = false; };
  cpuCtranslate2 = pkgs.ctranslate2.override { rocmSupport = false; withCUDA = false; };
  python = pkgs.python3.override {
    packageOverrides = pyFinal: pyPrev: {
      onnxruntime = pyPrev.onnxruntime.override { onnxruntime = cpuOnnxruntime; };
      sherpa-onnx = pyPrev.sherpa-onnx.override {
        sherpa-onnx = pkgs.sherpa-onnx.override { onnxruntime = cpuOnnxruntime; };
      };
      ctranslate2 = (pyPrev.ctranslate2.override {
        ctranslate2-cpp = cpuCtranslate2;
        # The wrapper's derivation hash includes its test inputs (torch,
        # transformers), which are ROCm variants here; skip the test run.
      }).overridePythonAttrs (_old: { doCheck = false; });
    };
  };

  servicePython = python.withPackages (ps: with ps; [
    sherpa-onnx
    scikit-learn
    fastapi
    uvicorn
    python-multipart
  ] ++ optionals cfg.enableTranscription [ faster-whisper ]);

  # When serve is enabled, bind loopback only so tailscaled owns the tailnet
  # IP:port and terminates TLS; a 0.0.0.0 bind would shadow the serve proxy.
  bindHost = if cfg.serve then "127.0.0.1" else cfg.host;
in
{
  options.speaker-diarize = {
    enable = mkEnableOption "speaker diarization jobs API (who spoke when)";

    autoStart = mkOption {
      type = types.bool;
      default = true;
      description = "Start the service automatically at boot (cheap idle process; the models lazy-load on the first job).";
    };

    port = mkOption {
      type = types.port;
      default = 7862;
      description = "Public port for the jobs API and web UI (7862 on every host, matching nemotron-diarize).";
    };

    host = mkOption {
      type = types.str;
      default = "0.0.0.0";
      description = ''
        Address to bind. When serve is enabled the service always binds
        loopback so Tailscale Serve owns the public listener.
      '';
    };

    modelDir = mkOption {
      type = types.path;
      default = "/home/jay/models/sherpa-diarization";
      description = ''
        Directory holding the ONNX models (fetched once from the
        k2-fsa/sherpa-onnx GitHub releases; see speaker-diarize-api.md).
      '';
    };

    segmentationModel = mkOption {
      type = types.str;
      default = "sherpa-onnx-pyannote-segmentation-3-0/model.onnx";
      description = "Speaker activity/segmentation model, relative to modelDir or absolute (pyannote/segmentation-3.0 ONNX export).";
    };

    embeddingModel = mkOption {
      type = types.str;
      default = "nemo_en_titanet_small.onnx";
      description = "Speaker embedding extractor model, relative to modelDir or absolute.";
    };

    threshold = mkOption {
      type = types.float;
      default = 0.6;
      description = ''
        Cosine distance threshold for the agglomerative clustering
        (0.5-0.7 is a plateau on real meetings; lower finds more speakers).
        Ignored when a job passes num_speakers.
      '';
    };

    minClusterSize = mkOption {
      type = types.ints.positive;
      default = 6;
      description = "Clusters with fewer embeddings (about 1 per second of speech) are merged into their nearest neighbour.";
    };

    threads = mkOption {
      type = types.ints.positive;
      default = 16;
      description = "CPU threads for the diarization models; leave half the cores to the desktop and Ollama.";
    };

    hfHome = mkOption {
      type = types.path;
      default = "/home/jay/.cache/huggingface";
      description = "HF_HOME holding the offline Systran/faster-whisper-* snapshots (only read when transcription is enabled).";
    };

    enableTranscription = mkOption {
      type = types.bool;
      default = false;
      description = ''
        Speaker-attributed transcription with faster-whisper (CPU): segments
        carry text, SRT export is available, jobs accept transcribe=0 for a
        diarize-only pass. Pulls the asrModel snapshot from hfHome.
      '';
    };

    asrModel = mkOption {
      type = types.str;
      default = "large-v3";
      description = "faster-whisper model name (Systran/faster-whisper-<name> snapshot in hfHome) or a local CTranslate2 model directory.";
    };

    asrComputeType = mkOption {
      type = types.enum [ "int8" "int8_float32" "int16" "float16" "bfloat16" "float32" ];
      default = "int8";
      description = "CTranslate2 compute type for ASR (int8 is the CPU default).";
    };

    asrThreads = mkOption {
      type = types.ints.positive;
      default = 16;
      description = "Worker threads for CPU ASR.";
    };

    asrBatchSize = mkOption {
      type = types.ints.positive;
      default = 8;
      description = "Batch size of faster-whisper's batched (VAD-merged) pipeline.";
    };

    streamAsrModel = mkOption {
      type = types.str;
      default = "";
      description = ''
        Smaller faster-whisper model for live sessions (POST /api/stream),
        traded for latency: ~0.6 s per utterance with base vs ~2 s with
        small on a laptop CPU. The batch job keeps asrModel and stays the
        authoritative transcript. Empty uses asrModel.
      '';
    };

    idleUnloadMinutes = mkOption {
      type = types.ints.unsigned;
      default = 30;
      description = "Unload the resident models after this many idle minutes to free RAM (0 disables).";
    };

    openFirewall = mkOption {
      type = types.bool;
      default = false;
      description = "Whether to open the firewall port.";
    };

    serve = mkOption {
      type = types.bool;
      default = false;
      description = "Expose over HTTPS via Tailscale Serve (https://<host>.tail69fe1.ts.net:<port>).";
    };
  };

  config = mkIf cfg.enable {
    systemd.services.speaker-diarize = {
      description = "Speaker diarization jobs API";
      after = [ "network.target" ];
      wantedBy = optionals cfg.autoStart [ "multi-user.target" ];

      environment = {
        HF_HUB_OFFLINE = "1";
        HF_HOME = cfg.hfHome;
        TOKENIZERS_PARALLELISM = "false";
        OMP_NUM_THREADS = toString cfg.threads;
      };

      serviceConfig = {
        StateDirectory = "speaker-diarize";
        WorkingDirectory = "/var/lib/speaker-diarize";
        ExecStart = concatStringsSep " " ([
          "${servicePython}/bin/python" "${./speaker-diarize-web.py}"
          "--model-dir ${cfg.modelDir}"
          "--segmentation-model ${cfg.segmentationModel}"
          "--embedding-model ${cfg.embeddingModel}"
          "--threshold ${toString cfg.threshold}"
          "--min-cluster-size ${toString cfg.minClusterSize}"
          "--threads ${toString cfg.threads}"
          "--runs-dir /var/lib/speaker-diarize/runs"
          "--host ${bindHost}"
          "--port ${toString cfg.port}"
          "--idle-unload-minutes ${toString cfg.idleUnloadMinutes}"
        ] ++ optionals cfg.enableTranscription [
          "--asr-model ${cfg.asrModel}"
          "--asr-compute-type ${cfg.asrComputeType}"
          "--asr-threads ${toString cfg.asrThreads}"
          "--asr-batch-size ${toString cfg.asrBatchSize}"
        ] ++ optionals (cfg.enableTranscription && cfg.streamAsrModel != "") [
          "--stream-asr-model ${cfg.streamAsrModel}"
        ]);
        Restart = "on-failure";
        RestartSec = 10;
      };

      unitConfig = {
        StartLimitIntervalSec = 600;
        StartLimitBurst = 5;
      };

      path = [ pkgs.ffmpeg ];
    };

    networking.firewall.allowedTCPPorts = mkIf cfg.openFirewall [ cfg.port ];

    systemd.services.tailscale-serve-speaker-diarize = mkIf cfg.serve {
      description = "Tailscale Serve for speaker diarization";
      after = [ "tailscaled.service" "speaker-diarize.service" ];
      wants = [ "tailscaled.service" "speaker-diarize.service" ];
      wantedBy = optionals cfg.autoStart [ "multi-user.target" ];
      path = [ pkgs.tailscale ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStartPre = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 30); do tailscale status >/dev/null 2>&1 && exit 0; sleep 1; done; exit 1'";
        # Retry: concurrent serve units racing one config write get an etag
        # mismatch ("Another client is changing the serve config").
        ExecStart = "${pkgs.bash}/bin/bash -c 'for i in $(seq 1 5); do ${pkgs.tailscale}/bin/tailscale serve --bg --https=${toString cfg.port} http://127.0.0.1:${toString cfg.port} && exit 0; sleep 2; done; exit 1'";
        ExecStop = "${pkgs.tailscale}/bin/tailscale serve --https=${toString cfg.port} off";
      };
    };
  };
}
