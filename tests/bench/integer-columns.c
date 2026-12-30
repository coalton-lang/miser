/* Checked signed 32-bit arithmetic matching integer-columns.lisp.
 * clang -std=c11 -O3 -mcpu=native integer-columns.c -o integer-columns */
#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#ifdef _WIN32
#include <windows.h>
#else
#include <time.h>
#endif

#ifdef __aarch64__
#include <arm_neon.h>
#elif defined(__AVX2__)
#include <immintrin.h>
#endif

enum { n = 32768, passes = 1024 };
_Alignas(64) static int32_t dst[n], x[n], y[n];

static uint64_t now(void)
{
#ifdef _WIN32
    LARGE_INTEGER frequency, ticks;
    QueryPerformanceFrequency(&frequency);
    QueryPerformanceCounter(&ticks);
    return (uint64_t)((double)ticks.QuadPart * 1e9 / (double)frequency.QuadPart);
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (uint64_t)ts.tv_sec * 1000000000 + ts.tv_nsec;
#endif
}

static inline int64_t apply(char op, int64_t a, int64_t b)
{
    return op == '+' ? a + b : op == '-' ? a - b : a * b;
}

static inline void update(char op)
{
    size_t i = 0;
#ifdef __aarch64__
    for (; i + 4 <= n; i += 4) {
        int32x4_t a = vld1q_s32(x + i), b = vld1q_s32(y + i), z;
        if (op == '*') {
            int64x2_t lo = vmull_s32(vget_low_s32(a), vget_low_s32(b));
            int64x2_t hi = vmull_high_s32(a, b);
            z = vcombine_s32(vmovn_s64(lo), vmovn_s64(hi));
            uint64x2_t ok = vandq_u64(vceqq_s64(lo, vmovl_s32(vget_low_s32(z))),
                                      vceqq_s64(hi, vmovl_high_s32(z)));
            if (!vminvq_u32(vreinterpretq_u32_u64(ok))) {
                break;
            }
        } else {
            z = op == '+' ? vaddq_s32(a, b) : vsubq_s32(a, b);
            int32x4_t flags = vandq_s32(veorq_s32(a, z),
                                        op == '+' ? veorq_s32(b, z) : veorq_s32(a, b));
            if (vminvq_s32(flags) < 0) {
                break;
            }
        }
        vst1q_s32(dst + i, z);
    }
#elif defined(__AVX2__)
    for (; i + 8 <= n; i += 8) {
        __m256i a = _mm256_loadu_si256((const __m256i *)(x + i));
        __m256i b = _mm256_loadu_si256((const __m256i *)(y + i));
        __m256i z;

        if (op == '*') {
            __m256i even = _mm256_mul_epi32(a, b);
            __m256i odd = _mm256_mul_epi32(_mm256_srli_epi64(a, 32), _mm256_srli_epi64(b, 32));
            __m256i hi = _mm256_blend_epi32(_mm256_srli_epi64(even, 32), odd, 0xaa);
            z = _mm256_blend_epi32(even, _mm256_slli_epi64(odd, 32), 0xaa);
            __m256i diff = _mm256_xor_si256(hi, _mm256_srai_epi32(z, 31));
            if (!_mm256_testz_si256(diff, diff)) {
                break;
            }
        } else {
            z = op == '+' ? _mm256_add_epi32(a, b) : _mm256_sub_epi32(a, b);
            __m256i flags = _mm256_and_si256(_mm256_xor_si256(a, z),
                                             _mm256_xor_si256(b, op == '+' ? z : a));
            if (_mm256_movemask_ps(_mm256_castsi256_ps(flags))) {
                break;
            }
        }
        _mm256_storeu_si256((__m256i *)(dst + i), z);
    }
#endif
    for (; i < n; i++) {
        int64_t z = apply(op, x[i], y[i]);
        if (z < INT32_MIN || z > INT32_MAX) {
            abort();
        }
        dst[i] = (int32_t)z;
    }
}

static void add(void) { update('+'); }
static void subtract(void) { update('-'); }
static void multiply(void) { update('*'); }

static void measure(char op, void (*volatile run)(void))
{
    run();
    uint64_t start = now();
    for (int j = 0; j < passes; j++) {
        run();
    }
    uint64_t elapsed = now() - start;
    long long checksum = 0;
    for (int i = 0; i < n; i++) {
        if (dst[i] != apply(op, i % 8, 4)) {
            abort();
        }
        checksum += dst[i];
    }
    printf("C %c %.6f ns/record, checksum %lld\n", op, (double)elapsed / n / passes, checksum);
}

int main(void)
{
    for (int i = 0; i < n; i++) {
        x[i] = i % 8;
        y[i] = 4;
    }
    measure('+', add);
    measure('-', subtract);
    measure('*', multiply);
    return 0;
}
