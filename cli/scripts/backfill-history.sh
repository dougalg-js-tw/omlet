#!/usr/bin/env bash
#
# Backfills Omlet's historical data for a repo by replaying its git history.
#
# For each point on a date range this checks out the commit that was current at that date, runs
# `omlet analyze --analyzed-at <date>`, and moves on. The result is one point per interval on the
# workspace's over-time charts, rather than a single point at today.
#
# The server must have ALLOW_ANALYSIS_BACKFILL=true, and OMLET_TOKEN must be set.
#
# See docs/cli/backfilling-historical-data.md for the full walkthrough.

set -euo pipefail

ROOT="."
FROM=""
TO="$(date -u +%Y-%m-%d)"
INTERVAL=7
INSTALL_CMD=""
SKIP_UNCHANGED=false
DRY_RUN=false
OMLET_BIN="npx @omlet/cli"

# Which workspace to watch the analysis lock on, and where to reach the server.
# Both are optional: without them we still retry a `locked` rejection, we just
# can't wait for idle up front.
WORKSPACE_SLUG="${OMLET_WORKSPACE:-}"
BASE_URL="${OMLET_BASE_URL:-}"
BASE_URL="${BASE_URL%/}"

# How long to wait for the server to go idle before each point, and how many times
# to retry a point the server rejects as locked.
LOCK_POLL_INTERVAL="${OMLET_LOCK_POLL_INTERVAL:-5}"
LOCK_MAX_WAIT="${OMLET_LOCK_MAX_WAIT:-600}"
LOCK_MAX_RETRIES="${OMLET_LOCK_MAX_RETRIES:-10}"

usage() {
    cat <<'EOF'
Usage: backfill-history.sh --from <YYYY-MM-DD> [options]

Required:
  --from <date>          First date to record an analysis at.

Options:
  --to <date>            Last date to record (default: today, UTC).
  --interval <days>      Days between points (default: 7).
  --root <path>          Repo to analyze (default: current directory).
  --install-cmd <cmd>    Command to install dependencies after each checkout,
                         e.g. 'npm ci'. Omitted by default — see the note below.
  --skip-unchanged       Skip a date if it resolves to the same commit as the
                         previous one, instead of recording a duplicate point.
  --omlet-bin <cmd>      How to invoke the CLI (default: 'npx @omlet/cli').
  --workspace <slug>     Workspace to watch the analysis lock on. Defaults to the
                         token's default workspace, looked up from the server.
  --dry-run              Print what would run without checking out or analyzing.
  -h, --help             Show this help.

The analysis lock:
  The server processes one analysis per workspace at a time, and `analyze` returns
  before that processing finishes. This waits for the workspace to go idle before
  each point and retries anything rejected as locked, so a dense --interval doesn't
  quietly lose half its points. Tune with OMLET_LOCK_POLL_INTERVAL (default 5s),
  OMLET_LOCK_MAX_WAIT (600s) and OMLET_LOCK_MAX_RETRIES (10). Polling needs
  OMLET_BASE_URL set and `curl` on PATH; without them the retry still applies,
  there's just no up-front wait.

Dependencies:
  Omlet resolves imports against the dependency tree present on disk. If a repo's
  dependencies changed materially over the range being replayed, pass --install-cmd
  so each historical commit is analyzed against its own dependencies. Without it,
  every commit is analyzed against whatever is currently installed, which is faster
  but can misattribute components to the wrong package.

Points are always replayed oldest-first: Omlet computes added/deleted component
counts against the chronologically previous analysis, so out-of-order runs corrupt
those deltas.
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from) FROM="$2"; shift 2 ;;
        --to) TO="$2"; shift 2 ;;
        --interval) INTERVAL="$2"; shift 2 ;;
        --root) ROOT="$2"; shift 2 ;;
        --install-cmd) INSTALL_CMD="$2"; shift 2 ;;
        --omlet-bin) OMLET_BIN="$2"; shift 2 ;;
        --workspace) WORKSPACE_SLUG="$2"; shift 2 ;;
        --skip-unchanged) SKIP_UNCHANGED=true; shift ;;
        --dry-run) DRY_RUN=true; shift ;;
        -h|--help) usage; exit 0 ;;
        *) echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
    esac
done

if [[ -z "$FROM" ]]; then
    echo "Error: --from is required." >&2
    usage >&2
    exit 1
fi

if [[ "$DRY_RUN" == false && -z "${OMLET_TOKEN:-}" ]]; then
    echo "Error: OMLET_TOKEN is not set. Run 'omlet login --print-token' to obtain one." >&2
    exit 1
fi

cd "$ROOT"

if ! git rev-parse --git-dir >/dev/null 2>&1; then
    echo "Error: $(pwd) is not a git repository." >&2
    exit 1
fi

# A dirty tree would be clobbered by the checkouts below, and would also silently
# contaminate every analysis in the range. --dry-run never checks anything out.
if [[ "$DRY_RUN" == false && -n "$(git status --porcelain)" ]]; then
    echo "Error: working tree is not clean. Commit or stash your changes first." >&2
    exit 1
fi

# Remember where to return to, whether we started on a branch or a detached HEAD.
ORIGINAL_REF="$(git symbolic-ref --quiet --short HEAD || git rev-parse HEAD)"

# Where each analyze's output is captured so we can tell a `locked` rejection from
# a genuine failure. Only needed when we actually analyze.
ANALYZE_OUT=""
if [[ "$DRY_RUN" == false ]]; then
    ANALYZE_OUT="$(mktemp "${TMPDIR:-/tmp}/omlet-backfill.XXXXXX")"
fi

# The checkout comes first on purpose: this runs from an EXIT trap, so anything
# that can fail must come after the part that matters. Braces on ${ORIGINAL_REF}
# matter too -- an unbraced variable followed by a multibyte character (we used to
# have an ellipsis here) gets read as part of the identifier by bash 3.2 under a
# UTF-8 locale, and `set -u` then aborts the trap before the checkout runs.
restore() {
    git checkout --quiet "${ORIGINAL_REF}"
    rm -f "$ANALYZE_OUT"
    echo ""
    echo "Restored ${ORIGINAL_REF}"
}
if [[ "$DRY_RUN" == false ]]; then
    trap restore EXIT
fi

# GNU date and BSD (macOS) date disagree on arithmetic flags.
add_days() {
    local date_str="$1" days="$2"
    if date -u -d "@0" >/dev/null 2>&1; then
        date -u -d "$date_str + $days days" +%Y-%m-%d
    else
        date -u -j -v"+${days}d" -f %Y-%m-%d "$date_str" +%Y-%m-%d
    fi
}

# ---------------------------------------------------------------------------
# Server-side analysis lock
#
# `analyze` returns as soon as the upload is accepted -- the server then processes
# it asynchronously, holding a per-workspace lock the whole time. Firing the next
# point straight away gets it rejected with `(code: locked)`, so a dense interval
# silently loses half its points. We wait for the workspace to go idle before each
# point, and retry a rejection rather than skipping it.
# ---------------------------------------------------------------------------

# Resolve the slug once so the poll below has something to ask about. An explicit
# --workspace wins; otherwise ask the server which workspace this token defaults
# to. Left empty when we can't work it out, which downgrades us to retry-only.
#
# Deliberately node-free: nvm often provides `node` as a shell function, which a
# plain `bash script.sh` can't see, and silently losing the wait is worse than a
# crude parse. The workspace's own `slug` precedes the `projects` array in this
# payload, so the first match is the one we want.
resolve_workspace_slug() {
    [[ -n "$WORKSPACE_SLUG" ]] && return 0
    [[ -n "$BASE_URL" ]] || return 0
    command -v curl >/dev/null 2>&1 || return 0

    WORKSPACE_SLUG="$(api_get "/api/workspaces/default" \
        | LC_ALL=C grep -oa '"slug":"[^"]*"' \
        | head -1 \
        | sed 's/^"slug":"//; s/"$//')"
}

api_get() {
    curl -fsS -m 10 -H "Cookie: omlet-auth-token=${OMLET_TOKEN:-}" "$BASE_URL$1" 2>/dev/null || true
}

# True while the server is still chewing on a previous analysis. A failed request
# reads as "not busy" so a flaky poll can never wedge the replay.
workspace_busy() {
    api_get "/api/workspaces/$WORKSPACE_SLUG" \
        | LC_ALL=C grep -qa '"analysisInProgress":[[:space:]]*true'
}

wait_for_idle() {
    [[ -n "$WORKSPACE_SLUG" ]] || return 0

    local waited=0
    while [[ "$waited" -lt "$LOCK_MAX_WAIT" ]]; do
        workspace_busy || return 0
        [[ "$waited" -eq 0 ]] && echo "    server busy, waiting for the previous analysis to finish…"
        sleep "$LOCK_POLL_INTERVAL"
        waited=$((waited + LOCK_POLL_INTERVAL))
        LOCK_WAITED=$((LOCK_WAITED + LOCK_POLL_INTERVAL))
    done

    echo "    WARNING: server still busy after ${LOCK_MAX_WAIT}s; analyzing anyway." >&2
    return 0
}

# Analyze one point, waiting out the lock and retrying a `locked` rejection.
# Any other failure returns immediately -- a bad commit shouldn't stall the replay.
analyze_point() {
    local at="$1" sha="$2"
    local attempt=1 status=0

    while :; do
        wait_for_idle

        set +e
        $OMLET_BIN analyze --analyzed-at "$at" 2>&1 | tee "$ANALYZE_OUT"
        status=${PIPESTATUS[0]}
        set -e

        [[ "$status" -eq 0 ]] && return 0
        LC_ALL=C grep -qa 'code: locked' "$ANALYZE_OUT" || return "$status"

        if [[ "$attempt" -ge "$LOCK_MAX_RETRIES" ]]; then
            echo "    WARNING: still locked after $attempt attempt(s) at ${sha:0:8}." >&2
            return "$status"
        fi

        echo "    rejected as locked; retrying in ${LOCK_POLL_INTERVAL}s (attempt $attempt/$LOCK_MAX_RETRIES)"
        LOCK_RETRIES=$((LOCK_RETRIES + 1))
        sleep "$LOCK_POLL_INTERVAL"
        attempt=$((attempt + 1))
    done
}

LOCK_RETRIES=0
LOCK_WAITED=0
if [[ "$DRY_RUN" == false ]]; then
    resolve_workspace_slug
fi

echo "Backfilling $(git rev-parse --show-toplevel)"
echo "  range:    $FROM → $TO (every $INTERVAL day(s))"
echo "  ref:      $ORIGINAL_REF"
if [[ "$DRY_RUN" == false ]]; then
    if [[ -n "$WORKSPACE_SLUG" ]]; then
        echo "  lock:     waiting on workspace '$WORKSPACE_SLUG' to go idle between points"
    else
        echo "  lock:     workspace unknown, relying on retries only (set OMLET_BASE_URL"
        echo "            and OMLET_WORKSPACE to wait for idle instead)"
    fi
fi
echo ""

CURSOR="$FROM"
PREVIOUS_SHA=""
RECORDED=0
SKIPPED=0

while [[ "$CURSOR" < "$TO" || "$CURSOR" == "$TO" ]]; do
    # End-of-day, so a commit made on CURSOR itself is included.
    AT="${CURSOR}T23:59:59Z"

    SHA="$(git rev-list -1 --before="$AT" "$ORIGINAL_REF" 2>/dev/null || true)"

    if [[ -z "$SHA" ]]; then
        echo "$CURSOR — no commit yet, skipping"
        SKIPPED=$((SKIPPED + 1))
        CURSOR="$(add_days "$CURSOR" "$INTERVAL")"
        continue
    fi

    if [[ "$SKIP_UNCHANGED" == true && "$SHA" == "$PREVIOUS_SHA" ]]; then
        echo "$CURSOR — unchanged since previous point (${SHA:0:8}), skipping"
        SKIPPED=$((SKIPPED + 1))
        CURSOR="$(add_days "$CURSOR" "$INTERVAL")"
        continue
    fi

    echo "$CURSOR — ${SHA:0:8}"

    if [[ "$DRY_RUN" == true ]]; then
        echo "    would run: $OMLET_BIN analyze --analyzed-at $AT"
    else
        git checkout --quiet --detach "$SHA"

        if [[ -n "$INSTALL_CMD" ]]; then
            echo "    installing dependencies…"
            if ! eval "$INSTALL_CMD" >/dev/null 2>&1; then
                echo "    WARNING: '$INSTALL_CMD' failed at ${SHA:0:8}; analyzing anyway." >&2
            fi
        fi

        # Let one bad commit fail without aborting the whole replay; a gap is
        # recoverable, a half-finished range is harder to reason about.
        if ! analyze_point "$AT" "$SHA"; then
            echo "    WARNING: analyze failed at ${SHA:0:8}, continuing." >&2
            SKIPPED=$((SKIPPED + 1))
            PREVIOUS_SHA="$SHA"
            CURSOR="$(add_days "$CURSOR" "$INTERVAL")"
            continue
        fi

        RECORDED=$((RECORDED + 1))
    fi

    PREVIOUS_SHA="$SHA"
    CURSOR="$(add_days "$CURSOR" "$INTERVAL")"
done

echo ""
# Keep this line's shape stable -- omlet-scan.sh parses the counts out of it and
# treats the tally, not the exit code, as the authoritative result.
echo "Done — $RECORDED analysis/analyses recorded, $SKIPPED point(s) skipped."
if [[ "$LOCK_RETRIES" -gt 0 || "$LOCK_WAITED" -gt 0 ]]; then
    echo "Lock — $LOCK_RETRIES retry/retries, ${LOCK_WAITED}s spent waiting for the server."
fi
