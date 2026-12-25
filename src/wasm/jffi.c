/* jffi.c -- The single-threaded Wasm JavaScript bridge.
 * One JS transition per operation. Pass a stack-local array of unboxed
 * arguments; JS reads all borrowed UTF-8 slices before it can reenter Lisp.
 * References stay on the host. Only opaque, never reused ids enter the heap.
 */
#ifdef MISER_WASM_JFFI
#include <emscripten.h>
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
    JS_OP_INIT           = 0,
    JS_OP_EVAL           = 1,
    JS_OP_GLOBAL         = 2,
    JS_OP_OGET           = 3,
    JS_OP_SET            = 4,
    JS_OP_CALL           = 5,
    JS_OP_NEW            = 6,
    JS_OP_TYPEOF         = 7,
    JS_OP_INSTANCEOF     = 8,
    JS_OP_IN             = 9,
    JS_OP_RELEASE        = 10,
    JS_OP_CALLBACK       = 11,
    JS_OP_CALLBACK_ARG   = 12,
    JS_OP_CALLBACK_REPLY = 13,
    JS_OP_CALLBACK_ERROR = 14,
    JS_OP_EQ             = 15,
    JS_OP_METHOD_CALL    = 16,
    JS_OP_MAKE_OBJECT    = 17
};

/* Keep the bridge local to this Emscripten module. Slots 0 and 1 in the
 * reference table are permanent, distinct from Lisp NIL (JS false). */
EM_JS(void, reset_bridge, (void), {
    // Replacing the state invalidates callbacks from a previous RUN-WORLD.
    Module['miserJffi'] = {
        refs: new Map([[0, null], [1, undefined]]), next: 2,
        decoder: new TextDecoder('utf-8', {ignoreBOM: true}), encoder: new TextEncoder(), frame: null,
        read(p) {
            const n = HEAPF64[(p + 2) >>> 1];
            switch (HEAP32[p]) {
            case 0: return n;
            case 1: return !!n;
            case 2: {
                const start = HEAPU32[p + 2];
                return this.decoder.decode(HEAPU8.subarray(start, start + HEAPU32[p + 1]));
            }
            case 3: {
                const ref = this.refs.get(n);
                if (ref === undefined && !this.refs.has(n))
                    throw new Error('Released JS reference');
                return ref;
            }
            }
        },
        write(base, result, failed) {
            let kind;
            if (failed) kind = 4;
            else if (typeof result === 'number') kind = 0;
            else if (typeof result === 'boolean') kind = 1;
            else if (typeof result === 'string') kind = 2;
            else {
                kind = 3;
                if (result === null) result = 0;
                else if (result === undefined) result = 1;
                else {
                    const id = this.next++;
                    this.refs.set(id, result);
                    result = id;
                }
            }
            HEAP32[base] = kind;
            if (kind === 2 || kind === 4) {
                // TextEncoder replaces unpaired UTF-16 surrogates with U+FFFD.
                const bytes = this.encoder.encode(result);
                const ptr = _malloc(bytes.length || 1);
                if (ptr) HEAPU8.set(bytes, ptr);
                HEAPU32[base + 1] = bytes.length;
                HEAPU32[base + 2] = ptr;
            } else HEAPF64[(base + 2) >>> 1] = +result;
        },
        // Scope the frame to each Wasm entry, including Asyncify rewinds.
        // Another event can run before the dispatch promise settles.
        withFrame(frame, fn, ...args) {
            const previous = this.frame;
            this.frame = frame;
            try { return fn(...args); }
            finally { this.frame = previous; }
        }
    };
})

EM_JS(void, exchange, (int op, struct slot *slots, unsigned count), {
    const
      JS_OP_EVAL           = 1,
      JS_OP_GLOBAL         = 2,
      JS_OP_OGET           = 3,
      JS_OP_SET            = 4,
      JS_OP_CALL           = 5,
      JS_OP_NEW            = 6,
      JS_OP_TYPEOF         = 7,
      JS_OP_INSTANCEOF     = 8,
      JS_OP_IN             = 9,
      JS_OP_RELEASE        = 10,
      JS_OP_CALLBACK       = 11,
      JS_OP_CALLBACK_ARG   = 12,
      JS_OP_CALLBACK_REPLY = 13,
      JS_OP_CALLBACK_ERROR = 14,
      JS_OP_EQ             = 15,
      JS_OP_METHOD_CALL    = 16,
      JS_OP_MAKE_OBJECT    = 17;

    const state = Module['miserJffi'];
    const base = slots >>> 2;
    const args = [];
    let result;
    try {
        for (let i = 0; i < count; i++) args.push(state.read(base + i * 4));
        const a = args[0], b = args[1];
        switch (op) {
        case JS_OP_EVAL: result = (0, eval)(a); break;
        case JS_OP_GLOBAL: result = globalThis; break;
        case JS_OP_OGET:
            result = a;
            for (let k = 1; k < count; k++) result = result[args[k]];
            break;
        case JS_OP_SET: {
            // [base, ...keys, value]; keep intermediate receivers in JS.
            let receiver = a;
            for (let i = 1; i < count - 2; i++) receiver = receiver[args[i]];
            if (!Reflect.set(receiver, args[count - 2], args[count - 1]))
                throw new TypeError('Cannot assign JS property');
            break;
        }
        case JS_OP_METHOD_CALL: {
            // [base, path length, ...path including method, ...arguments]
            let receiver = a;
            for (let i = 2; i < b + 1; i++) receiver = receiver[args[i]];
            result = Reflect.apply(receiver[args[b + 1]], receiver, args.slice(b + 2));
            break;
        }
        case JS_OP_CALL: result = Reflect.apply(a, b, args.slice(2)); break;
        case JS_OP_NEW: result = Reflect.construct(a, args.slice(1)); break;
        case JS_OP_MAKE_OBJECT: {
            if (count % 2) throw new TypeError('Expected JavaScript key/value pairs');
            result = {};
            // Define own data properties, bypassing inherited setters such as __proto__.
            const desc = {__proto__: null, value: undefined, writable: true,
                          enumerable: true, configurable: true};
            for (let i = 0; i < count; i += 2) {
                desc.value = args[i + 1];
                Object.defineProperty(result, args[i], desc);
            }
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
        default: throw new Error('Unknown JFFI operation');
        }
        state.write(base, result, false);
    } catch (e) {
        try { result = String(e); } catch (_) { result = 'JavaScript exception'; }
        state.write(base, result, true);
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

/* One frame per invocation, including reentrant calls. Copy the result back
 * before leaving Wasm: strings borrow VM storage, even on an Asyncify rewind. */
EM_JS(void, callback_inputs, (struct slot *slots, unsigned count), {
    const state = Module['miserJffi'];
    for (let i = 0; i < count; i++)
        state.write((slots >>> 2) + 4 * i, state.frame.values[i], false);
})

EM_JS(void, callback_output, (struct slot *slot), {
    const state = Module['miserJffi'];
    state.frame.reply = state.read(slot >>> 2);
})

struct invocation {
    unsigned id, count;
    struct slot args[3];
};

/* vm_callback roots each argument before requesting the next one. */
static int callback_arg(struct thread *th, unsigned i, value *x, void *data)
{
    struct invocation *call = data;
    if (i < 2) {
        *x = make_fixnum(i ? call->count : call->id);
    } else {
        struct slot *s = &call->args[i - 2];
        *x = decode(th, s);
        if (s->kind == STRING) s->data.bytes = NULL; /* freed by decode */
        if (!decoded(s, *x)) {
            th->trap_args[0] = make_fixnum(sizeof *s);
            return MISER_TRAP_HEAP_EXHAUSTED;
        }
    }
    return PRIM_OK;
}

EMSCRIPTEN_KEEPALIVE int jffi_dispatch(unsigned id, unsigned count)
{
    struct thread *th = vm_current_thread();
    if (!th || !vm.callback_count) return 0;
    /* ID zero is a finalization notification. Larger arities use the
     * ordinary frame-based argument and reply operations. */
    int fast = id && count <= 3;
    struct invocation call = {.id = id, .count = count};
    if (fast && count) callback_inputs(call.args, count);
    value result;
    if (vm_callback(th, vm.callbacks[0], 2 + (fast ? count : 0), callback_arg,
                    &call, &result) != VM_RETURNED) {
        for (unsigned i = 0; fast && i < count; i++)
            if (call.args[i].kind == STRING) free((void *)call.args[i].data.bytes);
        return 0;
    }
    if (fast) {
        struct slot reply;
        if (!encode(&reply, result)) return 0;
        callback_output(&reply);
    }
    return 1;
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
