/* Checked arithmetic for contiguous, unboxed float columns.
 * Each vector is committed only when every lane is finite. On an
 * exception Lisp must be able to resume at the first unwritten record,
 * even when the destination aliases either input. */

#include <float.h>
#include <math.h>

#include "miser.h"

#if (defined(__x86_64__) || defined(_M_X64)) && !defined(_M_ARM64EC) && \
    (defined(__GNUC__) || defined(__clang__) || defined(_MSC_VER))
#define MAP_X86 1
#include <immintrin.h>
#ifdef _MSC_VER
#include <intrin.h>
#endif
#elif defined(__aarch64__) || defined(_M_ARM64)
#define MAP_NEON 1
#if defined(_MSC_VER) && !defined(__clang__)
#include <arm64_neon.h>
#else
#include <arm_neon.h>
#endif
#endif

/* Called only after the AVX2 gate has checked OSXSAVE and leaf 7. */
int map_avx512_available(void)
{
#if defined(MAP_X86) && defined(_MSC_VER)
    int regs[4];

    __cpuidex(regs, 7, 0);
    return (regs[1] & (1 << 16)) && (_xgetbv(0) & 0xe6) == 0xe6;
#elif defined(MAP_X86)
    return __builtin_cpu_supports("avx512f") != 0;
#else
    return 0;
#endif
}

/* memcpy handles unaligned payloads without casting the VM's word
 * storage to a vector pointer. Each instantiation has a fixed width. */
#define MAP_BLOCK(T, ADD, SUB, MUL, FINITE)                                      \
    do {                                                                         \
        size_t lanes = sizeof(T) / width;                                         \
        for (; count - i >= lanes; i += lanes) {                                  \
            T x, y, z;                                                           \
            memcpy(&x, a + i * width, sizeof x);                                  \
            memcpy(&y, b + i * width, sizeof y);                                  \
            z = op == 0 ? ADD(x, y) : op == 1 ? SUB(x, y) : MUL(x, y);            \
            if (!(FINITE(z))) {                                                   \
                return i;                                                        \
            }                                                                    \
            memcpy(dst + i * width, &z, sizeof z);                                \
        }                                                                        \
    } while (0)

#ifdef MAP_X86
#if defined(__clang__) || defined(__GNUC__)
#define TARGET(isa) __attribute__((target(isa), noinline))
#else
#pragma warning(push)
#pragma warning(disable : 4752)
#define TARGET(isa) __declspec(noinline)
#endif

#define FINITE_PS(x) (_mm256_movemask_ps(_mm256_cmp_ps(                           \
    _mm256_andnot_ps(_mm256_set1_ps(-0.0f), x), _mm256_set1_ps(FLT_MAX), _CMP_LE_OQ)) == 255)
#define FINITE_PD(x) (_mm256_movemask_pd(_mm256_cmp_pd(                           \
    _mm256_andnot_pd(_mm256_set1_pd(-0.0), x), _mm256_set1_pd(DBL_MAX), _CMP_LE_OQ)) == 15)

TARGET("avx2")
static size_t map_avx2(unsigned char *dst, const unsigned char *a, const unsigned char *b,
                       size_t count, size_t width, unsigned op)
{
    size_t i = 0;

    if (width == 4) {
        MAP_BLOCK(__m256, _mm256_add_ps, _mm256_sub_ps, _mm256_mul_ps, FINITE_PS);
    } else {
        MAP_BLOCK(__m256d, _mm256_add_pd, _mm256_sub_pd, _mm256_mul_pd, FINITE_PD);
    }
    return i;
}

#define FINITE_512_PS(x) (_mm512_cmp_ps_mask(_mm512_abs_ps(x), _mm512_set1_ps(FLT_MAX), \
                                              _CMP_LE_OQ) == 65535)
#define FINITE_512_PD(x) (_mm512_cmp_pd_mask(_mm512_abs_pd(x), _mm512_set1_pd(DBL_MAX), \
                                              _CMP_LE_OQ) == 255)

TARGET("avx512f")
static size_t map_avx512(unsigned char *dst, const unsigned char *a, const unsigned char *b,
                         size_t count, size_t width, unsigned op)
{
    size_t i = 0;

    if (width == 4) {
        MAP_BLOCK(__m512, _mm512_add_ps, _mm512_sub_ps, _mm512_mul_ps, FINITE_512_PS);
    } else {
        MAP_BLOCK(__m512d, _mm512_add_pd, _mm512_sub_pd, _mm512_mul_pd, FINITE_512_PD);
    }
    return i;
}

#if defined(_MSC_VER) && !defined(__clang__)
#pragma warning(pop)
#endif
#elif defined(MAP_NEON)
#define FINITE_F32(x) vminvq_u32(vcleq_f32(vabsq_f32(x), vdupq_n_f32(FLT_MAX)))
#define FINITE_F64(x) vminvq_u32(vreinterpretq_u32_u64(vcleq_f64(vabsq_f64(x), vdupq_n_f64(DBL_MAX))))
#endif

#define ADD(x, y) ((x) + (y))
#define SUB(x, y) ((x) - (y))
#define MUL(x, y) ((x) * (y))

size_t map_floats(unsigned char *dst, const unsigned char *a, const unsigned char *b,
                  size_t count, size_t width, unsigned op)
{
    size_t i = 0;

#ifdef MAP_X86
    if (vm.map_avx512 && count >= 256) {
        i = map_avx512(dst, a, b, count, width, op);
    } else if (vm.motion_avx2) {
        i = map_avx2(dst, a, b, count, width, op);
    }
#elif defined(MAP_NEON)
    if (width == 4) {
        MAP_BLOCK(float32x4_t, vaddq_f32, vsubq_f32, vmulq_f32, FINITE_F32);
    } else {
        MAP_BLOCK(float64x2_t, vaddq_f64, vsubq_f64, vmulq_f64, FINITE_F64);
    }
#endif
    if (width == 4) {
        MAP_BLOCK(float, ADD, SUB, MUL, isfinite);
    } else {
        MAP_BLOCK(double, ADD, SUB, MUL, isfinite);
    }
    return i;
}
