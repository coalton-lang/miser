/* ffi.c -- Foreign libraries, memory, and functions (docs/vm.md section 11).
 *
 * A foreign pointer holds an address. Foreign memory holds values of the
 * foreign types, which are read and written as the elements of the
 * specialized vectors that hold them are. With libffi, the VM calls
 * functions of any signature and makes callbacks. Built without it, by
 * defining MISER_NO_FFI, it calls through a fixed table of signatures,
 * whose arguments are up to six integers or pointers, or up to four that
 * mix them with doubles, and whose result is nothing, an integer or a
 * pointer, or a double. Every supported ABI passes an integer of up to 64
 * bits, extended as its type says, or a pointer, as it passes a 64-bit
 * integer, so those share the table's entries.
 */

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "miser.h"

#ifndef MISER_NO_FFI
#include <ffi.h>
#endif

_Static_assert(sizeof(void (*)(void)) == sizeof(uint64_t), "function pointers are 64 bits");

#define MAX_ARGUMENTS 16

/* A value of a foreign type, as a call passes or returns it. */
union slot {
    int64_t i;
    double d;
    unsigned char bytes[8];
};

static int value_error(struct thread *th, value x, unsigned type)
{
    th->trap_args[0] = x;
    th->trap_args[1] = make_fixnum(type);
    return MISER_TRAP_FOREIGN_VALUE_ERROR;
}

static int unsupported(struct thread *th, value type)
{
    th->trap_args[0] = type;
    return MISER_TRAP_UNSUPPORTED_FOREIGN_TYPE;
}

/* The address of x if it is a foreign pointer whose address is not 0. */
static void *address_of(value x)
{
    return is_type(x, MISER_WIDETAG_FOREIGN_POINTER)
               ? (void *)(uintptr_t)obj(x)[MISER_FOREIGN_POINTER_ADDRESS] : 0;
}

static int foreign_pointer(struct thread *th, uint64_t address, value *result)
{
    *result = alloc_object(th, MISER_WIDETAG_FOREIGN_POINTER, 0);
    if (!*result) {
        return prim_heap_error(th, MISER_FOREIGN_POINTER_FIXED_WORDS * WORD_BYTES);
    }
    obj(*result)[MISER_FOREIGN_POINTER_ADDRESS] = address;
    return PRIM_OK;
}

/* The widetag of the vectors that hold the values of a foreign integer
 * or float type. */
static unsigned vector_widetag(unsigned type)
{
    return type == MISER_FOREIGN_TYPE_FLOAT    ? MISER_WIDETAG_SINGLE_FLOAT_VECTOR
           : type == MISER_FOREIGN_TYPE_DOUBLE ? MISER_WIDETAG_DOUBLE_FLOAT_VECTOR
                                               : MISER_WIDETAG_U8_VECTOR + type;
}

/* The value of the type at b, in *result. */
static int load(struct thread *th, unsigned type, const void *b, value *result)
{
    uint64_t address;

    if (type == MISER_FOREIGN_TYPE_POINTER) {
        memcpy(&address, b, sizeof address);
        return foreign_pointer(th, address, result);
    }
    return element_load(th, vector_widetag(type), b, result);
}

/* Store x as the type at b; return 0 if it is not a value of the type. */
static int store_value(unsigned type, void *b, value x)
{
    uint64_t address;

    if (type == MISER_FOREIGN_TYPE_POINTER) {
        if (!is_type(x, MISER_WIDETAG_FOREIGN_POINTER)) {
            return 0;
        }
        address = obj(x)[MISER_FOREIGN_POINTER_ADDRESS];
        memcpy(b, &address, sizeof address);
        return 1;
    }
    return element_store(vector_widetag(type), b, x);
}

/* The integer or pointer of the type in s, extended to 64 bits. */
static int64_t extended(unsigned type, const union slot *s)
{
    unsigned bits = type < MISER_FOREIGN_TYPE_FLOAT ? 8u << type / 2 : 64;
    uint64_t u = 0;
    unsigned j;

    for (j = 0; j < bits / 8; j++) {
        u |= (uint64_t)s->bytes[j] << 8 * j;
    }
    if (bits < 64 && (type & 1) && u >> (bits - 1)) {
        u |= UINT64_MAX << bits;
    }
    return to_signed(u);
}

/* Copy signature, a u8-vector of a result type and argument types, to t,
 * since Lisp can change it, and return the number of arguments, or -1 if
 * it is not a signature. */
static int read_signature(value signature, unsigned char t[1 + MAX_ARGUMENTS])
{
    size_t n, i;

    if (!is_type(signature, MISER_WIDETAG_U8_VECTOR)) {
        return -1;
    }
    n = header_info(obj(signature)[0]);
    if (n < 1 || n > 1 + MAX_ARGUMENTS) {
        return -1;
    }
    memcpy(t, obj(signature) + 1, n);
    if (t[0] > MISER_FOREIGN_TYPE_VOID) {
        return -1;
    }
    for (i = 1; i < n; i++) {
        if (t[i] > MISER_FOREIGN_TYPE_POINTER) {
            return -1;
        }
    }
    return (int)n - 1;
}

#ifdef MISER_NO_FFI

typedef int64_t i64;
typedef double f64;

/* The signatures of the table, by their number of arguments and a mask
 * whose bit i says that argument i is a double. */
#define SIGNATURES(X)                                                                            \
    X(0, 0x0, (void), ())                                                                        \
    X(1, 0x0, (i64), (a[0].i))                                                                   \
    X(1, 0x1, (f64), (a[0].d))                                                                   \
    X(2, 0x0, (i64, i64), (a[0].i, a[1].i))                                                      \
    X(2, 0x1, (f64, i64), (a[0].d, a[1].i))                                                      \
    X(2, 0x2, (i64, f64), (a[0].i, a[1].d))                                                      \
    X(2, 0x3, (f64, f64), (a[0].d, a[1].d))                                                      \
    X(3, 0x0, (i64, i64, i64), (a[0].i, a[1].i, a[2].i))                                         \
    X(3, 0x1, (f64, i64, i64), (a[0].d, a[1].i, a[2].i))                                         \
    X(3, 0x2, (i64, f64, i64), (a[0].i, a[1].d, a[2].i))                                         \
    X(3, 0x3, (f64, f64, i64), (a[0].d, a[1].d, a[2].i))                                         \
    X(3, 0x4, (i64, i64, f64), (a[0].i, a[1].i, a[2].d))                                         \
    X(3, 0x5, (f64, i64, f64), (a[0].d, a[1].i, a[2].d))                                         \
    X(3, 0x6, (i64, f64, f64), (a[0].i, a[1].d, a[2].d))                                         \
    X(3, 0x7, (f64, f64, f64), (a[0].d, a[1].d, a[2].d))                                         \
    X(4, 0x0, (i64, i64, i64, i64), (a[0].i, a[1].i, a[2].i, a[3].i))                            \
    X(4, 0x1, (f64, i64, i64, i64), (a[0].d, a[1].i, a[2].i, a[3].i))                            \
    X(4, 0x2, (i64, f64, i64, i64), (a[0].i, a[1].d, a[2].i, a[3].i))                            \
    X(4, 0x3, (f64, f64, i64, i64), (a[0].d, a[1].d, a[2].i, a[3].i))                            \
    X(4, 0x4, (i64, i64, f64, i64), (a[0].i, a[1].i, a[2].d, a[3].i))                            \
    X(4, 0x5, (f64, i64, f64, i64), (a[0].d, a[1].i, a[2].d, a[3].i))                            \
    X(4, 0x6, (i64, f64, f64, i64), (a[0].i, a[1].d, a[2].d, a[3].i))                            \
    X(4, 0x7, (f64, f64, f64, i64), (a[0].d, a[1].d, a[2].d, a[3].i))                            \
    X(4, 0x8, (i64, i64, i64, f64), (a[0].i, a[1].i, a[2].i, a[3].d))                            \
    X(4, 0x9, (f64, i64, i64, f64), (a[0].d, a[1].i, a[2].i, a[3].d))                            \
    X(4, 0xA, (i64, f64, i64, f64), (a[0].i, a[1].d, a[2].i, a[3].d))                            \
    X(4, 0xB, (f64, f64, i64, f64), (a[0].d, a[1].d, a[2].i, a[3].d))                            \
    X(4, 0xC, (i64, i64, f64, f64), (a[0].i, a[1].i, a[2].d, a[3].d))                            \
    X(4, 0xD, (f64, i64, f64, f64), (a[0].d, a[1].i, a[2].d, a[3].d))                            \
    X(4, 0xE, (i64, f64, f64, f64), (a[0].i, a[1].d, a[2].d, a[3].d))                            \
    X(4, 0xF, (f64, f64, f64, f64), (a[0].d, a[1].d, a[2].d, a[3].d))                            \
    X(5, 0x0, (i64, i64, i64, i64, i64), (a[0].i, a[1].i, a[2].i, a[3].i, a[4].i))               \
    X(6, 0x0, (i64, i64, i64, i64, i64, i64), (a[0].i, a[1].i, a[2].i, a[3].i, a[4].i, a[5].i))

/* Call f, of the signature t with n arguments, with the arguments a, and
 * put its result in *r. Return 0 if the table has no such signature. */
static int call(void (*f)(void), const unsigned char *t, unsigned n, const union slot *a,
                union slot *r)
{
    unsigned mask = 0, i;

    if (t[0] == MISER_FOREIGN_TYPE_FLOAT || n > 6) {
        return 0;
    }
    for (i = 0; i < n; i++) {
        if (t[1 + i] == MISER_FOREIGN_TYPE_FLOAT) {
            return 0;
        }
        mask |= (unsigned)(t[1 + i] == MISER_FOREIGN_TYPE_DOUBLE) << i;
    }
    /* The mask has a bit for each of up to six arguments, so it is kept
     * apart from their number. */
    switch (n << 8 | mask) {
#define X(n, mask, types, values)                                         \
    case (n) << 8 | (mask):                                               \
        if (t[0] == MISER_FOREIGN_TYPE_VOID) {                            \
            ((void (*) types)f) values;                                   \
        } else if (t[0] == MISER_FOREIGN_TYPE_DOUBLE) {                   \
            r->d = ((f64 (*) types)f) values;                               \
        } else {                                                          \
            r->i = ((i64 (*) types)f) values;                               \
        }                                                                 \
        return 1;
        SIGNATURES(X)
#undef X
    default:
        return 0;
    }
}

#else

static ffi_type *const ffi_types[] = {
    &ffi_type_uint8, &ffi_type_sint8, &ffi_type_uint16, &ffi_type_sint16,
    &ffi_type_uint32, &ffi_type_sint32, &ffi_type_uint64, &ffi_type_sint64,
    &ffi_type_float, &ffi_type_double, &ffi_type_pointer, &ffi_type_void,
};

static int call(void (*f)(void), const unsigned char *t, unsigned n, union slot *a, union slot *r)
{
    ffi_cif cif;
    ffi_type *types[MAX_ARGUMENTS];
    void *values[MAX_ARGUMENTS];
    unsigned i;

    for (i = 0; i < n; i++) {
        types[i] = ffi_types[t[1 + i]];
        values[i] = &a[i];
    }
    if (ffi_prep_cif(&cif, FFI_DEFAULT_ABI, n, ffi_types[t[0]], types) != FFI_OK) {
        return 0;
    }
    ffi_call(&cif, f, r, values);
    return 1;
}

/* A callback: the code that foreign functions call, and what it needs to
 * call the Lisp function vm.callbacks[root]. */
struct callback {
    ffi_cif cif;
    ffi_type *types[MAX_ARGUMENTS];
    unsigned char signature[1 + MAX_ARGUMENTS];
    size_t root;
    ffi_closure *closure;
    struct callback *next;    /* in vm.callback_list */
};

/* The arguments of a call of a callback. */
struct call {
    const struct callback *cb;
    void **args;
};

static int callback_argument(struct thread *th, unsigned i, value *x, void *data)
{
    const struct call *c = data;

    return load(th, c->cb->signature[1 + i], c->args[i], x);
}

/* Enter Lisp from a foreign function that FOREIGN-CALL called on this
 * thread, which is therefore in the safe state with its registers saved. */
static void enter_callback(ffi_cif *cif, void *ret, void **args, void *data)
{
    struct callback *cb = data;
    struct thread *th = vm_current_thread();
    unsigned type = cb->signature[0];
    struct call c;
    union slot s;
    value f, result;
    int status;

    if (!th || th->state != THREAD_SAFE) {
        vm_fatal("a foreign function called Lisp outside a foreign call");
    }
    leave_safe(th);
    world_lock();
    f = vm.callbacks[cb->root];
    world_unlock();
    c.cb = cb;
    c.args = args;
    status = vm_callback(th, f, cif->nargs, callback_argument, &c, &result);
    if (status != VM_RETURNED) {
        /* EXIT, or a trap with no handler, ends the program. */
        os_exit(status);
    }
    memset(&s, 0, sizeof s);
    if (type != MISER_FOREIGN_TYPE_VOID && !store_value(type, s.bytes, result)) {
        vm_fatal("a callback returned a value that is not of its foreign type");
    }
    if (type < MISER_FOREIGN_TYPE_FLOAT) {
        /* libffi returns small integers as a whole ffi_arg. */
        ffi_arg x = (ffi_arg)extended(type, &s);

        memcpy(ret, &x, sizeof x);
    } else if (type != MISER_FOREIGN_TYPE_VOID) {
        memcpy(ret, s.bytes, type == MISER_FOREIGN_TYPE_FLOAT ? sizeof(float) : 8);
    }
    enter_safe(th);
}

/* FOREIGN-CALLBACK: (function signature). The callback and the Lisp
 * function it calls live as long as the process. */
static int make_callback(struct thread *th, value function, value signature, value *result)
{
    unsigned char t[1 + MAX_ARGUMENTS];
    int n = read_signature(signature, t);
    struct callback *cb;
    ffi_closure *closure;
    void *code = 0;
    unsigned i;
    int rooted;

    if (!is_function(function)) {
        return prim_type_error(th, function, MISER_CLASS_FUNCTION);
    }
    if (n < 0) {
        return unsupported(th, signature);
    }
    cb = malloc(sizeof *cb);
    closure = ffi_closure_alloc(sizeof *closure, &code);
    if (!cb || !closure) {
        free(cb);
        if (closure) {
            ffi_closure_free(closure);
        }
        return prim_heap_error(th, sizeof *cb);
    }
    memcpy(cb->signature, t, (size_t)n + 1);
    for (i = 0; i < (unsigned)n; i++) {
        cb->types[i] = ffi_types[cb->signature[1 + i]];
    }
    world_lock();
    if (vm.callback_count == vm.callback_capacity) {
        size_t capacity = vm.callback_capacity ? 2 * vm.callback_capacity : 16;
        value *grown = realloc(vm.callbacks, capacity * sizeof *grown);

        if (grown) {
            vm.callbacks = grown;
            vm.callback_capacity = capacity;
        }
    }
    cb->root = vm.callback_count;
    rooted = cb->root < vm.callback_capacity;
    if (rooted) {
        vm.callbacks[vm.callback_count++] = function;
    }
    world_unlock();
    if (!rooted ||
        ffi_prep_cif(&cb->cif, FFI_DEFAULT_ABI, (unsigned)n, ffi_types[cb->signature[0]],
                     cb->types) != FFI_OK ||
        ffi_prep_closure_loc(closure, &cb->cif, enter_callback, cb, code) != FFI_OK) {
        /* The function stays in its root, which nothing else uses. */
        ffi_closure_free(closure);
        free(cb);
        return prim_heap_error(th, sizeof *cb);
    }
    cb->closure = closure;
    world_lock();
    cb->next = vm.callback_list;
    vm.callback_list = cb;
    world_unlock();
    return foreign_pointer(th, (uintptr_t)code, result);
}

#endif

/* FOREIGN-CALL: (function signature arguments). */
static int foreign_call(struct thread *th, value *args, value *result)
{
    void *address = address_of(args[0]);
    value signature = args[1], arguments = args[2];
    unsigned char t[1 + MAX_ARGUMENTS];
    int n = read_signature(signature, t);
    union slot a[MAX_ARGUMENTS], r;
    void (*f)(void);
    int called, i;

    if (!address) {
        return value_error(th, args[0], MISER_FOREIGN_TYPE_POINTER);
    }
    if (n < 0) {
        return unsupported(th, signature);
    }
    if (!is_type(arguments, MISER_WIDETAG_SIMPLE_VECTOR) ||
        header_info(obj(arguments)[0]) != (uint64_t)n) {
        return prim_type_error(th, arguments, MISER_CLASS_SIMPLE_VECTOR);
    }
    memset(a, 0, sizeof a);
    for (i = 0; i < n; i++) {
        value x = obj(arguments)[1 + i];

        if (!store_value(t[1 + i], a[i].bytes, x)) {
            return value_error(th, x, t[1 + i]);
        }
        if (t[1 + i] < MISER_FOREIGN_TYPE_FLOAT) {
            a[i].i = extended(t[1 + i], &a[i]);
        }
    }
    /* ISO C has no conversion from void * to a function pointer. */
    memcpy(&f, &address, sizeof f);
    memset(&r, 0, sizeof r);
    enter_safe(th);
    called = call(f, t, (unsigned)n, a, &r);
    leave_safe(th);
    if (!called) {
        return unsupported(th, signature);
    }
    if (t[0] == MISER_FOREIGN_TYPE_VOID) {
        *result = vm.nil;
        return PRIM_OK;
    }
    return load(th, t[0], r.bytes, result);
}

/* Pin the heap object v. Nothing moves objects yet, but a collector that
 * did would not move one that foreign code may know the address of. A
 * string's bytes still move when a store changes the length of their
 * encoding. An object of the image never moves, and its page is left
 * shared. */
static void pin(value v)
{
    if (!in_image(obj(v))) {
        word_fetch_or(obj(v), HEADER_FLAG(MISER_FLAG_PINNED));
    }
}

/* VECTOR-DATA-POINTER: (vector). */
static int data_pointer(struct thread *th, value v, value *result)
{
    unsigned w = is_headered(v) ? widetag_of(v) : 0;
    const void *data;
    size_t n;

    if (w == MISER_WIDETAG_STRING) {
        data = string_bytes(v, &n);
        if (obj(v)[0] & HEADER_FLAG(MISER_FLAG_INDIRECT)) {
            /* The bytes are in another object, which is pinned too. */
            pin(obj(v)[1]);
        }
    } else if (w >= MISER_WIDETAG_BIT_VECTOR && w <= MISER_WIDETAG_DOUBLE_FLOAT_VECTOR) {
        data = obj(v) + 1;
    } else {
        return prim_type_error(th, v, MISER_CLASS_VECTOR);
    }
    pin(v);
    return foreign_pointer(th, (uintptr_t)data, result);
}

/* FOREIGN-LIBRARY-OPEN: (path). */
static int open_library(struct thread *th, value path, value *result)
{
    char *name = 0, *why = 0;
    char message[256];
    void *library = 0;

    if (path != vm.nil) {
        if (!is_type(path, MISER_WIDETAG_STRING)) {
            return prim_type_error(th, path, MISER_CLASS_SIMPLE_STRING);
        }
        name = c_string(path);
    }
    if (path != vm.nil && !name) {
        os_error_message(os_invalid(), message, sizeof message);
    } else {
        enter_safe(th);
        library = os_library_open(name, &why);
        leave_safe(th);
        snprintf(message, sizeof message, "%s", why ? why : "out of memory");
    }
    free(name);
    free(why);
    if (library) {
        return foreign_pointer(th, (uintptr_t)library, result);
    }
    *result = make_string(th, message, strlen(message));
    return *result ? PRIM_OK : prim_heap_error(th, sizeof message);
}

/* FOREIGN-LIBRARY-SYMBOL: (library name). */
static int library_symbol(struct thread *th, value library, value name, value *result)
{
    void *handle = address_of(library), *address;
    char *s;

    if (!handle) {
        return value_error(th, library, MISER_FOREIGN_TYPE_POINTER);
    }
    if (!is_type(name, MISER_WIDETAG_STRING)) {
        return prim_type_error(th, name, MISER_CLASS_SIMPLE_STRING);
    }
    s = c_string(name);
    address = 0;
    if (s) {
        /* The system's loader can wait for another thread. */
        enter_safe(th);
        address = os_library_symbol(handle, s);
        leave_safe(th);
    }
    free(s);
    *result = vm.nil;
    return address ? foreign_pointer(th, (uintptr_t)address, result) : PRIM_OK;
}

/* FOREIGN-REF and FOREIGN-SET: (pointer offset type [value]). */
static int memory_access(struct thread *th, int set, value *args, value *result)
{
    unsigned char *address = address_of(args[0]);
    value offset = args[1], type = args[2];

    if (!is_fixnum(offset)) {
        return prim_type_error(th, offset, MISER_CLASS_FIXNUM);
    }
    if (!is_fixnum(type) || type > make_fixnum(MISER_FOREIGN_TYPE_POINTER)) {
        return unsupported(th, type);
    }
    if (!address) {
        return value_error(th, args[0], MISER_FOREIGN_TYPE_POINTER);
    }
    address += fixnum_value(offset);
    if (!set) {
        return load(th, (unsigned)fixnum_value(type), address, result);
    }
    if (!store_value((unsigned)fixnum_value(type), address, args[3])) {
        return value_error(th, args[3], (unsigned)fixnum_value(type));
    }
    *result = args[3];
    return PRIM_OK;
}

void ffi_free(void)
{
#ifndef MISER_NO_FFI
    struct callback *cb, *next;

    for (cb = vm.callback_list; cb; cb = next) {
        next = cb->next;
        ffi_closure_free(cb->closure);
        free(cb);
    }
#endif
    free(vm.callbacks);
}

int ffi_prim(struct thread *th, unsigned prim, value *args, value *result)
{
    union slot s;
    void *p;
    int status;

    switch (prim) {
    case MISER_PRIM_FOREIGN_LIBRARY_OPEN:
        return open_library(th, args[0], result);
    case MISER_PRIM_FOREIGN_LIBRARY_SYMBOL:
        return library_symbol(th, args[0], args[1], result);
    case MISER_PRIM_FOREIGN_LIBRARY_CLOSE:
        p = address_of(args[0]);
        if (!p) {
            return value_error(th, args[0], MISER_FOREIGN_TYPE_POINTER);
        }
        enter_safe(th);
        status = os_library_close(p);
        leave_safe(th);
        *result = status == 0 ? vm.t : vm.nil;
        return PRIM_OK;
    case MISER_PRIM_MAKE_FOREIGN_POINTER:
        if (!store_value(MISER_FOREIGN_TYPE_U64, s.bytes, args[0])) {
            return value_error(th, args[0], MISER_FOREIGN_TYPE_U64);
        }
        return foreign_pointer(th, (uint64_t)extended(MISER_FOREIGN_TYPE_U64, &s), result);
    case MISER_PRIM_FOREIGN_POINTER_ADDRESS:
        if (!is_type(args[0], MISER_WIDETAG_FOREIGN_POINTER)) {
            return value_error(th, args[0], MISER_FOREIGN_TYPE_POINTER);
        }
        return integer_from_u64(th, obj(args[0])[MISER_FOREIGN_POINTER_ADDRESS], result);
    case MISER_PRIM_FOREIGN_REF:
    case MISER_PRIM_FOREIGN_SET:
        return memory_access(th, prim == MISER_PRIM_FOREIGN_SET, args, result);
    case MISER_PRIM_FOREIGN_ALLOC:
        if (!is_fixnum(args[0]) || word_less(args[0], 0)) {
            return prim_type_error(th, args[0], MISER_CLASS_FIXNUM);
        }
        p = malloc(args[0] == make_fixnum(0) ? 1 : (size_t)fixnum_value(args[0]));
        *result = vm.nil;
        return p ? foreign_pointer(th, (uintptr_t)p, result) : PRIM_OK;
    case MISER_PRIM_FOREIGN_FREE:
        if (!is_type(args[0], MISER_WIDETAG_FOREIGN_POINTER)) {
            return value_error(th, args[0], MISER_FOREIGN_TYPE_POINTER);
        }
        free(address_of(args[0]));
        *result = vm.nil;
        return PRIM_OK;
    case MISER_PRIM_VECTOR_DATA_POINTER:
        return data_pointer(th, args[0], result);
    case MISER_PRIM_FOREIGN_CALL:
        return foreign_call(th, args, result);
    default:
#ifdef MISER_NO_FFI
        if (!is_function(args[0])) {
            return prim_type_error(th, args[0], MISER_CLASS_FUNCTION);
        }
        *result = vm.nil;
        return PRIM_OK;
#else
        return make_callback(th, args[0], args[1], result);
#endif
    }
}
