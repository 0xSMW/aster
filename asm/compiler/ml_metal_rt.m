// Aster ML Metal runtime helpers (v0).
//
// This file is compiled into tools/build/out/ml_metal_rt.o and is meant to be
// linked into produced Aster binaries when `src/aster_ml/runtime/ops_metal.as`
// is imported (auto-link in asterc unit flags).
//
// Policy note: This is a runtime helper, not a compiler shim. Kernels are
// compiled by Metal at runtime.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalPerformanceShaders/MetalPerformanceShaders.h>
#import <CoreFoundation/CoreFoundation.h>

#include <pthread.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct {
  id<MTLDevice> dev;
  id<MTLCommandQueue> q;
  id<MTLLibrary> lib;
  id<MTLComputePipelineState> add_f32;
  id<MTLComputePipelineState> fill_f32;
  id<MTLComputePipelineState> mul_f32;
  id<MTLComputePipelineState> relu_f32;
  id<MTLComputePipelineState> add_scalar_ptr_f32;
  id<MTLComputePipelineState> sum_all_f32;
  id<MTLComputePipelineState> matmul_f32;
  MPSMatrixMultiplication* gemm_cache[8];
  uint32_t gemm_m[8];
  uint32_t gemm_n[8];
  uint32_t gemm_k[8];
  uint8_t gemm_ta[8];
  uint8_t gemm_tb[8];
  uint32_t gemm_alpha_bits[8];
  uint32_t gemm_beta_bits[8];
  uint32_t gemm_len;
  MPSMatrixSoftMax* softmax_f32;
  id<MTLCommandBuffer> pending_cb;
  int inited_devq;
} AsterMetalCtx;

static AsterMetalCtx g_ctx = {0};
static pthread_mutex_t g_metal_lock = PTHREAD_MUTEX_INITIALIZER;

static inline int env_enabled(const char* name) {
  const char* v = getenv(name);
  if (!v || !v[0]) return 0;
  if (v[0] == '0' && v[1] == 0) return 0;
  return 1;
}

static int aster_metal_async_enabled(void) {
  // Process-lifetime toggle (read once).
  static int inited = 0;
  static int enabled = 0;
  if (!inited) {
    enabled = env_enabled("ASTER_METAL_ASYNC");
    inited = 1;
  }
  return enabled;
}

static id<MTLCommandBuffer> aster_metal_pending_cb_locked(void) {
  if (g_ctx.pending_cb) return g_ctx.pending_cb;
  id<MTLCommandBuffer> cb = [g_ctx.q commandBuffer];
  if (!cb) return nil;
#if !__has_feature(objc_arc)
  [cb retain];
#endif
  g_ctx.pending_cb = cb;
  return cb;
}

static inline uint32_t f32_bits(float x) {
  uint32_t u = 0;
  memcpy(&u, &x, sizeof(u));
  return u;
}

static MPSMatrixMultiplication* aster_metal_gemm_get_locked(uint32_t m, uint32_t n, uint32_t k, uint32_t ta, uint32_t tb, float alpha,
                                                           float beta) {
  const uint32_t ab = f32_bits(alpha);
  const uint32_t bb = f32_bits(beta);
  for (uint32_t i = 0; i < g_ctx.gemm_len; i++) {
    if (g_ctx.gemm_m[i] == m && g_ctx.gemm_n[i] == n && g_ctx.gemm_k[i] == k && g_ctx.gemm_ta[i] == (uint8_t)ta &&
        g_ctx.gemm_tb[i] == (uint8_t)tb && g_ctx.gemm_alpha_bits[i] == ab && g_ctx.gemm_beta_bits[i] == bb) {
      return g_ctx.gemm_cache[i];
    }
  }

  MPSMatrixMultiplication* gemm =
      [[MPSMatrixMultiplication alloc] initWithDevice:g_ctx.dev
                                       transposeLeft:(ta != 0)
                                      transposeRight:(tb != 0)
                                          resultRows:m
                                       resultColumns:n
                                     interiorColumns:k
                                               alpha:alpha
                                                beta:beta];
  if (!gemm) return nil;

  uint32_t idx = g_ctx.gemm_len;
  if (idx < 8) {
    g_ctx.gemm_len++;
  } else {
    idx = 0;
#if !__has_feature(objc_arc)
    if (g_ctx.gemm_cache[idx]) [g_ctx.gemm_cache[idx] release];
#endif
  }
  g_ctx.gemm_cache[idx] = gemm;
  g_ctx.gemm_m[idx] = m;
  g_ctx.gemm_n[idx] = n;
  g_ctx.gemm_k[idx] = k;
  g_ctx.gemm_ta[idx] = (uint8_t)ta;
  g_ctx.gemm_tb[idx] = (uint8_t)tb;
  g_ctx.gemm_alpha_bits[idx] = ab;
  g_ctx.gemm_beta_bits[idx] = bb;
  return gemm;
}

static const char* kSrc =
    "#include <metal_stdlib>\n"
    "using namespace metal;\n"
    "\n"
    "kernel void add_f32(device const float* a [[buffer(0)]],\n"
    "                    device const float* b [[buffer(1)]],\n"
    "                    device float* out [[buffer(2)]],\n"
    "                    uint gid [[thread_position_in_grid]]) {\n"
    "  out[gid] = a[gid] + b[gid];\n"
    "}\n"
    "\n"
    "kernel void mul_f32(device const float* a [[buffer(0)]],\n"
    "                    device const float* b [[buffer(1)]],\n"
    "                    device float* out [[buffer(2)]],\n"
    "                    uint gid [[thread_position_in_grid]]) {\n"
    "  out[gid] = a[gid] * b[gid];\n"
    "}\n"
    "\n"
    "kernel void relu_f32(device const float* a [[buffer(0)]],\n"
    "                     device float* out [[buffer(1)]],\n"
    "                     uint gid [[thread_position_in_grid]]) {\n"
    "  float x = a[gid];\n"
    "  out[gid] = (x < 0.0f) ? 0.0f : x;\n"
    "}\n";

// Append additional kernels at build-time to keep a single MTLLibrary.
static const char* kSrcMatmul =
    "\n"
    "kernel void matmul_f32(device const float* a [[buffer(0)]],\n"
    "                       device const float* b [[buffer(1)]],\n"
    "                       device float* out [[buffer(2)]],\n"
    "                       constant uint& M [[buffer(3)]],\n"
    "                       constant uint& K [[buffer(4)]],\n"
    "                       constant uint& N [[buffer(5)]],\n"
    "                       uint gid [[thread_position_in_grid]]) {\n"
    "  if (N == 0) return;\n"
    "  uint row = gid / N;\n"
    "  uint col = gid - (row * N);\n"
    "  if (row >= M || col >= N) return;\n"
    "  float acc = 0.0f;\n"
    "  for (uint p = 0; p < K; p++) {\n"
    "    acc += a[row * K + p] * b[p * N + col];\n"
    "  }\n"
    "  out[row * N + col] = acc;\n"
    "}\n";

static const char* kSrcExtra =
    "\n"
    "kernel void fill_f32(device float* out [[buffer(0)]],\n"
    "                     constant float& v [[buffer(1)]],\n"
    "                     uint gid [[thread_position_in_grid]]) {\n"
    "  out[gid] = v;\n"
    "}\n"
    "\n"
    "kernel void add_scalar_ptr_f32(device float* dst [[buffer(0)]],\n"
    "                              device const float* scalar [[buffer(1)]],\n"
    "                              uint gid [[thread_position_in_grid]]) {\n"
    "  dst[gid] = dst[gid] + scalar[0];\n"
    "}\n"
    "\n"
    "kernel void sum_all_f32(device const float* a [[buffer(0)]],\n"
    "                        device float* out [[buffer(1)]],\n"
    "                        constant uint& N [[buffer(2)]],\n"
    "                        uint tid [[thread_position_in_threadgroup]]) {\n"
    "  threadgroup float tmp[256];\n"
    "  float acc = 0.0f;\n"
    "  for (uint i = tid; i < N; i += 256) {\n"
    "    acc += a[i];\n"
    "  }\n"
    "  tmp[tid] = acc;\n"
    "  threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  for (uint s = 128; s > 0; s >>= 1) {\n"
    "    if (tid < s) tmp[tid] += tmp[tid + s];\n"
    "    threadgroup_barrier(mem_flags::mem_threadgroup);\n"
    "  }\n"
    "  if (tid == 0) out[0] = tmp[0];\n"
    "}\n";

static int aster_metal_init_devq_locked(void) {
  if (g_ctx.inited_devq) return 0;
  @autoreleasepool {
    g_ctx.dev = MTLCreateSystemDefaultDevice();
    if (!g_ctx.dev) return 1;
    g_ctx.q = [g_ctx.dev newCommandQueue];
    if (!g_ctx.q) return 1;
    g_ctx.inited_devq = 1;
    return 0;
  }
}

static int aster_metal_init_devq(void) {
  pthread_mutex_lock(&g_metal_lock);
  int rc = aster_metal_init_devq_locked();
  pthread_mutex_unlock(&g_metal_lock);
  return rc;
}

static int aster_metal_ensure_library_locked(void) {
  if (g_ctx.lib) return 0;
  if (aster_metal_init_devq_locked() != 0) return 1;
  @autoreleasepool {
    NSError* err = nil;
    // Single compiled library cached for the process lifetime.
    NSString* src = [NSString stringWithFormat:@"%s%s%s", kSrc, kSrcMatmul, kSrcExtra];
    g_ctx.lib = [g_ctx.dev newLibraryWithSource:src options:nil error:&err];
    return g_ctx.lib ? 0 : 1;
  }
}

static int aster_metal_ensure_library(void) {
  pthread_mutex_lock(&g_metal_lock);
  int rc = aster_metal_ensure_library_locked();
  pthread_mutex_unlock(&g_metal_lock);
  return rc;
}

static int aster_metal_ensure_pso_locked(id<MTLComputePipelineState>* out, const char* name_cstr) {
  if (!out) return 1;
  if (*out) return 0;
  if (aster_metal_ensure_library_locked() != 0) return 1;
  @autoreleasepool {
    NSError* err = nil;
    NSString* name = [NSString stringWithUTF8String:name_cstr];
    if (!name) return 1;
    id<MTLFunction> f = [g_ctx.lib newFunctionWithName:name];
    if (!f) return 1;
    id<MTLComputePipelineState> pso = [g_ctx.dev newComputePipelineStateWithFunction:f error:&err];
#if !__has_feature(objc_arc)
    [f release];
#endif
    if (!pso) return 1;
    *out = pso;
    return 0;
  }
}

static int aster_metal_ensure_pso(id<MTLComputePipelineState>* out, const char* name_cstr) {
  pthread_mutex_lock(&g_metal_lock);
  int rc = aster_metal_ensure_pso_locked(out, name_cstr);
  pthread_mutex_unlock(&g_metal_lock);
  return rc;
}

static id<MTLCommandBuffer> aster_metal_get_cb(int async) {
  if (!async) return [g_ctx.q commandBuffer];
  pthread_mutex_lock(&g_metal_lock);
  id<MTLCommandBuffer> cb = aster_metal_pending_cb_locked();
  pthread_mutex_unlock(&g_metal_lock);
  return cb;
}

static int dispatch_1d(id<MTLComputePipelineState> pso, id<MTLBuffer> b0, NSUInteger o0, id<MTLBuffer> b1, NSUInteger o1,
                       id<MTLBuffer> b2, NSUInteger o2, uint64_t n, int nargs) {
  if (n == 0) return 0;
  @autoreleasepool {
    const int async = aster_metal_async_enabled();
    id<MTLCommandBuffer> cb = aster_metal_get_cb(async);
    if (!cb) return 1;
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return 1;
    [enc setComputePipelineState:pso];
    if (nargs >= 1) [enc setBuffer:b0 offset:o0 atIndex:0];
    if (nargs >= 2) [enc setBuffer:b1 offset:o1 atIndex:1];
    if (nargs >= 3) [enc setBuffer:b2 offset:o2 atIndex:2];

    MTLSize grid = MTLSizeMake((NSUInteger)n, 1, 1);
    NSUInteger tg = pso.maxTotalThreadsPerThreadgroup;
    if (tg == 0) tg = 1;
    if (tg > (NSUInteger)n) tg = (NSUInteger)n;
    MTLSize th = MTLSizeMake(tg, 1, 1);
    [enc dispatchThreads:grid threadsPerThreadgroup:th];
    [enc endEncoding];
    if (!async) {
      [cb commit];
      [cb waitUntilCompleted];
    }
    return 0;
  }
}

static int dispatch_matmul_f32(id<MTLComputePipelineState> pso, id<MTLBuffer> out_b, NSUInteger out_o, id<MTLBuffer> a_b, NSUInteger a_o,
                               id<MTLBuffer> b_b, NSUInteger b_o, uint32_t m, uint32_t k, uint32_t n) {
  uint64_t total = (uint64_t)m * (uint64_t)n;
  if (total == 0) return 0;
  if (total > (uint64_t)UINTPTR_MAX) return 1;
  @autoreleasepool {
    const int async = aster_metal_async_enabled();
    id<MTLCommandBuffer> cb = aster_metal_get_cb(async);
    if (!cb) return 1;
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return 1;
    [enc setComputePipelineState:pso];
    [enc setBuffer:a_b offset:a_o atIndex:0];
    [enc setBuffer:b_b offset:b_o atIndex:1];
    [enc setBuffer:out_b offset:out_o atIndex:2];
    [enc setBytes:&m length:sizeof(m) atIndex:3];
    [enc setBytes:&k length:sizeof(k) atIndex:4];
    [enc setBytes:&n length:sizeof(n) atIndex:5];

    MTLSize grid = MTLSizeMake((NSUInteger)total, 1, 1);
    NSUInteger tg = pso.maxTotalThreadsPerThreadgroup;
    if (tg == 0) tg = 1;
    if (tg > (NSUInteger)total) tg = (NSUInteger)total;
    MTLSize th = MTLSizeMake(tg, 1, 1);
    [enc dispatchThreads:grid threadsPerThreadgroup:th];
    [enc endEncoding];
    if (!async) {
      [cb commit];
      [cb waitUntilCompleted];
    }
    return 0;
  }
}

int aster_metal_buf_alloc(uint64_t nbytes, void** out_base, void** out_data) {
  if (!out_base || !out_data) return 1;
  *out_base = NULL;
  *out_data = NULL;
  if (aster_metal_init_devq() != 0) return 1;
  @autoreleasepool {
    // Shared storage so Aster can read/write via `contents`.
    id<MTLBuffer> buf = [g_ctx.dev newBufferWithLength:(NSUInteger)nbytes options:MTLResourceStorageModeShared];
    if (!buf) return 1;
#if __has_feature(objc_arc)
    // Under ARC, transfer ownership of `buf` to the opaque handle so it
    // doesn't get released when `buf` goes out of scope.
    *out_base = (void*)CFBridgingRetain(buf);
#else
    // MRC: `newBufferWithLength` returns retained (+1). Caller frees via
    // `aster_metal_buf_free`, which sends `release`.
    *out_base = (__bridge void*)buf;
#endif
    *out_data = [buf contents];
    return (*out_data != NULL) ? 0 : 1;
  }
}

void aster_metal_buf_free(void* base) {
  if (!base) return;
  @autoreleasepool {
#if __has_feature(objc_arc)
    CFRelease((CFTypeRef)base);
#else
    id obj = (__bridge id)base;
    [obj release];
#endif
  }
}

int aster_metal_sync(void) {
  pthread_mutex_lock(&g_metal_lock);
  id<MTLCommandBuffer> cb = g_ctx.pending_cb;
  g_ctx.pending_cb = nil;
  pthread_mutex_unlock(&g_metal_lock);
  if (!cb) return 0;
  @autoreleasepool {
    [cb commit];
    [cb waitUntilCompleted];
#if !__has_feature(objc_arc)
    [cb release];
#endif
    return 0;
  }
}

int aster_metal_add_f32(void* out_base, uint64_t out_off, void* a_base, uint64_t a_off, void* b_base, uint64_t b_off, uint64_t n) {
  if (aster_metal_init_devq() != 0) return 1;
  if (aster_metal_ensure_pso(&g_ctx.add_f32, "add_f32") != 0) return 1;
  return dispatch_1d(g_ctx.add_f32, (__bridge id<MTLBuffer>)a_base, (NSUInteger)a_off, (__bridge id<MTLBuffer>)b_base, (NSUInteger)b_off,
                     (__bridge id<MTLBuffer>)out_base, (NSUInteger)out_off, n, 3);
}

int aster_metal_fill_f32(void* out_base, uint64_t out_off, uint64_t n, float v) {
  if (!out_base) return 1;
  if (n == 0) return 0;
  if (aster_metal_init_devq() != 0) return 1;
  if (aster_metal_ensure_pso(&g_ctx.fill_f32, "fill_f32") != 0) return 1;
  const int async = aster_metal_async_enabled();
  @autoreleasepool {
    id<MTLCommandBuffer> cb = aster_metal_get_cb(async);
    if (!cb) return 1;
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return 1;
    [enc setComputePipelineState:g_ctx.fill_f32];
    [enc setBuffer:(__bridge id<MTLBuffer>)out_base offset:(NSUInteger)out_off atIndex:0];
    [enc setBytes:&v length:sizeof(v) atIndex:1];

    MTLSize grid = MTLSizeMake((NSUInteger)n, 1, 1);
    NSUInteger tg = g_ctx.fill_f32.maxTotalThreadsPerThreadgroup;
    if (tg == 0) tg = 1;
    if (tg > (NSUInteger)n) tg = (NSUInteger)n;
    MTLSize th = MTLSizeMake(tg, 1, 1);
    [enc dispatchThreads:grid threadsPerThreadgroup:th];
    [enc endEncoding];
    if (!async) {
      [cb commit];
      [cb waitUntilCompleted];
    }
    return 0;
  }
}

int aster_metal_mul_f32(void* out_base, uint64_t out_off, void* a_base, uint64_t a_off, void* b_base, uint64_t b_off, uint64_t n) {
  if (aster_metal_init_devq() != 0) return 1;
  if (aster_metal_ensure_pso(&g_ctx.mul_f32, "mul_f32") != 0) return 1;
  return dispatch_1d(g_ctx.mul_f32, (__bridge id<MTLBuffer>)a_base, (NSUInteger)a_off, (__bridge id<MTLBuffer>)b_base, (NSUInteger)b_off,
                     (__bridge id<MTLBuffer>)out_base, (NSUInteger)out_off, n, 3);
}

int aster_metal_relu_f32(void* out_base, uint64_t out_off, void* a_base, uint64_t a_off, uint64_t n) {
  if (aster_metal_init_devq() != 0) return 1;
  if (aster_metal_ensure_pso(&g_ctx.relu_f32, "relu_f32") != 0) return 1;
  return dispatch_1d(g_ctx.relu_f32, (__bridge id<MTLBuffer>)a_base, (NSUInteger)a_off, (__bridge id<MTLBuffer>)out_base, (NSUInteger)out_off, NULL, 0, n, 2);
}

int aster_metal_gemm_f32(void* out_base, uint64_t out_off, void* a_base, uint64_t a_off, void* b_base, uint64_t b_off, uint64_t m, uint64_t n,
                         uint64_t k, uint32_t trans_a, uint32_t trans_b, float alpha, float beta) {
  if (!out_base || !a_base || !b_base) return 1;
  if (aster_metal_init_devq() != 0) return 1;
  if (m == 0 || n == 0) return 0;
  if (m > UINT32_MAX || n > UINT32_MAX || k > UINT32_MAX) return 1;

  // If K=0, GEMM reduces to C := beta*C. Handle on CPU since it's rare.
  if (k == 0) {
    id<MTLBuffer> out_b = (__bridge id<MTLBuffer>)out_base;
    uint8_t* outp = (uint8_t*)[out_b contents];
    if (!outp) return 1;
    outp += (NSUInteger)out_off;
    const uint64_t elems = m * n;
    if (elems > UINT64_MAX / sizeof(float)) return 1;
    float* fp = (float*)outp;
    if (beta == 0.0f) {
      memset(fp, 0, (size_t)elems * sizeof(float));
      return 0;
    }
    for (uint64_t i = 0; i < elems; i++) fp[i] *= beta;
    return 0;
  }

  MPSMatrixMultiplication* gemm = nil;
  pthread_mutex_lock(&g_metal_lock);
  if (aster_metal_init_devq_locked() != 0) {
    pthread_mutex_unlock(&g_metal_lock);
    return 1;
  }
  gemm = aster_metal_gemm_get_locked((uint32_t)m, (uint32_t)n, (uint32_t)k, trans_a, trans_b, alpha, beta);
  pthread_mutex_unlock(&g_metal_lock);
  if (!gemm) return 1;

  @autoreleasepool {
    const NSUInteger M = (NSUInteger)m;
    const NSUInteger N = (NSUInteger)n;
    const NSUInteger K = (NSUInteger)k;

    const NSUInteger a_rows = trans_a ? K : M;
    const NSUInteger a_cols = trans_a ? M : K;
    const NSUInteger b_rows = trans_b ? N : K;
    const NSUInteger b_cols = trans_b ? K : N;

    const NSUInteger a_row_bytes = a_cols * sizeof(float);
    const NSUInteger b_row_bytes = b_cols * sizeof(float);
    const NSUInteger c_row_bytes = N * sizeof(float);

    MPSMatrixDescriptor* descA = [MPSMatrixDescriptor matrixDescriptorWithRows:a_rows columns:a_cols rowBytes:a_row_bytes dataType:MPSDataTypeFloat32];
    MPSMatrixDescriptor* descB = [MPSMatrixDescriptor matrixDescriptorWithRows:b_rows columns:b_cols rowBytes:b_row_bytes dataType:MPSDataTypeFloat32];
    MPSMatrixDescriptor* descC = [MPSMatrixDescriptor matrixDescriptorWithRows:M columns:N rowBytes:c_row_bytes dataType:MPSDataTypeFloat32];
    if (!descA || !descB || !descC) return 1;

    MPSMatrix* A = [[MPSMatrix alloc] initWithBuffer:(__bridge id<MTLBuffer>)a_base offset:(NSUInteger)a_off descriptor:descA];
    MPSMatrix* B = [[MPSMatrix alloc] initWithBuffer:(__bridge id<MTLBuffer>)b_base offset:(NSUInteger)b_off descriptor:descB];
    MPSMatrix* C = [[MPSMatrix alloc] initWithBuffer:(__bridge id<MTLBuffer>)out_base offset:(NSUInteger)out_off descriptor:descC];
    if (!A || !B || !C) {
#if !__has_feature(objc_arc)
      if (A) [A release];
      if (B) [B release];
      if (C) [C release];
#endif
      return 1;
    }

    const int async = aster_metal_async_enabled();
    id<MTLCommandBuffer> cb = aster_metal_get_cb(async);
    if (!cb) {
#if !__has_feature(objc_arc)
      [A release];
      [B release];
      [C release];
#endif
      return 1;
    }
    [gemm encodeToCommandBuffer:cb leftMatrix:A rightMatrix:B resultMatrix:C];
#if !__has_feature(objc_arc)
    [A release];
    [B release];
    [C release];
#endif
    if (!async) {
      [cb commit];
      [cb waitUntilCompleted];
    }
    return 0;
  }
}

int aster_metal_softmax_rows_f32(void* out_base, uint64_t out_off, void* in_base, uint64_t in_off, uint64_t rows, uint64_t cols) {
  if (!out_base || !in_base) return 1;
  if (aster_metal_init_devq() != 0) return 1;
  if (rows == 0 || cols == 0) return 0;
  if (rows > UINT32_MAX || cols > UINT32_MAX) return 1;

  MPSMatrixSoftMax* sm = nil;
  pthread_mutex_lock(&g_metal_lock);
  if (aster_metal_init_devq_locked() != 0) {
    pthread_mutex_unlock(&g_metal_lock);
    return 1;
  }
  if (!g_ctx.softmax_f32) {
    g_ctx.softmax_f32 = [[MPSMatrixSoftMax alloc] initWithDevice:g_ctx.dev];
  }
  sm = g_ctx.softmax_f32;
  pthread_mutex_unlock(&g_metal_lock);
  if (!sm) return 1;

  @autoreleasepool {
    const NSUInteger R = (NSUInteger)rows;
    const NSUInteger C = (NSUInteger)cols;
    const NSUInteger rb = C * sizeof(float);
    MPSMatrixDescriptor* desc = [MPSMatrixDescriptor matrixDescriptorWithRows:R columns:C rowBytes:rb dataType:MPSDataTypeFloat32];
    if (!desc) return 1;

    MPSMatrix* In = [[MPSMatrix alloc] initWithBuffer:(__bridge id<MTLBuffer>)in_base offset:(NSUInteger)in_off descriptor:desc];
    MPSMatrix* Out = [[MPSMatrix alloc] initWithBuffer:(__bridge id<MTLBuffer>)out_base offset:(NSUInteger)out_off descriptor:desc];
    if (!In || !Out) {
#if !__has_feature(objc_arc)
      if (In) [In release];
      if (Out) [Out release];
#endif
      return 1;
    }

    sm.sourceRows = R;
    sm.sourceColumns = C;

    const int async = aster_metal_async_enabled();
    id<MTLCommandBuffer> cb = aster_metal_get_cb(async);
    if (!cb) {
#if !__has_feature(objc_arc)
      [In release];
      [Out release];
#endif
      return 1;
    }
    [sm encodeToCommandBuffer:cb inputMatrix:In resultMatrix:Out];
#if !__has_feature(objc_arc)
    [In release];
    [Out release];
#endif
    if (!async) {
      [cb commit];
      [cb waitUntilCompleted];
    }
    return 0;
  }
}

int aster_metal_matmul_f32(void* out_base, uint64_t out_off, void* a_base, uint64_t a_off, void* b_base, uint64_t b_off, uint64_t m,
                           uint64_t k, uint64_t n) {
  // Route matmul through the MPS GEMM implementation for performance.
  return aster_metal_gemm_f32(out_base, out_off, a_base, a_off, b_base, b_off, m, n, k, 0, 0, 1.0f, 0.0f);
}

int aster_metal_add_scalar_ptr_f32(void* dst_base, uint64_t dst_off, void* scalar_base, uint64_t scalar_off, uint64_t n) {
  if (!dst_base || !scalar_base) return 1;
  if (aster_metal_init_devq() != 0) return 1;
  if (aster_metal_ensure_pso(&g_ctx.add_scalar_ptr_f32, "add_scalar_ptr_f32") != 0) return 1;
  return dispatch_1d(g_ctx.add_scalar_ptr_f32, (__bridge id<MTLBuffer>)dst_base, (NSUInteger)dst_off, (__bridge id<MTLBuffer>)scalar_base,
                     (NSUInteger)scalar_off, NULL, 0, n, 2);
}

int aster_metal_sum_all_f32(void* out_base, uint64_t out_off, void* in_base, uint64_t in_off, uint64_t n) {
  if (!out_base || !in_base) return 1;
  if (aster_metal_init_devq() != 0) return 1;
  if (aster_metal_ensure_pso(&g_ctx.sum_all_f32, "sum_all_f32") != 0) return 1;
  if (n == 0) {
    // Define sum(empty) = 0.
    float z = 0.0f;
    return aster_metal_fill_f32(out_base, out_off, 1, z);
  }
  if (n > UINT32_MAX) return 1;
  const uint32_t N = (uint32_t)n;
  const int async = aster_metal_async_enabled();
  @autoreleasepool {
    id<MTLCommandBuffer> cb = aster_metal_get_cb(async);
    if (!cb) return 1;
    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
    if (!enc) return 1;
    [enc setComputePipelineState:g_ctx.sum_all_f32];
    [enc setBuffer:(__bridge id<MTLBuffer>)in_base offset:(NSUInteger)in_off atIndex:0];
    [enc setBuffer:(__bridge id<MTLBuffer>)out_base offset:(NSUInteger)out_off atIndex:1];
    [enc setBytes:&N length:sizeof(N) atIndex:2];

    MTLSize tg = MTLSizeMake(256, 1, 1);
    MTLSize ng = MTLSizeMake(1, 1, 1);
    [enc dispatchThreadgroups:ng threadsPerThreadgroup:tg];
    [enc endEncoding];
    if (!async) {
      [cb commit];
      [cb waitUntilCompleted];
    }
    return 0;
  }
}
