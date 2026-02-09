# Aster ML (tinygrad Port) (v1)

This folder tracks the post-production ML work: a native Aster port of
[`tinygrad`](../../libraries/tinygrad/).

Goals:
- Define a concrete parity target surface for v1.
- Build a deterministic python parity harness (golden vectors + gradients).
- Implement the Aster port (`aster_ml`) with CPU + Metal backends on macOS.

Entry docs:
- `docs/ml/tinygrad_parity.md`: v1 parity surface + acceptance criteria.
- `docs/ml/architecture.md`: module boundaries + ABI conventions.
- `docs/ml/dominance.md`: performance dominance contract + regression guard.
- `tools/ml/must_pass.md`: curated "must pass" subset tracker.

Quickstart:

```bash
# Generates golden vectors using python tinygrad and runs the generated Aster parity runner.
bash tools/ml/run.sh
```

Bench:

```bash
# Compile+run ML microbenches (compile clean + compile noop + runtime median).
bash tools/ml/bench/run.sh

# Compare Aster vs python tinygrad (requires libraries/tinygrad checkout).
bash tools/ml/bench/compare.sh

# Enforce >=20% dominance on the "big" profile (CPU + Metal).
bash tools/ml/bench/dominance.sh
```

Env knobs:
- `ML_GOLDEN_SEED=...` (default: 1)
- `ML_GOLDEN_FUZZ_CASES=...` (default: 5; each adds add/matmul/permute cases)
- `ML_BENCH_RUNS=...` (default: 7)
