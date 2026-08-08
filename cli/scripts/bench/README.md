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
./scripts/bench/wait-for-idle.sh          # block until load average is sane
node scripts/bench/bench.mjs \
    --repo ~/omlet-test-repos/sentry/sentry-<commit> \
    --runs 5 --warmup 1 \
    --label my-change \
    --out scripts/bench/results/my-change.json
```

Close other applications first, and never run a benchmark concurrently with a
build — a parallel `cargo build` will dominate the measurement. Always gate on
`wait-for-idle.sh`: measurements taken at load average 16 came out 30-40%
slower, and in one set two runs were disrupted badly enough (32 s and 72 s
wall) to make mean and stddev meaningless. A trustworthy set has a stddev in
the tens of milliseconds, not the hundreds.

## Profiling

`scripts/bench/profile.sh <repo>` samples a run with the macOS `sample` tool.
The release profile sets `debug = 1`, so samples carry Rust symbol names. Read
the `Sort by top of stack` section for leaf costs and search the call graph for
a specific function to get its share.

## Results

Apple M-series laptop, 10 cores, 16 GiB, Node v24.16.0, release build with
`lto = true`, against the sentry corpus (4,753 modules).

| stage                             | wall (median) | native | parse  | analyze | peak RSS |
| --------------------------------- | ------------- | ------ | ------ | ------- | -------- |
| baseline                          | 22,799 ms     | 21,057 | 18,915 | 864     | 752 MiB  |
| compile hot-path regexes once     | 8,787 ms      | 6,377  | 3,971  | 987     | 808 MiB  |
| parse files in parallel           | 5,731 ms      | 4,153  | 2,084  | 830     | 875 MiB  |
| index declarations and scopes     | **5,207 ms**  | 3,856  | 1,843  | 807     | 866 MiB  |

**4.38x faster end to end** (4.40x comparing best run to best run), with the
correctness fingerprint byte-identical at every step.

Every row above except the baseline was measured at load average < 4. How much
that matters: re-running the final build at load average 13 gave a median of
7,820 ms rather than 5,207 ms — a 50% swing from background load alone, on an
identical binary (`results/04-final.json`). Quote a number from this benchmark
only alongside the load it was taken at.

The three wins, in the order they mattered:

1. `ModuleResolver::resolve_import_path` recompiled a `\w`-containing regex on
   every import in the project. A `sample` profile put ~75% of parse time in
   `Regex::new` alone. Hoisting it to `lazy_static!` cut wall clock by 62%.
2. The parse loop was serial, so analyze used one of ten cores for ~90% of its
   runtime. Reading and swc-parsing are `Send` and now run across all cores in
   bounded batches; only the inspector visit, which builds `Rc` data, stays
   single-threaded.
3. `Module::get_declaration` and `get_scope` linear-scanned vectors that the
   inspector had already built as hash maps.

Parsing was ~90% of native time at baseline and is ~48% now. The remaining
wall-clock budget is roughly: parse 1,843 ms, node-side JSON boundary and
output write ~1,350 ms, other native work ~1,200 ms, analyze 807 ms — so the
next candidates are the per-item `JSON.parse` at the napi boundary (the Rust
side `serde_json`-serialises each component, dependency and export into a
string that JS immediately parses) and the remaining serial inspector visit.
