# Omlet vs. Datadog

Prepared for the Jetstar (Qantas Group) tooling review. The question this document answers is not "static or runtime?" but the build-vs-buy one:

> **If we write our own static-analysis scripts to gather component names, usages, props and prop values, and use Datadog as the aggregation, storage and visualisation layer — how much of Omlet is actually impossible to build?**

All Datadog claims come from Datadog's own documentation and pricing pages, accessed **10 August 2026**. All Omlet claims are cited to this repository (`path:line`) or to in-repo docs. See [Sources](#sources) and [Not verified](#not-verified).

Companion document: [Omlet tooling review](./omlet-tooling-review.md) (the security/procurement questionnaire).

> **Note on the spike.** Jetstar already has a technical spike — a custom oxc-based React analyzer at `tools/02-oxc` — which is one concrete implementation of the "custom scripts + Datadog" plan. **That code was not available on disk in this workspace**, so every statement about it below is derived from its design specification, cross-checked against Omlet's actual source. Statements about the spike are marked as **inferred from the spec**; statements about Omlet are cited to `path:line`. Anything about the spike should be confirmed against the code before it is relied on.

## Verdict

Very little about Omlet's *data* is impossible on Datadog — anything our script can compute, Datadog can store — and the two objections most people reach for are both wrong. Datadog **can** accept backdated points: Historical Metrics Ingestion is a self-serve per-metric toggle that accepts timestamps "older than one hour from the time of submission, but no older than your total metric retention period (default of 15 months)", so git-history backfill into Datadog is feasible. What survives scrutiny is a shorter list: **history is capped at ~15 months** across metrics and logs alike, where self-hosted Omlet retains snapshots indefinitely and can backfill as far as git goes; **arbitrary-depth dependency traversal and graph visualisation cannot be expressed or rendered** (DDSQL has JOINs, self-joins and window functions but no recursive CTEs, its data directory does not expose Software Catalog custom entities, and Topology Map accepts only Service Map / Data Streams / Network Path); and **absence is not a first-class fact** — `fill(last)` is capped at 600 seconds, `default_zero()` conflates "zero usages" with "deleted", monitors "must be able to evaluate data before alerting on missing data", and tag values vanish from the tag search field after 28 hours. Everything else — inventory, usage counts, prop presence, prop-value distributions, per-project adoption, dead-component and unused-prop lists — is bucket 3, and **the entire delta is the scanner**. Measured against the existing spike, that delta is a bounded pile of engineering, and the single decisive gap is that **the spike's IR has no definition side**: it models imports and invocations but never enumerates the components a module *defines* or their *declared* props, so dead-component and unused-prop detection have no denominator. The good news — and this overturns the natural assumption — is that closing it does **not** require a type checker: Omlet performs zero type-level prop extraction (no `TsInterface`, no `TsTypeAlias`, no `propTypes` anywhere in its parser), doing the whole job from first-parameter destructuring and `props.x` member accesses, which is the same scope-level analysis the spike already does well.

## The logical frame

State the obvious out loud, because it collapses most of the question:

**Anything our script can compute, Datadog can store.** Datadog is a general-purpose timeseries, log and table store with a good query and dashboard layer. If our script can compute "`Button` from `@jetstarairways/jcl-buttons` has 38 usages across 12 files in project `dotcom` today", then `POST /api/v2/series` will accept it and a dashboard will chart it. So "impossible" cannot mean "Datadog can't hold this shape of data". It collapses to exactly two things:

1. **Things Datadog's query and visualisation layer cannot express** over data already stored — unbounded recursion, graph rendering, and absence.
2. **Hard platform limits** — retention.

Everything else is a question of *who writes the code* and *what it costs to store*. That is a build-vs-buy and a cardinality question, not an impossibility question.

**The distinction that matters most in this document**, and the one easiest to get wrong: *"Datadog cannot do X"* and *"our spike does not yet do X"* are completely different claims. The reviewer's question is about the first. Almost every gap between the spike and Omlet is the second. The two are separated into two tables below, deliberately.

## Why the runtime products aren't the comparison

The naive reading of "we already have Datadog" is "use RUM instead". That fails: RUM collects sessions, views, actions, resources, long tasks and errors, and its `data_collected` reference does not mention components at all; the React package `@datadog/browser-rum-react` documents error boundaries and router-based views, not component analytics; the one component-level API, `UNSTABLE_ReactComponentTracker`, is absent from `docs.datadoghq.com`, marked Experimental, requires hand-wrapping each component, and emits render *durations* retained 15 days. Session Replay records the DOM via rrweb, not the component tree, and its default `mask` privacy level strips the `data-*` attributes you would need to tag nodes. Code Security does statically analyse JSX (it ships `jsx-react` and `tsx-react` rulesets) but emits per-violation findings with no documented aggregation-to-metric path, and Software Catalog has no component or library entity kind. DORA, CI Visibility and Test Optimization measure delivery, not adoption.

None of that is the argument any more, because the premise here is that **we** do the static analysis. From this point on, "Datadog" means "Datadog as a store, query engine and dashboard for data our own scanner produces".

## The three-bucket table

Bucket 1 = genuinely impossible or infeasible on Datadog. Bucket 2 = expressible, but economics or operations make it a bad idea. Bucket 3 = straightforward; the work is in the scanner, not in Datadog.

| Omlet capability | Bucket | Why | What it would take on Datadog |
| --- | --- | --- | --- |
| Adoption trend backfilled from git history within the last ~15 months (`--analyzed-at`, [scripts/backfill-history.sh](../cli/scripts/backfill-history.sh)) | **2** | **Possible.** Historical Metrics Ingestion accepts timestamps "no older than your total metric retention period (default of 15 months)". Self-serve toggle. But: counts, rates and gauges only — **not distributions**; enabled per metric name or namespace prefix; points older than 30 days carry "over 14 hours latency"; and billed as indexed custom metrics. | Enable the toggle per metric, run the git-replay job, accept the ingestion latency. Genuinely workable. |
| Adoption trend longer than ~15 months | **1** | Metric retention is 15 months by default and Historical Metrics Ingestion is bounded by it. Logs are no better: Flex Logs retention tops out at 15 months. | Nothing queryable. Log Archives to a Jetstar-owned bucket keep raw JSON indefinitely, but Rehydration is a manual, billed ($0.10 per compressed GB scanned) index-into-a-window operation — not a chart. |
| "Which components existed last year and are gone now?" — absence as a queryable fact | **1** | `fill(last)` has a documented maximum gap of 600 seconds, so a discontinued series simply ends; `default_zero()` makes "zero usages" and "deleted" indistinguishable; monitors "must be able to evaluate data before alerting on missing data"; and **"Tag values are retained in the Tag search field for 28 hours"**, so a removed component's tag stops being selectable in filters within a day even though 15 months of its data remain. | Emit explicit zeros forever for every component that ever existed (a growing cardinality bill), or answer the question in the scanner and push the answer as its own metric. The latter works — but the question is then not a Datadog query. |
| Arbitrary-depth dependency traversal — "what breaks if I change `Button`" ([webapp/src/backend/service/component/graphUtils.ts:85-98](../webapp/src/backend/service/component/graphUtils.ts)) | **1** for in-Datadog; **3** for the computation | DDSQL supports `FULL/INNER/LEFT/RIGHT JOIN`, `USING`, self-joins and window functions, but recursive CTEs are not documented. Fixed-depth hops are expressible by hand-unrolling N self-joins; unbounded closure is not. Reference-table joins are single-hop lookups, not traversals. | Store edges as logs; compute the closure in our own code (Omlet does exactly this — 98 lines of in-memory DFS, *not* a database feature). But then the interesting query is not a Datadog query, and you need somewhere to show it. |
| Interactive dependency-graph *visualisation* | **1** | The Topology Map widget's only data sources are Service Map, Data Streams and Network Path. No node-link widget accepts custom data. Software Catalog does render a dependency graph and does model `dependsOn` / `partOf` relationships on custom entity kinds — but its multi-hop traversal behaviour, entity-count limits and pricing are all undocumented, and DDSQL's data directory does not expose custom catalog entities as tables. | Build a separate UI, or accept a table of parent/child pairs instead of a graph. Software Catalog is the one avenue worth a spike — see [Not verified](#not-verified). |
| Prop-value distributions at full fidelity (`variant=brand` ×8 etc.) | **2** | Expressible as tags, but `component × prop × value` measured 1,730 distinct series in **one** repo. At ~10 repos and $5 per 100 indexed custom metrics/month that is **~$865/month**; as a DISTRIBUTION, ×5 → ~$4,300/month. | Push as logs instead (~$1/month at this volume) and lose native timeseries charting, or use Metrics without Limits™ and lose the dimensions you wanted. |
| Per-call-site drill-down with file path and line number | **2** | 1,215 call sites in one repo; ~12,000 across ten. Trivially expressible as log events (1 MB max, 2,048 attributes, 100 tags, 50-char attribute keys). Two catches: logs have **no** historical-ingestion equivalent, so the 18h/7-day window is hard; and file paths survive tagging only partly — forward slashes and periods are preserved but spaces and backslashes become underscores. | A log pipeline plus a saved Log Explorer query. Ergonomically worse than Omlet's component page, but cheap. |
| High-cardinality `host` tag pollution from CI runners | **2** | "A custom metric is identified by a unique combination of a metric's name and tag values (including the host tag)." Ephemeral runners multiply every series by the number of runners. | Pin the `host` tag deliberately in the submission payload. Easy once known; expensive if missed. |
| Component inventory per repo (name, package, path, git created/updated dates) | **3** | Flat tagged records. | Scanner work. |
| Usage counts per component, per project | **3** | One gauge, tagged `component` + `project`. 356 series in one repo. | Scanner work. |
| Design-system adoption %, per project, over time | **3** | A ratio of two gauges; Datadog's formula editor handles it. | Scanner work — plus the tag/classification rules. |
| Dead-component list, unused-prop list | **3** | Set difference computed in the scanner and pushed as an explicit list or gauge. Datadog does not need to do the subtraction. | Scanner work. See the correctness warning below — this is where our measurements found Omlet itself failing. |
| Cross-repo component identity (`Button` in repo A ≡ `Button` in repo B) | **3** | Just a shared tag value. Datadog does not care how you derived it. | Scanner/pipeline work: the hard part is *deriving* identity, not storing it. Omlet does this in a ~310-line MongoDB aggregation ([models.ts:768-1080](../webapp/src/backend/service/component/models.ts)) joining `export_ids` across analyses. |
| Rule-based tags ("design system", "legacy", "deprecated") | **3** | Push the tag from the scanner. | Scanner work. Note Omlet's own tags are saved filter expressions re-evaluated server-side ([Tag.ts](../webapp/src/common/models/Tag.ts)) — but only against the **latest** snapshot ([workspace.ts:1066-1074](../webapp/src/backend/service/workspace/workspace.ts)), so historical points keep the tags they were written with. Datadog has the same limitation. Not a differentiator. |
| Ad-hoc filtering and charting (11 filter dimensions, breakdowns) | **3** | Datadog's dashboards, notebooks and DDSQL are a superset of Omlet's saved-charts page for anything expressible as tags. | Nothing — this is where Datadog is straightforwardly better. |
| Alerting on adoption regressions | **3** → **better than Omlet** | Datadog monitors. Omlet has no alerting at all. | Nothing. A genuine Datadog win. |
| SSO, MFA, RBAC, audit logging on the analytics UI | **3** → **much better than Omlet** | Inherited from the Datadog account. | Nothing. See [Governance](#the-governance-trade-off). |

## What is genuinely impossible, and why

Three items. The list is short, and I am not padding it. **First, two things that are commonly assumed impossible and are not** — stating these plainly matters more than lengthening the list:

- **Backdating works.** *"Enabling Historical Metrics Ingestion allows you to collect custom metric values with timestamps older than one hour from the time of submission, but no older than your total metric retention period (default of 15 months)."* It is a self-serve toggle on the Metrics Summary page, per metric name or namespace prefix, with bulk configuration. So the git-replay backfill that [scripts/backfill-history.sh](../cli/scripts/backfill-history.sh) performs **can** be pointed at Datadog. Caveats: counts, rates and gauges only — *"Historical Metrics Ingestion is not available for distribution metrics"*; points older than 30 days incur *"over 14 hours latency"*; and they bill as indexed custom metrics. Without the toggle, the default window is one hour (metrics) or 18 hours (logs, 7 days in Preview).
- **Joins work.** DDSQL supports `FULL`, `INNER`, `LEFT` and `RIGHT JOIN` plus `USING`, self-joins, and window functions (`OVER`, `PARTITION BY`), over `dd.logs()`, `dd.metrics_scalar()` and `dd.metrics_timeseries()`. Reference Tables can be joined to metrics at query time. This is a more capable query layer than "metrics and tags" suggests.

Now the three that survive:

**1. History beyond ~15 months.** Metric retention is 15 months by default, and Historical Metrics Ingestion is explicitly bounded by it — so backfill and retention are the same ceiling, not two independent ones. Logs are no better: Flex Logs retention tops out at 15 months. Reference Tables and Software Catalog metadata are *"Retained for the duration of the account"*, and Log Archives land in a Jetstar-owned bucket where raw JSON can be kept forever — but none of those is a queryable timeseries, and Rehydration is a manual, billed operation at *"$0.10 per compressed GB of log data scanned"*. Self-hosted Omlet keeps one snapshot per scan in Jetstar's own MongoDB for as long as Jetstar keeps the volume, and can backfill as far as git history reaches. If the design-system programme is expected to show a three-year trend, Datadog cannot hold it. If an 15-month rolling window is acceptable, this objection evaporates. Note the docs say *"default of 15 months"*, which implies it may be negotiable — unverified.

**2. Arbitrary-depth graph traversal and graph visualisation.** Two halves, and precision matters because the naive version of this claim is wrong. Joins and self-joins mean "what directly uses `Button`", and even "what uses something that uses `Button`", *are* expressible — a fixed-depth traversal can be hand-unrolled as N self-joins. What is not documented is `WITH RECURSIVE`, so **unbounded transitive closure is not expressible**. Reference-table joins are single-hop lookups, not traversals. On the rendering side, Topology Map — the only node-link widget — accepts only Service Map, Data Streams and Network Path, so **component edges cannot be drawn as a graph** even if stored. Software Catalog is the one genuine avenue: it models `dependsOn`, `partOf` and `componentOf` relationships, supports custom entity kinds created via API/Terraform, and does render a dependency graph — but its multi-hop behaviour, entity-count limits, batch-upsert semantics and pricing are all undocumented, and DDSQL's data directory does not expose custom catalog entities as tables. The honest qualifier throughout: Omlet's own traversal is 98 lines of ordinary in-memory DFS ([graphUtils.ts](../webapp/src/backend/service/component/graphUtils.ts)), not a database capability, so *computing* the closure is easy for us too. What you lose is that the answer cannot live in Datadog.

**3. Absence as a first-class fact.** This is the subtle one, and it is the only one of the three that strikes at what the design-system team is actually buying. Datadog expresses "no data"; it cannot express "deleted".

**Which Omlet capabilities this is about: dead components and unused props.** Unused props is one of the five questions the project README leads with — *"Which props are unused, and which values get passed in practice?"* ([`README.md:12`](../README.md)). Dead-component detection is the first advantage Omlet's own comparison claims over react-scanner, which *"doesn't detect components with zero usages"* ([`docs/faqs/omlet-vs-react-scanner.md:7`](./faqs/omlet-vs-react-scanner.md)).

**Why Omlet can answer them.** Each scan stores the complete *roster*, not just the events. `AnalyzerResult` carries `components` — every component found **defined**, not merely referenced ([analyzer/mod.rs:281-285](../cli/crates/core/src/analyzer/mod.rs)) — and each `Component` carries `props: AHashMap<String, PropDefinition>`, its **declared** props ([analyzer/mod.rs:131-145](../cli/crates/core/src/analyzer/mod.rs)). That roster is the denominator. "Zero usages" is therefore a **positively stated fact**: the component sits in the inventory with the number 0 beside it, and an unused prop is one that appears in `props` but at no call site.

**From a design-system owner's chair,** three states have to stay distinct:

| State | What you do about it |
| --- | --- |
| (a) Exists, is used | Leave alone. |
| (b) **Exists, nobody uses it** | **Deprecation candidate — this is the list you actually want.** |
| (c) No longer exists | Already removed; stop tracking it. |

Omlet separates all three. **Datadog collapses (b) into (c)** — and (b) is the answer the programme is being run to get. Concretely, if you emit `component.usages{component:Button}`:

- `fill(last)` carries a last-known value forward, but its gap parameter has a **default of 300 seconds and a maximum of 600 seconds**, so a series that stops being submitted simply ends. A component removed from the codebase does not visibly persist as zero — and neither does one that merely fell to zero usages.
- `default_zero()` fills gaps with zero — which makes "this component has zero usages" and "this component no longer exists" indistinguishable. So does the alternative of emitting an explicit `0`.
- Monitors cannot alert on something that never reported: *"The monitor must be able to evaluate data before alerting on missing data."* So "a component that should exist but doesn't" is not alertable.
- Worst for interactive use: *"Tag values are retained in the Tag search field for 28 hours. Values not submitted in the past 28 hours do not appear as search options, even if they remain visible in the metric details side panel."* A component deleted yesterday drops out of filter autocomplete within a day, while 15 months of its history sits in the store — so a deprecation dashboard quietly stops offering you the very components you are mid-way through retiring.

**Unused props are harder still.** "`variant` is declared but nobody has ever passed it" needs the declared-prop roster as its denominator. A prop that was never passed generates no events at all, so there is no series to query and nothing for a filter to autocomplete — the fact only exists if the scanner asserts it.

Note this is the **same problem as gap H1 below, one layer up**: H1 is the scanner having no definition side, this is the store having no way to hold one. Both reduce to needing a roster of what *should* exist. Closing H1 lets you *compute* the answer; it still does not let you *ask Datadog the question*.

The workaround is real but ugly: the scanner keeps a manifest of the previous scan's universe and emits explicit zeros for everything that vanished, forever — which grows cardinality monotonically, and still leaves (b) and (c) looking alike unless you add a second metric to distinguish them. Or you compute "unused" in the scanner and push the answer as its own metric, in which case the question is no longer a Datadog query and Datadog is a chart renderer over a verdict computed in code you maintain.

Everything else that looks impossible turns out to be cardinality cost (bucket 2) or scanner work (bucket 3).

## The spike vs. Omlet: what is unbuilt, not impossible

The `tools/02-oxc` spike is the concrete baseline for "custom scripts + Datadog". Its pipeline — oxc `parseSync` → `@typescript-eslint/scope-manager` → `extractImports`/`walkAST` → prop resolution → `ReactModuleIR { filepath, bindings, invocations }` — already does real work: scope-accurate identifier resolution, a mutation guard that downgrades a value to `Unknown` if any write reference exists, nested-spread pseudo-keys, and precomputed newline offsets for binary-searched line/column. None of that is trivial and none of it needs redoing.

**Everything in this table is a spike-scope limitation, not a Datadog limitation.** Difficulty ratings are my judgement; the Omlet citations are read from source.

| # | Gap | Holds? | What Omlet does instead | Difficulty to close |
| --- | --- | --- | --- | --- |
| **H1** | **No definition side.** The IR has `bindings` (imports) and `invocations` (usages) but never enumerates components *defined* in a module, nor their *declared* props. No denominator, so no dead-component and no unused-prop detection. | **Yes — decisive** | `AnalyzerResult { components, exports }` ([analyzer/mod.rs:281-285](../cli/crates/core/src/analyzer/mod.rs)); each `Component` carries `props: AHashMap<String, PropDefinition>` ([analyzer/mod.rs:131-145](../cli/crates/core/src/analyzer/mod.rs)) | **Split.** Declared props: **moderate**, and far cheaper than assumed — see below. Component enumeration: **hard**, because it needs export resolution plus JSX type inference. |
| **H2** | **No module resolution.** `resolvedSource` is the raw specifier. Bare specifiers (`@jetstarairways/jcl-buttons`) are canonical, so **the headline design-system-adoption use case genuinely works today**. Relative specifiers (`../components/Button` vs `./Button`) are not, so internal-component identity fragments. | **Yes** | 874-line resolver: tsconfig `paths` incl. inherited `baseUrl`, bundler aliases, `package.json` `exports`, workspace resolution ([module_resolver.rs](../cli/crates/core/src/module_resolver.rs), [projectUtils.ts:305-336](../cli/node-src/projectUtils/projectUtils.ts)) | **Moderate** for relative-path canonicalisation (resolve to a repo-relative real path — this alone fixes most of it). **Hard** for full parity; but note Omlet mis-resolves this repo's `@/*` alias, so parity with Omlet is not the same as correctness. |
| **H3** | **No enclosing-component attribution.** Invocations record `filepath`, not the containing component, so the graph is file→component, and "what breaks if I change `Button`" degrades to file-level blast radius. | **Yes** | `Dependency { from: DependencyNode, to: DependencyNode }` is component→component ([analyzer/mod.rs:101-109](../cli/crates/core/src/analyzer/mod.rs)); 946 such edges measured | **Easy.** Track the enclosing function/class declaration during `walkAST` and attach it to each invocation. |
| **H4** | **Usage semantics differ.** The spike emits one invocation per JSX opening element — **instances**. Omlet counts **unique parent components**. | **Yes** | `Usage` hashes on span ignoring props ([inspector.rs:355-362](../cli/crates/core/src/parser/inspector.rs)); analytics counts distinct parents ([aggregations.ts:390-415](../webapp/src/backend/service/component/aggregations.ts)); documented at [omlet-vs-react-scanner.md:124-127](./faqs/omlet-vs-react-scanner.md) | **Trivial** to compute either — but a **real trap**: the same repo measured 1,215 call sites vs 946 edges, so instance counts run ~28% higher. Any side-by-side or migration will show different numbers for identical code. Pick one definition and document it. |
| **H5** | **Tracked-modules filter narrows scope.** `matchesTrackedModule` records only configured patterns. | **Yes** | Analyzes everything, tagging internal vs external ([`isInternal`](../webapp/src/backend/service/component/models.ts) on `ComponentDoc`); 196 external components detected in the measured scan | **Easy** to widen (drop the filter), but it changes the cost profile: scanning everything is what produces "most-used non-design-system components", a stated Omlet use case ([README.md:9-13](../README.md)). |
| **H6** | **Parity points, stated fairly.** Template literals → `Unknown`. | **Parity, near enough** | Omlet returns a bare `TemplateLiteral` marker — `Expr::Tpl(_) => Some(Self::TemplateLiteral)` ([inspector.rs:298](../cli/crates/core/src/parser/inspector.rs)) — recording *that* it was a template literal but discarding the interpolated value. 26 occurrences measured. | **Trivial** (one node-type check) if the distinction is wanted. The mutation guard is arguably **more principled than Omlet**, which has no equivalent. `SourceLocation` everywhere is parity. |
| **H7** | **No git-history backfill.** Single-snapshot. | **Yes** | 322-line `--analyzed-at` replay ([scripts/backfill-history.sh](../cli/scripts/backfill-history.sh)) | **Easy** — a loop over `git checkout` — and this is where it connects to Datadog: Historical Metrics Ingestion accepts backdated points, but only within the 15-month retention window, so **there is little point replaying further back than 15 months** if Datadog is the store. The two findings cancel each other out. |

### H1 in detail, because the cost hypothesis was wrong

The natural assumption is that extracting *declared* props needs type-level analysis — resolving a prop type that may be imported, extended, intersected or generic. **Omlet does not do that at all.** There are **zero** occurrences of `TsInterface`, `TsTypeAlias` or `propTypes` in Omlet's parser and analyzer; the only `TsTypeAssertion` handling exists to *unwrap* `x as T`. `PropDefinitionFinder` ([inspector.rs:624-760](../cli/crates/core/src/parser/inspector.rs)) is purely syntactic and works in three ways:

1. Take the **first parameter** of the component function (fn decl, fn expr, or arrow).
2. If it is an **object destructuring pattern**, the destructured keys are the props, and `ObjectPatternProp::Assign` supplies defaults — so `{ size = "small" }` yields prop `size` with default `"small"`.
3. If it is a **plain identifier** (`props`) or has a **rest element**, walk the body for `props.foo` member expressions ([inspector.rs:781-819](../cli/crates/core/src/parser/inspector.rs)) and `const { a, b } = props` declarators ([inspector.rs:764-779](../cli/crates/core/src/parser/inspector.rs)).

That is scope-and-pattern analysis — precisely the class of work the spike's `@typescript-eslint/scope-manager` integration, `resolveVariableValue` and `trackVariableAsBinding` already perform. **Rebuilding it is moderate, not large.** Two consequences worth stating:

- **It works well in practice.** In the measured repo, 230 of 289 internal components had at least one prop detected; only 59 had none. 57 of 767 prop definitions carried a captured default.
- **The denominator is syntactic, not the TypeScript interface.** A component typed `React.FC<ButtonProps>` that forwards props without destructuring or member-accessing them yields **no** detected props in Omlet. So the "unused props" figure is measured against "props the component visibly touches", not "props the type declares". A spike built on the TS compiler API could in principle be *more* accurate here than Omlet.

The genuinely hard half of H1 is not props but **component enumeration**: deciding which exported symbols are components at all. Omlet answers it with `is_component`, a recursive walk over a 13-variant `InferredType` lattice asking "does this symbol's inferred type eventually return JSX", threaded through unions, class superclasses, return types and member access ([analyzer/mod.rs:1503-1541](../cli/crates/core/src/analyzer/mod.rs), [inspector.rs:885-904](../cli/crates/core/src/parser/inspector.rs)), plus HOC unwrapping via synthetic stub modules ([analyzer/mod.rs:293-363](../cli/crates/core/src/analyzer/mod.rs)) and re-export chain resolution ([analyzer/mod.rs:395-541](../cli/crates/core/src/analyzer/mod.rs)). That is the real work. On a 98%-TypeScript codebase, the TS compiler API supplies much of it — which is the strategic argument for the spike over a from-scratch rebuild.

### One limitation that binds both tools equally

Of 3,918 prop usages recorded in the measured repo, only **1,427 (36%) are literal scalars** (String 1,244, Number 115, Bool 68). The rest are `Identifier` 796, `JSXElement` 686 (mostly `children`), `Expression` 314, `Member` 275, `Object` 109, `Spread` 77, `Function` 77, `Array` 31, `TemplateLiteral` 26. **Prop-value analytics is inherently about a third of call sites**, for Omlet and the spike alike. Any expectation set with the design-system team should say so.

## The scanner: what Omlet actually does

Reference material for the gap analysis above — what a scanner has to get right, and how hard each part is. Difficulty here is rated against a **from-scratch** script; where the spike already has the machinery, the [spike table](#the-spike-vs-omlet-what-is-unbuilt-not-impossible) gives the smaller number.

**The single most important finding first, because it cuts against Omlet.** The target codebase is overwhelmingly TypeScript — the Jetstar `dotcom` repo has 593 `.tsx` + 286 `.ts` files against 14 `.js`/`.jsx` (1.6%). That matters enormously, because the **TypeScript compiler API already solves most of Omlet's hardest code**: it resolves `tsconfig` `paths`, follows re-export chains via `getAliasedSymbol()`, and gives you types that identify `ForwardRefExoticComponent` and `StyledComponent` without hand-written stubs. A script built on `ts-morph` or the compiler API inherits all of that for free. Omlet wrote its own resolver in Rust for speed and to work on untyped JS — a constraint Jetstar largely does not have.

**And Omlet demonstrably gets this wrong on this very repo.** The local dry-run reports 147 invalid dependencies, of which **104 are unresolved `@/*` imports** (`@/components` ×47, `@/widgets` ×35, `@/template` ×18, `@/ui` ×4). But `@/*` → `./src/*` *is* declared in the repo's `tsconfig.json` — it just arrives through `extends: "@internal/tsconfig/next.json"`, the inherited-`paths` case the CLI tries to handle at [projectUtils.ts:305-336](../cli/node-src/projectUtils/projectUtils.ts). The consequence is that Omlet invented 114 phantom "external" components under `@/components`, `@/widgets`, `@/template`, `@/ui` and `@/libs`, duplicating **108 component names** that also exist as internal components. `tsc` would have resolved every one of them correctly.

That misresolution inflates Omlet's own headline numbers:

| Measure (one Jetstar repo) | As Omlet reported it | After collapsing the alias duplicates |
| --- | --- | --- |
| Internal components with zero usages | 157 of 403 | **45 of 289** |
| Defined props never passed at any call site | 491 of 767 | **247 of 767** |

The normalised figures are the defensible ones. **The 3.5× error on dead-component detection is the real lesson of this document:** the value is not in the storage layer, it is in resolution correctness — and correctness is not guaranteed by buying Omlet either. It is fixable via `.omletrc` `aliases`/`exports` ([docs/cli/config-file/exports.md](./cli/config-file/exports.md)), which is precisely the ongoing tuning cost the docs warn about in [Ensure data accuracy](./cli/ensure-data-accuracy.md).

With that established, the inventory:

| What Omlet's analyzer does | Rebuild difficulty | Evidence |
| --- | --- | --- |
| **Component detection by JSX type inference, not a naming heuristic.** `is_component` asks "does this symbol's inferred type eventually return JSX", recursing through `Union`, `Class` (superclass), `Function` return types, `ReturnTypeOf`, `MemberOf`. `InferredType` is a 13-variant type lattice. | **Hard** from scratch; **moderate** on the TS compiler API, which supplies the types. Naive scripts use `/^[A-Z]/` on JSX names and are wrong on HOCs, dynamic components and re-exports. | [analyzer/mod.rs:1503-1541](../cli/crates/core/src/analyzer/mod.rs), [inspector.rs:885-904](../cli/crates/core/src/parser/inspector.rs) |
| **Re-export chain following through barrel files**, with named-export precedence over `export *`, member-property propagation (`Foo.Bar`), and circular-import detection. | **Hard** from scratch; **easy** via `getAliasedSymbol()`. Omlet's own bug report shows even a purpose-built implementation fails on nested conditional `exports` — the current branch is literally `fix-nested-exports`. | [analyzer/mod.rs:395-541](../cli/crates/core/src/analyzer/mod.rs), [cli/BUG_REPORT_nested_exports.md](../cli/BUG_REPORT_nested_exports.md) |
| **HOC / `forwardRef` / `memo` / `lazy` / `next/dynamic` unwrapping**, implemented by injecting synthetic stub modules so the generic tracer unwraps them naturally. Eight default modules including Preact and `@lit/react`. | **Moderate.** The trick is elegant but reproducible; the TS type checker gets much of it free on typed code. | [analyzer/mod.rs:293-363](../cli/crates/core/src/analyzer/mod.rs) |
| **styled-components support** via a 618-line synthetic module stubbing every HTML tag. | **Trivial but tedious.** | [analyzer/styled_components.rs](../cli/crates/core/src/analyzer/styled_components.rs) |
| **Module resolution**: `tsconfig` `paths` (including the inherited-`baseUrl` case), bundler aliases, `package.json` `exports`/`main` maps, and `.omletrc` overrides. | **Hard** from scratch; **mostly free** on the TS compiler API — and, per the measurement above, the compiler API would be *more* accurate here. | [module_resolver.rs](../cli/crates/core/src/module_resolver.rs) (874 lines), [projectUtils.ts:305-336](../cli/node-src/projectUtils/projectUtils.ts) |
| **Monorepo/workspace enumeration** for npm/Yarn `workspaces`, pnpm, Lerna, Bolt and Nx, each with its own config shape. | **Moderate.** Well-documented formats, straightforward but five separate code paths. | [projectUtils.ts:54-240](../cli/node-src/projectUtils/projectUtils.ts), [docs/faqs/monorepo-support.md](./faqs/monorepo-support.md) |
| **Cross-repo identity unification.** Each component carries `export_ids` — the alternate export identities it can be reached by (274 of 485 components have at least one). A consumer repo's *external* reference is joined to the defining repo's *internal* component across analyses. | **Moderate-to-hard**, and unavoidable: it is the whole cross-repo adoption story. `tsc` cannot do this for you because the two repos are separate programs. | [analyzer/mod.rs:132-145](../cli/crates/core/src/analyzer/mod.rs), [models.ts:768-1080](../webapp/src/backend/service/component/models.ts), `definitionId = "{package}:{pathHash}:{export}"` at [utils/src/lib.rs:52-54](../cli/crates/utils/src/lib.rs) |
| **Prop capture with typed values.** `PropValue` has 17 variants; non-literals are retained as their kind ("dynamic") rather than dropped. Spread props (`{...props}`) are recorded with an **empty name** and are *not* resolved to underlying prop names — a real limitation to inherit or improve on. | **Easy** (AST walk). | [inspector.rs:64-105](../cli/crates/core/src/parser/inspector.rs), [inspector.rs:343-350](../cli/crates/core/src/parser/inspector.rs) |
| **Usage semantics.** `Usage` hashes on span only, ignoring props; the analytics layer counts distinct **parent components**, not instances — 946 edges vs 1,215 call sites in the measured repo. | **Easy**, once you know the convention. | [inspector.rs:355-362](../cli/crates/core/src/parser/inspector.rs), [aggregations.ts:390-415](../webapp/src/backend/service/component/aggregations.ts), [docs/faqs/omlet-vs-react-scanner.md:124-127](./faqs/omlet-vs-react-scanner.md) |
| **Git-derived component created/updated dates**, 365-day window by default (`GIT_LIMIT`). | **Easy.** | [file_dates.rs](../cli/crates/cli/src/cli/file_dates.rs), [docs/cli/backfilling-historical-data.md](./cli/backfilling-historical-data.md) |
| **Historical replay** — checkout each past commit, re-scan, stamp the date. | **Easy** (322-line bash script) — but see bucket 1: **there is nowhere to put the output in Datadog.** | [scripts/backfill-history.sh](../cli/scripts/backfill-history.sh) |
| **The accumulated edge-case corpus**: 297 snapshot files, 39 analyzer tests, 53 package fixtures across 12 sample projects. 33 parser errors and 14 setup issues on the measured repo. | **This is the real moat.** Not one hard problem but hundreds of small ones, each found by someone hitting it. | `cli/crates/core/tests/snapshots/`, `cli/samples/` |

**Scale of the thing being rebuilt:** ~9,000 lines of Rust (excluding tests) plus ~5,000 lines of TypeScript in the CLI, plus the webapp's derived computations.

**Effort, from scratch and from the spike.** From nothing: a first script producing plausible per-repo numbers on the TS compiler API, **1-2 weeks**; something a design-system team would trust for inventory, usage counts and prop distributions, **4-8 weeks**; adding cross-repo identity, monorepo enumeration, explicit-zero handling and the Datadog pipeline, **3-5 months** total. **From the spike, which already holds the parse, scope, invocation and prop-value layers, the estimate is 6-12 weeks** — see the [options table](#cost-and-effort-comparison). Either way there is a standing maintenance cost each time a repo adopts a new bundler, alias scheme or `exports` shape. These are estimates. The 14,000-line and 297-snapshot counts *are* measured.

## The strongest hybrid: Omlet CLI as scanner, Datadog as backend

This is the option that dominates both alternatives and the review should consider it seriously.

`omlet analyze --dry-run` writes the complete per-repo analysis to `omlet.out.json` and uploads nothing ([docs/cli/commands/analyze.md:69-71](./cli/commands/analyze.md)). The artifact is not committed — it is gitignored at [cli/.gitignore:9](../cli/.gitignore). The file contains `components` (with `props`, `dependencies`, per-call-site `usages` including prop names, typed values and line/column spans), `exports`, `alias_map`, `repository`, `meta`, `setup_issues`, `invalid_dependencies` and `parser_errors`. In the measured repo that is 4.54 MB of JSON for 485 components. MIT licence, so using it this way is unambiguously fine.

**What you gain:** the entire 14,000-line scanner, its 297 regression snapshots, and its type-inference and resolution machinery, for free — and you skip the Omlet webapp entirely, which is where every governance problem in the [tooling review](./omlet-tooling-review.md) lives. No new service to host, harden, patch or SSO-proxy. Datadog's dashboards, monitors and RBAC come for free.

**What you lose** — the webapp's derived computations, which the CLI's raw output does not contain and which you would have to reimplement in the pipeline:

- **Cross-repo identity unification.** The CLI scans one repo at a time; the ~310-line aggregation at [models.ts:768-1080](../webapp/src/backend/service/component/models.ts) joins `export_ids` across analyses to make `Button`-in-repo-A and `Button`-in-repo-B one entity. Evidence it matters: the measured single-repo scan lists `@jetstarairways/jcl-core` among its unresolved dependencies because the design-system repo was not in that scan.
- **Reverse dependencies.** The CLI emits forward `dependencies` only; `usingComponents` and `numOfUsages` are derived server-side.
- **Rule-based tags**, the historic snapshot index, and the unused-props computation.
- **The dependency-tree UI and component drill-down.** Per bucket 1, these cannot be rebuilt in Datadog.

**One critical caveat.** You must build the CLI from this repository, **not** `npx @omlet/cli`. The [tooling review](./omlet-tooling-review.md) establishes that the published `@omlet/cli@2.2.0` carries a hardcoded Sentry DSN pointing at Zeplin's US tenant, machine-ID-keyed product analytics, and a default upload target of `https://feta.omlet.dev`. The open-source tree has zero egress beyond the configured base URL. A CI job running `npx @omlet/cli analyze --dry-run` would still phone home.

**Assessment:** this is the right shape *if* the scanner is the bottleneck. It gets ~80% of Omlet's value for a pipeline-integration effort of perhaps **2-4 weeks**, and it eliminates the self-hosting governance problems. Because Historical Metrics Ingestion exists, the git-replay backfill still works — up to 15 months. It does **not** escape the three bucket-1 limits: the ~15-month ceiling, no graph traversal or visualisation, and absence semantics.

**But it now competes with the spike, and the spike has a real advantage.** Wrapping Omlet's CLI means forking an unmaintained upstream (3 commits, 0 releases, no `SECURITY.md`) and inheriting its semantics wholesale — including the `@/*` mis-resolution measured below and the instances-vs-unique-parents convention. Extending the spike means Jetstar owns code its engineers wrote, shaped to its own IR, on a codebase that is 98% TypeScript where the compiler API does much of the heavy lifting. The trade is **battle-tested-but-orphaned versus smaller-but-owned**. The deciding question is narrow: how much does the 297-snapshot edge-case corpus actually matter for Jetstar's repos? On evidence from this very repo — where Omlet invented 114 phantom components — the answer is "less than it appears".

## Cost and effort comparison

**Datadog is incremental.** None of these SKUs is covered by an existing Infrastructure or APM subscription; per Datadog's allotments page, APM plans carry no custom-metric allotment at all. List prices, accessed 10 August 2026:

| SKU | Unit | Annual | On-demand |
| --- | --- | --- | --- |
| Custom Metrics (indexed) | per 100 metrics/month | $5 | $5 |
| Ingested Custom Metrics | per 100 metrics/month | $0.10 | $0.10 |
| Custom Events | per 100k events/month | $2 | $3 |
| Log ingestion | per ingested or scanned GB/month | $0.10 | — |
| Log indexing (15-day retention) | per million log events/month | $1.70 | $2.55 |
| Flex Storage (up to 15 months) | per million events stored/month | $0.05 | — |
| Log Rehydration | per compressed GB scanned | $0.10 | — |
| Infrastructure Pro / Enterprise | per host/month | $15 / $23 | $18 / $27 |

Measured cardinality from the local dry-run of **one** Jetstar repo, extrapolated linearly to ten frontend repos, gross of any free allotment:

| Tag combination | Series (1 repo) | Series (10 repos) | $/month |
| --- | --- | --- | --- |
| `project` only | 51 | ~500 | ~$25 |
| `component` × `project used in` | 356 | ~3,600 | ~$180 |
| `component` × `prop` | 767 | ~7,700 | ~$385 |
| `component` × `prop` × `value` | 1,730 | ~17,300 | **~$865** |

As a DISTRIBUTION or HISTOGRAM, multiply by five (Datadog's five default aggregations each count as a custom metric): the bottom row becomes ~86,500 series ≈ **$4,300/month**. Metrics without Limits™ can ingest all tags at $0.10/100 (~$17/month) and index only `project` (~$25/month) — cheap, but it discards the dimensions the design-system team wanted. Absorbing the bottom row inside the free allotment would need roughly 173 Pro hosts' worth of unused pool.

**The sane shape** is a handful of low-cardinality rollups as metrics — `omlet.adoption.pct` by `project` (~50 series ≈ **$2.50/month**), `omlet.components.total`, `omlet.components.unused` — with the full `{component × prop × value}` grid and the per-call-site detail pushed as **logs**. At ~12,000 call-site events per scan across ten repos, daily, that is ~360k events/month: **$0.61** indexing at $1.70/million plus roughly **$0.04** ingestion at $0.10/GB — call it **under $1/month**. Realistic Datadog storage cost for a well-designed pipeline: **$5-50/month**. That is genuinely cheap, and it is a real point in favour of this approach.

Two costing notes on backfill. Historical points *"are counted and billed as indexed custom metrics"*, but billing is the monthly average of **distinct series per hour**, so replaying 15 months of weekly history does not multiply the series count — it adds submission volume against the same series, in the month you submit. And historical ingestion is unavailable for distributions, so the backfilled series must be counts, rates or gauges. Datadog *"does not rate limit on data point/metric submission"*, so the replay itself is not throttled.

**Engineering effort is the dominant cost, and the spike changes the arithmetic.** All effort figures are judgement, not measurement; the code-size figures are measured.

| Option | Build from here | Ongoing | What you give up |
| --- | --- | --- | --- |
| **A. Extend the `tools/02-oxc` spike + Datadog** | **6-12 weeks.** H3 + H7 easy (~1 week combined); H2 relative-path canonicalisation moderate (~1-2 weeks); H1 declared props moderate (~2-3 weeks, no type checker needed); H1 component enumeration is the long pole (~3-6 weeks, cheaper on the TS compiler API given 98% TS) | Code Jetstar owns and understands; no service to run | Omlet's 297-snapshot edge-case corpus; the dependency-tree UI |
| **B. Omlet CLI (built from source) + Datadog** | **2-4 weeks** — pipeline only; the scanner is done | Forking an unmaintained upstream (3 commits, 0 releases, no `SECURITY.md`); pipeline maintenance; no service to run | Control of the IR; you inherit Omlet's semantics *and* its `@/*` mis-resolution until configured |
| **C. Self-hosted Omlet webapp (whole product)** | 2-4 weeks deploy **plus** the hardening prerequisites in the [tooling review](./omlet-tooling-review.md) | Own an unmaintained codebase *and* run Mongo, Redis, backups, patching and an SSO proxy | Datadog's SSO/MFA/RBAC/audit; adds a service to the estate |
| D. Custom scanner from scratch + Datadog | 3-5 months | As A | Superseded by A — the spike already exists |

Omlet's licence cost is $0 ([LICENSE](../LICENSE)) in every option. The cost is never the licence; it is scanner engineering (A), upstream ownership (B), or operational surface (C).

Note the honest asymmetry: **A and B converge on the same Datadog-side limits** (15-month history, no graph traversal or visualisation, absence semantics), so choosing between them is purely a scanner question. Only **C** escapes those limits, and it pays for them with the governance surface below.

## The governance trade-off

**Datadog wins this decisively, and the previous framing of this document missed it.** Self-hosting the Omlet webapp inherits, from the [tooling review](./omlet-tooling-review.md): **no native SSO and no MFA** (no SAML, OIDC, SCIM or LDAP anywhere in the codebase); an **ungated `/login/test` endpoint** that mints a valid session — a 365-day one with `?cli=true` — and is *not* gated by `ENABLE_TEST_USER=false`; **no roles** (every workspace member has write access); **no audit log** (events go to stdout only); **non-revocable** CLI tokens; **request bodies and client IPs written to stdout** in production; and an upstream that is effectively unmaintained. SSO is achievable only by fronting the app with an identity-aware proxy that also blocks `/login/test`.

A Datadog-based approach inherits all of this from the existing account: **SAML SSO** (SP- and IdP-initiated, with the option to disable other login methods entirely); **org-level MFA enforcement** via a "Require Multi-Factor Authentication" setting, with a "View users without MFA" report — noting it applies to email/password logins, since federated users' MFA is the IdP's job; **RBAC** with three built-in roles (Admin, Standard, Read Only), custom roles mappable from SAML attributes, and resource-level granular access control on dashboards and notebooks; and **Audit Trail**. And it adds **no new service to host, harden, patch or back up**. For a review whose questions 11 and 12 are precisely about SSO/MFA and maintenance health, this is a substantial and legitimate advantage.

Two qualifications, so the win is not overstated. Audit Trail must be explicitly enabled (Organization Settings → Audit Trail Settings) and its retention is capped: *"the default retention period for an audit trail event is 90 days. You can set the retention period to: 3, 7, 15, 30, or 90 days"* — versus 7 days if left disabled. Ninety days is far better than Omlet's zero, but it is not an archival audit record. And Audit Trail's price and billing unit are not published anywhere on Datadog's pricing pages, so it may be a paid add-on.

**The honest counterweight.** Omlet captures **JSX prop values verbatim**, with no truncation, hashing or allowlist ([inspector.rs:108-121](../cli/crates/core/src/parser/inspector.rs)). Pushing that into Datadog means component metadata and literal prop values — the measured repo's include `variant="brand"`, `size="small"`, `href` targets — **leave Jetstar infrastructure to a third-party SaaS**, where self-hosted Omlet keeps them entirely in-house. Datadog's **AP2 site (`ap2.datadoghq.com`)** satisfies Australian data residency, and note that "each site is completely independent, and you cannot share data across sites". But residency is not the same as never leaving: this converts a zero-egress deployment into a vendor data-processing relationship, with the DPA, egress review and prop-value sanitisation work that implies. A sanitising step in the pipeline (drop or hash string literals, keep only enum-like values) would mitigate it and is cheap to build.

So the trade is real in both directions: **Datadog buys identity and operational maturity at the price of data egress; self-hosted Omlet buys data sovereignty at the price of owning an unmaintained, SSO-less application.**

## Recommendation

Suitable for pasting into the questionnaire's "why not use that tool?" row:

**Recommended: option A — extend the `tools/02-oxc` spike, use Datadog as the backend.** The reasoning, briefly. Nothing that matters is impossible on Datadog except three bounded things (15-month history, graph traversal and visualisation, absence semantics), and options A and B hit those identically — so the choice is purely about the scanner. The spike already nails the headline use case, because design-system components arrive by bare package specifier and `resolvedSource` is canonical for those. The remaining gaps are enumerable and mostly small: enclosing-component attribution and git replay are easy, relative-path canonicalisation is moderate, and declared-prop extraction turns out to be moderate rather than large because Omlet does it with no type analysis whatsoever. Only component enumeration is genuinely hard, and a 98%-TypeScript estate lets the compiler API carry much of it. Against that, option B buys a battle-tested scanner at the price of forking an abandoned upstream and inheriting semantics that demonstrably mis-resolve this repo's own aliases; option C additionally adds a service with no SSO, no MFA, no roles, no audit log and an ungated login endpoint. Choose C only if a multi-year trend or the interactive dependency tree is judged essential — those are the two things Datadog genuinely cannot provide.

A sensible sequencing: close H3 and H7 first (cheap, and H7 unlocks up-to-15-months of backfilled trend immediately), then H2 relative-path canonicalisation, then H1's declared props, and treat H1's component enumeration as a separate decision once the cheaper wins are banked. Run one properly configured `.omletrc` Omlet scan alongside, purely as a correctness oracle for the spike's output — that is the highest-value use of Omlet here regardless of which option is chosen.

For the questionnaire's "why not use that tool?" row:

> Most of Omlet's data model *could* be reproduced by our own static-analysis scripts with Datadog as the store and dashboard — anything a script can compute, Datadog can store — so this was assessed as a genuine build-vs-buy option rather than dismissed, and two common objections turned out to be wrong: Datadog *can* accept backdated points (Historical Metrics Ingestion, self-serve, up to the 15-month retention period) and its DDSQL layer *does* support joins, self-joins and window functions. Three things remain genuinely impossible, per Datadog's own documentation: history beyond ~15 months, where a design-system adoption programme is a multi-year exercise and self-hosted Omlet retains snapshots indefinitely; arbitrary-depth dependency traversal and graph visualisation (no recursive CTEs, and the only node-link widget accepts Service Map, Data Streams and Network Path only); and absence as a queryable fact — `fill(last)` caps at 600 seconds, `default_zero()` cannot distinguish "zero usages" from "deleted", and tag values drop out of filter autocomplete after 28 hours, which directly undermines dead-component and unused-prop reporting. Everything else is scanner work, and the scanner is the real cost: ~14,000 lines of Rust and TypeScript implementing JSX type inference and module resolution, backed by 297 regression snapshots. Our own measurement on the Jetstar dotcom repo showed why that matters — an unresolved `tsconfig` path alias caused Omlet to invent 114 phantom components and overstate dead components by 3.5×, so resolution correctness, not storage, is what is actually being bought. Jetstar also already has a working oxc-based analyzer spike, so the build path is substantially de-risked: its remaining gaps against Omlet are enclosing-component attribution, relative-path canonicalisation, declared-prop extraction and component enumeration — an estimated 6-12 weeks, not a rewrite. **Recommended approach: extend the existing spike and push aggregates to Datadog, which inherits Datadog's SSO, MFA, RBAC and 90-day Audit Trail, adds no service to host or patch, and costs an estimated $5-50/month — accepting the 15-month history ceiling and that dependency-impact analysis and dead-component reporting are computed in the pipeline rather than queried in Datadog.** Use one properly configured Omlet scan as a correctness oracle for the spike's output. Deploy the self-hosted Omlet webapp only if a multi-year trend or the interactive dependency tree is judged essential, and only if the governance gaps (no SSO/MFA, ungated `/login/test`, no roles, no audit log) are remediated first.

## Sources

### This repository

- [`cli/crates/core/src/analyzer/mod.rs`](../cli/crates/core/src/analyzer/mod.rs) — `Component` (131-145), synthetic framework modules (293-363), `resolve_export_recursive` (395-541), `is_component` / `has_jsx` (1483-1541)
- [`cli/crates/core/src/parser/inspector.rs`](../cli/crates/core/src/parser/inspector.rs) — `PropValue` (64-105), verbatim literal capture (108-121), template literal discarded to a marker (298), `PropUsage` (317-321), spread handling (343-350), `Usage` (355-362), `PropDefinitionFinder` (624-760) and its `props.x` / `const {a} = props` visitors (764-819), `PropDefinition` (822-828), `InferredType` (885-904). **Zero occurrences of `TsInterface`, `TsTypeAlias` or `propTypes` in this file or `analyzer/mod.rs`** — verified by grep.
- [`cli/crates/core/src/module_resolver.rs`](../cli/crates/core/src/module_resolver.rs) — alias/export-map resolution
- [`cli/crates/core/src/analyzer/styled_components.rs`](../cli/crates/core/src/analyzer/styled_components.rs) — styled-components stub
- [`cli/crates/utils/src/lib.rs`](../cli/crates/utils/src/lib.rs) — `generate_definition_id` (52-54)
- [`cli/crates/cli/src/cli/file_dates.rs`](../cli/crates/cli/src/cli/file_dates.rs) — git-derived dates
- [`cli/node-src/projectUtils/projectUtils.ts`](../cli/node-src/projectUtils/projectUtils.ts) — workspace detection (54-240), tsconfig `paths` and inherited-`baseUrl` handling (305-336)
- [`cli/BUG_REPORT_nested_exports.md`](../cli/BUG_REPORT_nested_exports.md) — nested conditional `exports` crash
- [`cli/scripts/backfill-history.sh`](../cli/scripts/backfill-history.sh) — git-history replay
- [`cli/.gitignore`](../cli/.gitignore) — line 9, `omlet.out.json` is untracked
- `cli/crates/core/tests/snapshots/` (297 files), `cli/samples/` (12 projects, 53 `package.json`)
- [`webapp/src/backend/service/component/models.ts`](../webapp/src/backend/service/component/models.ts) — `ComponentDoc` (48-66), `createWorkspaceIndex` cross-repo reconciliation (768-1080), `HistoricComponentIndexDoc` (1169-1190), `recalculateTags` (1258-1312), `ComponentDependencyDoc` (1326-1335), `DependencyGraphDoc` (1392-1396)
- [`webapp/src/backend/service/component/graphUtils.ts`](../webapp/src/backend/service/component/graphUtils.ts) — `findSubgraph` transitive closure
- [`webapp/src/backend/service/component/aggregations.ts`](../webapp/src/backend/service/component/aggregations.ts) — usage-count grouping (390-444)
- [`webapp/src/backend/service/workspace/workspace.ts`](../webapp/src/backend/service/workspace/workspace.ts) — `updateAndRecalculateTags`, latest-snapshot-only (1066-1074)
- [`webapp/src/common/models/`](../webapp/src/common/models) — `Tag`, `FilterType`, `AnalysisType`, `AnalysisSubject`, `BreakdownType`
- [`webapp/src/backend/router/api.ts`](../webapp/src/backend/router/api.ts) — analytics REST endpoints (2233, 2355, 2454)
- [`LICENSE`](../LICENSE), [`README.md`](../README.md), [`webapp/docker-compose.yml`](../webapp/docker-compose.yml)
- In-repo docs: [analyze command](./cli/commands/analyze.md), [Ensure data accuracy](./cli/ensure-data-accuracy.md), [Exports configuration](./cli/config-file/exports.md), [Backfilling historical data](./cli/backfilling-historical-data.md), [Monorepo support](./faqs/monorepo-support.md), [Omlet vs. React Scanner](./faqs/omlet-vs-react-scanner.md), [How detection works](./faqs/how-detection-works.md), [Omlet tooling review](./omlet-tooling-review.md)

### Measured artifacts

- `cli/omlet.out.json` — local, **gitignored**, untracked `--dry-run` artifact for `jetstarairways/flock-static-sites` (dotcom): 1,058 modules, 485 components, 1,474 exports, 946 dependency edges, 1,215 call sites, 4.54 MB, 42 s wall clock. Source of every measured figure here.
- `/Users/dougal.graham/jetstar/flock-static-sites/dotcom` — file-type census (593 `.tsx`, 286 `.ts`, 13 `.js`, 1 `.jsx`) and `tsconfig.json` `paths`.

### Datadog, accessed 10 August 2026

- https://docs.datadoghq.com/metrics/custom_metrics/ — custom-metric identity; **"Metric timestamps cannot be more than ten minutes in the future or more than one hour in the past."**; metric-name limits
- https://docs.datadoghq.com/api/latest/metrics/submit-metrics/ — same timestamp window for v1 and v2; 500 KB uncompressed / 5 MB decompressed payload caps
- https://docs.datadoghq.com/logs/log_collection/ — **"Only log events with a timestamp up to 18h in the past can be submitted."**; 7-day Preview; 1 MB max event, 2,048 attributes, 100 tags
- https://docs.datadoghq.com/data_security/data_retention_periods/ — metrics **"Tags and values: 15 months"**; Reference Tables and service metadata "Retained for the duration of the account"
- https://docs.datadoghq.com/ddsql_reference/ — DDSQL over logs, metrics and cloud costs; `FULL/INNER/LEFT/RIGHT JOIN`, self-joins, window functions; **no recursive CTEs documented**
- https://docs.datadoghq.com/dashboards/widgets/ and https://docs.datadoghq.com/dashboards/widgets/topology_map/ — Topology Map restricted to Service Map, Data Streams, Network Path
- https://docs.datadoghq.com/account_management/billing/custom_metrics/ — metering formula, per-host allotments, submission-type multipliers
- https://docs.datadoghq.com/metrics/metrics-without-limits/ — ingested vs indexed decoupling
- https://docs.datadoghq.com/metrics/guide/custom_metrics_governance/ and https://docs.datadoghq.com/getting_started/tagging/ — cardinality guidance, 200-character tag limit
- https://docs.datadoghq.com/logs/log_configuration/logs_to_metrics/, https://docs.datadoghq.com/logs/log_configuration/archives/, https://docs.datadoghq.com/logs/archives/rehydrating/
- https://docs.datadoghq.com/integrations/guide/reference-tables/ — 200 MB / 4 MB / 50 columns / 500 KiB per row / 100 tables, 5-minute refresh
- https://docs.datadoghq.com/getting_started/site/ — regional sites including **AP2 (Australia)**
- https://docs.datadoghq.com/account_management/saml/, https://docs.datadoghq.com/account_management/rbac/, https://docs.datadoghq.com/account_management/audit_trail/ — SSO, RBAC, Audit Trail
- Runtime products, for the short section above: https://docs.datadoghq.com/real_user_monitoring/application_monitoring/browser/data_collected/, https://docs.datadoghq.com/integrations/rum-react/, https://datadoghq.dev/browser-sdk/modules/_datadog_browser-rum-react.html, https://docs.datadoghq.com/session_replay/, https://docs.datadoghq.com/security/code_security/static_analysis/static_analysis_rules/, https://docs.datadoghq.com/internal_developer_portal/software_catalog/
- https://www.datadoghq.com/pricing/ and https://www.datadoghq.com/pricing/list/ and https://www.datadoghq.com/pricing/allotments/ — list prices

## Not verified

Flagged rather than guessed.

**Carried forward from the earlier review, still open:**

- **Which metrics pricing model Jetstar's contract uses.** Datadog documents a Metric-Name model billed on datapoints, "mutually exclusive with the Timeseries (cardinality) pricing SKUs", at contract-only rates. Under that model the cardinality arithmetic above does not apply and cardinality is close to free. Check the contract before relying on any figure here.
- **Whether once-daily submission reduces custom-metric billing.** The documented metering formula (hourly distinct count ÷ hours in month) implies roughly a 1/24 reduction for a single daily push, but the same page states "Your billable usage is not impacted by data point submission frequency." These are in tension and no doc resolves it. Figures above assume no discount — a 24× lever.
- **Indexed custom-metric overage rate** — Datadog's billing doc says it is "specified in your current contract"; $5 per 100 is the public list figure only.
- **Reference Table billing** — no pricing statement, no SKU on the price list. Do not assume free.
- **Whether Datadog SCA inventories private/internal npm packages** — all wording says "open source"/"third-party". Unconfirmed, and material if package-version inventory were wanted.

**About the `tools/02-oxc` spike — all of it inferred, none of it read:**

- **The spike's source code was not available in this workspace.** Every statement about it derives from its design specification. In particular these were *not* verified against code: that `ComponentInvocation` carries no enclosing-component field (H3); that `matchesTrackedModule` cannot be widened trivially (H5); that no definition-side extraction exists anywhere outside the documented IR (H1); that one invocation is emitted per JSX opening element rather than deduplicated (H4). **H1 is the load-bearing claim of the recommendation and should be the first thing confirmed against the code.**
- **Whether the spike handles monorepo workspaces, `tsconfig` `paths`, or `package.json` `exports`** is not stated in the spec either way. If it already resolves `tsconfig` `paths`, H2 is substantially smaller than estimated.
- **oxc's performance on Jetstar's repos** is unmeasured here. oxc is Rust, so parity with Omlet's measured 42 s for 1,058 modules is plausible, but that is an inference from the parser's implementation language, not a measurement.
- **All H1-H7 difficulty ratings and the 6-12 week estimate for option A** are judgement, calibrated against reading Omlet's implementation of the same features. They are not derived from the spike's code.

**New to this reframing:**

- **DDSQL's availability, GA status and plan requirements.** Confirmed to exist with JOINs, self-joins and window functions over logs, metrics and cloud costs. Not confirmed: whether it is generally available, which subscription tiers include it, query timeouts/row limits, and whether Reference Tables can be joined in DDSQL. The absence of `WITH RECURSIVE` is inferred from its absence in the reference, **not** from an explicit statement that it is unsupported.
- **Software Catalog as a component store.** Not verified: whether custom entity kinds and relationships could hold ~500-5,000 component entities and ~1,000-10,000 edges, any documented entity-count limits, bulk-upsert API behaviour, whether relationships render as a traversable multi-hop graph, and whether Software Catalog is separately billed. A background check on this was still running at the time of writing; treat the graph conclusion as verified only for the Topology Map widget and DDSQL, not for Software Catalog.
- **Datadog maximum tags per metric** and any per-metric cardinality hard cap — not documented anywhere checked. (Log events are documented at 100 tags.)
- **Sparse-metric visual behaviour** when a tag combination stops being submitted — the bucket-2 "explicit zeros" recommendation is derived from the interpolation/`default_zero()` docs and general metric semantics, not from an explicit Datadog statement about series that permanently cease.
- **Audit Trail pricing/unit** — confirmed to exist; not confirmed whether it is bundled or a paid add-on, or its billing unit.
- **Whether metric retention is full-granularity for the whole 15 months** or rolled up at intervals. The retention page gives "15 months" with no granularity statement.
- **All engineering effort estimates** are judgement, not measurement. The code-size figures (~9,000 lines Rust, ~5,000 lines TypeScript, 297 snapshots, 39 tests, 53 fixtures) are measured.
- **Historical Metrics Ingestion's interaction with billing over a long replay** — the docs say historical points are "counted and billed as indexed custom metrics" and that billing is the hourly average of distinct series, which together imply a replay does not inflate the series count. That is an inference from two separate statements, not a single documented assurance.
- **The 10-repo extrapolation** is linear and therefore optimistic: it assumes no growth in distinct components per repo and no deduplication loss. The single-repo cardinality figures are measured; the 10-repo column is arithmetic on an assumption.
- **The alias-normalised figures** (45 of 289 zero-usage; 247 of 767 unused props) were computed by collapsing components on bare name, which is cruder than Omlet's `definitionId`. They are the right order of magnitude and directionally correct, but a properly configured `.omletrc` scan would give the authoritative numbers. Running one is the obvious next step.
