# cohere-transcribe: CrispASR bound to the Cohere Transcribe 2 q8_0 GGUF each
# host keeps under ~/models (fetched once per host with `hf download`, so the
# 2.3 GB file never enters the store). Refuses to start without the file and
# prints the fetch instead, so a fresh host fails loudly rather than
# downloading silently. hyprvoice shares the same GGUF through a hard link.
{
  lib,
  writeShellScriptBin,
  crispasr,
  modelRepo ? "cstr/cohere-transcribe-2.0-GGUF",
  modelFile ? "cohere-transcribe-2-q8_0.gguf",
  modelDir ? "/home/jay/models/cohere-transcribe-2.0-GGUF",
}:

writeShellScriptBin "cohere-transcribe" ''
  model=${modelDir}/${modelFile}
  if [ ! -f "$model" ]; then
    echo "cohere-transcribe: $model missing — fetch it once with:" >&2
    echo "  hf download ${modelRepo} ${modelFile} --local-dir ${modelDir}" >&2
    exit 1
  fi
  exec ${lib.getExe crispasr} -m "$model" "$@"
''
