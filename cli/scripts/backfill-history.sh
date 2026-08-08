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
  --dry-run              Print what would run without checking out or analyzing.
  -h, --help             Show this help.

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

restore() {
    echo ""
    echo "Restoring $ORIGINAL_REF…"
    git checkout --quiet "$ORIGINAL_REF"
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

echo "Backfilling $(git rev-parse --show-toplevel)"
echo "  range:    $FROM → $TO (every $INTERVAL day(s))"
echo "  ref:      $ORIGINAL_REF"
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
        if ! $OMLET_BIN analyze --analyzed-at "$AT"; then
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
echo "Done — $RECORDED analysis/analyses recorded, $SKIPPED point(s) skipped."
