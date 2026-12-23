#!/bin/bash
# Fetches the sources scripts/build-gpu-deps.sh needs into $GPU_DEPS, at the
# revisions in licenses/gpu-dependencies.json and without history.
#   GPU_DEPS=<directory outside the repository> scripts/fetch-gpu-deps.sh
# ANGLE brings its own compiler and dependencies (about 6 GB, for macOS).
set -euo pipefail
cd "$(dirname "$0")/.."
: "${GPU_DEPS:?Set GPU_DEPS to a directory outside the repository}"
pins=$PWD/licenses/gpu-dependencies.json
mkdir -p "$GPU_DEPS"; GPU_DEPS=$(cd "$GPU_DEPS" && pwd)
fetch() { # name url
    local revision; revision=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["revisions"][sys.argv[2]])' "$pins" "$1")
    local dir="$GPU_DEPS/$1"
    [[ $(git -C "$dir" rev-parse HEAD 2>/dev/null || true) != "$revision" ]] || { echo "$1 $revision (present)"; return 0; }
    [[ -d $dir/.git ]] || git init --quiet "$dir"
    for attempt in 1 2 3; do
        if git -C "$dir" fetch --quiet --depth 1 "$2" "$revision"; then
            git -C "$dir" checkout --quiet --detach "$revision"; echo "$1 $revision"; return 0
        fi
        [[ $attempt == 3 ]] || { echo "$1: attempt $attempt failed; trying again" >&2; sleep $((attempt * 15)); }
    done
    echo "$1: could not fetch $revision from $2" >&2; return 1
}
fetch depot_tools https://chromium.googlesource.com/chromium/tools/depot_tools.git
fetch virglrenderer https://gitlab.freedesktop.org/virgl/virglrenderer.git
fetch libepoxy https://github.com/anholt/libepoxy.git
fetch angle https://chromium.googlesource.com/angle/angle
# Keep depot_tools at its pinned revision instead of letting it update itself.
export DEPOT_TOOLS_UPDATE=0 DEPOT_TOOLS_METRICS=0 PATH="$GPU_DEPS/depot_tools:$PATH"
"$GPU_DEPS/depot_tools/ensure_bootstrap"
cd "$GPU_DEPS/angle"
# ANGLE's scripts/bootstrap.py configuration, without what the Metal-only static
# build leaves out: OpenCL, WebGPU (Dawn) and the conformance tests.
cat > .gclient <<'CONFIG'
solutions = [{
  "name": ".",
  "url": "https://chromium.googlesource.com/angle/angle.git",
  "deps_file": "DEPS",
  "managed": False,
  "custom_deps": {"third_party/VK-GL-CTS/src": None},
  "custom_vars": {"checkout_angle_cl_deps": False, "checkout_angle_dawn_deps": False},
}]
CONFIG
gclient sync --no-history --shallow --jobs 8
