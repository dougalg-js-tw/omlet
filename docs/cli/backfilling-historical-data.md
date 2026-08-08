# Backfilling historical data

When you start scanning a repo, Omlet's over-time charts begin at your first scan. Everything before that is blank, because each scan contributes exactly one point to the timeline, stamped with the moment it was received.

Backfilling replays a repo's git history: check out the commit that was current at some past date, scan it, and record the result at that date instead of now. Do that across a range and the charts fill in retroactively.

## What is and isn't backfilled by default

A normal `omlet analyze` already reads your git history to work out when each component was **created** and **last updated** — that's what powers the created-date filters and "new components" views. It looks back 365 days by default; set `GIT_LIMIT` to widen the window:

```sh
GIT_LIMIT=1825 npx @omlet/cli analyze   # 5 years
```

What it does **not** do is produce historical trend points. Component counts, usage counts, and adoption over time all come from stored scans, one point each — so a single scan today gives you a single point today, no matter how far back `GIT_LIMIT` reaches. That's what this guide covers.

## Before you start

**Enable backfilling on the server.** Set `ALLOW_ANALYSIS_BACKFILL=true` and restart. It's off by default because it lets any token with write access insert points anywhere on your workspace's timeline. Without it, backfill requests are rejected with a `400`.

**Complete a normal setup first.** Run `omlet init` and let a regular scan succeed before backfilling. Backfilling adds history to an already-working workspace; it isn't a substitute for setup.

**Use full clones.** Omlet derives component dates from the git history available on disk, so a shallow clone silently produces almost none. If you're scanning in CI, set `fetch-depth: 0` on `actions/checkout`.

**Get a token.** `omlet login --print-token`, then export it as `OMLET_TOKEN`.

## Replaying a repo's history

The `backfill-history.sh` script in the CLI's `scripts/` directory drives the whole loop. Preview a range without touching anything:

```sh
export OMLET_TOKEN=<your-token>

./scripts/backfill-history.sh \
    --root ~/code/my-app \
    --from 2025-01-01 \
    --interval 14 \
    --dry-run
```

That prints the date and commit for each point it would record. Drop `--dry-run` to run it:

```sh
./scripts/backfill-history.sh --root ~/code/my-app --from 2025-01-01 --interval 14
```

For each point the script resolves the last commit on or before that date, checks it out as a detached HEAD, and runs:

```sh
npx @omlet/cli analyze --analyzed-at 2025-01-01T23:59:59Z
```

It returns you to your original branch when it finishes, including on failure. The working tree must be clean before you start.

### Options

| Option | Description |
| --- | --- |
| `--from <date>` | First date to record. Required. |
| `--to <date>` | Last date to record. Defaults to today. |
| `--interval <days>` | Days between points. Defaults to `7`. |
| `--root <path>` | Repo to analyze. Defaults to the current directory. |
| `--install-cmd <cmd>` | Command to reinstall dependencies after each checkout, e.g. `npm ci`. |
| `--skip-unchanged` | Skip dates that resolve to the same commit as the previous point. |
| `--omlet-bin <cmd>` | How to invoke the CLI. Defaults to `npx @omlet/cli`. |
| `--dry-run` | Print the plan without checking out or scanning. |

### Choosing an interval

Every point is a full scan, so cost scales directly with the number of points. A large repo can take a minute per scan — a year of weekly points is around 52 scans per repo.

Weekly (`--interval 7`) is a good default: it matches how the charts group data and keeps a year's backfill to a manageable size. Monthly (`--interval 30`) is enough to show a trend line if you're replaying several years. Going finer than daily is pointless, since Omlet samples at most one commit per day when reading file dates.

By default a point is recorded even if no commits landed in that interval, which keeps the trend line continuous. Pass `--skip-unchanged` to skip those scans instead, trading a few gaps for a faster run.

### Dependencies across history

Omlet resolves imports against the dependency tree that's actually on disk. If the repo's dependencies changed materially over the range you're replaying, pass `--install-cmd` so each commit is analyzed against its own:

```sh
./scripts/backfill-history.sh --root ~/code/my-app --from 2025-01-01 --install-cmd 'npm ci'
```

Without it, every historical commit is analyzed against whatever is currently installed. That's considerably faster, and fine for a stable dependency set, but it can attribute components to the wrong package where versions moved.

## Things to know

**Always replay oldest-first.** Omlet computes added and deleted component counts for each scan against the chronologically previous one. Recording an older scan after a newer one corrupts those deltas for the older point. The script always walks forward; if you drive `--analyzed-at` yourself, preserve that order.

**Run one repo at a time.** Analyses are serialized per workspace by a write lock. Concurrent backfills will contend and slow each other down.

**Backfilled scans record an empty branch name.** The script checks out a detached HEAD, so there's no branch to report. Omlet only stores this field, so nothing else is affected.

**Backfilling is not idempotent.** Running the same range twice records a second set of points. If a run goes wrong, delete the unwanted scans (see [How to delete scans](../faqs/how-to-delete-scans.md)) before retrying.

Start with a single repo and a short range — say three months — and confirm the charts look right before committing to a full multi-repo backfill.

---

← [Set up regular scans](./set-up-regular-scans.md) · [Commands](./commands/README.md) →
