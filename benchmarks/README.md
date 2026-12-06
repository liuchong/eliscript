# Benchmarks

[Project README](../README.md) | [Tests](../tests/README.md) |
[Specifications](../specs/README.md)

The current candidate's accepted and open gates are listed in
[releasing](../docs/releasing.md). A historical passing report is not current
acceptance when its source binding differs.

Benchmark reports are evidence, not universal performance promises. Every
committed report records raw samples or bounded peak observations, host
fingerprints, correctness checks, parameters, and a digest of the source files
that determine the measurement.

## Core Performance Baseline

Run the unified compiler, project-build, Emacs worker, and persistent-data
corpus with:

```sh
bun run benchmark:core -- \
  --output benchmarks/core-performance-macos-arm64.json
```

The command rebuilds the self-hosted compiler and launches three fresh Bun
measurement processes. Each run validates output identities before retaining
cold timings and seven-sample warm medians. The committed report records all
raw samples, exact build decisions, worker equivalence, workload hashes,
reference-host metadata, fixed median/maximum/spread budgets, and a SHA-256
inventory of every measurement-defining source. Default tests validate this
evidence without rerunning wall-clock timings. See
[specification 0131](../specs/0131-source-bound-core-performance-baseline.md).

## Transient Bulk Builders

Run the source-bound Vector, Map, and Set comparison with:

```sh
bun run benchmark:transient-builders -- \
  --output benchmarks/transient-builder-macos-arm64.json
```

The persistent references apply one immutable update per preconstructed input.
Production calls public `into`, which selects owner-token transient mutation
through protocols and calls `persistent!` once. Complete value equality and
hashing, allocation counters, and source identity are checked outside the
timed region. Eleven samples alternate path order after two warmups. Default
tests validate the committed report without rerunning wall-clock timings.

Compiler benchmark commands can prepare the Emacs seed in `dist/bootstrap`.
After measuring, run `make check-release-package` to reinstall and authenticate
the accepted final stage3 before testing its actual archive; running the raw
installation test against the seed directory must fail its product identity.

## Compiler Ordered Source Map Cursors

Create the exact pre-specialization baseline, generate both compilers, and run:

```sh
git worktree add --detach _worktree/performance-baselines/source-map \
  a6013833226af047622aceca42d687b6e33e3701
bun run build:bootstrap
bun tools/compiler/source-map-cursor-benchmark.mjs \
  --baseline-root _worktree/performance-baselines/source-map \
  --output benchmarks/compiler-source-map-cursor-macos-arm64.json
git worktree remove _worktree/performance-baselines/source-map
```

The benchmark refuses another baseline. Its controlled build restores only the
named historical cursor functions into today's otherwise identical compiler;
it does not require building the historical checkout. It compares ordered generated-mark and
source-location cursors with retained complete-scan Eliscript references over
all thirteen compiler artifacts and explicit Source Map boundaries. Both
compilers must then emit byte-identical ESM and Source Maps for the same current
sources before alternating timing begins. The committed report records both
the cursor-pipeline and complete-compiler decisions.

## Compiler Reader Character Classification

Create the exact pre-specialization baseline, generate both compilers, and run:

```sh
git worktree add --detach _worktree/performance-baselines/reader \
  d6822134a187d4247611db56822ef47164a76a61
bun run build:bootstrap
bun tools/compiler/reader-character-benchmark.mjs \
  --baseline-root _worktree/performance-baselines/reader \
  --output benchmarks/compiler-reader-character-macos-arm64.json
git worktree remove _worktree/performance-baselines/reader
```

The benchmark refuses another baseline. Its controlled build restores only the
named historical reader predicates into today's otherwise identical compiler;
it does not require building the historical checkout. It checks production whitespace and
delimiter predicates against retained Eliscript references over the real
compiler source trace, then requires both compilers to emit identical ESM and
Source Maps for all thirteen current modules before alternating complete-compiler
timings. [`compiler-reader-character-macos-arm64.json`](compiler-reader-character-macos-arm64.json)
records the reviewed predicate and whole-compiler evidence. Default tests add
an exhaustive Unicode decision check and validate the report digest.

## Compiler Binary Comparison Emission

Create an exact detached baseline worktree, generate both compilers, and run:

```sh
git worktree add --detach _worktree/performance-baselines/binary \
  a123937b275d89e833434e84064e4e120cf5495b
(cd _worktree/performance-baselines/binary && bun run build:bootstrap)
bun run build:bootstrap
bun tools/compiler/binary-comparison-benchmark.mjs \
  --baseline-root _worktree/performance-baselines/binary \
  --output benchmarks/compiler-binary-comparison-macos-arm64.json
git worktree remove _worktree/performance-baselines/binary
```

The benchmark refuses a different baseline revision. Both generated compilers
compile the same current thirteen-module corpus with Source Maps in alternating
order. [`compiler-binary-comparison-macos-arm64.json`](compiler-binary-comparison-macos-arm64.json)
records source-bound optimized and baseline byte counts, checksums, raw samples,
medians, and the complete-compiler threshold decision.
Default tests separately execute binary and n-ary side-effect ordering and
validate the report digest.

## Compiler Ordered Source-mark Location

Generate the self-hosted compiler and run the location benchmark with:

```sh
bun run build:bootstrap
bun run benchmark:compiler-locate
```

The benchmark uses real nodes, generated declaration fragments, and ordered
Source Map marks from every maintained self-hosted compiler module. It compares
the production first-mark check and one-step prepend with the retained full
array scan and copy reference, including real shifted-prefix fragments.

```sh
bun tools/compiler/locate-benchmark.mjs \
  --output benchmarks/compiler-locate-macos-arm64.json
```

[`compiler-locate-macos-arm64.json`](compiler-locate-macos-arm64.json) records
the source-bound evidence. Default tests verify exact result equivalence,
identity and immutability boundaries, report digest, corpus shape, raw samples,
and threshold decision without rerunning timing.

## Compiler Source-map-aware Indentation

Generate the self-hosted compiler and run the indentation benchmark with:

```sh
bun run build:bootstrap
bun run benchmark:compiler-indent
```

The benchmark compiles every maintained self-hosted compiler module, partitions
the real generated JavaScript into declaration blocks, and compares the
production line-segment builder with the retained character-by-character
reference. It requires byte-identical text and exact Source Map mark offsets
over the full corpus and explicit line-boundary cases before recording timing.

```sh
bun tools/compiler/indent-benchmark.mjs \
  --output benchmarks/compiler-indent-macos-arm64.json
```

[`compiler-indent-macos-arm64.json`](compiler-indent-macos-arm64.json) records
the source-bound evidence. Default tests verify its digest, equivalence result,
corpus counts, raw samples, and threshold decision without rerunning timing.

## Compiler IR Node-kind Decisions

Generate the self-hosted compiler and run the IR node-kind benchmark with:

```sh
bun run build:bootstrap
bun run benchmark:compiler-ir-kind
```

The benchmark compiles every maintained self-hosted compiler module to real IR
and compares the production native `Set` membership decision with the retained
linear array reference. It requires exact agreement over every real node and
explicit invalid-value boundaries before recording timings. Refresh the local
reviewed report with:

```sh
bun tools/compiler/ir-kind-benchmark.mjs \
  --output benchmarks/compiler-ir-kind-macos-arm64.json
```

[`compiler-ir-kind-macos-arm64.json`](compiler-ir-kind-macos-arm64.json)
records the source-bound evidence. Default tests verify its source digest,
equivalence result, corpus counts, raw samples, and threshold decision without
rerunning wall-clock timing.

## Compiler Runtime Requirement Scan

Run the self-hosted compiler scan benchmark after generating the bootstrap
compiler:

```sh
bun run build:bootstrap
bun run benchmark:compiler-runtime-scan
```

The benchmark compiles all maintained self-hosted compiler modules into IR,
then compares the production one-pass runtime requirement scan with the
retained five-pass reference implementation. It requires exact requirement
agreement before recording timings. Refresh the reviewed local report only
after the implementation and source digest have been reviewed:

```sh
bun tools/compiler/runtime-scan-benchmark.mjs \
  --output benchmarks/compiler-runtime-scan-macos-arm64.json
```

[`compiler-runtime-scan-macos-arm64.json`](compiler-runtime-scan-macos-arm64.json)
records the current source-bound evidence. Default tests verify its digest,
equivalence result, corpus size, raw samples, and threshold decision; wall-clock
timings are not rerun as a normal test gate.

## Worker Value-stream Memory

Run the small real-process probe with:

```sh
bun run probe:worker-values
```

The PD-08 acceptance run sets `ELISCRIPT_VALUE_STREAM_PROBE_MIB=256` and the
2,048 MiB Emacs, 1,024 MiB Bun, and 2,560 MiB combined RSS budgets documented
in [specification 0090](../specs/0090-large-worker-value-memory-probe.md).
It hashes one complete 256 MiB string before and after an Emacs-to-Bun-to-Emacs
round trip and samples both resident sets throughout the transfer.

[`worker-value-stream-macos-arm64.json`](worker-value-stream-macos-arm64.json)
is the reviewed reference report. The default suite recomputes every measured
source digest, validates the aggregate digest, and runs a smaller subprocess
probe. A measurement-source change invalidates the committed report until the
full acceptance command is rerun and reviewed.

## Worker Lifecycle Soak

Run the fixed full acceptance workload with:

```sh
bun run soak:worker-lifecycle
```

Set `ELISCRIPT_WORKER_SOAK_OUTPUT` to intentionally refresh
[`worker-lifecycle-soak-macos-arm64.json`](worker-lifecycle-soak-macos-arm64.json).
The report records exactly 100,000 unique result-checked requests across five
worker generations, all injected recovery outcomes, forty fixed RSS
checkpoints, denser observed peaks, per-generation and global steady-state
windows, clean protocol shutdown, and reclamation of every owned PID and
temporary artifact. It binds the compiler, runtime, Emacs client, and runner by
SHA-256. Unlike wall-clock microbenchmarks, the default suite reruns this exact
acceptance workload and then independently validates the committed report.

## Emacs Analysis Reinvestment

Run the maintained three-candidate benchmark with:

```sh
bun run benchmark:emacs-analysis
```

Set `ELISCRIPT_ANALYSIS_OUTPUT` to intentionally refresh a reviewed report.
[`emacs-analysis-macos-arm64.json`](emacs-analysis-macos-arm64.json) records
service startup, one-time document indexing, six crossover corpora, and 30
alternating primary samples for exact Emacs Lisp and Eliscript implementations.
Search and statistics are the selected transducer-backed workflows; the
committed report records 10.270x and 8.335x median warm end-to-end speedups and
the conservative 16,000-character routing threshold.

Run the real buffer lifecycle soak with:

```sh
bun run soak:emacs-analysis
```

Set `ELISCRIPT_ANALYSIS_SOAK_OUTPUT` when refreshing
[`emacs-analysis-soak-macos-arm64.json`](emacs-analysis-soak-macos-arm64.json).
It records 100 stable atomic applications and 100 intentionally stale discards
on one worker generation. Default tests validate both reports and source
digests without rerunning wall-clock timing.

## HAMT Layout

Run the HAMT layout benchmark with:

```sh
bun run benchmark:hamt-layout
```

The command measures the same real `mapFind` path over equivalent
bitmap-indexed and dense 32-slot roots under Bun, Node.js, and local headless
Chrome. It serves a copied native-ESM closure with a package import map on fixed
loopback port 8740 and uses
Chrome DevTools Protocol on fixed port 8741. Both listeners and the exact
Chrome process are closed before the command returns.

Use `--output` when intentionally refreshing a reviewed baseline:

```sh
ELISCRIPT_LAYOUT_ITERATIONS=500000 \
ELISCRIPT_LAYOUT_MUTATION_ITERATIONS=100000 \
bun tools/collections/benchmark.mjs \
  --output benchmarks/hamt-layout-macos-arm64.json
```

HAMT timing values are never normal test gates. Default tests validate report
shape, lookup checksums, host coverage, source digest, and the stated threshold
decision. A threshold change requires a new measured report and specification
review.

## Four-Dimension Release & Native Emacs Lisp Comparison

Run the normalized four-dimension comparison across **Native Emacs Lisp
(current latest)**, **Previous Major Release**, **Previous Minor/Patch
Release**, and **Current Latest Workspace** with:

```sh
bun run benchmark:version-comparison
```

Pass `--json` for structured JSON output, `--release-summary` for a concise
GitHub Release main-page summary, `--output <path>` to save a single output, or
`--release-dir <dir>` to emit the full release bundle (`release-summary.md`,
`eliscript-<version>-benchmark-report.md`, and
`eliscript-<version>-benchmark-report.json`; see
[`.agents/skills/release-benchmark/SKILL.md`](../.agents/skills/release-benchmark/SKILL.md)).
`tools/performance/version-comparison.eli` resolves the four comparison
dimensions and handles all four boundary conditions automatically:

1. **Previous major does not exist** (for example `0.x.y` releases):
   `previousMajor` is recorded with `status: "absent"` and
   `reason: "no-prior-major-release"`.
2. **Previous minor/patch only absent on the very first release** (`0.0.1`):
   `previousMinor` is recorded with `status: "absent"` and
   `reason: "initial-release"`.
3. **Previous major equals previous minor/patch** (for example `1.0.0` when the
   latest `0.x` tag is `v0.0.4`): both resolve to `v0.0.4` with
   `sameAsPreviousMinor: true` / `sameAsPreviousMajor: true`, and the benchmark
   executes the `v0.0.4` worktree only once (`deduplicatedFrom: "previousMinor"`).
4. **Emacs Lisp only considers the current latest version**: `emacsLisp` always
   executes against the current host Emacs (`mode: "current-latest-only"`).

Each JavaScript workload interleaves its three isolated worker trials across
the applicable versions. The starting version rotates across trials and
workloads. Each version retains its own samples in acquisition order and the
calibration recorded for its median sample. The release gate uses the same
workloads and thresholds.

### Latest `v0.1.1` Four-Dimension Snapshot (`macOS arm64`, `Bun 1.4.0`, `Emacs 31.1`)

| Workload | 1. Emacs Lisp (`31.1`, current latest) | 2. Previous Major (`N/A`) | 3. Previous Minor (`v0.1.0`) | 4. Latest (`v0.1.1`) | Latest vs Emacs Lisp | Latest vs Previous Major | Latest vs Previous Minor |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **first(Vector, N=10,000)** | 0.11 µs (0.00011 ms) | N/A | 0.05 µs (0.00005 ms) | **0.04 µs (0.00004 ms)** | **2.39x** | N/A | **1.06x** |
| **last(Vector, N=10,000)** | 0.018 ms | N/A | 0.19 µs (0.00019 ms) | **0.25 µs (0.00025 ms)** | **71.42x** | N/A | **0.74x** |
| **take-last(64, N=10,000)** | 0.015 ms | N/A | 1.34 µs (0.00134 ms) | **1.71 µs (0.00171 ms)** | **9.02x** | N/A | **0.78x** |
| **[VALUE_EQUAL] / compare(sameVec, N=10,000)** | 0.016 ms | N/A | 0.07 µs (0.00007 ms) | **0.08 µs (0.00008 ms)** | **198.54x** | N/A | **0.92x** |
| **sort(Vector, N=10,000)** | 1.078 ms | N/A | 0.877 ms | **0.896 ms** | **1.20x** | N/A | **0.98x** |
| **group-by(x % 100, N=10,000)** | 2.430 ms | N/A | 0.770 ms | **0.730 ms** | **3.33x** | N/A | **1.05x** |
| **frequencies(1,000 keys, N=100,000)** | 13.993 ms | N/A | 6.960 ms | **6.597 ms** | **2.12x** | N/A | **1.06x** |
| **12,000-depth Zipper (down\*12k + path + replace + root)** | 3.270 ms | N/A | 1.933 ms | **1.654 ms** | **1.98x** | N/A | **1.17x** |
| **score-values(N=10,000 x 10 rounds)** | 17.115 ms | N/A | 1.614 ms | **1.651 ms** | **10.36x** | N/A | **0.98x** |


