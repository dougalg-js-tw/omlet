#!/bin/bash
# Block until the machine is quiet enough to benchmark on.
#
# Wall-clock benchmarks on a laptop are worthless under load: a background
# WebKit or Spotlight burst can add 30-100% to a run. Gate every measurement
# on this.
#
# Usage: wait-for-idle.sh [max-load] [max-wait-seconds]

set -euo pipefail

max_load=${1:-4.0}
max_wait=${2:-900}
waited=0

while [ "$waited" -lt "$max_wait" ]; do
    load=$(sysctl -n vm.loadavg | awk '{print $2}')
    if awk "BEGIN {exit !($load < $max_load)}"; then
        echo "load $load < $max_load — ok to benchmark"
        exit 0
    fi
    echo "load $load >= $max_load — waiting (${waited}s)"
    sleep 20
    waited=$((waited + 20))
done

echo "gave up waiting after ${max_wait}s; load is still $load" >&2
exit 1
