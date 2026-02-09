#!/usr/bin/env python3
"""
Helpers for tinygrad baseline benchmarks.

These scripts provide a python tinygrad performance baseline for Aster ML.
They are NOT part of the Aster compiler/toolchain.
"""

from __future__ import annotations

import os
import sys
import time


def repo_root() -> str:
    # tools/ml/bench/tinygrad/common.py -> repo root is 4 dirs up
    return os.path.abspath(os.path.join(os.path.dirname(__file__), "..", "..", "..", ".."))


def tinygrad_dir() -> str:
    return os.environ.get("TINYGRAD_DIR") or os.path.join(repo_root(), "libraries", "tinygrad")


def _sanitize_int_env(name: str) -> None:
    v = os.environ.get(name)
    if v is None:
        os.environ[name] = "0"
        return
    vv = v.strip()
    if not vv or any(ch not in "0123456789" for ch in vv):
        os.environ[name] = "0"


def sanitize_env() -> None:
    # tinygrad's getenv(int) casts will throw ValueError if these are non-numeric.
    for k in (
        "DEBUG",
        "IMAGE",
        "BEAM",
        "NOOPT",
        "CI",
        "PROFILE",
        # Device selection vars can also be read as ints.
        "METAL",
        "AMD",
        "NV",
        "CUDA",
        "QCOM",
        "CL",
        "CPU",
        "DSP",
        "WEBGPU",
    ):
        _sanitize_int_env(k)


def select_device() -> str:
    # Map Aster's device naming to tinygrad's.
    dev = os.environ.get("TINYGRAD_DEVICE") or os.environ.get("ASTER_ML_DEVICE") or ""
    dev = dev.strip().lower()
    if dev in ("", "cpu"):
        want = "CPU"
    elif dev == "metal":
        want = "METAL"
    else:
        # Allow passing "CPU"/"METAL" directly.
        want = dev.upper()

    # tinygrad asserts if multiple devices are selected in env. Force a single one.
    os.environ["DEV"] = want
    for d in ("METAL", "AMD", "NV", "CUDA", "QCOM", "CL", "CPU", "DSP", "WEBGPU"):
        os.environ[d] = "1" if d == want else "0"

    return want


def ensure_tinygrad_on_path() -> str:
    tg = tinygrad_dir()
    if not os.path.isdir(os.path.join(tg, "tinygrad")):
        sys.stderr.write(f"error: tinygrad not found at {tg}\n")
        sys.stderr.write("hint: clone tinygrad to libraries/tinygrad or set TINYGRAD_DIR\n")
        sys.exit(2)
    sys.path.insert(0, tg)
    return tg


def setup_tinygrad() -> tuple[str, str]:
    sanitize_env()
    dev = select_device()
    tg = ensure_tinygrad_on_path()
    return tg, dev


def getenv_int(name: str, default: int) -> int:
    v = os.environ.get(name)
    if v is None:
        return default
    vv = v.strip()
    if not vv:
        return default
    try:
        return int(vv, 10)
    except Exception:
        return default


def now_ns() -> int:
    return time.time_ns()

