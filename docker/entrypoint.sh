#!/usr/bin/env bash
# Container start: drops to PUID:PGID, writes the default config on first start, fetches the model when it is
# absent, then runs `basalt serve` with the config and the container's arguments.
set -euo pipefail

ROOT=/opt/basalt
CONFIG=/config/basalt_config.json

say() { echo "basalt container: $*"; }
fail() { echo "basalt container: error: $*" >&2; exit 1; }
gib() { if [ -n "$1" ]; then awk -v b="$1" 'BEGIN { printf "%.1f", b / 1073741824 }'; else echo "?"; fi; }

if [ "$(id -u)" = 0 ] && [ "${PUID:-99}" != 0 ]; then
    puid=${PUID:-99} pgid=${PGID:-100}
    mkdir -p /config
    for dir in /config /models; do
        if [ -d "$dir" ] && [ "$(stat -c %u "$dir")" = 0 ]; then chown "$puid:$pgid" "$dir"; fi
    done
    exec setpriv --reuid="$puid" --regid="$pgid" --clear-groups bash "$0" "$@"
fi

[ -e /dev/nvidiactl ] || fail "no NVIDIA GPU in the container (run it with --runtime=nvidia or --gpus all)"
if [ "$(ulimit -l)" != unlimited ]; then
    say "warning: locked-memory limit is $(ulimit -l) KiB (--ulimit memlock=-1:-1 lifts it)"
fi

if [ ! -e "$CONFIG" ]; then
    cp "$ROOT/docker/basalt_config.json" "$CONFIG"
    say "wrote the default config to $CONFIG"
fi

# The model path (relative to the config file) and the profile path, as the config names them. A config that does not
# parse gives neither; the server then reports what is wrong with it.
mapfile -t paths < <("$ROOT/.venv/bin/python" -I 2>/dev/null -c '
import json, os, sys
c = json.load(open(sys.argv[1]))
model = c.get("server", {}).get("model", "")
engine = c.get("engine", {})
print(os.path.join(os.path.dirname(sys.argv[1]), model) if model else "")
print(engine.get("expert-profile-save", engine.get("expert_profile_save", "")))
' "$CONFIG")
model=${paths[0]:-}
profile=${paths[1]:-}
if [ "${profile:0:1}" = / ]; then mkdir -p "$(dirname "$profile")"; fi

# The last value of a response header in curl's header dump, without quotes.
header() { awk -v k="$1:" 'tolower($1) == k { v = $2 } END { gsub(/"/, "", v); print v }' <<< "$2"; }

# Background jobs, so a stop signal ends them with this script.
job= ticker=
trap 'kill $job $ticker 2>/dev/null; exit 143' TERM INT

fetch() {
    local dest=$1 url part headers size sha
    local -a auth=()
    url="https://huggingface.co/$BASALT_HF_REPO/resolve/${BASALT_HF_REVISION:-main}/$(basename "$dest")"
    part="$dest.part"
    mkdir -p "$(dirname "$dest")"
    [ -w "$(dirname "$dest")" ] || fail "cannot write $(dirname "$dest") as uid $(id -u) (set PUID/PGID or the folder's owner)"
    if [ -n "${HF_TOKEN:-}" ]; then auth=(-H "Authorization: Bearer $HF_TOKEN"); fi
    headers=$(curl -fsSIL "${auth[@]}" "$url" | tr -d '\r') || fail "cannot reach $url"
    size=$(header x-linked-size "$headers")
    [ -n "$size" ] || size=$(header content-length "$headers")
    sha=$(header x-linked-etag "$headers")
    # a part as long as the file is complete (a stop came during its check); resuming it would ask past its end
    if [ -z "$size" ] || [ "$(stat -c %s "$part" 2>/dev/null || echo 0)" != "$size" ]; then
        say "downloading $url ($(gib "$size") GiB) to $dest"
        (
            trap 'kill $nap 2>/dev/null; exit 0' TERM
            while :; do
                sleep 60 & nap=$!
                wait $nap
                say "download: $(gib "$(stat -c %s "$part" 2>/dev/null || echo 0)") of $(gib "$size") GiB"
            done
        ) &
        ticker=$!
        curl -fsSL --retry 20 --retry-delay 10 --retry-all-errors -C - "${auth[@]}" -o "$part" "$url" &
        job=$!
        if ! wait "$job"; then
            kill "$ticker" 2>/dev/null
            fail "download failed; a restart resumes it"
        fi
        kill "$ticker" 2>/dev/null
        ticker=
    fi
    # an LFS file's etag is its SHA-256
    if [ "${#sha}" = 64 ]; then
        say "checking the SHA-256"
        sha256sum "$part" > "$part.sha256" &
        job=$!
        wait "$job"
        if [ "$(cut -d' ' -f1 "$part.sha256")" != "$sha" ]; then
            rm -f "$part" "$part.sha256"
            fail "SHA-256 of $dest is not $sha; the next start downloads it again"
        fi
        rm -f "$part.sha256"
    fi
    job=
    mv "$part" "$dest"
    say "downloaded $dest"
}

if [ -n "$model" ] && [ ! -e "$model" ]; then
    [ -n "${BASALT_HF_REPO:-}" ] || fail "no model at $model (put the .basalt file there or set BASALT_HF_REPO)"
    fetch "$model"
fi

args=(serve --config "$CONFIG")
if [ -n "${BASALT_API_KEY:-}" ]; then args+=(--api-key "$BASALT_API_KEY"); fi
exec "$ROOT/bin/basalt" "${args[@]}" "$@"
