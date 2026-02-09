# ML Performance Dominance (Aster vs python tinygrad)

## Definition

Dominance (big profile) means:

- For every ML benchmark in `tools/ml/bench/compare.sh` on `cpu` and `metal`:
- `aster_time_median_ns / tinygrad_time_median_ns <= 0.80x` (Aster >=20% faster)

## How To Run

One-command dominance gate (CPU + Metal, big profile):

```bash
bash tools/ml/bench/dominance.sh
```

Matrix (print small + big, still gates big by default):

```bash
ML_DOMINANCE_PROFILES="small big" bash tools/ml/bench/dominance.sh
```

## 5-Step Plan To Keep >=20% Lead (Big Profile)

1. Make the performance contract executable.
   - A single command must emit a table + PASS/FAIL (ratio threshold).
   - GPU timing must include device sync; cold-start work must be excluded via inner warmup.

2. Route CPU GEMM to BLAS (fast path).
   - Contiguous f32 2D matmul must call `cblas_sgemm` (Accelerate on macOS).
   - Keep naive fallback only for unsupported layouts.

3. Make matmul backward allocation-free.
   - `grad_a += grad_out * B^T` and `grad_b += A^T * grad_out` via GEMM with transpose flags.
   - Use `beta=1` accumulation into preallocated grad buffers; no transpose copies, no temporaries.

4. Express attention as GEMM + softmax + GEMM.
   - `scores = (q @ k^T) * scale`, `probs = softmax(scores)`, `out = probs @ v`.
   - Keep `scores/probs` on-device for Metal; avoid host reads inside the timed region.

5. Metal must use MPS and batch command buffers.
   - Use `MPSMatrixMultiplication` for GEMM and `MPSMatrixSoftMax` for softmax rows.
   - If `ASTER_METAL_ASYNC=1`, queue ops into a pending command buffer and sync only at explicit boundaries (e.g. before returning a CPU pointer).

## Autograd Notes (Precise, Minimal, Fast)

- Keep the autograd node set explicit and small; avoid dynamic dispatch in hot paths.
- Treat grads as buffers with explicit `+=` accumulation semantics.
- Never implicitly sync devices mid-graph; sync only when crossing back to host-visible data.
- Prefer contiguous-first invariants for fast paths; treat non-contiguous as slow paths.
- Optimize kernels under the existing minimal autograd before adding abstraction.

## Key Code Paths

- Dominance harness: `tools/ml/bench/dominance.sh`, `tools/ml/bench/compare.sh`
- CPU BLAS externs: `src/aster_ml/runtime/ops_blas.as`
- GEMM + matmul: `src/aster_ml/tensor.as`
- Autograd matmul backward + reductions: `src/aster_ml/gradient.as`
- SDPA forward: `src/aster_ml/nn/nn.as`
- Metal runtime (MPS + async batching): `asm/compiler/ml_metal_rt.m`
