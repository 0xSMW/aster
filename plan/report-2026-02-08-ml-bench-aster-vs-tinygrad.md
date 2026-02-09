# Aster ML Perf Suite: Aster vs. Python tinygrad

Date: 2026-02-08

## Goal

Build a reproducible ML performance benchmark suite that compares:

- **Aster ML** (Aster code using `aster_ml`) and
- **Python tinygrad** (reference implementation)

…on the same host, for the same workloads, with the same shapes/dtypes/devices, and report medians/variance plus cold vs warm cache behavior.

This is *in addition to* the existing correctness/parity harness (`tools/ml/run.sh`) and the existing Aster-only ML bench runner (`tools/ml/bench/run.sh`).

## Constraints / Non-Negotiables (Repo Policy)

- No Python build scripts in the **Aster compiler/toolchain**.
- No Python “compiler shims” for benchmarks: Aster benchmarks must be compiled from `.as` using the real `tools/build/out/asterc`.
- Python is allowed as an **external oracle/baseline** (tinygrad is Python), but benchmark provenance must record versions and cache modes.

## What Already Exists

- Aster ML benchmarks:
  - `aster/bench/ml/autograd_matmul.as`
  - `aster/bench/ml/train_mlp.as`
  - `aster/bench/ml/sdpa_forward.as`
- Aster ML bench runner (Aster-only):
  - `tools/ml/bench/run.sh`
- ML correctness/parity (python tinygrad oracle):
  - `tools/ml/run.sh` (uses `tools/ml/golden.py` + `tools/ml/parity_gen.py`)
- Aster CPU kernel caching currently writes under:
  - `.context/ml/cpu_cache` (see `src/aster_ml/runtime/ops_cpu.as`)

## Suite Definition (v1)

Start by mirroring the existing Aster ML bench set in python tinygrad, one-to-one:

1. **autograd_matmul**
   - Forward: `A @ B`, Loss: `sum()`, Backward: `backward()`
   - Current Aster shapes: `(m,k)=(32,32)`, `(k,n)=(32,32)`, `iters=25`
2. **train_mlp**
   - Forward: `l2(relu(l1(x)))`
   - Loss: `sum((yhat - y)^2)`
   - Backward + **AdamW step**
   - Current Aster: `batch=32, in=64, hid=64, out=32, iters=10`
3. **sdpa_forward**
   - Forward-only SDPA over `(batch, seq, dim)`
   - Current Aster: `batch=1, seq=32, dim=64, iters=10`

### v1.5 (Scale-Up Profiles)

Add “bigger” profiles to reduce overhead-dominance and better reflect real workloads:

- `autograd_matmul_big`: 256–1024 sized matmuls (tune per device)
- `train_mlp_big`: batch 128–1024; dims 256–2048
- `sdpa_forward_big`: seq 128–1024; dim 256–1024; include multihead variant

Implementation detail: prefer making sizes configurable via env vars in the existing `.as` benches rather than adding many new files.

### v2 (Additional ML Kernels / End-to-End)

Add benchmarks that better represent modern workloads:

- `conv2d_forward` and `conv2d_backward` (or at least backward wrt weights)
- `layernorm_forward`
- `softmax_forward`
- `gelu_forward`
- `transformer_block_forward` (LN + attention + MLP)
- Optional: `gguf_infer` token throughput given `ML_BENCH_GGUF=/path/model.gguf` (not CI-gated)

## Measurement Methodology

### Core metrics (per benchmark, per backend/device)

- `runtime_median_ns` over N runs (and `stdev_ns`).
- `runtime_p50/p90` (optional) if variance is high.
- **Cold vs warm cache**:
  - Cold: empty kernel cache
  - Warm: cache populated before measurement

### What “cache” means (must be explicit in output)

- **Aster compiler cache**: `ASTER_CACHE=1` (already measured by `tools/ml/bench/run.sh`)
- **Aster ML kernel cache** (CPU): `.context/ml/cpu_cache` (clang-compiled `.dylib`)
- **tinygrad cache**: whatever tinygrad uses for compiled artifacts (to be discovered and pinned to an overridable directory)

### Timing rules

- Time only the benchmark loop, not initialization.
  - Aster benches already start timing after allocations/fills.
  - Python tinygrad benches should do the same.
- For GPU/Metal timing: ensure **device synchronization** before reading the clock for “end”.
  - (Tinygrad usually needs an explicit `synchronize()`; Aster should use the metal runtime’s sync hook if needed.)

### Reproducibility knobs

- Deterministic input generation:
  - Use the same `linspace` patterns currently used by Aster benches.
- Record toolchain versions:
  - `clang`, `rustc`, `python3`, `asterc --version` (if available)
  - tinygrad provenance (path + git SHA if repo checkout)
- Control CPU frequency/noise when possible:
  - Warmup run(s)
  - Median reporting

## Implementation Plan

### Phase 0: Make tinygrad available (dependency hygiene)

Because `libraries/` is gitignored and tinygrad is not vendored, the benchmark must:

- Prefer a local checkout at `libraries/tinygrad` if present.
- Otherwise, fail fast with an actionable message (or optionally auto-clone in non-CI runs).

Recommended manual setup (dev machines):

```bash
git clone https://github.com/tinygrad/tinygrad.git libraries/tinygrad
```

Optional: pin a commit by recording `git -C libraries/tinygrad rev-parse HEAD` in `BENCH.md` runs.

### Phase 1: Add python tinygrad equivalents for the existing Aster benches

Add python scripts:

- `tools/ml/bench/tinygrad/autograd_matmul.py`
- `tools/ml/bench/tinygrad/train_mlp.py`
- `tools/ml/bench/tinygrad/sdpa_forward.py`

Each script:

- Imports tinygrad from `libraries/tinygrad` via `sys.path` insertion.
- Builds tensors using deterministic data.
- Executes the same workload and loop count as the Aster bench.
- Prints **one integer line**: elapsed ns for the loop (to match Aster bench output).

### Phase 2: Add a compare runner (Aster vs tinygrad)

Create a single entrypoint:

- `tools/ml/bench/compare.sh`

Responsibilities:

- Build `tools/build/out/asterc` if missing.
- Compile Aster benches (still via `asterc`, no shims).
- Run Aster bench binaries and python bench scripts with:
  - consistent `RUNS` and `WARMUP_RUNS`
  - controlled cache directories (cold vs warm)
- Emit:
  - human-readable Markdown table
  - machine-readable JSON (write to `.context/ml/bench/results.json`)

Output schema (v1 idea):

- host/toolchains
- tinygrad provenance (path + git SHA if available)
- for each `bench`:
  - `aster`: compile clean/noop ns, runtime median/stdev ns, cache_mode
  - `tinygrad`: runtime median/stdev ns, cache_mode
  - ratio(s): `aster/tinygrad`

### Phase 3: Integrate into perf governance (not the green gate)

Add optional perf hook:

- Extend `tools/ci/perf.sh` with `PERF_BENCH_SET=ml` or `PERF_ML=1` to run ML compare.

Do **not** add heavy ML perf comparisons to `tools/ci/gates.sh` by default.
Gates should remain deterministic, fast, and runnable on clean checkouts without network.

### Phase 4: Expand suite with scale profiles + Metal

- Parameterize existing Aster benches by env vars (sizes, iters, device).
- Add python tinygrad support for:
  - CPU vs METAL device selection
  - explicit synchronization for accurate timing
- Add “big” profiles and record both CPU and Metal runs in `BENCH.md`.

## Reporting in BENCH.md

Add a new run template section, e.g.:

- “ML Compare: Aster vs tinygrad (CPU)” and optionally “(Metal)”
- Include:
  - command line
  - device/dtype/shapes/iters
  - cache mode (cold/warm)
  - toolchains + tinygrad git SHA
  - variance notes

## Risks / Open Questions

- tinygrad availability: since it’s not vendored, either clone it or provide a “skip” mode.
- tinygrad cache dir control: may require locating/overriding its cache path to get reliable cold/warm comparisons.
- Metal timing correctness: requires reliable synchronization hooks in both stacks.

