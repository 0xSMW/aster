# aster_ml.runtime.ops_metal (v0)
#
# Metal runtime hooks. These functions are implemented in
# `asm/compiler/ml_metal_rt.m` and auto-linked when this module is imported.

use core.libc

# Buffer allocation/free (shared storage so CPU can read/write `data`).
extern def aster_metal_buf_alloc(nbytes is usize, out_base is mut ref MutString, out_data is mut ref MutString) returns i32
extern def aster_metal_buf_free(base is MutString) returns ()
extern def aster_metal_sync() returns i32

def metal_buf_alloc(nbytes is usize, out_base is mut ref MutString, out_data is mut ref MutString) returns i32
    return aster_metal_buf_alloc(nbytes, out_base, out_data)

def metal_buf_free(base is MutString) returns ()
    aster_metal_buf_free(base)
    return


def metal_sync() returns i32
    # Ensure all queued Metal work is complete.
    return aster_metal_sync()


# Kernels (v0 subset)
extern def aster_metal_add_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, n is usize) returns i32
extern def aster_metal_fill_f32(out_base is MutString, out_off is usize, n is usize, v is f32) returns i32
extern def aster_metal_mul_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, n is usize) returns i32
extern def aster_metal_relu_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, n is usize) returns i32
extern def aster_metal_matmul_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, m is usize, k is usize, n is usize) returns i32
extern def aster_metal_gemm_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, m is usize, n is usize, k is usize, trans_a is i32, trans_b is i32, alpha is f32, beta is f32) returns i32
extern def aster_metal_softmax_rows_f32(out_base is MutString, out_off is usize, in_base is MutString, in_off is usize, rows is usize, cols is usize) returns i32
extern def aster_metal_add_scalar_ptr_f32(dst_base is MutString, dst_off is usize, scalar_base is MutString, scalar_off is usize, n is usize) returns i32
extern def aster_metal_sum_all_f32(out_base is MutString, out_off is usize, in_base is MutString, in_off is usize, n is usize) returns i32

def metal_add_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, n is usize) returns i32
    return aster_metal_add_f32(out_base, out_off, a_base, a_off, b_base, b_off, n)

def metal_fill_f32(out_base is MutString, out_off is usize, n is usize, v is f32) returns i32
    return aster_metal_fill_f32(out_base, out_off, n, v)

def metal_mul_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, n is usize) returns i32
    return aster_metal_mul_f32(out_base, out_off, a_base, a_off, b_base, b_off, n)

def metal_relu_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, n is usize) returns i32
    return aster_metal_relu_f32(out_base, out_off, a_base, a_off, n)

def metal_matmul_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, m is usize, k is usize, n is usize) returns i32
    # out: (m,n), a: (m,k), b: (k,n) in row-major contiguous float32.
    return aster_metal_matmul_f32(out_base, out_off, a_base, a_off, b_base, b_off, m, k, n)


def metal_gemm_f32(out_base is MutString, out_off is usize, a_base is MutString, a_off is usize, b_base is MutString, b_off is usize, m is usize, n is usize, k is usize, trans_a is i32, trans_b is i32, alpha is f32, beta is f32) returns i32
    # out: (m,n) = alpha * op(a) * op(b) + beta * out
    return aster_metal_gemm_f32(out_base, out_off, a_base, a_off, b_base, b_off, m, n, k, trans_a, trans_b, alpha, beta)


def metal_softmax_rows_f32(out_base is MutString, out_off is usize, in_base is MutString, in_off is usize, rows is usize, cols is usize) returns i32
    # out[i,j] = exp(in[i,j]) / sum_k exp(in[i,k])  (softmax over columns)
    return aster_metal_softmax_rows_f32(out_base, out_off, in_base, in_off, rows, cols)

def metal_add_scalar_ptr_f32(dst_base is MutString, dst_off is usize, scalar_base is MutString, scalar_off is usize, n is usize) returns i32
    # dst[i] += scalar[0]
    return aster_metal_add_scalar_ptr_f32(dst_base, dst_off, scalar_base, scalar_off, n)

def metal_sum_all_f32(out_base is MutString, out_off is usize, in_base is MutString, in_off is usize, n is usize) returns i32
    # out[0] = sum(in[0:n])
    return aster_metal_sum_all_f32(out_base, out_off, in_base, in_off, n)
