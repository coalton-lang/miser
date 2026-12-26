/* float.c -- Single/double arithmetic and ISO C11 libm wrappers.
 * The wrappers and bit-level rounding are original implementations;
 * libm itself is supplied by the platform C runtime, not bundled here.
 */

#include <math.h>

#include "miser.h"

static int get_float(value v, double *d)
{
    if (is_single_float(v)) {
        *d = single_float_value(v);
    } else if (is_flonum(v)) {
        *d = flonum_value(v);
    } else if (is_type(v, MISER_WIDETAG_DOUBLE_FLOAT)) {
        *d = bits_double(obj(v)[MISER_DOUBLE_FLOAT_BITS]);
    } else {
        return 0;
    }
    return 1;
}

/* Comparisons, unlike arithmetic, must not round an integer to the
 * other operand's format. All singles widen exactly to double. */
int comparison_double(value v, double *d)
{
    if (is_fixnum(v)) {
        const int64_t limit = INT64_C(1) << DBL_MANT_DIG;
        int64_t n = fixnum_value(v);

        if (n < -limit || n > limit) {
            return 0;
        }
        *d = (double)n;
        return 1;
    }
    return get_float(v, d);
}

static uint64_t round_even(uint64_t x, unsigned shift)
{
    uint64_t half = UINT64_C(1) << (shift - 1);
    uint64_t low = x & ((half << 1) - 1);

    x >>= shift;
    return x + (uint64_t)(low > half || (low == half && (x & 1)));
}

/* Narrow without an out-of-range C cast, including the half-ulp above
 * FLT_MAX that still rounds to FLT_MAX, and the subnormal/zero ties. */
static uint32_t narrow(double x)
{
    uint64_t bits = double_bits(x);
    uint64_t mantissa = bits & UINT64_C(0x000FFFFFFFFFFFFF);
    uint32_t sign = (uint32_t)(bits >> 32) & UINT32_C(0x80000000);
    unsigned field = (unsigned)(bits >> 52) & 2047;
    int exponent = (int)field - 1023;

    if (field == 2047) {
        uint32_t payload = mantissa ? (uint32_t)(mantissa >> 29) | UINT32_C(0x00400000) : 0;

        return sign | UINT32_C(0x7F800000) | payload;
    }
    if (exponent < -150) {
        return sign;
    }
    mantissa |= UINT64_C(1) << 52;
    if (exponent < -126) {
        return sign | (uint32_t)round_even(mantissa, (unsigned)(-exponent - 97));
    }
    mantissa = round_even(mantissa, 29);
    if (mantissa == UINT64_C(1) << 24) {
        mantissa >>= 1;
        exponent++;
    }
    if (exponent > 127) {
        return sign | UINT32_C(0x7F800000);
    }
    return sign | (uint32_t)(exponent + 127) << 23 |
           ((uint32_t)mantissa & UINT32_C(0x007FFFFF));
}

static value classify(value v)
{
    uint64_t bits;
    unsigned exponent, maximum, sign;
    uint64_t fraction;
    int category;

    if (is_single_float(v)) {
        bits = v >> MISER_IMMEDIATE_PAYLOAD_SHIFT;
        exponent = (unsigned)(bits >> 23) & 255;
        maximum = 255;
        fraction = bits & UINT64_C(0x007FFFFF);
        sign = (unsigned)(bits >> 31);
    } else {
        bits = is_flonum(v) ? double_bits(flonum_value(v)) : obj(v)[MISER_DOUBLE_FLOAT_BITS];
        exponent = (unsigned)(bits >> 52) & 2047;
        maximum = 2047;
        fraction = bits & UINT64_C(0x000FFFFFFFFFFFFF);
        sign = (unsigned)(bits >> 63);
    }
    category = !exponent ? (fraction ? 1 : 0) : exponent == maximum ? (fraction ? 4 : 3) : 2;
    return make_fixnum(category + (int)(8 * sign));
}

static int scale_exponent(value v, int *exponent)
{
    if (is_fixnum(v)) {
        int64_t n = fixnum_value(v);

        *exponent = n < INT_MIN ? INT_MIN : n > INT_MAX ? INT_MAX : (int)n;
        return 1;
    }
    if (is_type(v, MISER_WIDETAG_BIGNUM)) {
        size_t n = (size_t)header_info(obj(v)[0]);

        if (n) {
            *exponent = obj(v)[n] & SIGN_BIT ? INT_MIN : INT_MAX;
            return 1;
        }
    }
    return 0;
}

static int complex_part(struct thread *th, value *args, value *result)
{
    value z = args[0], index = args[1];
    unsigned part;

    if (!is_fixnum(index)) {
        return prim_type_error(th, index, MISER_CLASS_FIXNUM);
    }
    if (index != make_fixnum(0) && index != make_fixnum(1)) {
        return prim_index_error(th, z, index, 2);
    }
    part = (unsigned)fixnum_value(index);
    if (is_type(z, MISER_WIDETAG_COMPLEX_RATIONAL)) {
        *result = obj(z)[MISER_COMPLEX_RATIONAL_REAL + part];
    } else if (is_type(z, MISER_WIDETAG_COMPLEX_SINGLE_FLOAT)) {
        uint32_t bits = (uint32_t)(obj(z)[MISER_COMPLEX_SINGLE_FLOAT_PARTS] >> (32 * part));

        *result = (value)bits << MISER_IMMEDIATE_PAYLOAD_SHIFT | MISER_SINGLE_FLOAT_SUBTAG;
    } else if (is_type(z, MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT)) {
        *result = make_double(th, bits_double(obj(z)[MISER_COMPLEX_DOUBLE_FLOAT_REAL + part]));
        if (!*result) {
            return prim_heap_error(th, 2 * WORD_BYTES);
        }
    } else {
        return prim_type_error(th, z, MISER_CLASS_T);
    }
    return PRIM_OK;
}

#define UNARY(name, function)                                             \
    case MISER_PRIM_FLOAT_##name:                                         \
        d = single ? (double)function##f((float)x) : function(x);          \
        break

int float_prim(struct thread *th, unsigned prim, value *args, value *result)
{
    value av = args[0], bv = make_fixnum(0);
    double x, y = 0, d;
    int binary = prim <= MISER_PRIM_FLOAT_DIVIDE || prim == MISER_PRIM_FLOAT_ATAN2 ||
                 prim == MISER_PRIM_FLOAT_POW || prim == MISER_PRIM_FLOAT_COMPLEX;
    int single = is_single_float(av), pole = 0, trap, exponent;

    if (prim == MISER_PRIM_COMPLEX_PART) {
        return complex_part(th, args, result);
    }
    if (!get_float(av, &x)) {
        return prim_type_error(th, av, MISER_CLASS_DOUBLE_FLOAT);
    }
    if (binary) {
        bv = args[1];
        if (!get_float(bv, &y)) {
            return prim_type_error(th, bv, MISER_CLASS_DOUBLE_FLOAT);
        }
        single = single && is_single_float(bv);
    }
    switch (prim) {
    case MISER_PRIM_FLOAT_COMPLEX: {
        unsigned type = single ? MISER_WIDETAG_COMPLEX_SINGLE_FLOAT
                               : MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT;
        size_t words = single ? MISER_COMPLEX_SINGLE_FLOAT_FIXED_WORDS
                              : MISER_COMPLEX_DOUBLE_FLOAT_FIXED_WORDS;
        value *p = alloc_raw(th, words, make_header(type, 0, 0));

        if (!p) {
            return prim_heap_error(th, words * WORD_BYTES);
        }
        if (single) {
            p[MISER_COMPLEX_SINGLE_FLOAT_PARTS] =
                (av >> MISER_IMMEDIATE_PAYLOAD_SHIFT) |
                (bv >> MISER_IMMEDIATE_PAYLOAD_SHIFT) << 32;
        } else {
            p[MISER_COMPLEX_DOUBLE_FLOAT_REAL] = double_bits(x);
            p[MISER_COMPLEX_DOUBLE_FLOAT_IMAG] = double_bits(y);
        }
        *result = tag_pointer(p, MISER_OBJECT_LOWTAG);
        return PRIM_OK;
    }
    case MISER_PRIM_FLOAT_CLASSIFY:
        *result = classify(av);
        return PRIM_OK;
    case MISER_PRIM_FLOAT_TO_DOUBLE:
        *result = is_single_float(av) ? make_double(th, x) : av;
        return *result ? PRIM_OK : prim_heap_error(th, 2 * WORD_BYTES);
    case MISER_PRIM_FLOAT_TO_SINGLE: {
        uint32_t bits = single ? (uint32_t)(av >> MISER_IMMEDIATE_PAYLOAD_SHIFT) : narrow(x);

        if ((bits & UINT32_C(0x7FFFFFFF)) == UINT32_C(0x7F800000) && isfinite(x) &&
            (th->float_traps & MISER_FLOAT_TRAP_OVERFLOW)) {
            return prim_numeric_error(th, MISER_TRAP_FLOATING_POINT_OVERFLOW, prim, av, bv);
        }
        *result = (value)bits << MISER_IMMEDIATE_PAYLOAD_SHIFT | MISER_SINGLE_FLOAT_SUBTAG;
        return PRIM_OK;
    }
    case MISER_PRIM_FLOAT_ADD:
        d = single ? (double)((float)x + (float)y) : x + y;
        break;
    case MISER_PRIM_FLOAT_SUBTRACT:
        d = single ? (double)((float)x - (float)y) : x - y;
        break;
    case MISER_PRIM_FLOAT_MULTIPLY:
        d = single ? (double)((float)x * (float)y) : x * y;
        break;
    case MISER_PRIM_FLOAT_DIVIDE:
        d = single ? (double)((float)x / (float)y) : x / y;
        break;
    UNARY(SQRT, sqrt);
    UNARY(EXP, exp);
    UNARY(LOG, log);
    UNARY(SIN, sin);
    UNARY(COS, cos);
    UNARY(TAN, tan);
    /* Compute single-float inverse trig in double and narrow once; some
     * platforms' single-precision libm rounds pi and its half toward zero. */
    case MISER_PRIM_FLOAT_ASIN:
        d = asin(x);
        break;
    case MISER_PRIM_FLOAT_ACOS:
        d = acos(x);
        break;
    UNARY(SINH, sinh);
    UNARY(COSH, cosh);
    UNARY(TANH, tanh);
    UNARY(ASINH, asinh);
    UNARY(ACOSH, acosh);
    UNARY(ATANH, atanh);
    UNARY(FLOOR, floor);
    UNARY(CEILING, ceil);
    case MISER_PRIM_FLOAT_ATAN2:
        d = atan2(x, y);
        break;
    case MISER_PRIM_FLOAT_POW:
        d = single ? (double)powf((float)x, (float)y) : pow(x, y);
        break;
    case MISER_PRIM_FLOAT_SCALE:
        bv = args[1];
        if (!scale_exponent(bv, &exponent)) {
            return prim_type_error(th, bv, MISER_CLASS_INTEGER);
        }
        d = single ? (double)scalbnf((float)x, exponent) : scalbn(x, exponent);
        break;
    default:
        return prim_type_error(th, make_fixnum(prim), MISER_CLASS_FIXNUM);
    }
    pole = (prim == MISER_PRIM_FLOAT_LOG && x == 0) ||
           (prim == MISER_PRIM_FLOAT_ATANH && (x == 1 || x == -1)) ||
           (prim == MISER_PRIM_FLOAT_POW && x == 0 && y < 0 && isfinite(y));
    if (pole && isinf(d)) {
        trap = th->float_traps & MISER_FLOAT_TRAP_DIVISION_BY_ZERO ? MISER_TRAP_DIVISION_BY_ZERO
                                                                   : -1;
    } else {
        trap = float_trap(d, x, y, prim == MISER_PRIM_FLOAT_DIVIDE, th->float_traps);
    }
    if (trap >= 0) {
        return prim_numeric_error(th, trap, prim, av, bv);
    }
    *result = single ? make_single_float((float)d) : make_double(th, d);
    return *result ? PRIM_OK : prim_heap_error(th, 2 * WORD_BYTES);
}

#undef UNARY

/* %COMPLEX-OP supplies #(widetag kind add subtract multiply). The
 * operation symbols and kind numbers belong to Lisp, not to the VM. */
const value *complex_ops(const value *tp)
{
    const value *ops = specialization(tp, 5);

    return ops && word_load(ops) == make_fixnum(MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT) ? ops : NULL;
}

/* Keep both components unboxed, but decline any intermediate that
 * would leave the ordinary VM's immediate arithmetic path. */
value complex_result(struct thread *th, const value *ops, value op, value a, value b)
{
    double ar, ai, br, bi, real, imag;
    value *p;

    if (!room_to_box(th) || th->nhandles > THREAD_HANDLES - 2 ||
        !is_type(a, MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT) ||
        !is_type(b, MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT)) {
        return 0;
    }
    ar = bits_double(obj(a)[MISER_COMPLEX_DOUBLE_FLOAT_REAL]);
    ai = bits_double(obj(a)[MISER_COMPLEX_DOUBLE_FLOAT_IMAG]);
    br = bits_double(obj(b)[MISER_COMPLEX_DOUBLE_FLOAT_REAL]);
    bi = bits_double(obj(b)[MISER_COMPLEX_DOUBLE_FLOAT_IMAG]);
    if (!flonum_fits(ar) || !flonum_fits(ai) || !flonum_fits(br) || !flonum_fits(bi)) {
        return 0;
    }
    if (op == word_load(&ops[2])) {
        real = ar + br;
        imag = ai + bi;
    } else if (op == word_load(&ops[3])) {
        real = ar - br;
        imag = ai - bi;
    } else if (op == word_load(&ops[4])) {
        /* Round all four products separately, as the Lisp code does. */
        double ac = ar * br, bd = ai * bi, ad = ar * bi, bc = ai * br;

        if (!flonum_fits(ac) || !flonum_fits(bd) || !flonum_fits(ad) || !flonum_fits(bc)) {
            return 0;
        }
        real = ac - bd;
        imag = ad + bc;
    } else {
        return 0;
    }
    if (!flonum_fits(real) || !flonum_fits(imag)) {
        return 0;
    }
    p = alloc_raw(th, MISER_COMPLEX_DOUBLE_FLOAT_FIXED_WORDS,
                  make_header(MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT, 0, 0));
    p[MISER_COMPLEX_DOUBLE_FLOAT_REAL] = double_bits(real);
    p[MISER_COMPLEX_DOUBLE_FLOAT_IMAG] = double_bits(imag);
    return tag_pointer(p, MISER_OBJECT_LOWTAG);
}

/* The trap vector and its function designator have already been resolved. */
value complex_dispatch(struct thread *th, const value *handler, unsigned op, value a, value b)
{
    const value *path, *kernel, *ops;
    size_t available = (size_t)(th->regs.fast - th->sp) - MISER_FRAME_HEADER_WORDS;
    unsigned tag = MISER_WIDETAG_COMPLEX_DOUBLE_FLOAT;
    unsigned index = op == MISER_OP_MUL ? 4 : op == MISER_OP_SUB ? 3 : 2;
    value kinds, operation;

    path = arithmetic_path(handler, available, &operation, &kinds);
    if (!path) {
        return 0;
    }
    kernel = arithmetic_target(word_load(&path[1]), 5, available);
    ops = kernel ? complex_ops(kernel) : NULL;
    if (!ops || operation != word_load(&ops[index]) || header_length(obj(kinds)[0]) <= tag ||
        make_fixnum(((const int8_t *)(obj(kinds) + 1))[tag]) != word_load(&ops[1])) {
        return 0;
    }
    return complex_result(th, ops, operation, a, b);
}
