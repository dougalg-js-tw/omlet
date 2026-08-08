#!/usr/bin/env node
/**
 * Benchmark harness for `omlet analyze`.
 *
 * Measures end-to-end wall clock of `omlet analyze --dry-run` against a fixture
 * repo, and records a correctness fingerprint from the emitted omlet.json so we
 * can prove an optimisation is non-breaking as well as faster.
 *
 * Usage:
 *   node scripts/bench/bench.mjs --repo <path> [--runs 5] [--warmup 1]
 *                               [--label name] [--out results.json]
 */

import { spawnSync } from "node:child_process";
import { readFileSync, writeFileSync, existsSync, rmSync, mkdirSync } from "node:fs";
import { dirname, resolve, join } from "node:path";
import { fileURLToPath } from "node:url";

const __dirname = dirname(fileURLToPath(import.meta.url));
const CLI_ROOT = resolve(__dirname, "../..");
const CLI_ENTRY = join(CLI_ROOT, "dist/node-src/cli.js");

function parseArgs(argv) {
    const out = { runs: 5, warmup: 1, label: "unlabelled", out: null, repo: null, include: null };
    for (let i = 0; i < argv.length; i++) {
        const a = argv[i];
        const next = () => argv[++i];
        if (a === "--repo") out.repo = resolve(next());
        else if (a === "--runs") out.runs = Number(next());
        else if (a === "--warmup") out.warmup = Number(next());
        else if (a === "--label") out.label = next();
        else if (a === "--out") out.out = resolve(next());
        else if (a === "--include") out.include = next();
        else throw new Error(`Unknown argument: ${a}`);
    }
    if (!out.repo) throw new Error("--repo is required");
    return out;
}

function stats(xs) {
    const s = [...xs].sort((a, b) => a - b);
    const n = s.length;
    const mean = s.reduce((a, b) => a + b, 0) / n;
    const variance = s.reduce((a, b) => a + (b - mean) ** 2, 0) / n;
    const median = n % 2 ? s[(n - 1) / 2] : (s[n / 2 - 1] + s[n / 2]) / 2;
    return {
        min: s[0],
        max: s[n - 1],
        mean: Number(mean.toFixed(1)),
        median: Number(median.toFixed(1)),
        stddev: Number(Math.sqrt(variance).toFixed(1)),
        runs: s.map(x => Number(x.toFixed(1))),
    };
}

function runOnce(opts) {
    const outputPath = join(opts.repo, "omlet.out.json");
    // Remove any previous output so we never read a stale fingerprint.
    if (existsSync(outputPath)) rmSync(outputPath);

    const args = [CLI_ENTRY, "analyze", "--dry-run", "--no-color"];
    if (opts.include) args.push("--include", opts.include);

    const t0 = process.hrtime.bigint();
    const res = spawnSync(process.execPath, args, {
        cwd: opts.repo,
        encoding: "utf8",
        env: {
            ...process.env,
            NO_COLOR: "1",
            CI: "1",
            // Required at import time even for --dry-run; never contacted in dry-run.
            OMLET_BASE_URL: process.env.OMLET_BASE_URL ?? "http://localhost:9999",
        },
        maxBuffer: 512 * 1024 * 1024,
    });
    const t1 = process.hrtime.bigint();
    const wallMs = Number(t1 - t0) / 1e6;

    if (res.status !== 0) {
        throw new Error(
            `analyze exited ${res.status}\n--- stdout ---\n${res.stdout?.slice(-4000)}\n--- stderr ---\n${res.stderr?.slice(-4000)}`
        );
    }

    let fingerprint = null;
    let phases = null;
    if (existsSync(outputPath)) {
        const json = JSON.parse(readFileSync(outputPath, "utf8"));
        const m = json.meta ?? {};
        // Correctness fingerprint: must not change when we optimise.
        fingerprint = {
            num_of_modules: m.num_of_modules ?? null,
            num_of_components: m.num_of_components ?? null,
            num_of_exports: m.num_of_exports ?? null,
            num_of_dependencies: m.num_of_dependencies ?? null,
            num_of_deltas: m.num_of_deltas ?? null,
            components_len: json.components?.length ?? null,
            exports_len: json.exports?.length ?? null,
            parser_errors_len: json.parser_errors?.length ?? null,
            invalid_dependencies_len: json.invalid_dependencies?.length ?? null,
        };
        phases = {
            total: m.duration_msec ?? null,
            parse: m.parse_duration_msec ?? null,
            analyze: m.analyze_duration_msec ?? null,
            date_extraction: m.date_extraction_msec ?? null,
            peak_rss: m.mem_usages?.after_analyze_rss ?? null,
        };
    }

    return { wallMs, fingerprint, phases, stdout: res.stdout, stderr: res.stderr };
}

const opts = parseArgs(process.argv.slice(2));

if (!existsSync(CLI_ENTRY)) {
    throw new Error(`CLI not built: ${CLI_ENTRY} missing. Run the release build first.`);
}

console.log(`=== omlet analyze benchmark ===`);
console.log(`label   : ${opts.label}`);
console.log(`repo    : ${opts.repo}`);
console.log(`warmup  : ${opts.warmup}   runs: ${opts.runs}`);
console.log("");

for (let i = 0; i < opts.warmup; i++) {
    const r = runOnce(opts);
    console.log(`  warmup ${i + 1}: ${r.wallMs.toFixed(0)} ms`);
}

const wall = [];
const phaseSamples = { total: [], parse: [], analyze: [], date_extraction: [] };
let fingerprint = null;
let peakRss = null;
const fingerprintsSeen = new Set();

for (let i = 0; i < opts.runs; i++) {
    const r = runOnce(opts);
    wall.push(r.wallMs);
    if (r.phases) {
        for (const k of Object.keys(phaseSamples)) {
            if (r.phases[k] != null) phaseSamples[k].push(r.phases[k]);
        }
        peakRss = r.phases.peak_rss;
    }
    if (r.fingerprint) {
        fingerprint = r.fingerprint;
        fingerprintsSeen.add(JSON.stringify(r.fingerprint));
    }
    console.log(
        `  run ${i + 1}: wall ${r.wallMs.toFixed(0)} ms  native ${r.phases?.total ?? "?"} ` +
        `(parse ${r.phases?.parse ?? "?"} / analyze ${r.phases?.analyze ?? "?"}) ms`
    );
}

const result = {
    label: opts.label,
    repo: opts.repo,
    include: opts.include,
    git_commit: spawnSync("git", ["rev-parse", "--short", "HEAD"], {
        cwd: CLI_ROOT, encoding: "utf8",
    }).stdout.trim(),
    node_version: process.version,
    wall_ms: stats(wall),
    phases_ms: Object.fromEntries(
        Object.entries(phaseSamples)
            .filter(([, v]) => v.length)
            .map(([k, v]) => [k, stats(v)])
    ),
    peak_rss_bytes: peakRss,
    fingerprint,
    fingerprint_stable: fingerprintsSeen.size <= 1,
};

console.log("");
console.log(`wall clock : min ${result.wall_ms.min.toFixed(0)}  median ${result.wall_ms.median}  mean ${result.wall_ms.mean}  stddev ${result.wall_ms.stddev} ms`);
for (const [k, v] of Object.entries(result.phases_ms)) {
    console.log(`  ${k.padEnd(16)}: median ${v.median} ms  (min ${v.min})`);
}
console.log(`peak rss   : ${peakRss ? (peakRss / 1024 / 1024).toFixed(0) + " MiB" : "?"}`);
console.log(`fingerprint: ${JSON.stringify(fingerprint)}`);
console.log(`fingerprint stable across runs: ${result.fingerprint_stable}`);
if (!result.fingerprint_stable) {
    console.log("WARNING: fingerprint varied between runs — analyze output is not deterministic!");
}

if (opts.out) {
    mkdirSync(dirname(opts.out), { recursive: true });
    writeFileSync(opts.out, JSON.stringify(result, null, 2));
    console.log(`\nwrote ${opts.out}`);
}
