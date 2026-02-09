#!/usr/bin/env python3
"""
tinygrad baseline: matmul + sum + backward (float32).

Prints: elapsed nanoseconds as a single integer line.
Matches `aster/bench/ml/autograd_matmul.as` defaults and env overrides.
"""

from __future__ import annotations

import os
import sys

sys.path.insert(0, os.path.dirname(__file__))
from common import getenv_int, now_ns, setup_tinygrad  # type: ignore  # noqa: E402


def main() -> int:
    setup_tinygrad()

    from tinygrad import Tensor  # type: ignore
    from tinygrad.dtype import dtypes  # type: ignore

    m = getenv_int("ML_BENCH_AUTOGRAD_MATMUL_M", 32)
    k = getenv_int("ML_BENCH_AUTOGRAD_MATMUL_K", 32)
    n = getenv_int("ML_BENCH_AUTOGRAD_MATMUL_N", 32)
    iters = getenv_int("ML_BENCH_AUTOGRAD_MATMUL_ITERS", 25)
    warmup = getenv_int("TINYGRAD_INNER_WARMUP", 1)

    device = None  # uses Device.DEFAULT (driven by env: DEV / CPU / METAL)

    # Deterministic init (realize outside timed region).
    a = (Tensor.arange(m * k, dtype=dtypes.float32, device=device).reshape(m, k) * 0.001).contiguous().requires_grad_(True)
    b = (Tensor.arange(k * n, dtype=dtypes.float32, device=device).reshape(k, n) * 0.002).contiguous().requires_grad_(True)
    a.realize()
    b.realize()

    for _ in range(max(0, warmup)):
        a.grad = None
        b.grad = None
        s = a.matmul(b).sum()
        s.backward()
        if a.grad is not None:
            a.grad.realize()
        if b.grad is not None:
            b.grad.realize()

    t0 = now_ns()
    for _ in range(iters):
        a.grad = None
        b.grad = None
        s = a.matmul(b).sum()
        s.backward()
        # Ensure the backward pass actually runs inside the timed region.
        if a.grad is not None:
            a.grad.realize()
        if b.grad is not None:
            b.grad.realize()
    t1 = now_ns()
    print(t1 - t0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
