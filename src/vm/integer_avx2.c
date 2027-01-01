/* AVX2 integer columns. Never store a vector containing a failed lane.
 * The scalar kernel resumes at its first element, so even an in-place
 * operation can recover the exact prefix before the exception. */

#include "miser.h"

#ifdef MISER_X86_SIMD
#include <immintrin.h>

#if defined(__GNUC__) || defined(__clang__)
#define AVX2 __attribute__((target("avx2")))
#else
#pragma warning(push)
#pragma warning(disable : 4752)
#define AVX2
#endif

/* Addition overflows when both operands differ in sign from the sum.
 * Subtraction requires differing input signs and a change from x to z.
 * For unsigned order, flip the sign bit before the signed comparison. */
#define ADD_SUB(bits, bias, sub)                                                     \
    do {                                                                             \
        const __m256i flip = bias;                                                   \
        for (; i < limit; i += lanes) {                                              \
            __m256i x, y, z, overflow;                                               \
            memcpy(&x, a + i * width, sizeof x);                                     \
            memcpy(&y, b + i * width, sizeof y);                                     \
            z = sub ? _mm256_sub_epi##bits(x, y) : _mm256_add_epi##bits(x, y);       \
            if (sign) {                                                              \
                __m256i p = _mm256_xor_si256(x, z);                                  \
                __m256i q = _mm256_xor_si256(y, sub ? x : z);                        \
                overflow = _mm256_and_si256(p, q);                                   \
            } else {                                                                 \
                __m256i p = _mm256_xor_si256(sub ? y : x, flip);                     \
                __m256i q = _mm256_xor_si256(sub ? x : z, flip);                     \
                overflow = _mm256_cmpgt_epi##bits(p, q);                             \
            }                                                                        \
            if (!_mm256_testz_si256(overflow, flip)) {                               \
                return i;                                                            \
            }                                                                        \
            memcpy(dst + i * width, &z, sizeof z);                                   \
        }                                                                            \
        return i;                                                                    \
    } while (0)

#define MAP_WIDTH(bits, bias)                                                        \
    do {                                                                             \
        const size_t lanes = 256 / bits;                                             \
        const size_t limit = count - count % lanes;                                  \
        if (op == 0) {                                                               \
            ADD_SUB(bits, bias, 0);                                                  \
        }                                                                            \
        if (op == 1) {                                                               \
            ADD_SUB(bits, bias, 1);                                                  \
        }                                                                            \
        for (; i < limit; i += lanes) {                                              \
            __m256i x, y, z;                                                         \
            memcpy(&x, a + i * width, sizeof x);                                     \
            memcpy(&y, b + i * width, sizeof y);                                     \
            if (!product(x, y, bits / 8, sign, &z)) {                                \
                return i;                                                            \
            }                                                                        \
            memcpy(dst + i * width, &z, sizeof z);                                   \
        }                                                                            \
        return i;                                                                    \
    } while (0)

/* Multiply even and odd bytes separately in 16-bit lanes. A product
 * fits if extending the low byte reproduces the full product. */
AVX2 static inline __m256i low_byte(__m256i x, int sign)
{
    return sign ? _mm256_srai_epi16(_mm256_slli_epi16(x, 8), 8)
                : _mm256_and_si256(x, _mm256_set1_epi16(255));
}

AVX2 static inline int product(__m256i x, __m256i y, size_t width, int sign, __m256i *z)
{
    __m256i zero = _mm256_setzero_si256(), hi, expected;

    switch (width) {
    case 1: {
        __m256i even = _mm256_mullo_epi16(low_byte(x, sign), low_byte(y, sign));
        __m256i u = sign ? _mm256_srai_epi16(x, 8) : _mm256_srli_epi16(x, 8);
        __m256i v = sign ? _mm256_srai_epi16(y, 8) : _mm256_srli_epi16(y, 8);
        __m256i odd = _mm256_mullo_epi16(u, v);
        __m256i diff = _mm256_or_si256(_mm256_xor_si256(even, low_byte(even, sign)),
                                       _mm256_xor_si256(odd, low_byte(odd, sign)));

        *z = _mm256_or_si256(low_byte(even, 0), _mm256_slli_epi16(odd, 8));
        return _mm256_testz_si256(diff, diff);
    }
    case 2:
        *z = _mm256_mullo_epi16(x, y);
        hi = sign ? _mm256_mulhi_epi16(x, y) : _mm256_mulhi_epu16(x, y);
        expected = sign ? _mm256_srai_epi16(*z, 15) : zero;
        break;
    case 4: {
        __m256i u = _mm256_srli_epi64(x, 32), v = _mm256_srli_epi64(y, 32);
        __m256i even = sign ? _mm256_mul_epi32(x, y) : _mm256_mul_epu32(x, y);
        __m256i odd = sign ? _mm256_mul_epi32(u, v) : _mm256_mul_epu32(u, v);

        *z = _mm256_blend_epi32(even, _mm256_slli_epi64(odd, 32), 0xaa);
        hi = _mm256_blend_epi32(_mm256_srli_epi64(even, 32), odd, 0xaa);
        expected = sign ? _mm256_srai_epi32(*z, 31) : zero;
        break;
    }
    default: {
        /* AVX2 offers 32 x 32 -> 64. Use it when both operands fit,
         * and leave wider operands to checked scalar multiplication. */
        __m256i u = _mm256_srli_epi64(x, 32), v = _mm256_srli_epi64(y, 32);

        if (sign) {
            __m256i mask = _mm256_set1_epi64x(UINT32_MAX);
            u = _mm256_xor_si256(u, _mm256_and_si256(mask, _mm256_srai_epi32(x, 31)));
            v = _mm256_xor_si256(v, _mm256_and_si256(mask, _mm256_srai_epi32(y, 31)));
        }
        __m256i wide = _mm256_or_si256(u, v);
        *z = sign ? _mm256_mul_epi32(x, y) : _mm256_mul_epu32(x, y);
        return _mm256_testz_si256(wide, wide);
    }
    }
    __m256i diff = _mm256_xor_si256(hi, expected);
    return _mm256_testz_si256(diff, diff);
}

AVX2 size_t map_integer_avx2(unsigned char *dst, const unsigned char *a, const unsigned char *b,
                             size_t count, size_t width, int sign, unsigned op)
{
    size_t i = 0;

    switch (width) {
    case 1:
        MAP_WIDTH(8, _mm256_set1_epi8(INT8_MIN));
    case 2:
        MAP_WIDTH(16, _mm256_set1_epi16(INT16_MIN));
    case 4:
        MAP_WIDTH(32, _mm256_set1_epi32(INT32_MIN));
    default:
        MAP_WIDTH(64, _mm256_set1_epi64x(INT64_MIN));
    }
}

#if defined(_MSC_VER) && !defined(__clang__)
#pragma warning(pop)
#endif
#endif
