#!/usr/bin/env bash
set -euo pipefail

SRC=${DROPBOX_DIR:-$HOME/Dropbox}
DEST=/my-files/Dropbox
STATE=${XDG_STATE_HOME:-$HOME/.local/state}/dropbox-to-proton
JOBS=12
UPLOAD_JOBS=1
RETRIES=3
CMD=all
FORCE=0
DRY_RUN=0
THUMBNAILS=1
ONLY=()
SKIP=()
EXCLUDES=(.dropbox .dropbox.cache)
PIDS=()
NAMES=()

usage() {
  cat <<EOF
Usage: $(basename "$0") [check|upload|verify|all] [options]

Migrates the local Dropbox folder into Proton Drive with proton-drive-cli,
one top-level entry at a time, then verifies every file and folder by size.

Commands:
  check   Preflight: tools, Proton login, Dropbox sync state, quota
  upload  Upload every selected top-level entry (resumable via done.txt)
  verify  List Proton Drive and compare it with the local tree
  all     check, upload, verify (default)

Options:
  --src DIR          Local Dropbox folder (default: $SRC)
  --dest PATH        Remote parent folder (default: $DEST)
  --only NAME        Only this top-level entry (repeatable)
  --skip NAME        Skip this top-level entry (repeatable)
  --jobs N           Parallel remote listings during verify (default: $JOBS)
  --upload-jobs N    Entries uploaded concurrently (default: $UPLOAD_JOBS)
  --retries N        Retries per entry on transient errors (default: $RETRIES)
  --skip-thumbnails  Upload without thumbnails from the start (the script already
                     falls back to this for files whose thumbnail cannot be generated)
  --force            Skip the Dropbox "Up to date" and quota gates
  --dry-run          Show what would be uploaded without uploading
  -h, --help         This help

State lives in $STATE: done.txt (finished entries), failed.txt,
logs/<entry>.log (full CLI output), verify/report.txt.
EOF
}

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
die() { log "ERROR: $*"; exit 1; }
human() { numfmt --to=iec-i --suffix=B --format='%.1f' "${1:-0}" 2>/dev/null || printf '%s B' "${1:-0}"; }
in_array() { local v=$1 x; shift; for x in "$@"; do [[ $x == "$v" ]] && return 0; done; return 1; }

while (($#)); do
  case $1 in
    check | upload | verify | all) CMD=$1 ;;
    --src) SRC=$2; shift ;;
    --dest) DEST=${2%/}; shift ;;
    --only) ONLY+=("$2"); shift ;;
    --skip) SKIP+=("$2"); shift ;;
    --jobs) JOBS=$2; shift ;;
    --upload-jobs) UPLOAD_JOBS=$2; shift ;;
    --retries) RETRIES=$2; shift ;;
    --skip-thumbnails) THUMBNAILS=0 ;;
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h | --help) usage; exit 0 ;;
    *) usage >&2; die "unknown argument: $1" ;;
  esac
  shift
done

[[ -d $SRC ]] || die "not a directory: $SRC"
[[ $JOBS =~ ^[0-9]+$ && $JOBS -ge 1 ]] || die "--jobs must be a positive integer"
[[ $UPLOAD_JOBS =~ ^[0-9]+$ && $UPLOAD_JOBS -ge 1 ]] || die "--upload-jobs must be a positive integer"
[[ $RETRIES =~ ^[0-9]+$ ]] || die "--retries must be a non-negative integer"
for o in "${ONLY[@]}"; do [[ -e $SRC/$o ]] || die "--only: no such entry in $SRC: $o"; done
SRC=${SRC%/}
mkdir -p "$STATE" "$STATE/logs"
trap '((${#PIDS[@]})) && kill -TERM "${PIDS[@]}" 2>/dev/null; log "interrupted; finished entries are recorded in $STATE/done.txt, re-run to resume"; exit 130' INT TERM

selected_entries() {
  local e
  while IFS= read -r -d '' e; do
    if in_array "$e" "${EXCLUDES[@]}"; then continue; fi
    if ((${#SKIP[@]})) && in_array "$e" "${SKIP[@]}"; then continue; fi
    if ((${#ONLY[@]})) && ! in_array "$e" "${ONLY[@]}"; then continue; fi
    printf '%s\0' "$e"
  done < <(find "$SRC" -mindepth 1 -maxdepth 1 -printf '%f\0' | sort -z)
}

entry_size() { du -sb -- "$SRC/$1" | cut -f1; }

sort_by_size() {
  local e line
  while IFS= read -r -d '' e; do printf '%s\t%s\0' "$(entry_size "$e")" "$e"; done | sort -z -n |
    while IFS= read -r -d '' line; do printf '%s\0' "${line#*$'\t'}"; done
}

local_inventory() {
  python3 - "$SRC" "$@" <<'PY'
import os, sys
root = sys.argv[1]
files = dirs = total = 0
for e in sys.argv[2:]:
    p = os.path.join(root, e)
    if os.path.isfile(p) and not os.path.islink(p):
        files += 1
        total += os.lstat(p).st_size
        continue
    for dp, dn, fn in os.walk(p):
        dirs += len(dn)
        for f in fn:
            fp = os.path.join(dp, f)
            if os.path.islink(fp):
                continue
            try:
                total += os.lstat(fp).st_size
                files += 1
            except OSError:
                pass
print(files, dirs, total)
PY
}

check_tools() {
  local c
  for c in proton-drive find python3 curl numfmt xargs; do
    command -v "$c" >/dev/null || die "missing command: $c"
  done
}

check_proton() {
  proton-drive filesystem list /my-files -j >/dev/null 2>&1 || die "proton-drive is not logged in (run: proton-drive auth login)"
  log "proton-drive: logged in"
}

check_dropbox() {
  if ! command -v dropbox >/dev/null; then
    if ((FORCE)); then log "dropbox CLI not found; --force: skipping sync check"; return; fi
    die "dropbox CLI not found; pass --force to skip the sync check"
  fi
  local status
  status=$(dropbox status 2>&1) || true
  if grep -qx 'Up to date' <<<"$status"; then log "dropbox: up to date"; return; fi
  log "dropbox is still syncing:"
  sed 's/^/    /' <<<"$status"
  if ((FORCE)); then log "--force: continuing anyway"; return; fi
  die "wait for Dropbox to finish, or pass --force"
}

check_quota() {
  local files dirs need
  read -r files dirs need < <(local_inventory "$@")
  log "local: $files files, $dirs folders, $(human "$need")"
  local session=${XDG_DATA_HOME:-$HOME/.local/share}/proton-drive-cli/auth-session.json
  if [[ ! -r $session ]]; then log "no proton-drive session file; skipping quota check"; return; fi
  local creds
  creds=$(python3 - "$session" <<'PY'
import json, sys
s = json.load(open(sys.argv[1]))["session"]
print(s["uid"], s["accessToken"])
PY
  ) || { log "cannot read session file; skipping quota check"; return; }
  local uid tok used max
  read -r uid tok <<<"$creds"
  used=$(curl -s -m 20 -H "Authorization: Bearer $tok" -H "x-pm-uid: $uid" -H "x-pm-appversion: web-drive@5.0.100" \
    https://drive-api.proton.me/core/v4/users | python3 -c '
import json, sys
d = json.load(sys.stdin)
if d.get("Code") != 1000:
    sys.exit(1)
u = d["User"]
print(u["UsedSpace"], u["MaxSpace"])') || { log "quota query failed (access token may be expired); skipping quota check"; return; }
  read -r used max <<<"$used"
  local free=$((max - used))
  log "proton drive: $(human "$used") used of $(human "$max"), $(human "$free") free"
  if ((need > free)); then
    log "not enough space for $(human "$need")"
    if ((FORCE)); then log "--force: continuing anyway"; return; fi
    die "free up space or pass --force"
  fi
}

cmd_check() {
  local -a entries
  mapfile -d '' -t entries < <(selected_entries)
  ((${#entries[@]})) || die "nothing selected"
  check_tools
  check_proton
  check_dropbox
  check_quota "${entries[@]}"
}

ensure_dest() {
  proton-drive filesystem list "$DEST" -j >/dev/null 2>&1 && return
  proton-drive filesystem create-folder "${DEST%/*}" "${DEST##*/}" >/dev/null
  log "created $DEST"
}

pending_entries() {
  local e
  while IFS= read -r -d '' e; do
    if [[ -f $STATE/done.txt ]] && grep -qxF -- "$e" "$STATE/done.txt"; then continue; fi
    printf '%s\0' "$e"
  done < <(selected_entries | sort_by_size)
}

summary() { awk '/^Transfer summary:/{f = 1} f && /^  - / && !/: / {next} f'; }

failed_items() { awk '/^  Failed:/{f = 1; next} f && /^  - /{print; next} f{exit}'; }

transient() {
  local fails
  fails=$(failed_items)
  if grep -qiE 'EACCES|EPERM|ENOENT|ENOTDIR|EISDIR|ENOSPC|EDQUOT|permission denied|no such file|is a directory|not enough|quota|storage|ValidationError|not supported|unsupported|invalid|too large|exceeds' <<<"$fails"; then
    return 1
  fi
  return 0
}

upload_entry() {
  local e=$1 attempt=0 rc out fails n_fail n_thumb thumbs=$THUMBNAILS logf="$STATE/logs/$1.log" cli= start
  local args=(-c merge -f skip -d merge)
  ((thumbs)) || args+=(-t)
  trap '[[ -n $cli ]] && kill "$cli"; exit 130' INT TERM
  if ((UPLOAD_JOBS > 1)); then
    export XDG_CACHE_HOME=$STATE/cache/$BASHPID
    trap '[[ -n $cli ]] && kill "$cli"; rm -rf "$XDG_CACHE_HOME"; exit 130' INT TERM
  fi
  while :; do
    attempt=$((attempt + 1))
    start=$(wc -l <"$logf" 2>/dev/null || echo 0)
    printf '=== %s attempt %s/%s ===\n' "$(date '+%F %T')" "$attempt" "$((RETRIES + 1))" >>"$logf"
    cli=
    proton-drive filesystem upload "${args[@]}" "$SRC/$e" "$DEST" >>"$logf" 2>&1 & cli=$!
    rc=0
    wait "$cli" || rc=$?
    printf '=== exit %s ===\n' "$rc" >>"$logf"
    out=$(tail -n +"$((start + 2))" "$logf" | sed '$d')
    summary <<<"$out" | sed "s/^/[$e] /"
    if ((rc == 0)); then return 0; fi
    fails=$(failed_items <<<"$out")
    n_fail=$(grep -c . <<<"$fails" || true)
    n_thumb=$(grep -c 'Failed to generate thumbnails' <<<"$fails" || true)
    if ((thumbs && n_thumb > 0)); then
      args+=(-t)
      thumbs=0
      log "[$e] thumbnail generation failed for $n_thumb file(s); continuing with --skip-thumbnails"
    fi
    if ((n_fail > 0 && n_thumb == n_fail)); then continue; fi
    if ! transient <<<"$out"; then
      log "[$e] non-transient failure, not retrying (see $logf)"
      return 1
    fi
    if ((attempt <= RETRIES)); then
      log "[$e] transient failure, retry $((attempt + 1)) in $((attempt * 30))s"
      sleep $((attempt * 30))
      continue
    fi
    return 1
  done
}

record() {
  local e=$1 rc=$2 size
  size=$(entry_size "$e")
  if ((rc == 0)); then
    printf '%s\n' "$e" >>"$STATE/done.txt"
    sort -u -o "$STATE/done.txt" "$STATE/done.txt"
    log "[$e] done ($(human "$size"))"
  else
    printf '%s\n' "$e" >>"$STATE/failed.txt"
    log "[$e] FAILED after $((RETRIES + 1)) attempt(s) ($(human "$size"), see $STATE/logs/$e.log)"
  fi
}

reap() {
  local pid=$1 rc=$2 i
  for i in "${!PIDS[@]}"; do
    if [[ ${PIDS[i]} == "$pid" ]]; then
      record "${NAMES[i]}" "$rc"
      PIDS=("${PIDS[@]:0:i}" "${PIDS[@]:i+1}")
      NAMES=("${NAMES[@]:0:i}" "${NAMES[@]:i+1}")
      return
    fi
  done
}

cmd_upload() {
  local -a entries
  mapfile -d '' -t entries < <(pending_entries)
  log "uploading ${#entries[@]} top-level entries from $SRC to $DEST ($UPLOAD_JOBS at a time)"
  if ((DRY_RUN)); then
    local e
    for e in "${entries[@]}"; do printf '  %12s  %s\n' "$(human "$(entry_size "$e")")" "$e"; done
    return
  fi
  ((${#entries[@]})) || { log "nothing to upload"; return; }
  ensure_dest
  : >"$STATE/failed.txt"
  local e pid rc
  for e in "${entries[@]}"; do
    upload_entry "$e" &
    PIDS+=($!)
    NAMES+=("$e")
    if ((${#PIDS[@]} >= UPLOAD_JOBS)); then
      rc=0; wait -n -p pid || rc=$?
      reap "$pid" "$rc"
    fi
  done
  while ((${#PIDS[@]})); do
    rc=0; wait -n -p pid || rc=$?
    reap "$pid" "$rc"
  done
  local failed
  failed=$(grep -c . "$STATE/failed.txt" || true)
  log "upload finished: $((failed == 0 ? ${#entries[@]} : ${#entries[@]} - failed)) ok, $failed failed (logs: $STATE/logs)"
  ((failed == 0))
}

cmd_verify() {
  local vd="$STATE/verify"
  rm -rf "$vd"
  mkdir -p "$vd/listings"
  local -a entries
  mapfile -d '' -t entries < <(selected_entries)
  ((${#entries[@]})) || die "nothing selected"
  check_proton
  python3 - "$SRC" "${entries[@]}" >"$vd/local.tsv" <<'PY'
import os, sys
root = sys.argv[1]
out = []
for e in sys.argv[2:]:
    p = os.path.join(root, e)
    if os.path.isfile(p) and not os.path.islink(p):
        out.append(f"f\t{e}\t{os.lstat(p).st_size}")
        continue
    out.append(f"d\t{e}\t")
    for dp, dn, fn in os.walk(p):
        for d in sorted(dn):
            if not os.path.islink(os.path.join(dp, d)):
                out.append(f"d\t{os.path.relpath(os.path.join(dp, d), root)}\t")
        for f in sorted(fn):
            fp = os.path.join(dp, f)
            if not os.path.islink(fp):
                out.append(f"f\t{os.path.relpath(fp, root)}\t{os.lstat(fp).st_size}")
print("\n".join(out))
PY
  cat >"$vd/list_remote.py" <<'PY'
import hashlib, json, os, shutil, subprocess, sys
dest, vd, rel = sys.argv[1], sys.argv[2], sys.argv[3]
cache = os.path.join(vd, "cache", str(os.getpid()))
env = dict(os.environ, XDG_CACHE_HOME=cache)
rpath = dest + ("" if not rel else "/" + rel.replace("\\", "\\\\"))
r = subprocess.run(["proton-drive", "filesystem", "list", rpath, "-j"], capture_output=True, text=True, env=env)
shutil.rmtree(cache, ignore_errors=True)
try:
    data = json.loads(r.stdout)
except ValueError:
    data = None
if r.returncode != 0 or not isinstance(data, list):
    with open(os.path.join(vd, "failed-dirs.txt"), "a") as f:
        f.write(rel + "\n")
    with open(os.path.join(vd, "failed-dirs.log"), "a") as f:
        f.write(f"{rpath}\n{r.stdout}\n{r.stderr}\n\n")
    sys.exit(1)
lines = []
for e in data:
    name = e.get("name")
    if not isinstance(name, dict) or not name.get("ok"):
        continue
    child = name["value"] if not rel else rel + "/" + name["value"]
    if e.get("type") == "folder":
        lines.append(f"d\t{child}\t")
    elif e.get("type") == "file":
        rev = e.get("activeRevision")
        rev = rev.get("value") if isinstance(rev, dict) else None
        claimed = rev.get("claimedSize") if isinstance(rev, dict) else None
        storage = e.get("totalStorageSize")
        lines.append(f"f\t{child}\t{'' if claimed is None else claimed}\t{'' if storage is None else storage}")
with open(os.path.join(vd, "listings", hashlib.md5(rel.encode()).hexdigest() + ".tsv"), "w") as f:
    f.write("\n".join(lines) + ("\n" if lines else ""))
PY
  local dirs="$vd/dirs0"
  { printf '\0'; awk -F'\t' '$1 == "d" {print $2}' "$vd/local.tsv" | tr '\n' '\0'; } >"$dirs"
  local total
  total=$(($(tr -cd '\0' <"$dirs" | wc -c)))
  log "verify: listing $total remote folders with $JOBS parallel calls"
  xargs -0 -n 1 -P "$JOBS" python3 "$vd/list_remote.py" "$DEST" "$vd" <"$dirs" || true
  if [[ -s $vd/failed-dirs.txt ]]; then
    local n
    n=$(grep -c . "$vd/failed-dirs.txt")
    log "verify: $n folder listing(s) failed; retrying serially"
    sleep 10
    mv "$vd/failed-dirs.txt" "$vd/failed-dirs.first.txt"
    tr '\n' '\0' <"$vd/failed-dirs.first.txt" | xargs -0 -n 1 -P 1 python3 "$vd/list_remote.py" "$DEST" "$vd" || true
  fi
  rm -rf "$vd/cache"
  python3 - "$vd" <<'PY'
import glob, os, sys, collections
vd = sys.argv[1]
local_f, local_d, remote_f, remote_d = {}, set(), {}, set()
for line in open(os.path.join(vd, "local.tsv")):
    t, p, *rest = line.rstrip("\n").split("\t")
    if t == "f":
        local_f[p] = int(rest[0])
    else:
        local_d.add(p)
for fn in glob.glob(os.path.join(vd, "listings", "*.tsv")):
    with open(fn) as f:
        for line in f:
            t, p, *rest = line.rstrip("\n").split("\t")
            if t == "f":
                remote_f[p] = (int(rest[0]) if rest[0] else None, int(rest[1]) if len(rest) > 1 and rest[1] else None)
            else:
                remote_d.add(p)
failed = set()
fp = os.path.join(vd, "failed-dirs.txt")
if os.path.exists(fp):
    failed = {l.rstrip("\n") for l in open(fp) if l.strip()}
def under_failed(p):
    return any(d and p.startswith(d + "/") for d in failed)
missing = sorted(p for p in local_f if p not in remote_f and not under_failed(p))
unverified = sorted(p for p in local_f if under_failed(p) or any(d == "" for d in failed))
mismatch, nosize = [], []
for p, sz in sorted(local_f.items()):
    if p not in remote_f:
        continue
    claimed, storage = remote_f[p]
    if claimed is None:
        (nosize if storage is None or storage >= sz else mismatch).append((p, sz, storage))
    elif claimed != sz:
        mismatch.append((p, sz, claimed))
extra_f = sorted(p for p in remote_f if p not in local_f and "/" in p)
missing_d = sorted(p for p in local_d if p not in remote_d and not under_failed(p))
extra_d = sorted(p for p in remote_d if p not in local_d and "/" in p)
local_bytes = sum(local_f.values())
remote_bytes = sum(remote_f[p][0] for p in local_f if p in remote_f and remote_f[p][0] is not None)
def top(p):
    return p.split("/")[0]
per = collections.defaultdict(collections.Counter)
for label, items in (("missing file", missing), ("size mismatch", [m[0] for m in mismatch]), ("unverified", unverified),
                     ("extra file", extra_f), ("missing folder", missing_d), ("extra folder", extra_d)):
    for p in items:
        per[top(p)][label] += 1
bad = bool(missing or mismatch or missing_d or failed)
with open(os.path.join(vd, "report.txt"), "w") as f:
    for title, items in (("MISSING FILES", missing), ("SIZE MISMATCHES (path, local, remote)", mismatch),
                         ("UNVERIFIED FILES (folder listing failed)", unverified), ("EXTRA REMOTE FILES", extra_f),
                         ("MISSING FOLDERS", missing_d), ("EXTRA REMOTE FOLDERS", extra_d),
                         ("FOLDERS WHOSE LISTING FAILED", sorted(failed)), ("FILES WITHOUT A CLAIMED SIZE", [n[0] for n in nosize])):
        f.write(f"== {title}: {len(items)}\n")
        for it in items:
            f.write(f"{it}\n")
print(f"local:  {len(local_f)} files, {len(local_d)} folders, {local_bytes:,} bytes")
print(f"remote: {len(remote_f)} files, {len(remote_d)} folders, {remote_bytes:,} bytes in matched files")
print(f"missing files: {len(missing)}  size mismatches: {len(mismatch)}  unverified: {len(unverified)}  "
      f"extra remote files: {len(extra_f)}  missing folders: {len(missing_d)}  extra remote folders: {len(extra_d)}")
if per:
    print("problems by top-level entry:")
    for k in sorted(per):
        print(f"  {k}: " + ", ".join(f"{v} {l}" for l, v in per[k].most_common()))
print(f"full report: {vd}/report.txt")
sys.exit(1 if bad else 0)
PY
}

log "src=$SRC dest=$DEST state=$STATE"
case $CMD in
  check) cmd_check ;;
  upload) cmd_check; cmd_upload ;;
  verify) cmd_verify ;;
  all) cmd_check; cmd_upload; cmd_verify ;;
esac
