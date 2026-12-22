# The design of Miser

Miser is a self-hosting implementation of ANSI Common Lisp. Its compiler
has a single target: a register machine with a compact bytecode instruction
set. An executable consists of two parts:

- The **virtual machine** (VM) implements the instruction set, memory
  management, and operating system interface in ISO C11.
- The **world** is a saved heap with an entry point. The standard world
  contains the compiler, runtime library, and development environment,
  all written in Common Lisp.

The VM is native to each platform. A single release world runs on all
supported platforms, which share a 64-bit little-endian object
representation. Bytecode favors code density and portability over
execution speed. Compiling Lisp requires no executable memory.

[layout.lisp](../src/layout.lisp) defines the Lisp/C interface: object
layouts, opcodes, primitives, traps, and image roots. Both the compiler's
target tables and the VM's generated headers derive from these definitions.
Table positions determine the numeric encodings, so entries are append-only
within a release. Compiled files and worlds carry an ABI fingerprint
computed from the headers.

## Compiler

`compile`, `compile-file`, and `eval` share one [compiler](../src/compiler).
There is no separate interpreter for Lisp forms.

**Frame analysis.** Macro expansion and lexical analysis produce a tree
IR. [Contification](../src/compiler/contify.lisp) precedes closure
analysis. A group of mutually tail-recursive local functions with a
common continuation can compile to labels and jumps in the enclosing
frame. Normally only references across frames count as captures. A single-use
lexical binding of an integer, character or symbol literal can be replaced
by the literal if no assignment occurs, even in a nested function. Such a
binding takes no slot in a closure. A template alone therefore cannot
establish that a function was compiled in a null lexical environment;
`function-lambda-expression` conservatively returns `t` as its second
value. A `block` or `tagbody` needs a runtime exit point only if an exit
crosses a frame boundary.

**Mapping.** A call to `mapc` or `mapcar` on one list with a literal
one-parameter lambda can become a loop with an immediate lambda call.
Each iteration binds the parameter afresh. The loop introduces no block
that could intercept a `return` in the lambda.

**Code generation.** The compiler distinguishes four contexts: effect,
single value, multiple values, and tail position. It emits instructions
on virtual registers. Immutable lexical copies can share a location.
On a branch that tests the accumulator for `nil`, the compiler can use
the value already in the accumulator rather than load it again.
The tests in an `and` can branch directly to a common alternative.
An `eql` test against a known symbol, character, or fixnum needs only
an identity comparison.
When the result of `cons`, `list`, `list*`, or `multiple-value-list` is
discarded, the arguments still run in order but no list is built.
The compiler folds negations, binary sums and differences of known small
integers. Unary minus and subtraction from integer zero have distinct
one-byte instructions: only unary minus turns positive floating-point
zero into negative zero.
A failed comparison still checks the types of earlier operands, except
where a real literal makes the check unnecessary.

A single-variable `multiple-value-bind` needs only the primary value,
as in `let`. `multiple-value-setq` captures the requested values in
temporary bindings before assigning them. When `multiple-value-prog1`
is the protected form of `unwind-protect`, one save suffices across both
the trailing forms and the cleanup unless the debugger needs a separate
stop for the protected form.

**Assembly.** The assembler threads jumps as it follows transfers from
the entry point, including nonlocal exits and cleanup paths. Only reachable
code needs frame slots and constants. After linear-scan register allocation
the assembler drops branches to the next instruction and combines common
instruction pairs within a basic block. For registers
0 through 15, `STA` fits in the opcode byte and `MOVE` and `STLD` pack
both register numbers into one operand byte, first register low.

`JUMP`, conditional branches, and `STORE-JUMP` use a signed byte for
the displacement from the end of the instruction. After fusion the
assembler promotes out-of-range branches to their `-W` forms, which
widen only the displacement to 32 bits. It repeats layout until every
branch reaches, since widening one can move another's target out of
range. `CATCH`, `PROTECT`, and `EXIT-POINT` always use 32-bit landing
offsets. The disassembler shows explicit registers and absolute byte
offsets.

**Compiler data.** The [target tables](../src/compiler/target.lisp)
index the same opcode entries by name and number. Instructions with the
same operand kinds share a size and operand list; each kind has one set
of byte widths and bounds. The compiler's IR is made of structures.
After installing a structure with a layout, `defstruct` keeps only the
parent, slots and keyword constructor needed by `:include` and `#S`.

**Functions.** A code template contains bytecode, a constant pool, a
frame size, and optional debug information. A template with no free
variables is directly callable. A closure pairs a template with a flat
sequence of captured values. Captured variables subject to assignment
reside in shared cells.

**Debugger instrumentation.** At `debug` 2 and 3, `debug-entry` saves
the original arguments before ordinary parameter binding. A private catch
tag identifies the activation and keeps its frame on the stack. At `debug`
3 the compiler also marks expressions with the source positions recorded
by the reader. Each such expression runs under a tag holding its position,
operator and visible lexical bindings. The compiler treats these bindings
as captured and assignable, so the debugger and closures share cells.

The [frame interface](../src/conditions/frames.lisp) joins the register
stack's functions and return PCs to the control stack's tags by frame
number. It never exposes a pointer into either stack. Returning from or
restarting a frame throws a thunk to its activation; ordinary unwinding
runs the cleanups before the landing code tail-calls the thunk.
[Stepping](../src/kernel/stepping.lisp) uses the same tags to distinguish
recursive invocations and nested expressions.

## Execution model

Each native thread has a register stack, a dynamic binding stack, and a
control stack. The accumulator holds the primary value. Secondary values
occupy a per-thread buffer.

**Calling convention.** The allocator places arguments in consecutive
registers that are free while each argument is live. An ordinary call
needs three registers immediately below the arguments for the frame
header, above everything live across the call. The callee's frame starts
at the first argument, so ordinary calls require no argument copying.
Every word on the register stack is tagged, including the frame headers.
The collector needs no stack maps.

**Tail calls.** A tail call retains the current header. The allocator can
place arguments directly at the base of the frame; otherwise the VM
moves them there. This works independently of the callee's identity or
arity. A pending unbinding, `catch`, or
`unwind-protect` cleanup precludes frame reuse. Neither ordinary nor
tail calls recurse in C.

**Dispatch.** A generic function is a funcallable instance. Its
discriminating function selects and tail-calls an effective method.
On a cache hit it can pass one or two arguments directly to a standard
primary method without building an argument list.
Dispatch, method combination, and cache invalidation are entirely in Lisp.

**Traps.** The [interpreter](../src/vm/interp.c) uses ordinary Lisp calls
for arithmetic slow paths and for entry into the condition system. On
fixnum overflow, for instance, `ADD` traps to a Lisp function whose
bignum result becomes the value of the instruction.

## Storage management

A Lisp value is a tagged 64-bit word. Pointers are tagged machine
addresses, zero-extended on a 32-bit VM. All heap objects start on an
eight-byte boundary. Fixnums, characters, and single-floats are immediate. Most
double-floats of moderate magnitude also fit in one word by exploiting
redundant exponent bits. The remaining doubles are boxed. Strings use
UTF-8, with direct indexing for ASCII strings.

The [collector](../src/vm/gc.c) is precise, nonmoving, and
stop-the-world. Threads allocate from private regions of a shared heap.
Collection reclaims unmarked lines within blocks and releases empty
blocks without reserving space for a second copy of the live heap.

The [image loader](../src/vm/image.c) maps the saved heap copy-on-write.
At its preferred address the image needs no relocation. A 32-bit VM
cannot map the standard world at its saved address of 64 GiB. It checks
that the sections fit, maps the world elsewhere and relocates the tagged
pointers. Saving uses the original address, not the relocated one.
Docstrings and debug information occupy a separate, demand-paged section.

Ordinary collections treat image objects as live. A write barrier marks
the cards of the image modified since loading. Only these cards can hold
pointers into the new heap, so collection need not fault in untouched
image pages. A full collection traces the image as well.

## Compiled files and saved worlds

A compiled file, or *tape*, describes how to construct objects in an
existing Lisp. A world contains the objects themselves.

The [tape loader](../src/compiler/load.lisp) interleaves object
construction with execution of top-level forms. Symbol resolution thus
respects package definitions earlier in the file. An object table
preserves sharing, circularity, and the identity of uninterned symbols.
Loading a tape requires no compiler.

Saving a world traverses the objects reachable from its roots in
breadth-first order. The resulting image is independent of the objects'
original addresses. [Stripping](../src/ext/stripping.lisp) removes
subsystems or weakens references before tracing. Weak package tables
allow an otherwise unreachable function and its name to disappear together.

When saving, the [package system](../src/kernel/packages.lisp) packs the
internal and external symbol tables of each `MISER-INTERNAL/` package.
Each slot holds just a symbol or an empty marker; the symbol's header
already holds its name hash. Lookups use these tables directly in the
mapped image. Adding or removing a symbol expands only the affected table
into its mutable representation.

`save-executable` embeds the new world in a copy of the running VM.
The [executable writer](../src/ext/executables.lisp) replaces any
existing image rather than appending a second one. No linker is needed.

## Bootstrapping and self-hosting

The bootstrap runs Miser's compiler as a cross-compiler under SBCL or
Clozure CL. It requires no preexisting Miser binary.

```
Host Lisp:  sources  --compile-->  tapes  --genesis-->  cold.mir
Miser VM:   cold.mir  --initialize and save-->  miser.mir
```

**Build order.** [build-order.lisp](../src/build-order.lisp) groups
sources into stages. Each Lisp source file defines one package.
Dependencies declared by the initial `defpackage` form determine file
order within a stage. Package names follow file paths, with exceptions
for `COMMON-LISP`, `MISER-XC`, and the public extension packages.
Lisp sources follow the [Common Lisp and Coalton style guide](https://github.com/stylewarning/lisp-coalton-style).

**Host and target.** Stages marked `:host t` load into the host Lisp.
Stages marked `:target t` compile to tapes for the new world. The reader
and compiler belong to both sets.

**[Implementation subsets](manual.md#implementation-subsets).** Resolve the target's
omissions before loading the complete cross-compiler. The target reader
and the running Lisp get the same feature list. A stage's `:feature`
can exclude it from the target without removing it from the host. A
`:bootstrap` stage still runs for its compile-time effects: Miser can
use extended `loop` in its own implementation even when only simple
`loop` is installed in the new world.

All subsets share the VM's image ABI. The tape ABI additionally encodes
which optional features were omitted, since macro expansions can refer to
private runtime helpers. The bit positions in `*optional-features*` are
append-only. Subset names and save-time stripping do not affect them.

Shared source cannot refer directly to a target-only package. The early
definition macros check package locks through a hook, for instance.
The target's package system installs the hook during cold initialization.

**Cross-compilation.** The [host loader](../src/bootstrap/host.lisp)
substitutes `MISER-XC` for `COMMON-LISP` in package definitions.
`MISER-XC` shadows the host symbols whose definitions must differ,
including `read`, `compile-file`, and `most-positive-fixnum`. The host
reader reads the cross-compiler's source; Miser's reader reads target
source, including its own.

Macro expansion and compile-time evaluation run in the host. A separate
[compilation environment](../src/bootstrap/xc-environment.lisp) records
target macros, compiler macros, constants, and proclamations. In
particular, target `loop` forms expand with Miser's expander regardless
of the host.

**[Genesis](../src/bootstrap/genesis.lisp).** The bootstrap tape reader
constructs packages, interns symbols, and installs function definitions
in a simulated target heap without executing target bytecode. The cold
world's entry point calls thunks for the remaining load-time operations
in source order.

**Cold initialization.** The VM executes the thunks once during the
release build. The resulting world starts with the Lisp system already
initialized. Platform features, standard streams, and other process
state are established at startup rather than inherited from the build.

**Self-hosting.** [`make self-host`](../tools/self-host.lisp) compares
three worlds. SBCL builds stage 1, stage 1 builds stage 2, and stage 2
builds stage 3. All three must be byte-for-byte identical. Per-file
gensym numbering, relative source paths, and deterministic heap traversal
keep host state and build location out of the image.

This equality also constrains compile-time dependencies. A compiler
macro defined late in the build may be absent during cross-compilation
but already installed when Miser compiles itself. Both compilations
can succeed and still produce different bytecode.
