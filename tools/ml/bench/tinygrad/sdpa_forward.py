#!/usr/bin/env python3
"""
tinygrad baseline: SDPA forward (float32).

Workload:
- out = sdpa(q,k,v) for q,k,v shape (batch, seq, dim)

Prints: elapsed nanoseconds as a single integer line.
Matches `aster/bench/ml/sdpa_forward.as` defaults and env overrides.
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

    batch = getenv_int("ML_BENCH_SDPA_BATCH", 1)
    seq = getenv_int("ML_BENCH_SDPA_SEQ", 32)
    dim = getenv_int("ML_BENCH_SDPA_DIM", 64)
    iters = getenv_int("ML_BENCH_SDPA_ITERS", 10)
    warmup = getenv_int("TINYGRAD_INNER_WARMUP", 1)

    device = None  # uses Device.DEFAULT (driven by env: DEV / CPU / METAL)

    q = (Tensor.arange(batch * seq * dim, dtype=dtypes.float32, device=device).reshape(batch, seq, dim) * 0.0001).contiguous()
    k = (Tensor.arange(batch * seq * dim, dtype=dtypes.float32, device=device).reshape(batch, seq, dim) * 0.0002).contiguous()
    v = (Tensor.arange(batch * seq * dim, dtype=dtypes.float32, device=device).reshape(batch, seq, dim) * 0.0003).contiguous()
    q.realize()
    k.realize()
    v.realize()

    for _ in range(max(0, warmup)):
        out = q.scaled_dot_product_attention(k, v)
        out.realize()

    t0 = now_ns()
    for _ in range(iters):
        out = q.scaled_dot_product_attention(k, v)
        out.realize()
    t1 = now_ns()
    print(t1 - t0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
