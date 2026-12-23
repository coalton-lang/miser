/* jit.c -- Compile hot loops and function bodies.
 *
 * Native code uses the interpreter's tagged frames. All fragments have
 * the same SLJIT register convention, so a Lisp call or return is a jump,
 * never C recursion. A failed guard returns the bytecode PC at which to
 * resume, with the instruction's inputs intact. No helper may collect or
 * stop the world while the native return addresses are in use.
 */

#include "miser.h"

#ifdef MISER_JIT

#include <stdio.h>
#include <stdlib.h>
#include <sljitLir.h>

#if !SLJIT_CONFIG_X86_64 && !SLJIT_CONFIG_ARM_64
#error "Miser's loop JIT requires x86-64 or AArch64"
#endif

typedef const unsigned char *(SLJIT_FUNC *native_fn)(struct thread *, uintptr_t);

_Static_assert(sizeof(native_fn) == sizeof(void *), "function and data pointer sizes differ");
_Static_assert(sizeof(sljit_sw) == WORD_BYTES, "a register holds a Lisp word");
_Static_assert(sizeof(atomic_int) == 4 && _Alignof(atomic_int) >= 4, "native poll width and alignment");

#define LOOP_BYTES 1024
#define FUNCTION_BYTES 2048
#define JIT_HIGH_WATER (3 * JIT_BLOCKS / 4)

static const struct {
    const char *format;
    unsigned length;
} instructions[] = {
#define X(name, number, format, length) {format, length},
    MISER_OPCODE_LIST(X)
#undef X
};

static int room_to_box(struct thread *th)
{
    return th->small.limit - th->small.ptr >= MISER_COMPLEX_DOUBLE_FLOAT_FIXED_WORDS * WORD_BYTES;
}

/* Only narrow registers and constants are translated. Check their
 * indices before turning them into native memory operands. */
static int operands_fit(unsigned op, const unsigned char *p, size_t frame, size_t constants)
{
    const char *format;

    if (op >= MISER_OP_STA_0 && op <= MISER_OP_STA_15) {
        return op - MISER_OP_STA_0 < frame;
    }
    if (op >= MISER_OP_CALL && op <= MISER_OP_TAIL_CALL_GLOBAL) {
        int global = op == MISER_OP_CALL_GLOBAL || op == MISER_OP_TAIL_CALL_GLOBAL;
        int tail = op == MISER_OP_TAIL_CALL || op == MISER_OP_TAIL_CALL_GLOBAL;

        return p[0] < (global ? constants : frame) && (tail || p[1] >= MISER_FRAME_HEADER_WORDS)
               && (size_t)p[1] + p[2] <= frame;
    }
    if (op == MISER_OP_VALUES || op == MISER_OP_MV_BIND) {
        return (size_t)p[0] + p[1] <= frame;
    }
    if (op == MISER_OP_CALL_PRIM) {
        return (size_t)p[2] + p[3] <= frame;
    }
    for (format = instructions[op].format; *format; format++, p++) {
        if ((*format == 'r' && *p >= frame) || (*format == 'k' && *p >= constants) ||
            (*format == 'd' && ((*p & 15) >= frame || (*p >> 4) >= frame))) {
            return 0;
        }
        if (strchr("RKpN", *format)) {
            p++;
        } else if (*format == 'J') {
            p += 3;
        }
    }
    return 1;
}

enum {
    TH = SLJIT_S0, FP = SLJIT_S1, ACC = SLJIT_S2, NIL_REG = SLJIT_S3, T_REG = SLJIT_S4,
    A = SLJIT_R0, B = SLJIT_R1, TMP = SLJIT_R2, HEADER = SLJIT_R3
};

#define SLOT(i) SLJIT_MEM1(FP), ((sljit_sw)(i) * WORD_BYTES)
#define FIELD(name) SLJIT_MEM1(TH), offsetof(struct thread, name)
#define FIX8(x) SLJIT_IMM, to_signed(make_fixnum((int8_t)(x)))
#define CALL(c, args, fn) sljit_emit_icall(c, SLJIT_CALL, args, SLJIT_IMM, SLJIT_FUNC_ADDR(fn))

struct point {
    unsigned length;            /* zero between instruction boundaries */
    struct sljit_label *label;  /* non-NULL once emitted */
};

struct patch {
    struct sljit_jump *jump;
    unsigned target;
    struct patch *next;
};

struct builder {
    struct sljit_compiler *c;
    const unsigned char *start;
    value self;                 /* fixed-arity body, never a loop fragment */
    unsigned pc, bytes;
    size_t frame;
    const value *sample;
    size_t sampled;
    struct point *points;
    struct patch *branches, *exits;
};

static void patch(struct builder *b, struct sljit_jump *jump, unsigned target, int native)
{
    struct patch **list = native ? &b->branches : &b->exits;
    struct patch *p = sljit_alloc_memory(b->c, sizeof *p);

    if (!p) {
        return; /* SLJIT records the allocation failure. */
    }
    *p = (struct patch){jump, target, *list};
    *list = p;
}

static void guard(struct builder *b, struct sljit_jump *failure)
{
    patch(b, failure, b->pc, 0);
}

static void check_fixnum(struct builder *b, int reg)
{
    sljit_emit_op2u(b->c, SLJIT_AND | SLJIT_SET_Z, reg, 0, SLJIT_IMM, MISER_FIXNUM_TAG_MASK);
    guard(b, sljit_emit_jump(b->c, SLJIT_NOT_ZERO));
}

static void check_tag(struct builder *b, int reg, unsigned mask, unsigned tag)
{
    sljit_emit_op2(b->c, SLJIT_AND, TMP, 0, reg, 0, SLJIT_IMM, mask);
    guard(b, sljit_emit_cmp(b->c, SLJIT_NOT_EQUAL, TMP, 0, SLJIT_IMM, tag));
}

/* Compare A and B and put a Lisp boolean in ACC. SLJIT's condition
 * pairs share a flag, selected by the even member of the pair. */
static void compare(struct sljit_compiler *c, int condition)
{
    int flag = condition == SLJIT_EQUAL ? SLJIT_SET_Z : SLJIT_SET(condition & ~1);

    sljit_emit_op2u(c, SLJIT_SUB | flag, A, 0, B, 0);
    sljit_emit_select(c, condition, ACC, T_REG, 0, NIL_REG);
}

static void checked_arithmetic(struct builder *b, int op, int rhs, sljit_sw arg)
{
    sljit_emit_op2(b->c, op | SLJIT_SET_OVERFLOW, TMP, 0, A, 0, rhs, arg);
    guard(b, sljit_emit_jump(b->c, SLJIT_OVERFLOW));
    sljit_emit_op1(b->c, SLJIT_MOV, ACC, 0, TMP, 0);
}

static void binary(struct builder *b, unsigned op)
{
    struct sljit_compiler *c = b->c;

    sljit_emit_op2(c, SLJIT_OR, TMP, 0, A, 0, B, 0);
    check_fixnum(b, TMP);
    switch (op) {
    case MISER_OP_LD_ADD:
    case MISER_OP_ADD:
        checked_arithmetic(b, SLJIT_ADD, B, 0);
        break;
    case MISER_OP_SUB:
        checked_arithmetic(b, SLJIT_SUB, B, 0);
        break;
    case MISER_OP_MUL:
        /* Untag just one factor: signed word overflow is then exactly
         * fixnum overflow. */
        sljit_emit_op2(c, SLJIT_ASHR, A, 0, A, 0, SLJIT_IMM, MISER_FIXNUM_TAG_BITS);
        checked_arithmetic(b, SLJIT_MUL, B, 0);
        break;
    case MISER_OP_LOGAND:
    case MISER_OP_LOGIOR:
    case MISER_OP_LOGXOR:
        sljit_emit_op2(c, op == MISER_OP_LOGAND ? SLJIT_AND
                          : op == MISER_OP_LOGIOR ? SLJIT_OR : SLJIT_XOR, ACC, 0, A, 0, B, 0);
        break;
    case MISER_OP_LD_LESS:
    case MISER_OP_LESS:
        compare(c, SLJIT_SIG_LESS);
        break;
    case MISER_OP_LD_LESS_EQ:
    case MISER_OP_LESS_EQ:
        compare(c, SLJIT_SIG_LESS_EQUAL);
        break;
    case MISER_OP_GREATER:
        compare(c, SLJIT_SIG_GREATER);
        break;
    case MISER_OP_GREATER_EQ:
        compare(c, SLJIT_SIG_GREATER_EQUAL);
        break;
    case MISER_OP_NUM_EQ:
        compare(c, SLJIT_EQUAL);
        break;
    }
}

/* With a tagged pointer in A, check the header and leave its length in
 * HEADER. Aligned word loads on both targets have word_load semantics. */
static void load_length(struct builder *b, int lowtag, unsigned widetag)
{
    struct sljit_compiler *c = b->c;

    sljit_emit_op1(c, SLJIT_MOV, HEADER, 0, SLJIT_MEM1(A), -lowtag);
    check_tag(b, HEADER, MISER_HEADER_WIDETAG_MASK, widetag);
    sljit_emit_op2(c, SLJIT_LSHR, HEADER, 0, HEADER, 0, SLJIT_IMM, MISER_HEADER_INFO_SHIFT);
}

/* Emit a non-branch, or return 0 to resume interpretation here. */
static int instruction(struct builder *b, unsigned op, const unsigned char *p, const value *k)
{
    struct sljit_compiler *c = b->c;
    int from, to;

    if (op >= MISER_OP_STA_0 && op <= MISER_OP_STA_15) {
        sljit_emit_op1(c, SLJIT_MOV, SLOT(op - MISER_OP_STA_0), ACC, 0);
        return 1;
    }
    switch (op) {
    case MISER_OP_NOP:
        break;
    case MISER_OP_LDA:
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, SLOT(p[0]));
        break;
    case MISER_OP_STA:
        sljit_emit_op1(c, SLJIT_MOV, SLOT(p[0]), ACC, 0);
        break;
    case MISER_OP_MOVE:
    case MISER_OP_MOVE4:
        from = op == MISER_OP_MOVE ? p[0] : p[0] & 15;
        to = op == MISER_OP_MOVE ? p[1] : p[0] >> 4;
        sljit_emit_op1(c, SLJIT_MOV, SLOT(to), SLOT(from));
        break;
    case MISER_OP_STLD:
    case MISER_OP_STLD4:
        to = op == MISER_OP_STLD ? p[0] : p[0] & 15;
        from = op == MISER_OP_STLD ? p[1] : p[0] >> 4;
        sljit_emit_op1(c, SLJIT_MOV, SLOT(to), ACC, 0);
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, SLOT(from));
        break;
    case MISER_OP_LDA_CONST:
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, SLJIT_MEM0(), (sljit_sw)(uintptr_t)&k[p[0]]);
        break;
    case MISER_OP_LDA_GLOBAL:
        sljit_emit_op1(c, SLJIT_MOV, A, 0, SLJIT_MEM0(), (sljit_sw)(uintptr_t)&k[p[0]]);
        sljit_emit_op1(c, SLJIT_MOV, A, 0, SLJIT_MEM1(A),
                       MISER_SYMBOL_VALUE * WORD_BYTES - MISER_OBJECT_LOWTAG);
        guard(b, sljit_emit_cmp(c, SLJIT_EQUAL, A, 0, SLJIT_IMM, MISER_UNBOUND_MARKER));
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, A, 0);
        break;
    case MISER_OP_LDA_CLOSED:
        /* The code belongs to the template, not to any one closure. */
        sljit_emit_op1(c, SLJIT_MOV, A, 0, FIELD(fn));
        load_length(b, MISER_FUNCTION_LOWTAG, MISER_WIDETAG_CLOSURE);
        guard(b, sljit_emit_cmp(c, SLJIT_LESS_EQUAL, HEADER, 0, SLJIT_IMM, p[0]));
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, SLJIT_MEM1(A),
                       (MISER_CLOSURE_FIXED_WORDS + p[0]) * WORD_BYTES - MISER_FUNCTION_LOWTAG);
        break;
    case MISER_OP_LDA_FIXNUM:
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, FIX8(p[0]));
        break;
    case MISER_OP_CHAR_CODE:
        check_tag(b, ACC, MISER_IMMEDIATE_SUBTAG_MASK, MISER_CHARACTER_SUBTAG);
        sljit_emit_op2(c, SLJIT_LSHR, ACC, 0, ACC, 0, SLJIT_IMM,
                       MISER_IMMEDIATE_PAYLOAD_SHIFT - MISER_FIXNUM_TAG_BITS);
        break;
    case MISER_OP_CODE_CHAR:
        check_fixnum(b, ACC);
        guard(b, sljit_emit_cmp(c, SLJIT_GREATER_EQUAL, ACC, 0, SLJIT_IMM,
                               make_fixnum(MISER_CHAR_CODE_LIMIT)));
        sljit_emit_op2(c, SLJIT_SHL, ACC, 0, ACC, 0, SLJIT_IMM,
                       MISER_IMMEDIATE_PAYLOAD_SHIFT - MISER_FIXNUM_TAG_BITS);
        sljit_emit_op2(c, SLJIT_OR, ACC, 0, ACC, 0, SLJIT_IMM, MISER_CHARACTER_SUBTAG);
        break;
    case MISER_OP_LDA_NIL:
    case MISER_OP_LDA_T:
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, op == MISER_OP_LDA_NIL ? NIL_REG : T_REG, 0);
        break;
    case MISER_OP_CHECK_CLASS:
        if (p[0] == MISER_CLASS_FIXNUM) {
            check_fixnum(b, ACC);
        } else {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, ACC, 0);
            sljit_emit_op1(c, SLJIT_MOV32, B, 0, SLJIT_IMM, p[0]);
            CALL(c, SLJIT_ARGS2(W, W, 32), jit_typep);
            guard(b, sljit_emit_cmp(c, SLJIT_EQUAL, A, 0, NIL_REG, 0));
        }
        break;
    case MISER_OP_TYPE_CODE:
        sljit_emit_op1(c, SLJIT_MOV, A, 0, ACC, 0);
        CALL(c, SLJIT_ARGS1(W, W), jit_type_code);
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, A, 0);
        break;
    case MISER_OP_NOT:
        sljit_emit_op2u(c, SLJIT_SUB | SLJIT_SET_Z, ACC, 0, NIL_REG, 0);
        sljit_emit_select(c, SLJIT_EQUAL, ACC, T_REG, 0, NIL_REG);
        break;
    case MISER_OP_EQL:
        sljit_emit_op1(c, SLJIT_MOV, A, 0, SLOT(p[0]));
        sljit_emit_op1(c, SLJIT_MOV, B, 0, ACC, 0);
        CALL(c, SLJIT_ARGS2(W, W, W), jit_eql);
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, A, 0);
        break;
    case MISER_OP_LD_TYPE:
    case MISER_OP_TYPEP_CLASS:
        if (op == MISER_OP_LD_TYPE) {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, SLOT(*p++));
        } else {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, ACC, 0);
        }
        if (*p != MISER_CLASS_CONS && *p != MISER_CLASS_FIXNUM) {
            sljit_emit_op1(c, SLJIT_MOV32, B, 0, SLJIT_IMM, *p);
            CALL(c, SLJIT_ARGS2(W, W, 32), jit_typep);
            sljit_emit_op1(c, SLJIT_MOV, ACC, 0, A, 0);
            break;
        }
        sljit_emit_op2(c, SLJIT_AND, A, 0, A, 0, SLJIT_IMM,
                       *p == MISER_CLASS_CONS ? MISER_LOWTAG_MASK : MISER_FIXNUM_TAG_MASK);
        sljit_emit_op1(c, SLJIT_MOV, B, 0, SLJIT_IMM,
                       *p == MISER_CLASS_CONS ? MISER_CONS_LOWTAG : MISER_FIXNUM_TAG);
        compare(c, SLJIT_EQUAL);
        break;
    case MISER_OP_LD_CAR:
    case MISER_OP_LD_CDR:
    case MISER_OP_CAR:
    case MISER_OP_CDR:
        if (op == MISER_OP_LD_CAR || op == MISER_OP_LD_CDR) {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, SLOT(p[0]));
        } else {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, ACC, 0);
        }
        check_tag(b, A, MISER_LOWTAG_MASK, MISER_CONS_LOWTAG);
        sljit_emit_op1(c, SLJIT_MOV, ACC, 0, SLJIT_MEM1(A),
                       (op == MISER_OP_CDR || op == MISER_OP_LD_CDR ? WORD_BYTES : 0)
                       - MISER_CONS_LOWTAG);
        break;
    case MISER_OP_NEGATE:
    case MISER_OP_SUB_FROM_ZERO:
        /* Only equivalent for fixnums: the signs of floating zeros differ. */
        check_fixnum(b, ACC);
        sljit_emit_op1(c, SLJIT_MOV, A, 0, SLJIT_IMM, 0);
        checked_arithmetic(b, SLJIT_SUB, ACC, 0);
        break;
    case MISER_OP_LD_ADDI:
    case MISER_OP_ADD_FIXNUM:
        if (op == MISER_OP_LD_ADDI) {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, SLOT(*p++));
        } else {
            sljit_emit_op1(c, SLJIT_MOV, A, 0, ACC, 0);
        }
        check_fixnum(b, A);
        checked_arithmetic(b, SLJIT_ADD, FIX8(p[0]));
        break;
    case MISER_OP_LD_ADD:
    case MISER_OP_LD_LESS:
    case MISER_OP_LD_LESS_EQ:
        sljit_emit_op1(c, SLJIT_MOV, B, 0, SLOT(*p++));
        goto pair;
    case MISER_OP_EQ:
    case MISER_OP_ADD:
    case MISER_OP_SUB:
    case MISER_OP_MUL:
    case MISER_OP_LOGAND:
    case MISER_OP_LOGIOR:
    case MISER_OP_LOGXOR:
    case MISER_OP_LESS:
    case MISER_OP_LESS_EQ:
    case MISER_OP_GREATER:
    case MISER_OP_GREATER_EQ:
    case MISER_OP_NUM_EQ:
        sljit_emit_op1(c, SLJIT_MOV, B, 0, ACC, 0);
    pair:
        sljit_emit_op1(c, SLJIT_MOV, A, 0, SLOT(p[0]));
        if (op == MISER_OP_EQ) {
            compare(c, SLJIT_EQUAL);
        } else {
            binary(b, op);
        }
        break;
    default:
        return 0;
    }
    return 1;
}

/* Only the displacement widens; the register and condition stay the same. */
static unsigned narrow_branch(unsigned op)
{
    switch (op) {
    case MISER_OP_JUMP_W:             return MISER_OP_JUMP;
    case MISER_OP_JUMP_IF_NIL_W:      return MISER_OP_JUMP_IF_NIL;
    case MISER_OP_JUMP_IF_NOT_NIL_W:  return MISER_OP_JUMP_IF_NOT_NIL;
    case MISER_OP_JUMP_IF_EQ_W:       return MISER_OP_JUMP_IF_EQ;
    case MISER_OP_JUMP_IF_NOT_EQ_W:   return MISER_OP_JUMP_IF_NOT_EQ;
    case MISER_OP_JUMP_IF_UNBOUND_W:  return MISER_OP_JUMP_IF_UNBOUND;
    case MISER_OP_STORE_JUMP_W:       return MISER_OP_STORE_JUMP;
    default:                          return op;
    }
}

static struct sljit_jump *branch(struct sljit_compiler *c, unsigned op, const unsigned char *p)
{
    switch (op) {
    case MISER_OP_STORE_JUMP:
        sljit_emit_op1(c, SLJIT_MOV, SLOT(p[0]), ACC, 0);
        /* fall through */
    case MISER_OP_JUMP:
        return sljit_emit_jump(c, SLJIT_JUMP);
    case MISER_OP_JUMP_IF_NIL:
    case MISER_OP_JUMP_IF_NOT_NIL:
        return sljit_emit_cmp(c, op == MISER_OP_JUMP_IF_NIL ? SLJIT_EQUAL : SLJIT_NOT_EQUAL,
                              ACC, 0, NIL_REG, 0);
    case MISER_OP_JUMP_IF_UNBOUND:
        return sljit_emit_cmp(c, SLJIT_EQUAL, SLOT(p[0]), SLJIT_IMM, MISER_UNBOUND_MARKER);
    default:
        return sljit_emit_cmp(c, op == MISER_OP_JUMP_IF_EQ ? SLJIT_EQUAL : SLJIT_NOT_EQUAL,
                              ACC, 0, SLOT(p[0]));
    }
}

static void resume_at(struct builder *b, unsigned offset)
{
    struct sljit_compiler *c = b->c;

    sljit_emit_op1(c, SLJIT_MOV, FIELD(acc), ACC, 0);
    sljit_emit_return(c, SLJIT_MOV_P, SLJIT_IMM, (sljit_sw)(uintptr_t)(b->start + offset));
}

/* Unresolved branches double as the worklist. A block can be reached
 * solely by a backward edge, for example the step of a DO loop. */
static int next_block(struct builder *b)
{
    while (b->branches) {
        struct patch *p = b->branches;
        struct sljit_label *label = b->points[p->target].label;

        if (!label) {
            b->pc = p->target;
            return 1;
        }
        sljit_set_label(p->jump, label);
        b->branches = p->next;
    }
    return 0;
}

/* The interpreter can hand control back after these instructions. Don't
 * cross a control transfer or bounce back just to execute a return. */
static int can_resume(const unsigned char *start, unsigned pc, unsigned bytes)
{
    unsigned op = start[pc], next = pc + instructions[op].length;

    if (next >= bytes || start[next] == MISER_OP_RETURN || start[next] == MISER_OP_LD_RETURN ||
        start[next] == MISER_OP_RETURN_MV) {
        return 0;
    }
    return op == MISER_OP_CALL || op == MISER_OP_CALL_GLOBAL || op == MISER_OP_CALL_PRIM ||
           op == MISER_OP_MAKE_CELL || op == MISER_OP_MAKE_CLOSURE || op == MISER_OP_CONS ||
           op == MISER_OP_ALLOCATE || op == MISER_OP_ALLOCATE_VECTOR ||
           op == MISER_OP_BIND || op == MISER_OP_BIND_X;
}

static void link_exits(struct builder *b, unsigned bytes)
{
    struct patch *p;
    struct sljit_label *exit = NULL;
    unsigned last = 0;

    for (p = b->exits; p; p = p->next) {
        /* All guards for one instruction share its exit. */
        if (!exit || last != p->target) {
            exit = sljit_emit_label(b->c);
            last = p->target;
            if (last < bytes && can_resume(b->start, last, bytes)) {
                unsigned next = last + b->points[last].length;

                sljit_set_label(sljit_emit_op_addr(b->c, SLJIT_MOV_ADDR, FIELD(jit_next)),
                                b->points[next].label);
            }
            resume_at(b, last);
        }
        sljit_set_label(p->jump, exit);
    }
}

/* An outer loop must have a native path back to its header. A function
 * starts after argument setup and must have a return or tail call. */
static struct sljit_label *emit_code(struct sljit_compiler *c, value *tp,
                                     const unsigned char *start, unsigned bytes, int loop,
                                     const value *sample, struct point *points)
{
    struct builder b = {0};
    const value *k = template_constants(tp);
    const unsigned char *entry = template_code(tp);
    size_t length = (size_t)fixnum_value(tp[MISER_TEMPLATE_BYTECODE_LENGTH]);
    size_t offset = (size_t)(start - entry);
    unsigned next;
    int complete = 0;
    struct sljit_label *body;

    if (offset > length || bytes > length - offset) {
        return 0;
    }
    for (next = 0; next < bytes; next += points[next].length) {
        unsigned op = start[next];

        if (op >= MISER_OP_COUNT || instructions[op].length > bytes - next) {
            return 0;
        }
        points[next].length = instructions[op].length;
    }
    b.c = c;
    b.start = start;
    b.bytes = bytes;
    b.frame = template_frame_size(tp);
    b.sample = sample;
    b.sampled = !loop && entry[0] == MISER_OP_ENTRY_EXACT ? entry[1] : b.frame;
    if (!loop && entry[0] == MISER_OP_ENTRY_EXACT) {
        b.self = tag_pointer(tp, MISER_FUNCTION_LOWTAG);
    }
    b.points = points;
    sljit_emit_enter(c, 0, SLJIT_ARGS2(P, P, W_R), 4 | SLJIT_ENTER_FLOAT(2), 5, 0);
    sljit_emit_op1(c, SLJIT_MOV_P, FP, 0, FIELD(fp));
    sljit_emit_op1(c, SLJIT_MOV, ACC, 0, FIELD(acc));
    sljit_emit_op1(c, SLJIT_MOV, NIL_REG, 0, SLJIT_IMM, to_signed(vm.nil));
    sljit_emit_op1(c, SLJIT_MOV, T_REG, 0, SLJIT_IMM, to_signed(vm.t));
    /* The second argument selects the body or a continuation. */
    sljit_emit_ijump(c, SLJIT_JUMP, B, 0);
    body = sljit_emit_label(c);
    for (;;) {
        unsigned op = start[b.pc];
        const unsigned char *p = start + b.pc + 1;
        int fallthrough = 1;

        next = b.pc + points[b.pc].length;
        if (!operands_fit(op, p, b.frame, header_info(tp[0]))) {
            return 0;
        }
        points[b.pc].label = sljit_emit_label(c);
        if (!points[b.pc].label) {
            return 0;
        }
        op = narrow_branch(op);
        if ((op >= MISER_OP_JUMP && op <= MISER_OP_JUMP_IF_UNBOUND) || op == MISER_OP_STORE_JUMP) {
            int32_t delta;
            int64_t target;

            if (op != start[b.pc]) {
                memcpy(&delta, start + next - sizeof delta, sizeof delta);
            } else {
                delta = (int8_t)start[next - 1];
            }
            target = (int64_t)next + delta;
            if (target < 0 || (size_t)target >= length - offset ||
                (target < bytes && !points[target].length)) {
                return 0;
            }
            if (delta < 0) {
                /* Re-execute the jump, including any store, in the
                 * interpreter to poll at exactly the usual PC. */
                guard(&b, sljit_emit_cmp(c, SLJIT_NOT_EQUAL | SLJIT_32, FIELD(pending), SLJIT_IMM, 0));
                complete |= loop && target == 0;
            }
            patch(&b, branch(c, op, p), (unsigned)target, target < bytes);
            fallthrough = op != MISER_OP_JUMP && op != MISER_OP_STORE_JUMP;
        } else if (!loop && (op == MISER_OP_RETURN || op == MISER_OP_LD_RETURN ||
                             op == MISER_OP_RETURN_MV)) {
            resume_at(&b, b.pc);
            complete = 1;
            fallthrough = 0;
        } else if (!instruction(&b, op, p, k)) {
            if (can_resume(start, b.pc, bytes)) {
                guard(&b, sljit_emit_jump(c, SLJIT_JUMP));
            } else {
                resume_at(&b, b.pc);
                fallthrough = 0;
            }
        }
        if (fallthrough) {
            if (next == bytes) {
                if (bytes == length - offset) {
                    return 0;
                }
                resume_at(&b, bytes);
            } else if (points[next].label) {
                sljit_set_label(sljit_emit_jump(c, SLJIT_JUMP), points[next].label);
            } else {
                b.pc = next;
                continue;
            }
        }
        if (!next_block(&b)) {
            break;
        }
    }
    if (!complete) {
        return 0;
    }
    link_exits(&b, bytes);
    return body;
}

static int compile(value *tp, const unsigned char *pc, size_t bytes, const value *sample,
                   struct native_code *block)
{
    struct sljit_compiler *c;
    struct sljit_label *body;
    void *code = NULL;
    struct point *points;
    size_t length = (size_t)fixnum_value(tp[MISER_TEMPLATE_BYTECODE_LENGTH]);
    int loop = bytes != 0;
    unsigned span;

    if ((loop && bytes > LOOP_BYTES) || (!loop && (length <= 2 || length - 2 > FUNCTION_BYTES))) {
        return 0;
    }
    span = (unsigned)(loop ? bytes : length - 2);
    points = calloc(span, sizeof *points);
    c = points ? sljit_create_compiler(NULL) : NULL;
    if (!c) {
        free(points);
        fputs("miser: cannot allocate a JIT compiler; interpreting bytecode\n", stderr);
        return 0;
    }
    /* SLJIT remembers an emission error through code generation. */
    body = emit_code(c, tp, loop ? pc : pc + 2, span, loop, sample, points);
    free(points);
    if (body && (code = sljit_generate_code(c, 0, NULL))) {
        block->template = tag_pointer(tp, MISER_FUNCTION_LOWTAG);
        block->pc = pc;
        block->loop_bytes = bytes;
        block->code = code;
        block->body = sljit_get_label_addr(body);
    } else if (sljit_get_compiler_error(c)) {
        fprintf(stderr, "miser: SLJIT error %d; interpreting bytecode\n", sljit_get_compiler_error(c));
    }
    sljit_free_compiler(c);
    return code != NULL;
}

/* Invalidate every cached entry point before moving or freeing code. */
static void invalidate_sites(void)
{
    struct thread *t;

    for (t = vm.threads; t; t = t->next) {
        memset(t->sites, 0, sizeof t->sites);
        t->jit_resume = (struct jit_continuation){0};
    }
}

/* A loop that doesn't allocate may never see a collection. Only an
 * interpreter poll can stop the world, never a call from native code.
 * Retire the oldest quarter together to amortize the stop. */
static void make_room(struct thread *th)
{
    size_t i, drop = JIT_BLOCKS - JIT_HIGH_WATER;

    stop_world(th);
    invalidate_sites();
    for (i = 0; i < drop; i++) {
        sljit_free_code(vm.jit[i].code, NULL);
    }
    vm.njit -= drop;
    memmove(vm.jit, vm.jit + drop, vm.njit * sizeof *vm.jit);
    start_world();
}

/* The world lock serializes installation, not execution. Only a stopped
 * world can discard code, and threads cannot stop while in native code. */
static struct native_code *find_or_compile(struct thread *at_poll, struct jit_site *site, value *tp,
                                           const unsigned char *pc, size_t bytes, const value *sample)
{
    struct native_code *block = NULL;
    unsigned countdown = 0;
    size_t i;

    world_lock();
    for (i = 0; i < vm.njit; i++) {
        if (vm.jit[i].pc == pc) {
            block = &vm.jit[i];
            break;
        }
    }
    if (!block) {
        struct native_code fresh = {0};

        /* Near capacity, count calls instead of compiling every callee.
         * Don't evict anything for a body the emitter cannot handle. */
        if ((!at_poll && vm.njit >= JIT_HIGH_WATER && site->pc != pc) ||
            (vm.njit == JIT_BLOCKS && (!at_poll || vm.stopping))) {
            countdown = JIT_THRESHOLD;
        } else if (compile(tp, pc, bytes, sample, &fresh)) {
            if (vm.njit == JIT_BLOCKS) {
                make_room(at_poll);
            }
            block = &vm.jit[vm.njit++];
            *block = fresh;
        }
    }
    if (block) {
        block->last_use = vm.heap.collections;
    }
    world_unlock();
    *site = (struct jit_site){pc, block, countdown};
    return block;
}

/* A guard miss usually repeats; a poll or an allocation refill does not.
 * Normal exits include a return from the outermost compiled function
 * and a branch past the end of the loop. */
static int retry_later(struct thread *th, const unsigned char *key, size_t bytes)
{
    unsigned op = *th->pc;

    if (atomic_load_explicit(&th->pending, memory_order_relaxed) ||
        (op == MISER_OP_CONS && th->conses.limit - th->conses.ptr < 2 * WORD_BYTES) ||
        (op == MISER_OP_CALL_PRIM && !room_to_box(th))) {
        return 0;
    }
    return op != MISER_OP_RETURN && op != MISER_OP_LD_RETURN && op != MISER_OP_RETURN_MV &&
           (!bytes || (uintptr_t)th->pc - (uintptr_t)key < bytes);
}

/* Resume after the interpreter completes a side exit. */
static int execute(struct thread *th, void *code, uintptr_t address)
{
    native_fn run;
    struct jit_continuation next;

    memcpy(&run, &code, sizeof run);
    th->jit_entries++;
    th->pc = run(th, address);
    if (th->jit_next) {
        next.pc = th->pc + instructions[*th->pc].length;
        next.fp = th->fp;
        next.address = th->jit_next;
        th->jit_next = 0;
    } else {
        return 0;
    }
    next.code = code;
    th->jit_resume = next;
    return 1;
}

void jit_resume(struct thread *th)
{
    th->jit_resume.pc = NULL;
    if (vm.jit_enabled && !th->nread_deadlines &&
        !atomic_load_explicit(&th->pending, memory_order_relaxed)) {
        execute(th, th->jit_resume.code, th->jit_resume.address);
    }
}

void jit_run(struct thread *th, value *tp, size_t bytes)
{
    const unsigned char *key = bytes ? th->pc : template_code(tp);
    struct jit_site *site = jit_site(th, key, 0);
    struct native_code *block = site->pc == key ? site->compiled : NULL;

    if (!block) {
        block = find_or_compile(th, site, tp, key, bytes, th->fp);
        if (!block) {
            return;
        }
    }
    if (!execute(th, block->code, block->body) && retry_later(th, key, block->loop_bytes) &&
        site->pc == key) {
        site->countdown = JIT_THRESHOLD;
    }
}

void jit_sweep(int all)
{
    size_t i, kept = 0;
    int crowded = vm.njit >= JIT_HIGH_WATER;

    invalidate_sites();
    /* Per-thread hits need no shared write. The first lookup after
     * each collection records use under the world lock. */
    for (i = 0; i < vm.njit; i++) {
        if (all || !gc_is_live(vm.jit[i].template)) {
            sljit_free_code(vm.jit[i].code, NULL);
        } else if (crowded && vm.jit[i].last_use != vm.heap.collections) {
            sljit_free_code(vm.jit[i].code, NULL);
        } else {
            vm.jit[kept++] = vm.jit[i];
        }
    }
    vm.njit = kept;
    if (all) {
        sljit_free_unused_memory_exec();
    }
}

#endif /* MISER_JIT */
