#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

OUT_DIR="${ML_COMPARE_OUT_DIR:-$ROOT/.context/ml/bench/compare_out}"
mkdir -p "$OUT_DIR"

RESULT_NDJSON="$OUT_DIR/results.ndjson"
RESULT_JSON="${ML_COMPARE_JSON:-$ROOT/.context/ml/bench/results.json}"
RESULT_MD="${ML_COMPARE_MD:-$ROOT/.context/ml/bench/results.md}"

mkdir -p "$(dirname "$RESULT_JSON")" "$(dirname "$RESULT_MD")"

TINYGRAD_DIR="${TINYGRAD_DIR:-$ROOT/libraries/tinygrad}"
if [[ ! -d "$TINYGRAD_DIR/tinygrad" ]]; then
  if [[ -n "${TINYGRAD_AUTO_CLONE:-}" && "${TINYGRAD_AUTO_CLONE}" != "0" ]]; then
    mkdir -p "$(dirname "$TINYGRAD_DIR")"
    git clone --depth 1 https://github.com/tinygrad/tinygrad.git "$TINYGRAD_DIR" >/dev/null
  else
    echo "error: tinygrad not found at $TINYGRAD_DIR" >&2
    echo "hint: git clone https://github.com/tinygrad/tinygrad.git libraries/tinygrad" >&2
    echo "hint: or set TINYGRAD_DIR=/path/to/tinygrad" >&2
    echo "hint: or run once with TINYGRAD_AUTO_CLONE=1" >&2
    exit 2
  fi
fi

ASTER_COMPILER="${ASTER_COMPILER:-$ROOT/tools/build/out/asterc}"
if [[ ! -x "$ASTER_COMPILER" ]]; then
  bash "$ROOT/tools/build/build.sh" "$ROOT/asm/driver/asterc.S" >/dev/null
fi

now_ns() {
  python3 - <<'PY'
import time
print(time.time_ns())
PY
}

calc_stats() {
  python3 -c '
import sys, math
xs=[]
for line in sys.stdin:
  line=line.strip()
  if not line: continue
  xs.append(int(line))
if not xs: raise SystemExit(2)
xs.sort()
median = xs[(len(xs)-1)//2]
mean = sum(xs)/len(xs)
var = sum((x-mean)**2 for x in xs)/len(xs)
stdev = int(round(math.sqrt(var)))
print(median, stdev, len(xs), xs[0], xs[-1])
'
}

fmt_ratio() {
  python3 - "$1" "$2" <<'PY'
import sys
a = float(sys.argv[1])
b = float(sys.argv[2])
if b == 0.0:
  print("inf")
else:
  print(f"{a/b:.3f}x")
PY
}

RUNS="${ML_COMPARE_RUNS:-${ML_BENCH_RUNS:-7}}"
WARMUP="${ML_COMPARE_WARMUP:-1}"

# Which device to run (Aster: ASTER_ML_DEVICE; tinygrad: DEV env via scripts).
# Accepted: cpu|metal. Default: cpu.
ML_DEVICE="${ML_COMPARE_DEVICE:-${ASTER_ML_DEVICE:-cpu}}"
export ASTER_ML_DEVICE="$ML_DEVICE"
export TINYGRAD_DEVICE="${TINYGRAD_DEVICE:-$ML_DEVICE}"

# tinygrad disk cache DB path (one per bench) so we can do cold/warm modes deterministically.
TINYGRAD_CACHE_MODE="${ML_COMPARE_TINYGRAD_CACHE_MODE:-warm}" # warm|cold

# Warmup iterations inside each tinygrad benchmark process. Default:
# - warm: 1 (compile/setup outside timed region)
# - cold: 0 (include cold compile in timed region)
TG_INNER_WARMUP="${ML_COMPARE_TINYGRAD_INNER_WARMUP:-}"
if [[ -z "$TG_INNER_WARMUP" ]]; then
  if [[ "$TINYGRAD_CACHE_MODE" == "cold" ]]; then
    TG_INNER_WARMUP=0
  else
    TG_INNER_WARMUP=1
  fi
fi

# Warmup iterations inside each Aster benchmark process.
ASTER_INNER_WARMUP="${ML_COMPARE_ASTER_INNER_WARMUP:-$TG_INNER_WARMUP}"
export ASTER_INNER_WARMUP

# Optional: batch Metal work until a sync point (dramatically reduces per-op overhead).
ASTER_METAL_ASYNC="${ML_COMPARE_ASTER_METAL_ASYNC:-}"
if [[ -z "$ASTER_METAL_ASYNC" ]]; then
  if [[ "$ML_DEVICE" == "metal" ]]; then
    ASTER_METAL_ASYNC=1
  else
    ASTER_METAL_ASYNC=0
  fi
fi
export ASTER_METAL_ASYNC

# Optional profile helper (env var overrides always win).
ML_PROFILE="${ML_BENCH_PROFILE:-small}" # small|big
if [[ "$ML_PROFILE" == "big" ]]; then
  export ML_BENCH_AUTOGRAD_MATMUL_M="${ML_BENCH_AUTOGRAD_MATMUL_M:-256}"
  export ML_BENCH_AUTOGRAD_MATMUL_K="${ML_BENCH_AUTOGRAD_MATMUL_K:-256}"
  export ML_BENCH_AUTOGRAD_MATMUL_N="${ML_BENCH_AUTOGRAD_MATMUL_N:-256}"
  export ML_BENCH_AUTOGRAD_MATMUL_ITERS="${ML_BENCH_AUTOGRAD_MATMUL_ITERS:-10}"

  export ML_BENCH_TRAIN_MLP_BATCH="${ML_BENCH_TRAIN_MLP_BATCH:-128}"
  export ML_BENCH_TRAIN_MLP_IN_DIM="${ML_BENCH_TRAIN_MLP_IN_DIM:-256}"
  export ML_BENCH_TRAIN_MLP_HID_DIM="${ML_BENCH_TRAIN_MLP_HID_DIM:-256}"
  export ML_BENCH_TRAIN_MLP_OUT_DIM="${ML_BENCH_TRAIN_MLP_OUT_DIM:-128}"
  export ML_BENCH_TRAIN_MLP_ITERS="${ML_BENCH_TRAIN_MLP_ITERS:-5}"

  export ML_BENCH_SDPA_BATCH="${ML_BENCH_SDPA_BATCH:-1}"
  export ML_BENCH_SDPA_SEQ="${ML_BENCH_SDPA_SEQ:-256}"
  export ML_BENCH_SDPA_DIM="${ML_BENCH_SDPA_DIM:-256}"
  export ML_BENCH_SDPA_ITERS="${ML_BENCH_SDPA_ITERS:-5}"
fi

echo "Toolchains:"
echo "- host: $(uname -a)"
echo "- clang: $(clang --version | head -n 1)"
echo "- rustc: $(rustc --version)"
echo "- python3: $(python3 --version)"
echo "- asterc: $ASTER_COMPILER"
echo ""

TG_SHA=""
if command -v git >/dev/null 2>&1 && [[ -d "$TINYGRAD_DIR/.git" ]]; then
  TG_SHA="$(git -C "$TINYGRAD_DIR" rev-parse HEAD 2>/dev/null || true)"
fi
if [[ -n "$TG_SHA" ]]; then
  echo "tinygrad:"
  echo "- path: $TINYGRAD_DIR"
  echo "- sha:  $TG_SHA"
  echo ""
fi

echo "Config:"
echo "- runs:   $RUNS"
echo "- warmup: $WARMUP"
echo "- device: $ML_DEVICE"
echo "- profile: $ML_PROFILE"
echo "- aster inner warmup: $ASTER_INNER_WARMUP"
echo "- aster metal async: $ASTER_METAL_ASYNC"
echo "- tinygrad cache mode: $TINYGRAD_CACHE_MODE"
echo "- tinygrad inner warmup: $TG_INNER_WARMUP"
echo ""

rm -f "$RESULT_NDJSON"

BENCHES=(autograd_matmul train_mlp sdpa_forward)

run_collect() {
  local out_path="$1"
  shift
  local -a cmd=( "$@" )

  for ((i=0;i<WARMUP;i++)); do
    "${cmd[@]}" >/dev/null
  done

  : > "$out_path"
  for ((i=0;i<RUNS;i++)); do
    local t
    t="$("${cmd[@]}")"
    printf '%s\n' "$t" >>"$out_path"
  done
}

for bench in "${BENCHES[@]}"; do
  SRC="$ROOT/aster/bench/ml/$bench.as"
  BIN="$OUT_DIR/aster_$bench"

  # Compile-time (clean + cached no-op) via ASTER_CACHE.
  CACHE_DIR="$OUT_DIR/cache_$bench"
  rm -rf "$CACHE_DIR"
  mkdir -p "$CACHE_DIR"

  rm -f "$BIN" "$BIN.ll"
  t0="$(now_ns)"
  ASTER_CACHE=1 ASTER_CACHE_DIR="$CACHE_DIR" "$ASTER_COMPILER" "$SRC" "$BIN" >/dev/null
  t1="$(now_ns)"
  compile_clean_ns="$((t1 - t0))"

  rm -f "$BIN" "$BIN.ll"
  t2="$(now_ns)"
  ASTER_CACHE=1 ASTER_CACHE_DIR="$CACHE_DIR" "$ASTER_COMPILER" "$SRC" "$BIN" >/dev/null
  t3="$(now_ns)"
  compile_noop_ns="$((t3 - t2))"

  # Aster runtime.
  ASTER_TIMES="$OUT_DIR/aster_${bench}.times"
  run_collect "$ASTER_TIMES" "$BIN"
  read -r aster_med aster_sd aster_n aster_min aster_max <<<"$(calc_stats < "$ASTER_TIMES")"

  # tinygrad runtime (controlled CACHEDB).
  TG_SCRIPT="$ROOT/tools/ml/bench/tinygrad/${bench}.py"
  TG_CACHEDB="$OUT_DIR/tinygrad_${bench}_${ML_DEVICE}.cache.db"
  if [[ "$TINYGRAD_CACHE_MODE" == "cold" ]]; then
    rm -f "$TG_CACHEDB"
  fi

  TINY_TIMES="$OUT_DIR/tinygrad_${bench}.times"
  if [[ "$TINYGRAD_CACHE_MODE" == "cold" ]]; then
    # Cold: clear the cache DB before each measurement run.
    : > "$TINY_TIMES"
    for ((i=0;i<WARMUP;i++)); do
      rm -f "$TG_CACHEDB"
      CACHEDB="$TG_CACHEDB" TINYGRAD_DIR="$TINYGRAD_DIR" TINYGRAD_INNER_WARMUP="$TG_INNER_WARMUP" python3 "$TG_SCRIPT" >/dev/null
    done
    for ((i=0;i<RUNS;i++)); do
      rm -f "$TG_CACHEDB"
      t="$(CACHEDB="$TG_CACHEDB" TINYGRAD_DIR="$TINYGRAD_DIR" TINYGRAD_INNER_WARMUP="$TG_INNER_WARMUP" python3 "$TG_SCRIPT")"
      printf '%s\n' "$t" >>"$TINY_TIMES"
    done
  else
    run_collect "$TINY_TIMES" env CACHEDB="$TG_CACHEDB" TINYGRAD_DIR="$TINYGRAD_DIR" TINYGRAD_INNER_WARMUP="$TG_INNER_WARMUP" python3 "$TG_SCRIPT"
  fi
  read -r tg_med tg_sd tg_n tg_min tg_max <<<"$(calc_stats < "$TINY_TIMES")"

  ratio="$(fmt_ratio "$aster_med" "$tg_med")"

  python3 - <<PY >>"$RESULT_NDJSON"
import json
print(json.dumps({
  "bench": "${bench}",
  "device": "${ML_DEVICE}",
  "profile": "${ML_PROFILE}",
  "tinygrad_cache_mode": "${TINYGRAD_CACHE_MODE}",
  "aster": {
    "compile_clean_ns": ${compile_clean_ns},
    "compile_noop_ns": ${compile_noop_ns},
    "runtime": {"median_ns": ${aster_med}, "stdev_ns": ${aster_sd}, "n": ${aster_n}, "min_ns": ${aster_min}, "max_ns": ${aster_max}},
  },
  "tinygrad": {
    "cachedb": "${TG_CACHEDB}",
    "runtime": {"median_ns": ${tg_med}, "stdev_ns": ${tg_sd}, "n": ${tg_n}, "min_ns": ${tg_min}, "max_ns": ${tg_max}},
  },
  "ratio": {"aster_over_tinygrad_median": ${aster_med} / ${tg_med} if ${tg_med} else None},
}))
PY
done

# Emit markdown + JSON artifact.
python3 - "$ROOT" "$OUT_DIR" "$RESULT_NDJSON" "$RUNS" "$WARMUP" "$ML_DEVICE" "$ML_PROFILE" "$TINYGRAD_CACHE_MODE" "$TG_INNER_WARMUP" "$ASTER_INNER_WARMUP" "$ASTER_METAL_ASYNC" <<'PY' >"$RESULT_JSON"
import json, os, sys, datetime, platform, subprocess

root = sys.argv[1]
out_dir = sys.argv[2]
ndjson = sys.argv[3]
runs = int(sys.argv[4])
warmup = int(sys.argv[5])
device = sys.argv[6]
profile = sys.argv[7]
tg_cache_mode = sys.argv[8]
tg_inner_warmup = int(sys.argv[9])
aster_inner_warmup = int(sys.argv[10])
aster_metal_async = int(sys.argv[11])

rows = []
with open(ndjson, "r", encoding="utf-8") as f:
  for line in f:
    line = line.strip()
    if not line: continue
    rows.append(json.loads(line))

def sh(cmd):
  try:
    return subprocess.check_output(cmd, text=True).strip()
  except Exception:
    return None

tinygrad_path = os.environ.get("TINYGRAD_DIR") or os.path.join(root, "libraries", "tinygrad")

meta = {
  "date": datetime.date.today().isoformat(),
  "compare": {
    "runs": runs,
    "warmup": warmup,
    "device": device,
    "profile": profile,
    "aster_inner_warmup": aster_inner_warmup,
    "aster_metal_async": aster_metal_async,
    "tinygrad_cache_mode": tg_cache_mode,
    "tinygrad_inner_warmup": tg_inner_warmup,
  },
  "host": platform.platform(),
  "uname": sh(["uname", "-a"]),
  "clang": sh(["bash", "-lc", "clang --version | head -n 1"]),
  "rustc": sh(["rustc", "--version"]),
  "python3": sh(["python3", "--version"]),
  "asterc": os.environ.get("ASTER_COMPILER") or os.path.join(root, "tools", "build", "out", "asterc"),
  "tinygrad_path": tinygrad_path,
  "tinygrad_sha": sh(["git", "-C", tinygrad_path, "rev-parse", "HEAD"]),
}

print(json.dumps({"meta": meta, "results": rows}, indent=2, sort_keys=True))
PY

python3 - "$RESULT_JSON" <<'PY' >"$RESULT_MD"
import json, sys

path = sys.argv[1]
with open(path, "r", encoding="utf-8") as f:
  doc = json.load(f)

meta = doc.get("meta", {})
rows = doc.get("results", [])

print("# ML Compare: Aster vs tinygrad")
print()
print(f"Date: {meta.get('date','')}")
print()

cfg = meta.get("compare", {})
if cfg:
  print("## Config")
  for k in (
    "device",
    "profile",
    "runs",
    "warmup",
    "aster_inner_warmup",
    "aster_metal_async",
    "tinygrad_cache_mode",
    "tinygrad_inner_warmup",
  ):
    if k in cfg:
      print(f"- {k}: {cfg[k]}")
  print()

print("## Toolchains")
for k in ("uname","clang","rustc","python3","asterc","tinygrad_sha"):
  v = meta.get(k)
  if v: print(f"- {k}: {v}")
print("")

print("## Runtime (median ns; lower is better)")
print("| bench | device | aster median | aster stdev | tinygrad median | tinygrad stdev | winner | speedup | aster/tinygrad |")
print("|---|---|---:|---:|---:|---:|---|---:|---:|")
for r in rows:
  a = r["aster"]["runtime"]
  t = r["tinygrad"]["runtime"]
  am = a["median_ns"]
  tm = t["median_ns"]
  ratio = (am / tm) if tm else None
  if tm and am:
    if am <= tm:
      winner = "aster"
      speedup = tm / am
    else:
      winner = "tinygrad"
      speedup = am / tm
  else:
    winner = ""
    speedup = None
  ratio_s = f"{ratio:.3f}x" if ratio is not None else ""
  speedup_s = f"{speedup:.3f}x" if speedup is not None else ""
  print(f"| {r['bench']} | {r['device']} | {am} | {a['stdev_ns']} | {tm} | {t['stdev_ns']} | {winner} | {speedup_s} | {ratio_s} |")
print("")
print("Notes:")
print("- `aster/tinygrad` is a *time ratio* (Aster median time divided by tinygrad median time).")
print("  - `< 1.0x` means Aster is faster.")
print("  - `> 1.0x` means tinygrad is faster.")
print("")

print("## Aster Compile Time (ns)")
print("| bench | compile clean ns | compile noop ns |")
print("|---|---:|---:|")
for r in rows:
  print(f"| {r['bench']} | {r['aster']['compile_clean_ns']} | {r['aster']['compile_noop_ns']} |")
print("")
PY

echo "wrote:"
echo "- $RESULT_JSON"
echo "- $RESULT_MD"
echo "- $OUT_DIR/"

if [[ -n "${ML_COMPARE_REQUIRE_DOMINANCE:-}" && "${ML_COMPARE_REQUIRE_DOMINANCE}" != "0" ]]; then
  DOM_RATIO="${ML_COMPARE_DOMINANCE_RATIO:-0.80}"
  python3 - "$RESULT_JSON" "$DOM_RATIO" <<'PY'
import json, sys

path = sys.argv[1]
thr = float(sys.argv[2])

with open(path, "r", encoding="utf-8") as f:
  doc = json.load(f)

fails = []
for r in doc.get("results", []):
  am = r["aster"]["runtime"]["median_ns"]
  tm = r["tinygrad"]["runtime"]["median_ns"]
  if not tm:
    continue
  ratio = am / tm
  if ratio > thr:
    fails.append((r["bench"], ratio, am, tm))

if fails:
  print(f"dominance: FAIL (require aster/tinygrad <= {thr:.3f}x)")
  for bench, ratio, am, tm in fails:
    print(f"- {bench}: aster/tinygrad={ratio:.3f}x  (aster={am} ns, tinygrad={tm} ns)")
  raise SystemExit(1)

print(f"dominance: PASS (all aster/tinygrad <= {thr:.3f}x)")
PY
fi
