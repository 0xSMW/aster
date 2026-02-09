# ML Benchmarks

This directory contains the ML benchmark harness for Aster (`aster_ml`) and an
optional python tinygrad baseline.

## Aster-Only ML Bench

Run the Aster ML benches (compiled from `.as` using the real `asterc`):

```bash
bash tools/ml/bench/run.sh
```

Optional:

- `ML_BENCH_RUNS=7` (default: 7)
- `ML_BENCH_PROFILE=big` (sets larger default shapes/iters; env overrides win)
- `ASTER_ML_DEVICE=cpu|metal` (default: cpu)

## Aster vs tinygrad (Python) Compare

Prereq: tinygrad checkout (gitignored):

```bash
git clone https://github.com/tinygrad/tinygrad.git libraries/tinygrad
```

Run the compare harness:

```bash
bash tools/ml/bench/compare.sh
```

Outputs:

- JSON: `.context/ml/bench/results.json`
- Markdown: `.context/ml/bench/results.md`

## Dominance Gate (>=20% Faster, Big Profile)

Run CPU+Metal big-profile comparisons and fail non-zero if any benchmark is
slower than the dominance ratio:

```bash
bash tools/ml/bench/dominance.sh
```

This writes a summary table under `.context/ml/bench/dominance/.../summary.md`
plus per-run `results.json`/`results.md` artifacts.

Common knobs:

- `ML_DOMINANCE_RATIO=0.80` (default: 0.80)
- `ML_DOMINANCE_RUNS=7`
- `ML_DOMINANCE_WARMUP=1`
- `ML_DOMINANCE_DEVICES="cpu metal"` (default)
- `ML_DOMINANCE_PROFILES="big"` (default; use `"small big"` to print both)

Common knobs:

- `ML_COMPARE_RUNS=7`
- `ML_COMPARE_WARMUP=1`
- `ML_BENCH_PROFILE=small|big`
- `ASTER_ML_DEVICE=cpu|metal` (Aster) and `TINYGRAD_DEVICE=cpu|metal` (tinygrad)
- `ML_COMPARE_ASTER_INNER_WARMUP=1` (iterations inside each Aster process before timing; default mirrors tinygrad inner warmup)
- `ML_COMPARE_ASTER_METAL_ASYNC=1` (batch Metal ops until a sync point; default: 1 on metal, 0 on cpu)
- `ML_COMPARE_TINYGRAD_CACHE_MODE=warm|cold` (controls tinygrad `CACHEDB` reuse)
- `ML_COMPARE_TINYGRAD_INNER_WARMUP=1` (default: warm=1, cold=0)
- `ML_COMPARE_REQUIRE_DOMINANCE=1` (fail non-zero if any bench is slower than the dominance ratio)
- `ML_COMPARE_DOMINANCE_RATIO=0.80` (require `aster/tinygrad <= 0.80x` per bench; lower is faster)

Per-bench size/iters overrides (used by both Aster benches and tinygrad baselines):

- `ML_BENCH_AUTOGRAD_MATMUL_M`, `ML_BENCH_AUTOGRAD_MATMUL_K`, `ML_BENCH_AUTOGRAD_MATMUL_N`, `ML_BENCH_AUTOGRAD_MATMUL_ITERS`
- `ML_BENCH_TRAIN_MLP_BATCH`, `ML_BENCH_TRAIN_MLP_IN_DIM`, `ML_BENCH_TRAIN_MLP_HID_DIM`, `ML_BENCH_TRAIN_MLP_OUT_DIM`, `ML_BENCH_TRAIN_MLP_ITERS`
- `ML_BENCH_SDPA_BATCH`, `ML_BENCH_SDPA_SEQ`, `ML_BENCH_SDPA_DIM`, `ML_BENCH_SDPA_ITERS`
