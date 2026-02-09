#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"

# Dominance contract:
# For every ML bench in the big profile, require:
#   aster_median_time <= DOM_RATIO * tinygrad_median_time
# i.e. default DOM_RATIO=0.80 => Aster >= 20% faster.
DOM_RATIO="${ML_DOMINANCE_RATIO:-${ML_COMPARE_DOMINANCE_RATIO:-0.80}}"

RUNS="${ML_DOMINANCE_RUNS:-${ML_COMPARE_RUNS:-7}}"
WARMUP="${ML_DOMINANCE_WARMUP:-${ML_COMPARE_WARMUP:-1}}"

TG_CACHE_MODE="${ML_DOMINANCE_TINYGRAD_CACHE_MODE:-${ML_COMPARE_TINYGRAD_CACHE_MODE:-warm}}"
TG_INNER_WARMUP="${ML_DOMINANCE_TINYGRAD_INNER_WARMUP:-${ML_COMPARE_TINYGRAD_INNER_WARMUP:-1}}"
ASTER_INNER_WARMUP="${ML_DOMINANCE_ASTER_INNER_WARMUP:-${ML_COMPARE_ASTER_INNER_WARMUP:-$TG_INNER_WARMUP}}"

# Default: check both CPU and Metal. Override with: ML_DOMINANCE_DEVICES="cpu" etc.
DEVICES_STR="${ML_DOMINANCE_DEVICES:-cpu metal}"
read -r -a DEVICES <<<"$DEVICES_STR"

# Default: big profile only. Override with: ML_DOMINANCE_PROFILES="small big".
PROFILES_STR="${ML_DOMINANCE_PROFILES:-big}"
read -r -a PROFILES <<<"$PROFILES_STR"

TS="$(date +%Y%m%dT%H%M%S)"
OUT_DIR="${ML_DOMINANCE_OUT_DIR:-$ROOT/.context/ml/bench/dominance/$TS}"
mkdir -p "$OUT_DIR"

echo "ML dominance runner:"
echo "- out: $OUT_DIR"
echo "- devices: ${DEVICES_STR}"
echo "- profiles: ${PROFILES_STR}"
echo "- require: aster/tinygrad <= ${DOM_RATIO}x  (big profile intent)"
echo ""

json_paths=()

for prof in "${PROFILES[@]}"; do
  for dev in "${DEVICES[@]}"; do
    run_dir="$OUT_DIR/${dev}_${prof}"
    mkdir -p "$run_dir"

    json="$run_dir/results.json"
    md="$run_dir/results.md"
    out="$run_dir/out"

    # Enforce dominance by default on big only. Can be overridden via env.
    require="${ML_DOMINANCE_REQUIRE:-}"
    if [[ -z "$require" ]]; then
      if [[ "$prof" == "big" ]]; then
        require=1
      else
        require=0
      fi
    fi

    echo "Running: device=$dev profile=$prof (require=$require)"
    ML_BENCH_PROFILE="$prof" \
      ASTER_ML_DEVICE="$dev" \
      TINYGRAD_DEVICE="$dev" \
      ML_COMPARE_RUNS="$RUNS" \
      ML_COMPARE_WARMUP="$WARMUP" \
      ML_COMPARE_TINYGRAD_CACHE_MODE="$TG_CACHE_MODE" \
      ML_COMPARE_TINYGRAD_INNER_WARMUP="$TG_INNER_WARMUP" \
      ML_COMPARE_ASTER_INNER_WARMUP="$ASTER_INNER_WARMUP" \
      ML_COMPARE_OUT_DIR="$out" \
      ML_COMPARE_JSON="$json" \
      ML_COMPARE_MD="$md" \
      ML_COMPARE_REQUIRE_DOMINANCE="$require" \
      ML_COMPARE_DOMINANCE_RATIO="$DOM_RATIO" \
      bash "$ROOT/tools/ml/bench/compare.sh"

    json_paths+=("$json")
  done
done

python3 - "$OUT_DIR" "${json_paths[@]}" <<'PY' >"$OUT_DIR/summary.md"
import json, sys

out_dir = sys.argv[1]
paths = sys.argv[2:]

rows = []
meta0 = None
for p in paths:
  with open(p, "r", encoding="utf-8") as f:
    doc = json.load(f)
  if meta0 is None:
    meta0 = doc.get("meta", {})
  for r in doc.get("results", []):
    bench = r["bench"]
    device = r.get("device") or (doc.get("meta", {}) or {}).get("compare", {}).get("device", "")
    profile = r.get("profile") or (doc.get("meta", {}) or {}).get("compare", {}).get("profile", "")
    am = r["aster"]["runtime"]["median_ns"]
    tm = r["tinygrad"]["runtime"]["median_ns"]
    ratio = (am / tm) if tm else None
    rows.append((bench, device, profile, am, tm, ratio))

# stable ordering for eyeballing diffs
rows.sort(key=lambda x: (x[2], x[1], x[0]))

print("# ML Dominance Summary")
print()
if meta0:
  cfg = meta0.get("compare", {}) or {}
  print("## Config")
  for k in (
    "runs",
    "warmup",
    "tinygrad_cache_mode",
    "tinygrad_inner_warmup",
    "aster_inner_warmup",
    "aster_metal_async",
  ):
    if k in cfg:
      print(f"- {k}: {cfg[k]}")
  print()
  print("## Toolchains")
  for k in ("uname","clang","rustc","python3","asterc","tinygrad_sha"):
    v = meta0.get(k)
    if v:
      print(f"- {k}: {v}")
  print()

print("## Runtime (median ns; lower is better)")
print("| profile | device | bench | aster median | tinygrad median | aster/tinygrad |")
print("|---|---|---|---:|---:|---:|")
for bench, device, profile, am, tm, ratio in rows:
  rs = f"{ratio:.3f}x" if ratio is not None else ""
  print(f"| {profile} | {device} | {bench} | {am} | {tm} | {rs} |")
print()
print("Notes:")
print("- `aster/tinygrad` is a time ratio (median Aster time divided by median tinygrad time).")
print("  - `< 1.0x` means Aster is faster.")
print("  - `<= 0.80x` means Aster is >=20% faster (dominance target).")
PY

echo ""
echo "wrote:"
echo "- $OUT_DIR/summary.md"
for p in "${json_paths[@]}"; do
  d="$(dirname "$p")"
  echo "- $d/results.md"
done
