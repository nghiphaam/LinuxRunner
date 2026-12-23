#!/bin/bash
# Fetches the source dependencies an app build needs, at their pinned revisions
# and without history. A checkout made from a source archive has no submodule
# records; they are added from SOURCE_ORIGIN.txt first.
set -euo pipefail
cd "$(dirname "$0")/.."
deps=(deps/libapps deps/libarchive deps/glslang deps/spirv-cross)   # deps/linux is not used by the app
for dep in "${deps[@]}"; do
    [[ -z $(git ls-files --stage -- "$dep") ]] || continue
    revision=$(awk -v dep="$dep" '$1 == dep {print $2}' SOURCE_ORIGIN.txt)
    [[ $revision =~ ^[0-9a-f]{40}$ ]] || { echo "No pinned revision for $dep in SOURCE_ORIGIN.txt" >&2; exit 1; }
    echo "$dep: no submodule record; using $revision"
    git update-index --add --cacheinfo "160000,$revision,$dep"
done
git submodule sync --quiet -- "${deps[@]}"
for attempt in 1 2 3; do
    if git submodule update --init --recursive --checkout --depth 1 -- "${deps[@]}"; then exit 0; fi
    [[ $attempt == 3 ]] || { echo "Attempt $attempt failed; trying again" >&2; sleep $((attempt * 10)); }
done
exit 1
