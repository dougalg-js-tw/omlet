# `omlet analyze` performance benchmark

Reproducible wall-clock benchmark for `omlet analyze`, used to drive and verify
performance work on the CLI.

## Why it looks like this

`analyze --dry-run` is the only auth-free end-to-end path, so it is what we time.
The harness reads the phase timings the native layer already reports in
`omlet.out.json` (`parse_duration_msec`, `analyze_duration_msec`,
`date_extraction_msec`), which lets us attribute a change to a specific phase
rather than guessing from wall clock alone.

Every run also records a **correctness fingerprint** (module / component /
export / dependency / parser-error counts). An optimisation is only acceptable if
the fingerprint is byte-identical to the baseline — that is how we keep changes
non-breaking.

Wall clock on a developer laptop is noisy (background load can add 30%+ to a
single run). Compare using **`min`** across runs, which is the most robust
estimator of the underlying cost; `median` is reported alongside as a sanity
check.

## Setup

Fetch and prepare a real-world corpus. The repo needs to be a git repo because
`analyze` derives file dates from git history:

```bash
./scripts/bench/setup-fixture.sh sentry \
    https://github.com/getsentry/sentry 1bc12ed398eb84ef0f64d1cbd28d6a487ca0fabd
```

This lands in `~/omlet-test-repos/sentry/sentry-<commit>` (~4,750 JS/TS modules).
The commit matches `tests/cross-platform/fixtures/sentry.json`, so the benchmark
corpus is the same one the cross-platform test uses.

## Build

Timings are only meaningful against a release build:

```bash
npm run clean && npm run build:napi -- --release && npm run build:ts \
    && mv *.node ./dist/node-src/
```

## Run

```bash
node scripts/bench/bench.mjs \
    --repo ~/omlet-test-repos/sentry/sentry-<commit> \
    --runs 3 --warmup 1 \
    --label my-change \
    --out scripts/bench/results/my-change.json
```

Close other applications first, and never run a benchmark concurrently with a
build — a parallel `cargo build` will dominate the measurement.

## Baseline

Recorded on an Apple M-series laptop, 10 cores, 16 GiB, Node v24.16.0,
release build with `lto = true`:

| metric        | value        |
| ------------- | ------------ |
| wall (min)    | 22,655 ms    |
| wall (median) | 22,799 ms    |
| native total  | 21,057 ms    |
| parse         | 18,915 ms    |
| analyze       | 864 ms       |
| peak RSS      | 752 MiB      |

Parsing is ~90% of native time, so that is where the headroom is.
