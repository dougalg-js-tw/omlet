#!/bin/bash
# Sample-profile `omlet analyze` with the macOS `sample` tool.
#
# The release profile sets `debug = 1`, so samples carry Rust symbol names.
#
# Usage: profile.sh <repo-path> [seconds] [out-file]

set -euo pipefail

repo=$1
seconds=${2:-25}
out=${3:-$PWD/scripts/bench/results/profile.txt}

cli_entry=$(cd "$(dirname "$0")/../.." && pwd)/dist/node-src/cli.js
mkdir -p "$(dirname "$out")"

export OMLET_BASE_URL=${OMLET_BASE_URL:-http://localhost:9999}
export CI=1
export NO_COLOR=1

echo "launching analyze in $repo"
( cd "$repo" && node "$cli_entry" analyze --dry-run --no-color >/dev/null 2>&1 ) &
runner_pid=$!

# Find the node process actually doing the work.
sleep 2
target_pid=$(pgrep -P "$runner_pid" node 2>/dev/null | head -1 || true)
if [ -z "$target_pid" ]; then
    target_pid=$runner_pid
fi

echo "sampling pid $target_pid for ${seconds}s -> $out"
sample "$target_pid" "$seconds" -f "$out" >/dev/null 2>&1 || {
    echo "sample failed (may need to finish sooner than the run)"
}

wait "$runner_pid" 2>/dev/null || true
echo "done: $out"
