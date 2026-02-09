# aster_ml.runtime.ops_blas (v0)
#
# BLAS/Accelerate externs for fast GEMM on CPU (macOS).
#
# Importing this module triggers asterc auto-linking of `-framework Accelerate`
# (see unit flags in `asm/compiler/asterc1_core.c` and the driver in
# `asm/driver/asterc.S`).

use core.libc

# CBLAS constants (subset; stable across implementations).
const CBLAS_ROW_MAJOR is i32 = 101
const CBLAS_COL_MAJOR is i32 = 102

const CBLAS_NO_TRANS is i32 = 111
const CBLAS_TRANS is i32 = 112
const CBLAS_CONJ_TRANS is i32 = 113

# void cblas_sgemm(Order, TransA, TransB, M, N, K, alpha, A, lda, B, ldb, beta, C, ldc)
extern def cblas_sgemm(order is i32, trans_a is i32, trans_b is i32, m is i32, n is i32, k is i32, alpha is f32, a is slice of f32, lda is i32, b is slice of f32, ldb is i32, beta is f32, c is slice of f32, ldc is i32) returns ()

