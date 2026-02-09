# Plan: Aster ML Dominance vs. Python tinygrad (Big Profile, >=20% Faster)

Date: 2026-02-08

## Target (Definition of “Dominance”)

For every ML benchmark in the “big” profile (CPU and Metal), Aster must satisfy:

- `aster_time_median <= 0.80 * tinygrad_time_median`  (Aster >=20% faster)
- Equivalently: `speedup = tinygrad/aster >= 1.25x`

Measured with:

```bash
ML_BENCH_PROFILE=big ML_COMPARE_RUNS=7 ML_COMPARE_WARMUP=1 \
ML_COMPARE_TINYGRAD_CACHE_MODE=warm ML_COMPARE_TINYGRAD_INNER_WARMUP=1 \
ASTER_ML_DEVICE=cpu \
bash tools/ml/bench/compare.sh
```

Repeat for Metal:

```bash
ASTER_ML_DEVICE=metal bash tools/ml/bench/compare.sh
```

## Current Reality (Big Profile Baseline)

Big profile currently flips the winner: tinygrad wins hard on compute-heavy ops because Aster is running naive scalar kernels.

Baseline (CPU, big profile, warm caches; runs=7):  
Command:
```bash
ML_BENCH_PROFILE=big ML_COMPARE_RUNS=7 ML_COMPARE_WARMUP=1 \
ML_COMPARE_TINYGRAD_CACHE_MODE=warm ML_COMPARE_TINYGRAD_INNER_WARMUP=1 \
ASTER_ML_DEVICE=cpu \
bash tools/ml/bench/compare.sh
```

| bench | aster median ns | tinygrad median ns | winner | aster/tinygrad |
|---|---:|---:|---|---:|
| autograd_matmul | 467471000 | 13049000 | tinygrad | 35.824x |
| train_mlp | 121814000 | 112301000 | tinygrad | 1.085x |
| sdpa_forward | 122299000 | 9214000 | tinygrad | 13.273x |

To hit dominance (`aster/tinygrad <= 0.80x`), required speedups vs current Aster:

- autograd_matmul: `35.824 / 0.80 = 44.78x`
- train_mlp: `1.085 / 0.80 = 1.36x`
- sdpa_forward: `13.273 / 0.80 = 16.59x`

Primary offenders:

- `src/aster_ml/tensor.as:def tensor_matmul_f32` is a naive i/j/k triple loop with strided B access (cache-unfriendly).
- `src/aster_ml/nn/nn.as:def sdpa_forward` is fully naive O(seq^2*dim) loops and always allocates output on `DEV_CPU`.
- `src/aster_ml/gradient.as` matmul backward:
  - explicitly transposes by **copying** (`tensor_transpose_2d_contig_f32`)
  - allocates temporaries (`ga`, `gb`) and then adds into grads

Fixing matmul alone will move *all* big benches because `train_mlp` and `sdpa_forward` are dominated by GEMM when implemented correctly.

## Step 0: Make the Perf Contract Explicit in the Harness

Goal: a single command that prints pass/fail for dominance.

Changes:

- Extend `tools/ml/bench/compare.sh` to optionally enforce:
  - `ML_COMPARE_REQUIRE_DOMINANCE=1`
  - `ML_COMPARE_DOMINANCE_RATIO=0.80` (default 0.80)
  - exits non-zero if any bench violates ratio
- Emit a compact summary line per bench:
  - `bench=<name> device=<cpu|metal> ratio=<aster/tinygrad> pass=<0|1>`

This gives a clean “green gate” for ML perf without mixing it into `tools/ci/gates.sh`.

## Step 1: Replace CPU Matmul with BLAS (Fastest Path to Dominance)

This is the big lever. We need ~10–40x improvements on big matmul-derived workloads.

### 1.1 Add a BLAS-backed GEMM primitive (float32)

Add module: `src/aster_ml/runtime/blas.as` (or similar) with:

- `extern def cblas_sgemm(...)`
- constants for `CblasRowMajor`, `CblasNoTrans`, `CblasTrans`

On macOS, link Accelerate:

- `asm/driver/asterc.S` already supports `ASTER_LINK_ACCELERATE=1` (`-Wl,-framework,Accelerate`).
- Prefer making this *automatic* when importing the BLAS module (UNIT flag), so users don’t have to set env vars.

### 1.2 Rework `tensor_matmul_f32` to use GEMM

File: `src/aster_ml/tensor.as:def tensor_matmul_f32`

Fast path conditions:

- dtype f32
- 2D
- contiguous
- device CPU

Implementation:

- allocate output as today (contiguous (m,n))
- call `cblas_sgemm(RowMajor, NoTrans, NoTrans, m, n, k, alpha=1, A, lda=k, B, ldb=n, beta=0, Out, ldc=n)`

Fallback:

- keep current naive path for non-contiguous/unsupported layouts

### 1.3 Add “GEMM into existing buffer” API (needed for backward)

Add `tensor_gemm_f32_into(out, a, trans_a, b, trans_b, alpha, beta)`:

- writes into pre-initialized `out` (contiguous)
- supports `beta=1` to *accumulate* into grads (no temporary `ga`/`gb`)

## Step 2: Fix Matmul Backward to be Allocation-Free and Transpose-Free

File: `src/aster_ml/gradient.as` in `GT_NODE_MATMUL`:

Replace this:

- copy-transpose `a` and `b`
- allocate `ga` and `gb`
- `grad += ga/gb`

With this:

- `grad_a += grad_out * B^T` using GEMM with `trans_b=1`, `beta=1`
- `grad_b += A^T * grad_out` using GEMM with `trans_a=1`, `beta=1`

This removes:

- transpose copies (big memory traffic)
- two temporary tensor allocations per backward

Expected effect:

- autograd_matmul big profile should drop from “catastrophic” to “competitive” immediately.

## Step 3: Rewrite SDPA to Matmul-Based (and Device-Correct)

File: `src/aster_ml/nn/nn.as:def sdpa_forward`

### 3.1 Device correctness

Stop hardcoding `DEV_CPU`:

- allocate `out` on `(*q).device`

### 3.2 Algorithm rewrite (CPU + Metal)

Replace nested loops with:

1. `scores = q @ transpose(k, -2, -1)`  (shape: batch x seq x seq)
2. `scores *= (1/sqrt(dim))`
3. `softmax(scores, axis=-1)`  (stable)
4. `out = scores @ v`          (batch x seq x dim)

For big shapes, this turns SDPA into two GEMMs + softmax, which is exactly what optimized stacks do.

Softmax:

- CPU: vectorized implementation; optionally use Accelerate/vDSP for exp/sum if needed.
- Metal: either MPSGraph softmax or a dedicated metal kernel.

## Step 4: Metal Path to Dominance (Use MPS, Not Naive Kernels)

Current `asm/compiler/ml_metal_rt.m` matmul kernel is one-thread-per-output with an inner loop: it will never compete.

Fast path options (ranked):

1. **MPSMatrixMultiplication** for matmul, and MPS/MPSGraph for softmax
   - minimal code, best performance
2. simdgroup-tiled custom matmul kernel
   - high engineering cost, high perf ceiling

Plan:

- Add MPS-backed entrypoints in `asm/compiler/ml_metal_rt.m`
- Expose them in `src/aster_ml/runtime/ops_metal.as`
- Route `tensor_matmul_f32` (DEV_METAL) to MPS matmul (not the naive shader)
- Add metal softmax for SDPA (MPSGraph easiest)

Dominance criteria on Metal should be evaluated separately from CPU because tinygrad’s Metal backend is strong.

## Step 5: Autograd Code Notes (Keep It Minimal, Keep It Correct, Make It Fast)

The current autograd in `src/aster_ml/gradient.as` is *good engineering*:

- **Precise**:
  - explicit ops (ADD/MUL/RELU/MATMUL/SUM_ALL)
  - explicit shape/device/contiguity checks
  - explicit accumulation semantics (`+=` into `grad`)
- **Minimal**:
  - `GradTensor` holds only `{data, grad, requires_grad, node}`
  - `GradNode` is fixed-size and stores just `{op, a, b, perm metadata}`
  - no dynamic dispatch, no Python-level scheduler overhead
- **Accurate**:
  - `sum_all` backward is a scalar broadcast
  - `relu` backward is mask-based
  - `mul` backward uses product rule
  - `matmul` backward is correct (but currently implemented with expensive copies)

Best-in-class perf path is not “more abstraction”. It is:

1. Replace the *kernels* under the existing minimal autograd with best-in-class implementations (BLAS/MPS).
2. Remove avoidable allocations in backward (use GEMM with transpose flags and `beta=1`).
3. Keep the invariants tight (contiguous-first) to keep fast paths simple and safe.

## Step 6: Finish Line Checklist (Dominance)

We ship dominance when all of the below are true:

- CPU big profile: all benches show `winner=aster` and `speedup>=1.25x`
- Metal big profile: same (or an explicit device policy that the “official” dominance target is Metal)
- `tools/ml/bench/compare.sh` can enforce the above via `ML_COMPARE_REQUIRE_DOMINANCE=1`
- `BENCH.md` has a “dominance epoch” run recorded with:
  - command line
  - toolchains + tinygrad SHA
  - cache mode details
  - variance notes
