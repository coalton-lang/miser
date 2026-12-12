/* test_value.c -- Flonum encoding (docs/vm.md section 1). */

#include "test.h"
#include "../../src/vm/value.h"

static uint64_t random_state = UINT64_C(0x9E3779B97F4A7C15);

/* xorshift64*, from Sebastiano Vigna's public-domain reference code
 * (https://prng.di.unimi.it/): a fixed sequence, so failures can be
 * reproduced. */
static uint64_t random_word(void)
{
    random_state ^= random_state >> 12;
    random_state ^= random_state << 25;
    random_state ^= random_state >> 27;
    return random_state * UINT64_C(2685821657736338717);
}

/* Whether the double with bits b must be a flonum (docs/vm.md section 1). */
static int flonum_expected(uint64_t b)
{
    unsigned top = (unsigned)(b >> 60) & 7;

    return ((b & ~SIGN_BIT) == 0) ||
           ((top == 3 || top == 4) && (b & ~SIGN_BIT) != MISER_FLONUM_EXCLUDED_BITS);
}

/* Encode the double with bits b and check the result decodes exactly. */
static int round_trip(uint64_t b)
{
    value v = flonum_encode(bits_double(b));

    CHECK((v != 0) == flonum_expected(b));
    if (v) {
        CHECK(is_flonum(v) && !is_fixnum(v));
        CHECK(double_bits(flonum_value(v)) == b);
    }
    return 0;
}

int test_flonum_boundaries(void)
{
    static const uint64_t cases[] = {
        UINT64_C(0x0000000000000000), /* +0.0 */
        UINT64_C(0x8000000000000000), /* -0.0 */
        UINT64_C(0x3000000000000000), /* 2^-255, boxed */
        UINT64_C(0xB000000000000000), /* -2^-255, boxed */
        UINT64_C(0x3000000000000001), /* the smallest flonum above 2^-255 */
        UINT64_C(0xB000000000000001),
        UINT64_C(0x2FFFFFFFFFFFFFFF), /* just below the range */
        UINT64_C(0xAFFFFFFFFFFFFFFF),
        UINT64_C(0x4FFFFFFFFFFFFFFF), /* the largest flonum */
        UINT64_C(0xCFFFFFFFFFFFFFFF),
        UINT64_C(0x5000000000000000), /* just above the range */
        UINT64_C(0xD000000000000000),
        UINT64_C(0x3FF0000000000000), /* 1.0 */
        UINT64_C(0xBFF0000000000000),
        UINT64_C(0x400921FB54442D18), /* pi */
        UINT64_C(0x7FF0000000000000), /* +infinity */
        UINT64_C(0xFFF0000000000000), /* -infinity */
        UINT64_C(0x7FF8000000000000), /* a quiet NaN */
        UINT64_C(0x7FF0000000000001), /* a signaling NaN */
        UINT64_C(0x0000000000000001), /* the smallest subnormal */
        UINT64_C(0x000FFFFFFFFFFFFF), /* the largest subnormal */
        UINT64_C(0x0010000000000000), /* the smallest normal */
        UINT64_C(0x7FEFFFFFFFFFFFFF), /* the largest double */
    };
    size_t i;

    for (i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        CHECK(round_trip(cases[i]) == 0);
    }
    CHECK(flonum_encode(0.0) == MISER_FLONUM_POSITIVE_ZERO);
    CHECK(flonum_encode(-0.0) == MISER_FLONUM_NEGATIVE_ZERO);
    CHECK(double_bits(flonum_value(MISER_FLONUM_NEGATIVE_ZERO)) == SIGN_BIT);
    CHECK(flonum_encode(bits_double(UINT64_C(0x3000000000000000))) == 0);
    CHECK(flonum_value(flonum_encode(1.5)) == 1.5);
    return 0;
}

int test_flonum_random(void)
{
    long i;

    for (i = 0; i < 2000000; i++) {
        uint64_t b = random_word();
        value v = (random_word() & ~(value)3) | MISER_FLONUM_TAG;

        /* Random doubles, and doubles from the middle range. */
        CHECK(round_trip(b) == 0);
        CHECK(round_trip((b & ~(UINT64_C(7) << 60)) | (UINT64_C(3) + (b & 1)) << 60) == 0);
        /* Every word tagged as a flonum is the code of exactly one double. */
        CHECK(flonum_encode(flonum_value(v)) == v);
    }
    return 0;
}
