/* fiber.c -- Fibers: the stacks that a thread can exchange its own for,
 * and the two primitives that exchange and release them.
 *
 * A fiber holds a context, the three stacks and the registers into them,
 * while no thread runs it. A fiber that runs has lent its context to its
 * thread. MISER-FIBER, in Lisp, is made of EXCHANGE-STACK and
 * RELEASE-STACK and keeps everything else: which fiber a thread runs, the
 * fiber to return to, and the states that a program sees.
 */

#include <stdlib.h>
#include <string.h>

#include "miser.h"

/* Fibers. The size of a stack is address space that it reserves, of
 * which it commits what it uses, so the default register stack is far
 * larger than most fibers need. WebAssembly allocates the whole of a
 * reservation, and there it is small. */

#ifdef __EMSCRIPTEN__
#define FIBER_STACK ((size_t)256 * 1024)
#else
#define FIBER_STACK ((size_t)8 * 1024 * 1024)
#endif
#define FIBER_SMALL_STACK ((size_t)1024 * 1024)

struct fiber *fiber_at(size_t i)
{
    return i < vm.fiber_count ? &vm.fiber_chunks[i / FIBER_CHUNK][i % FIBER_CHUNK] : 0;
}

/* The fiber that the fixnum id names, if it is in use. A chunk, once
 * made, stays, and a thread that has an id was given it afterwards. */
static struct fiber *fiber_find(value id)
{
    struct fiber *f;

    if (!is_fixnum(id) || id >= make_fixnum(FIBER_CHUNK * FIBER_CHUNKS) ||
        !(f = vm.fiber_chunks[fixnum_value(id) / FIBER_CHUNK])) {
        return 0;
    }
    f += fixnum_value(id) % FIBER_CHUNK;
    return atomic_load(&f->state) == FIBER_FREE ? 0 : f;
}

/* Make f, in the given state, running, so that no other thread takes it
 * up or releases it; return 0 if it is in another state. */
static int fiber_claim(struct fiber *f, int state)
{
    return atomic_compare_exchange_strong(&f->state, &state, FIBER_RUNNING);
}

/* A fiber to fill in, still FIBER_FREE, or 0 if there is no more room. */
static struct fiber *fiber_take(void)
{
    struct fiber *f;

    world_lock();
    f = vm.free_fibers;
    if (f) {
        vm.free_fibers = f->next_free;
    } else if (vm.fiber_count < FIBER_CHUNK * (size_t)FIBER_CHUNKS) {
        size_t chunk = vm.fiber_count / FIBER_CHUNK;

        if (!vm.fiber_chunks[chunk]) {
            vm.fiber_chunks[chunk] = calloc(FIBER_CHUNK, sizeof *f);
        }
        if (vm.fiber_chunks[chunk]) {
            f = &vm.fiber_chunks[chunk][vm.fiber_count % FIBER_CHUNK];
            atomic_init(&f->state, FIBER_FREE);
            f->id = (int)vm.fiber_count++;
        }
    }
    world_unlock();
    return f;
}

/* Free the stacks of a context. */
static void context_free(struct context *c)
{
    stack_free(&c->regs);
    stack_free(&c->binds);
    stack_free(&c->ctl);
}

/* Free the stacks that f holds and make it free, for another fiber to
 * use. */
static void fiber_put(struct fiber *f)
{
    context_free(&f->context);
    world_lock();
    atomic_store(&f->state, FIBER_FREE);
    f->next_free = vm.free_fibers;
    vm.free_fibers = f;
    world_unlock();
}

void fiber_thread_exit(struct thread *th)
{
    struct fiber *f = th->fiber, *own = 0;
    size_t i;

    th->fiber = 0;
    if (!f) {
        return;
    }
    if (!f->main) {
        /* The thread ends on other stacks than its own, which are
         * suspended, and which nothing would continue or free. A
         * collection, which holds the world lock, marks them until they
         * are claimed. */
        world_lock();
        for (i = 0; (own = fiber_at(i)) != 0; i++) {
            if (own->main && own->owner == th && fiber_claim(own, FIBER_SUSPENDED)) {
                break;
            }
        }
        world_unlock();
        if (own) {
            fiber_put(own);
        }
    }
    /* It runs, so the thread holds its stacks, and frees them. */
    memset(&f->context, 0, sizeof f->context);
    fiber_put(f);
}

void fibers_free(void)
{
    struct fiber *f;
    size_t i;

    for (i = 0; (f = fiber_at(i)) != 0; i++) {
        if (fiber_parked(f)) {
            context_free(&f->context);
        }
    }
    for (i = 0; i < FIBER_CHUNKS; i++) {
        free(vm.fiber_chunks[i]);
    }
}

/* A fiber for the stacks that th started with, which it runs; 0 if there
 * is no more room. */
static struct fiber *fiber_own(struct thread *th)
{
    struct fiber *f = fiber_take();

    if (f) {
        f->main = 1;
        f->owner = th;
        atomic_store(&f->state, FIBER_RUNNING);
        th->fiber = f;
    }
    return f;
}

/* A fiber with stacks of its own, the register stack of the given bytes,
 * on which callee is about to be called with the one argument, and the
 * floating-point traps of th, which starts it. It is
 * running, so that no thread takes it up but the one that loads it. Return
 * 0 if there is no more room or no memory. */
static struct fiber *fiber_start(struct thread *th, value callee, size_t bytes, value argument)
{
    struct fiber *f = fiber_take();
    struct context *c;

    if (!f) {
        return 0;
    }
    f->main = 0;
    c = &f->context;
    if (stack_init(&c->regs, bytes, REGISTER_RESERVE) != 0 ||
        stack_init(&c->binds, FIBER_SMALL_STACK, SMALL_RESERVE) != 0 ||
        stack_init(&c->ctl, FIBER_SMALL_STACK, SMALL_RESERVE) != 0 ||
        stack_reach(&c->regs, c->regs.base, MISER_FRAME_HEADER_WORDS + 1) != STACK_OK) {
        fiber_put(f);
        return 0;
    }
    /* The VM's base frame, as vm_call makes it, to which the function
     * must not return. */
    c->regs.base[0] = vm.nil;
    c->regs.base[1] = make_fixnum(0);
    c->regs.base[2] = make_fixnum(0);
    c->fp = c->regs.base + MISER_FRAME_HEADER_WORDS;
    c->fp[0] = argument;
    c->sp = c->fp + 1;
    c->bsp = c->binds.base;
    c->csp = c->ctl.base;
    c->pc = template_code(template_of(callee));
    c->cleanup_depth = 0;
    c->float_traps = th->float_traps;
    f->fn = callee;
    atomic_store(&f->state, FIBER_RUNNING);
    return f;
}

/* Exchange the thread's value of the special variable that the binding
 * at p binds with the value it saved. Done to a binding stack from the
 * newest binding to the oldest, that takes the bindings out of the
 * thread, leaving their values in the stack, and from the oldest to the
 * newest, it puts them back. */
static void exchange_binding(struct thread *th, value *p)
{
    value *slot = &th->tls[tls_index(p[0])], old = *slot;

    *slot = p[1];
    p[1] = old;
}

/* EXCHANGE-STACK: (cell value). The interpreter has saved its registers
 * in th. A main fiber keeps its bindings in place, so that the fibers its
 * thread runs see them under their own. */
static int exchange_stack(struct thread *th, value cell, value v, value *result)
{
    struct fiber *from = th->fiber, *to;
    value callee = 0, contents, size;
    value *word, *p;
    int fresh;

    if (!is_cons(cell)) {
        return prim_type_error(th, cell, MISER_CLASS_CONS);
    }
    word = obj(cell);
    contents = word_load(&word[0]);
    size = word_load(&word[1]);
    fresh = is_function(contents);
    if (fresh) {
        callee = defined_callable(contents);
        if (!callee) {
            return prim_type_error(th, contents, MISER_CLASS_FUNCTION);
        }
        if (size != vm.nil && (!is_fixnum(size) || fixnum_value(size) <= 0)) {
            return prim_type_error(th, size, MISER_CLASS_FIXNUM);
        }
    }
    if (th->callbacks) {
        *result = make_fixnum(MISER_EXCHANGE_IN_CALLBACK);
        return PRIM_OK;
    }
    if (!from && !(from = fiber_own(th))) {
        *result = make_fixnum(MISER_EXCHANGE_NO_MEMORY);
        return PRIM_OK;
    }
    if (fresh) {
        to = fiber_start(th, callee, size == vm.nil ? FIBER_STACK : (size_t)fixnum_value(size), v);
        if (!to) {
            *result = make_fixnum(MISER_EXCHANGE_NO_MEMORY);
            return PRIM_OK;
        }
    } else if (!(to = fiber_find(contents))) {
        *result = make_fixnum(MISER_EXCHANGE_NO_STACKS);
        return PRIM_OK;
    } else if (to->main && to->owner != th) {
        *result = make_fixnum(MISER_EXCHANGE_OTHER_THREAD);
        return PRIM_OK;
    } else if (!fiber_claim(to, FIBER_SUSPENDED)) {
        *result = make_fixnum(MISER_EXCHANGE_BUSY);
        return PRIM_OK;
    }
    /* The cell names the stacks that the thread leaves before they are
     * suspended, which they are last, so that no thread takes them up or
     * releases them while this one still runs on them. */
    if (!word_cas(&word[0], &contents, make_fixnum(from->id))) {
        if (fresh) {
            fiber_put(to);
        } else {
            atomic_store(&to->state, FIBER_SUSPENDED);
        }
        *result = make_fixnum(MISER_EXCHANGE_BUSY);
        return PRIM_OK;
    }
    mark_card(&word[0]);
    if (!from->main) {
        for (p = th->bsp; p > th->binds.base;) {
            exchange_binding(th, p -= 2);
        }
    }
    from->context = th->context;
    from->fn = th->fn;
    th->context = to->context;
    th->fn = to->fn;
    /* New stacks have the value as their function's argument. Suspended
     * ones take it as the value of the EXCHANGE-STACK that suspended them. */
    th->acc = fresh ? vm.nil : v;
    th->nargs = fresh ? 1 : 0;
    if (!to->main) {
        for (p = th->binds.base; p < th->bsp; p += 2) {
            exchange_binding(th, p);
        }
    }
    to->owner = th;
    th->fiber = to;
    atomic_store(&from->state, FIBER_SUSPENDED);
    return PRIM_SWITCH;
}

/* RELEASE-STACK: (cell). */
static int release_stack(struct thread *th, value cell, value *result)
{
    struct fiber *f;
    value contents;
    value *word;

    if (!is_cons(cell)) {
        return prim_type_error(th, cell, MISER_CLASS_CONS);
    }
    word = obj(cell);
    contents = word_load(&word[0]);
    *result = vm.nil;
    if (is_function(contents)) {
        if (word_cas(&word[0], &contents, vm.nil)) {
            mark_card(&word[0]);
            *result = vm.t;
        }
    } else if ((f = fiber_find(contents)) != 0 && !f->main && fiber_claim(f, FIBER_SUSPENDED)) {
        if (word_cas(&word[0], &contents, vm.nil)) {
            mark_card(&word[0]);
            fiber_put(f);
            *result = vm.t;
        } else {
            atomic_store(&f->state, FIBER_SUSPENDED);
        }
    }
    return PRIM_OK;
}

int fiber_prim(struct thread *th, unsigned prim, value *args, value *result)
{
    return prim == MISER_PRIM_EXCHANGE_STACK ? exchange_stack(th, args[0], args[1], result)
                                             : release_stack(th, args[0], result);
}
