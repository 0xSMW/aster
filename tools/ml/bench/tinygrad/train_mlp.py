#!/usr/bin/env python3
"""
tinygrad baseline: tiny MLP training step (float32).

Workload:
- forward: l2(relu(l1(x)))
- loss: sum((yhat - y)^2)
- backward + AdamW step

Prints: elapsed nanoseconds as a single integer line.
Matches `aster/bench/ml/train_mlp.as` defaults and env overrides.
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
    from tinygrad.nn import Linear  # type: ignore
    from tinygrad.nn.optim import AdamW  # type: ignore

    batch = getenv_int("ML_BENCH_TRAIN_MLP_BATCH", 32)
    in_dim = getenv_int("ML_BENCH_TRAIN_MLP_IN_DIM", 64)
    hid_dim = getenv_int("ML_BENCH_TRAIN_MLP_HID_DIM", 64)
    out_dim = getenv_int("ML_BENCH_TRAIN_MLP_OUT_DIM", 32)
    iters = getenv_int("ML_BENCH_TRAIN_MLP_ITERS", 10)
    warmup = getenv_int("TINYGRAD_INNER_WARMUP", 1)

    device = None  # uses Device.DEFAULT (driven by env: DEV / CPU / METAL)

    # Match Aster: x is deterministic, no grad.
    x = (Tensor.arange(batch * in_dim, dtype=dtypes.float32, device=device).reshape(batch, in_dim) * 0.001).contiguous()
    # Match Aster: store -y so diff = yhat + yneg.
    yneg = (Tensor.arange(batch * out_dim, dtype=dtypes.float32, device=device).reshape(batch, out_dim) * (-0.0005)).contiguous()
    x.realize()
    yneg.realize()

    # Match Aster: Linear is weight-only (no bias).
    l1 = Linear(in_dim, hid_dim, bias=False)
    l2 = Linear(hid_dim, out_dim, bias=False)

    # Deterministic weight init like Aster: w[i] = (i+1)*0.01 (row-major).
    l1.weight.assign(((Tensor.arange(hid_dim * in_dim, dtype=dtypes.float32, device=device).reshape(hid_dim, in_dim) + 1.0) * 0.01).contiguous())
    l2.weight.assign(((Tensor.arange(out_dim * hid_dim, dtype=dtypes.float32, device=device).reshape(out_dim, hid_dim) + 1.0) * 0.01).contiguous())
    l1.weight.realize()
    l2.weight.realize()

    # tinygrad optimizer requires Tensor.training enabled.
    Tensor.training = True
    opt = AdamW([l1.weight, l2.weight], lr=0.01, b1=0.90, b2=0.999, eps=1e-8, weight_decay=0.0)

    for _ in range(max(0, warmup)):
        opt.zero_grad()
        yhat = l2(l1(x).relu())
        diff = yhat + yneg
        loss = (diff * diff).sum()
        loss.backward()
        opt.step()

    t0 = now_ns()
    for _ in range(iters):
        opt.zero_grad()
        yhat = l2(l1(x).relu())
        diff = yhat + yneg
        loss = (diff * diff).sum()
        loss.backward()
        opt.step()
    t1 = now_ns()
    print(t1 - t0)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
