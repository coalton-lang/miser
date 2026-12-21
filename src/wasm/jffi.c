/* jffi.c -- The single-threaded Wasm JavaScript bridge.
 * One JS transition per operation. Pass a stack-local array of unboxed
 * arguments; JS reads all borrowed UTF-8 slices before it can reenter Lisp.
 * References stay on the host. Only opaque, never reused ids enter the heap.
 */
#ifdef MISER_WASM_JFFI
#include <emscripten.h>
#include <limits.h>
#include <math.h>
#include <stdlib.h>
#include "../vm/miser.h"

enum kind { NUMBER, BOOLEAN, STRING, REFERENCE, EXCEPTION };
struct slot {
    int kind;
    unsigned length;
    union {
        double number;
        const char *bytes;
    } data;
};
_Static_assert(sizeof(struct slot) == 16, "JFFI wire slot");

/* Keep in sync with the +JS-*+ constants in src/jffi/core.lisp. */
enum js_operation {
    JS_OP_INIT = 0,
    JS_OP_EVAL = 1,
    JS_OP_GLOBAL = 2,
    JS_OP_OGET = 3,
    JS_OP_SET = 4,
    JS_OP_CALL = 5,
    JS_OP_NEW = 6,
    JS_OP_TYPEOF = 7,
    JS_OP_INSTANCEOF = 8,
    JS_OP_IN = 9,
    JS_OP_RELEASE = 10,
    JS_OP_CALLBACK = 11,
    JS_OP_CALLBACK_ARG = 12,
    JS_OP_CALLBACK_REPLY = 13,
    JS_OP_CALLBACK_ERROR = 14,
    JS_OP_EQ = 15,
    JS_OP_METHOD_CALL = 16,
    JS_OP_CALLBACK_ARGS = 17
};

/* A single GC root for the Lisp dispatcher, not one permanent root per
 * callback. The JS invocation stack holds arguments and replies across
 * reentrant calls, including calls after the initial program has returned. */
static int callback_arg(struct thread *th, unsigned i, value *x, void *data)
{
    (void)th;
    *x = make_fixnum(((unsigned *)data)[i]);
    return PRIM_OK;
}

EMSCRIPTEN_KEEPALIVE int jffi_dispatch(unsigned id, unsigned count)
{
    struct thread *th = vm_current_thread();
    unsigned args[] = {id, count};
    value result;
    return th && vm.callback_count &&
           vm_callback(th, vm.callbacks[0], 2, callback_arg, args, &result) == VM_RETURNED;
}

EM_JS(void, reset_bridge, (void), {
    // Invalidate callbacks from a previous RUN-WORLD in this module.
    Module['miserJffi'] = null;
})

/* Keep the bridge local to this Emscripten module. Slots 0 and 1 in the
 * reference table are permanent, distinct from Lisp NIL (JS false). */
EM_JS(void, exchange, (int op, struct slot *slots, unsigned count), {
    const JS_OP_INIT = 0, JS_OP_EVAL = 1, JS_OP_GLOBAL = 2,
        JS_OP_OGET = 3, JS_OP_SET = 4, JS_OP_CALL = 5, JS_OP_NEW = 6,
        JS_OP_TYPEOF = 7, JS_OP_INSTANCEOF = 8, JS_OP_IN = 9,
        JS_OP_RELEASE = 10, JS_OP_CALLBACK = 11, JS_OP_CALLBACK_ARG = 12,
        JS_OP_CALLBACK_REPLY = 13, JS_OP_CALLBACK_ERROR = 14,
        JS_OP_EQ = 15, JS_OP_METHOD_CALL = 16, JS_OP_CALLBACK_ARGS = 17;
    const state = Module['miserJffi'] || (Module['miserJffi'] = {
        refs: new Map([[0, null], [1, undefined]]), next: 2,
        decode: new TextDecoder('utf-8', {ignoreBOM: true}), frame: null,
        // Scope the frame to each Wasm entry, including Asyncify rewinds.
        // Another event can run before the dispatch promise settles.
        withFrame(frame, fn, ...args) {
            const previous = this.frame;
            this.frame = frame;
            try { return fn(...args); }
            finally { this.frame = previous; }
        }
    });
    const base = slots >>> 2;
    const args = [];
    let result, kind;
    try {
        for (let i = 0; i < count; i++) {
            const p = base + i * 4;
            const n = HEAPF64[(p + 2) >>> 1];
            switch (HEAP32[p]) {
            case 0: args.push(n); break;
            case 1: args.push(!!n); break;
            case 2: {
                const start = HEAPU32[p + 2];
                args.push(state.decode.decode(HEAPU8.subarray(start, start + HEAPU32[p + 1])));
                break;
            }
            case 3: {
                const ref = state.refs.get(n);
                if (ref === undefined && !state.refs.has(n))
                    throw new Error('Released JS reference');
                args.push(ref);
                break;
            }
            }
        }
        const a = args[0], b = args[1];
        switch (op) {
        case JS_OP_EVAL: result = (0, eval)(a); break;
        case JS_OP_GLOBAL: result = globalThis; break;
        case JS_OP_OGET:
            result = a;
            for (let k = 1; k < count; k++) result = result[args[k]];
            break;
        case JS_OP_SET:
            if (!Reflect.set(a, b, args[2])) throw new TypeError('Cannot assign JS property');
            break;
        case JS_OP_CALL: {
            args.copyWithin(0, 2);
            args.length -= 2;
            result = Reflect.apply(a, b, args);
            break;
        }
        case JS_OP_NEW: {
            args.copyWithin(0, 1);
            args.length -= 1;
            result = Reflect.construct(a, args);
            break;
        }
        case JS_OP_TYPEOF: result = typeof a; break;
        case JS_OP_INSTANCEOF: result = a instanceof b; break;
        case JS_OP_IN: result = a in b; break;
        case JS_OP_RELEASE: if (a > 1) state.refs.delete(a); result = false; break;
        case JS_OP_CALLBACK:
            result = function callback(...values) {
                if (state !== Module['miserJffi']) throw new Error('Expired Lisp world');
                // Events must not re-enter a suspended interpreter.
                if (Module['miserWait']) return Module['miserWait'].then(() => callback(...values));
                const frame = {values};
                function reply(ok) {
                    if (!ok) throw new Error('Lisp callback failed');
                    if (frame.error !== undefined) throw new Error(frame.error);
                    return frame.reply;
                }
                const ok = state.withFrame(frame, _jffi_dispatch, a, values.length);
                return frame.done ? frame.done.then(reply) : reply(ok);
            };
            if (typeof FinalizationRegistry !== 'undefined') {
                if (!state.registry) state.registry = new FinalizationRegistry(function release(id) {
                    if (Module['miserWait']) return Module['miserWait'].then(() => release(id));
                    if (state === Module['miserJffi']) _jffi_dispatch(0, id);
                });
                state.registry.register(result, a);
            }
            break;
        case JS_OP_CALLBACK_ARG: result = state.frame.values[a]; break;
        case JS_OP_CALLBACK_REPLY: state.frame.reply = a; break;
        case JS_OP_CALLBACK_ERROR: state.frame.error = a; break;
        case JS_OP_EQ: result = a === b; break;
        case JS_OP_METHOD_CALL: {
            let receiver = b;
            for (let k = 2; k <= a; k++) receiver = receiver[args[k]];
            const method = receiver[args[a + 1]];
            args.copyWithin(0, a + 2);
            args.length -= a + 2;
            result = Reflect.apply(method, receiver, args);
            break;
        }
        default: throw new Error('Unknown JFFI operation');
        }
        if (typeof result === 'number') kind = 0;
        else if (typeof result === 'boolean') kind = 1;
        else if (typeof result === 'string') kind = 2;
        else {
            kind = 3;
            if (result === null) result = 0;
            else if (result === undefined) result = 1;
            else {
                const id = state.next++;
                state.refs.set(id, result);
                result = id;
            }
        }
    } catch (e) {
        kind = 4;
        try { result = String(e); } catch (_) { result = 'JavaScript exception'; }
    }
    HEAP32[base] = kind;
    if (kind === 2 || kind === 4) {
        const size = lengthBytesUTF8(result) + 1;
        const ptr = _malloc(size);
        HEAPU32[base + 1] = ptr ? stringToUTF8(result, ptr, size) : 0;
        HEAPU32[base + 2] = ptr;
    } else HEAPF64[(base + 2) >>> 1] = +result;
})

/* Encode every argument of the current callback frame into SLOTS. */
EM_JS(void, exchange_callback_args, (struct slot *slots, unsigned count), {
    const state = Module['miserJffi'];
    const values = state && state.frame && state.frame.values ? state.frame.values : [];
    const base = slots >>> 2;
    for (let i = 0; i < count; i++) {
        const value = values[i];
        const p = base + i * 4;
        let kind;
        if (typeof value === 'number') {
            kind = 0;
            HEAPF64[(p + 2) >>> 1] = +value;
        } else if (typeof value === 'boolean') {
            kind = 1;
            HEAPF64[(p + 2) >>> 1] = value ? 1 : 0;
        } else if (typeof value === 'string') {
            kind = 2;
            const size = lengthBytesUTF8(value) + 1;
            const ptr = _malloc(size);
            HEAPU32[p + 1] = ptr ? stringToUTF8(value, ptr, size) : 0;
            HEAPU32[p + 2] = ptr;
        } else {
            kind = 3;
            let id;
            if (value === null) id = 0;
            else if (value === undefined) id = 1;
            else {
                id = state.next++;
                state.refs.set(id, value);
            }
            HEAPF64[(p + 2) >>> 1] = +id;
        }
        HEAP32[p] = kind;
    }
})

static int encode(struct slot *s, value x)
{
    s->kind = NUMBER;
    if (is_fixnum(x)) {
        s->data.number = (double)fixnum_value(x);
    } else if (x == vm.nil || x == vm.t) {
        s->kind = BOOLEAN;
        s->data.number = x == vm.t;
    } else if (is_flonum(x)) {
        s->data.number = flonum_value(x);
    } else if (is_single_float(x)) {
        s->data.number = single_float_value(x);
    } else if (is_type(x, MISER_WIDETAG_DOUBLE_FLOAT)) {
        s->data.number = bits_double(obj(x)[MISER_DOUBLE_FLOAT_BITS]);
    } else if (is_type(x, MISER_WIDETAG_STRING)) {
        size_t n;
        s->kind = STRING;
        s->data.bytes = (const char *)string_bytes(x, &n);
        s->length = n;
    } else if (is_cons(x) && is_fixnum(car(x))) {
        s->kind = REFERENCE;
        s->data.number = (double)fixnum_value(car(x));
    } else {
        return 0;
    }
    return 1;
}

static value decode(struct thread *th, struct slot *s)
{
    if (s->kind == STRING || s->kind == EXCEPTION) {
        if (!s->data.bytes) return 0;
        value text = make_string(th, s->data.bytes, s->length);
        free((void *)s->data.bytes);
        return text && s->kind == EXCEPTION ? make_cons(th, vm.nil, text) : text;
    }
    double n = s->data.number;
    if (s->kind == BOOLEAN) return n ? vm.t : vm.nil;
    if (s->kind == REFERENCE) return make_cons(th, make_fixnum((int64_t)n), vm.nil);
    if (fabs(n) < 0x1p53 && trunc(n) == n && !(n == 0 && signbit(n))) {
        return make_fixnum((int64_t)n);
    }
    return make_double(th, n);
}

/* Zero denotes both allocation failure and the fixnum 0. */
static int decoded(const struct slot *s, value x)
{
    return x || (s->kind == NUMBER && s->data.number == 0 && !signbit(s->data.number));
}

int jffi_call(struct thread *th, value op, value v, value *result)
{
    if (!is_fixnum(op)) return prim_type_error(th, op, MISER_CLASS_FIXNUM);
    if (op == make_fixnum(JS_OP_INIT)) {
        if (!is_function(v)) return prim_type_error(th, v, MISER_CLASS_FUNCTION);
        if (!vm.callbacks) {
            vm.callbacks = malloc(sizeof(value));
            if (!vm.callbacks) goto exhausted;
            vm.callback_capacity = vm.callback_count = 1;
            reset_bridge();
        }
        vm.callbacks[0] = v;
        *result = vm.t;
        return PRIM_OK;
    }
    if (!is_type(v, MISER_WIDETAG_SIMPLE_VECTOR)) {
        return prim_type_error(th, v, MISER_CLASS_SIMPLE_VECTOR);
    }
    size_t n = header_info(obj(v)[0]);
    if (op == make_fixnum(JS_OP_CALLBACK_ARGS)) {
        if (n != 1 || !is_fixnum(obj(v)[1])) {
            return prim_type_error(th, v, MISER_CLASS_SIMPLE_VECTOR);
        }
        int64_t count = fixnum_value(obj(v)[1]);
        if (count < 0 || (uint64_t)count > UINT_MAX) goto exhausted;
        if (count == 0) {
            *result = vm.nil;
            return PRIM_OK;
        }
        struct slot local[8], *slots = (size_t)count <= 8 ? local : calloc((size_t)count, sizeof *slots);
        if (!slots) goto exhausted;
        exchange_callback_args(slots, (unsigned)count);
        handle_push(th, vm.nil);
        value list = vm.nil;
        size_t i = (size_t)count;
        while (i-- > 0) {
            value item = decode(th, &slots[i]);
            value next = decoded(&slots[i], item) ? make_cons(th, item, list) : 0;
            if (!next) {
                for (size_t j = 0; j < i; j++) {
                    if (slots[j].kind == STRING || slots[j].kind == EXCEPTION)
                        free((void *)slots[j].data.bytes);
                }
                if (slots != local) free(slots);
                handle_pop(th, 1);
                goto exhausted;
            }
            list = next;
            handle_pop(th, 1);
            handle_push(th, list);
        }
        handle_pop(th, 1);
        if (slots != local) free(slots);
        *result = list;
        return PRIM_OK;
    }
    struct slot local[8], *slots = n <= 8 ? local : calloc(n, sizeof *slots);
    if (!slots) goto exhausted;
    for (size_t i = 0; i < n; i++) {
        value x = obj(v)[1 + i];
        if (!encode(&slots[i], x)) {
            if (slots != local) free(slots);
            return prim_type_error(th, x, MISER_CLASS_NUMBER);
        }
    }
    exchange((int)fixnum_value(op), slots, n);
    *result = decode(th, slots);
    int ok = decoded(slots, *result);
    if (slots != local) free(slots);
    if (ok) return PRIM_OK;
exhausted:
    th->trap_args[0] = make_fixnum(sizeof(struct slot));
    return MISER_TRAP_HEAP_EXHAUSTED;
}
#endif
