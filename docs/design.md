# Miser: design

Miser is a lean, self-hosting implementation of ANSI Common Lisp: a compiler
written in Lisp compiles code to bytecode for a virtual machine written in
strict ISO C11. This document describes the system as built, how its parts
fit together and why, and how it bootstraps. Section 13 gives the status and
the places where the implementation falls short. Other documents own their
topics, and where they disagree with this one, they are right:

| Document | Topic |
|---|---|
| [README.md](../README.md) | What Miser is, comparisons with other Lisps, usage, extensions, building |
| [vm.md](vm.md) | The VM: values, objects, instructions, traps, primitives, images, the system interface, threads, foreign functions |
| [`src/layout.lisp`](../src/layout.lisp) | The numbers: tags, widetags, layouts, opcodes, traps, primitives, roots, the image header |
| [ansi.md](ansi.md) | Conformance results, deliberate deviations, known issues |
| [testing.md](testing.md) | Test suites, the ANSI runner, benchmarks, how the README's comparisons are measured |

## 1. Goals

Requirements, which are not traded against anything:

- **ANSI Common Lisp**, measured by ansi-test, with deliberate deviations
  listed in ansi.md.
- **Proper tail calls** among all kinds of functions, at every optimization
  setting (section 5.3).
- **A self-hosting compiler in Lisp** that rebuilds Miser byte for byte
  (section 3).
- **A small, strict C kernel**: ISO C11 with every warning an error, needing
  only the C library, the operating system, and optionally libffi
  (section 12).
- **One world** for Linux and Windows on x86-64 and arm64 and macOS on arm64
  (section 12.1), **UTF-8 strings** (section 4.3), and **one package per
  file** (section 2.2).
- **Stripping** worlds and executables of what a program does not need, the
  compiler included (section 10).
- **Real programs**: the de facto standard libraries, Coalton and its test
  suite, and SBCL's build with Miser as its host (sections 9 and 13.2).

When choices conflict, the priorities are, in order:

1. **Resident memory**: an idle REPL of the full system under 5 MB
   (section 11), and a heap limited only by the machine.
2. **Speed that is good enough**: a real compiler to compact bytecode, no
   allocation for fixnum and most double-float arithmetic, and no speed-up that
   costs memory without a measured benefit.
3. **Compactness**: about 13,000 lines of C and 37,000 of Lisp; one mechanism
   for each job (one evaluator, the compiler; one string representation; one
   collector; one image format); C only where it must be; and simple
   algorithms until a measurement says otherwise.

Beyond the standard, Miser provides the extensions of section 9. Non-goals:
native code or a JIT; 32-bit or big-endian hosts; IEEE underflow and inexact
traps, and rounding other than to nearest (section 5.4).

## 2. Architecture

```mermaid
flowchart TB
    layout["src/layout.lisp<br/>tags, widetags, layouts,<br/>opcodes, traps, primitives"]
    subgraph vm["C virtual machine: src/vm/"]
        direction LR
        interp["interp.c<br/>interpreter, calls,<br/>traps, safepoints"]
        mem["alloc.c, gc.c<br/>mark-region heap,<br/>weak objects"]
        img["image.c<br/>map, relocate, save"]
        prims["array.c, prim.c,<br/>bignum.c, float.c<br/>primitives"]
        sys["sys.c, thread.c, ffi.c<br/>system, threads,<br/>foreign calls"]
        os["os.h: os_posix.c,<br/>os_win32.c"]
    end
    subgraph lisp["Lisp: src/, one package per file"]
        direction LR
        kernel["kernel/, conditions/<br/>symbols, packages,<br/>hash tables, printer,<br/>REPL, debugger"]
        lib["numbers/, arrays/,<br/>sequences/, streams/,<br/>pathnames/, reader/,<br/>format/, pprint/, loop/"]
        clos["types/, clos/, gray/"]
        comp["compiler/"]
        ext["threads/, ext/<br/>extensions, saving"]
    end
    layout -->|"tools/gen-headers.lisp:<br/>layout.h, opcodes.h"| vm
    layout -->|"tables copied when<br/>the compiler is read"| comp
    lisp -->|"compiled to bytecode"| world[("miser.mir")]
    world -->|"mapped copy-on-write"| img
```

The VM knows how objects are laid out and what each instruction and primitive
does, and nothing else: it has no reader, printer, evaluator, or compiler.
Everything else is Lisp, compiled by Miser, which the VM calls only through
traps (section 5.4). A Lisp call never recurses in C, and C primitives never
call Lisp except through a foreign callback, so anything that calls a Lisp
function, such as `sort` with a `:key`, is Lisp.

### 2.1 One source of truth for the C/Lisp boundary

`src/layout.lisp` defines what C and Lisp must agree on: tags, widetags,
object layouts, opcodes and operands, traps, primitives, image roots, and the
image header. `tools/gen-headers.lisp` generates the committed
`src/vm/layout.h` and `src/vm/opcodes.h` from it, and `make check-headers`
fails in CI if they are stale. `compiler/target.lisp` copies the tables that
the compiler, the assembler, and the disassembler need when it is read,
`kernel/widetags.lisp` makes constants of the widetags, and genesis reads
layout.lisp, which is not in the world. Its tables are append-only within a
release, since numbers are positions in them.

### 2.2 Source layout and packages

| Path | Contents |
|---|---|
| `src/vm/` | The C VM: the interpreter (`interp.c`), the heap and collector (`alloc.c`, `gc.c`), images (`image.c`), vectors, strings, and primitives (`array.c`, `prim.c`), bignum digit kernels and floats (`bignum.c`, `float.c`), threads (`thread.c`), the system and foreign calls (`sys.c`, `ffi.c`), and the OS layer (`os.h`, `os_posix.c`, `os_win32.c`) |
| `src/layout.lisp`, `src/build-order.lisp` | The C/Lisp boundary and the build stages (section 3.2) |
| `src/bootstrap/` | Host only: MISER-XC, the cross-compiler's environment, the host phase, genesis |
| `src/kernel/` | Primitives, the `defpackage` of COMMON-LISP, the first macros, `setf`, `defstruct`, lists, strings, characters, symbols, traps, hash tables, packages, the system, the printer, the REPL, tools |
| `src/conditions/` | Conditions, restarts, the debugger |
| `src/numbers/`, `arrays/`, `sequences/` | The numeric tower, arrays, sequences |
| `src/streams/`, `pathnames/` | Streams and external formats, pathnames and files |
| `src/reader/`, `format/`, `pprint/`, `loop/` | The reader, FORMAT and exact float printing, the pretty printer, LOOP |
| `src/types/`, `clos/`, `gray/` | The type system, CLOS and the MOP, Gray streams |
| `src/compiler/` | The compiler, tapes, EVAL, the disassembler |
| `src/threads/`, `ext/` | Threads; the public extension packages, stripping, executables, and running programs |
| `tools/` | Building worlds and headers, self-hosting, the ANSI runner, libraries, benchmarks, memory measurement |
| `tests/` | The VM's C tests (`vm/`), tests in SBCL (`xc/`, `host/`), and Lisp tests on the VM (`lisp/`) |

Each of the 104 Lisp files defines one package, with a `defpackage` as its
first form, which declares the file's dependencies with `:use`,
`:import-from`, and `:local-nicknames` and exports what other files may use.
The package is named after the file's path (`src/compiler/regalloc.lisp`
defines `miser-internal/compiler/regalloc`), except for COMMON-LISP, MISER-XC, and the
public extension packages (section 9). `kernel/common-lisp.lisp` defines
COMMON-LISP, with its 978 external symbols and nothing else, and
implementation files use it and define its functions: `sequences/sort.lisp`
defines `cl:sort`. The public packages, in `ext/`, work the same way: each
holds its external symbols and nothing else, and the files that define them
import them, so that they print as `MISER-EXT:GC`. All Lisp code follows the
[Common Lisp and Coalton style guide](https://github.com/stylewarning/lisp-coalton-style).

## 3. Bootstrapping

Miser is built by a host Lisp, which loads Miser's compiler as a
cross-compiler and compiles Miser's sources with it, and genesis, a host
program, turns the tapes into a *cold world* that the VM starts. There is no
binary seed, and target code is always read, expanded, and compiled with
Miser's definitions, never the host's. CI builds with both supported hosts,
SBCL and Clozure CL, and compares every tape and the cold world byte for byte.

```mermaid
flowchart TD
    subgraph host["1. The host Lisp, SBCL or Clozure CL, loads the cross-compiler"]
        direction LR
        h1["layout.lisp,<br/>kernel/primitives.lisp<br/>as plain host code"] --> h2["MISER-XC for<br/>COMMON-LISP, and the<br/>cross-compiler's<br/>environment"] --> h3[":host stages: macros,<br/>setf, defstruct, LOOP,<br/>DEFTYPE, FORMAT, CLOS<br/>syntax, reader, compiler"] --> h4["genesis.lisp,<br/>build.lisp"]
    end
    subgraph xcomp["2. The host cross-compiles and runs genesis"]
        direction LR
        xc["MISER-XC:COMPILE-FILE<br/>of the :target stages,<br/>in build order"] --> tape[("build/xc/*.tape")] --> gen["genesis: packages,<br/>symbols, functions;<br/>other top-level forms<br/>become thunks"] --> cold[("build/cold.mir")]
    end
    subgraph run["3. The VM runs cold init: the thunks in build order"]
        direction LR
        init["cold init"] -->|"plain cold world:<br/>exit status 0"| boot["CI's boot check"]
        init -->|"--release: REINITIALIZE,<br/>SAVE-THE-WORLD"| release[("build/miser.mir")]
    end
    host --> xcomp --> run
```

| Command | Product |
|---|---|
| `make` | The bare VM, `build/miser-vm`, which runs the world that its command line names |
| `make world`, or `sbcl --script tools/build-world.lisp` | The tapes in `build/xc/` and `build/cold.mir` |
| `make release-world`, or `build.bat msvc release-world` | Also runs the cold world, which saves `build/miser.mir` |
| `make release`, or `build.bat msvc release` | Also `build/miser`, the `miser` executable: the bare VM with `build/miser.mir` in it (section 10) |
| `make self-host` | `build/stage1.mir`, `stage2.mir`, and `stage3.mir`, which must be identical |
| `make test-lisp` | `build/test.mir`, the cold world with the tests of `tests/lisp/` |

The version of Miser is an input to the build, not part of the source: the
environment variable `MISER_VERSION`, such as `0.1.0`, which `make` also takes
on its command line, or else `dev`, a development build. `make` and
`build.bat` compile the VM with it as the C macro `MISER_VERSION`, which
`miser-vm --version` prints, and `src/build-order.lisp` reads it as
`*version*`, which the target files read, so that the world's
`lisp-implementation-version` and every tape's header carry it. The VM and the
world must be built with the same version; the build never consults git.

### 3.1 The cross-compiler

`load-cross-compiler` (`bootstrap/host.lisp`) loads into the host, in order,
`layout.lisp` and `kernel/primitives.lisp` as ordinary host code, MISER-XC,
the cross-compiler's environment, the stages that `build-order.lisp` marks
`:host`, and genesis. It reads the stages with the host's reader, with
`:miser-xc-host` in `*features*`, and evaluates them form by form. Both
build scripts establish standard reader and printer settings before loading
the bootstrap sources, so even these first reads are independent of the
invoking Lisp's settings.

- **MISER-XC** (`bootstrap/miser-xc.lisp`) stands for COMMON-LISP: it exports
  the host's COMMON-LISP but shadows symbols whose meaning must be Miser's,
  such as the definers, the reader's and compiler's entry points,
  `*features*`, `fixnum`, and the implementation limits. Miser's packages use
  it in the host, through rewritten `defpackage` forms, and genesis writes
  its symbols as Miser's COMMON-LISP. The target's `gensym` uses its own
  counter: compiling a `#.` form in the host cannot renumber macro parameters
  in target debug info. Once the tape bit readers are loaded, the host reads
  the same IEEE float constant definitions as the target.
- **The environment** (`bootstrap/xc-environment.lisp`) keeps macros, compiler
  macros, symbol macros, specials, constants, inline expansions, and policy in
  tables of its own, behind the definition and query functions (`%defmacro`,
  `%global-macro`, ...) that `kernel/environment.lisp` implements in Miser, so
  `loop` in target code expands with Miser's LOOP, not the host's.
- **Symbols are shared**: Miser's packages exist in the host under their own
  names, so the compiler compares the symbols it compiles with `eq`, and
  compile-time evaluation (`eval-when`, `#.`, macro expanders) runs in the
  host, which has loaded the same definitions. Miser's reader reads target
  code with the standard readtable and the target's features: `:miser`,
  `:ansi-cl`, `:common-lisp`, `:64-bit`, `:little-endian`,
  `:ieee-floating-point`, `:package-local-nicknames`, and `:unicode`.

`bootstrap/build.lisp` then compiles the `:target` stages, in order, with
`MISER-XC:COMPILE-FILE` into `build/xc/`.

### 3.2 Build stages

```mermaid
flowchart TD
    subgraph s1["kernel bootstrap"]
        direction LR
        a1["layout.lisp"]:::host --> a2["kernel/primitives"]:::both --> a3["kernel/common-lisp"]:::target --> a3b["ext/miser-ext, sys,<br/>thread, gray, mop, exe"]:::both --> a4["kernel/early-macros,<br/>kernel/widetags"]:::both --> a5["kernel/environment"]:::target --> a6["kernel/macros, setf,<br/>defstruct, loop/"]:::both
    end
    subgraph s2["kernel runtime"]
        direction LR
        b0["kernel/character-names"]:::both --> b1["kernel/lists, strings,<br/>characters, symbols"]:::target --> b2["conditions/"]:::target --> b3["kernel/objects, traps,<br/>hash-tables, packages"]:::target --> b4["streams/, pathnames/,<br/>kernel/system"]:::target --> b5["format/digits"]:::both --> b6["kernel/printer"]:::target
    end
    subgraph s3["library"]
        direction LR
        c1["numbers/, arrays/,<br/>sequences/"]:::target --> c2["types/deftype"]:::host --> c3["types/"]:::target --> c4["kernel/repl,<br/>threads/"]:::target --> c5["pprint/pprint,<br/>format/format"]:::both --> c6["pprint/integration"]:::target
    end
    subgraph s4["CLOS, the compiler, extensions"]
        direction LR
        d1["clos/syntax"]:::host --> d2["clos/, gray/"]:::target --> d3["reader/, compiler/"]:::both --> d4["kernel/tools, ext/float,<br/>executables, stripping,<br/>worlds, processes"]:::target
    end
    s1 --> s2 --> s3 --> s4
    classDef host fill:#f9e0c7,stroke:#b5651d,color:#000
    classDef both fill:#d7ecd0,stroke:#3c7a2e,color:#000
    classDef target fill:#d6e4f5,stroke:#2f5f9e,color:#000
```

`src/build-order.lisp` lists 52 stages, each a file or a directory under
`src/`, whose files are ordered by the packages their `defpackage` forms
depend on, with ties broken by path. Package dependencies alone cannot order
the build: nothing in a `defpackage` says that `loop/` precedes the files that
use LOOP. Green stages are loaded into the host and cross-compiled, and blue
ones only cross-compiled. Orange ones are loaded into the host but not
compiled at that point: `layout.lisp`, whose tables the compiler copies, and
`types/deftype.lisp` and `clos/syntax.lisp`, which the cross-compiler needs
early for DEFTYPE, the TYPEP compiler macro, and the CLOS defining macros,
and which are compiled later with their directories. The public packages of
section 9 come right after COMMON-LISP, so that they own the symbols they
export. Miser's own build uses the same order.

### 3.3 Genesis, cold init, and the release world

Genesis (`bootstrap/genesis.lisp`) loads the tapes into a simulated heap laid
out as layout.lisp says. It interns symbols, makes packages from
`%defpackage` operations, stores the functions of `%defun` operations in
function slots or in the function cells of `(setf f)` names, and moves debug
info into the cold section. Every other top-level operation, macro
definitions included, becomes a *thunk* for the initial function to call, and
the image (section 6.2) is written based at `#x1000000000`. Since functions
are installed now and macros only at cold init, a function cannot follow a
macro of the same name, and the cold world cannot hold objects that
MAKE-LOAD-FORM describes.

*Cold init* runs the thunks in build order. Until `kernel/traps.lisp`
installs the trap handlers, a trap prints its name and exits with status 70
(vm.md section 6). CLOS bootstraps late: `clos/bootstrap.lisp` makes the
class shells of the kernel metaobjects, whose first slots are fixed
(`clos/metaobjects.lisp`), installs the protocol's generic functions with
their kernel methods, and seeds their dispatch caches. A plain cold world then
returns, and the VM exits with status 0, which is how CI checks that it boots.
With `--release`, `tools/build-world.lisp` adds two last operations,
REINITIALIZE and SAVE-THE-WORLD to `build/miser.mir`: the release world is
warm, and starting it never replays cold init. Each start calls REINITIALIZE,
which sets the operating system's features, `*command-line*`, the program's
arguments, `*default-pathname-defaults*`, and the standard streams, sets up
Miser's own state (its threads and the `modules/` directory next to the
executable), and then calls the program's `miser-sys:*init-hooks*`, which
Miser itself never needs. A saved world omits the saving process's arguments, working
directory, and platform features. An unused default random state has no clock
seed in the world; its first draw or copy seeds it. A state already used
retains its sequence across a save.

### 3.4 Self-hosting

```mermaid
flowchart LR
    sbcl["SBCL with the<br/>cross-compiler"] -->|"cross-compile,<br/>genesis"| s1[("stage1.mir")]
    s1 -->|"Miser's COMPILE-FILE,<br/>genesis"| s2[("stage2.mir")]
    s2 -->|"Miser's COMPILE-FILE,<br/>genesis"| s3[("stage3.mir")]
    s1 -.-|"identical"| s2
    s2 -.-|"identical"| s3
```

`tools/self-host.lisp` builds a world with whichever Lisp runs it. SBCL
cross-compiles; Miser loads layout.lisp, the build order, and genesis,
unlocks its packages, and compiles the same files with its own COMPILE-FILE,
binding what the cross-compiler binds (the standard readtable, `single-float`
as the default float format, and `*features*` without the platform's). Each
stage's world ends with a call of TOPLEVEL, so it can run self-host.lisp in
turn. `make self-host` requires the three stages to be identical: both
compilers produce the same tapes, and Miser rebuilds itself exactly. That
takes determinism: COMPILE-FILE binds `*gensym-counter*` to 0 for each file
and keeps compile-time evaluation from advancing it, debug info names files
relative to the repository, genesis allocates in tape order, and nothing
depends on hash table order, timestamps, or absolute paths.

### 3.5 Writing code that bootstraps

- A file may depend at compile time only on the files before it. The
  cross-compiler knows only their definitions, but in stage 2 Miser compiles
  each file with the whole system loaded, so using a macro, compiler macro,
  inline function, constant, or type from a later file makes stages 1 and 2
  differ. The usual case is TYPEP, whose compiler macro open-codes the
  constant types it knows: `(typep x 'foo)`, for a type `foo` that a later
  file defines, is a call in stage 1 and open code in stage 2.
- Code before `clos/` uses `defstruct` and functions, not CLOS, and code
  before `kernel/traps.lisp` must not trap.
- Files loaded into the host cannot name target-only packages, so they offer
  hook variables that later files set, as `kernel/packages.lisp` sets
  `*package-lock-hook*` of `kernel/early-macros.lisp`, and CLOS sets the class
  hooks of `types/classes.lisp`.
- In those files, `#+miser-xc-host` and `#-miser-xc-host` select the host's or
  Miser's version of a definition. A `defpackage` option under
  `#-miser-xc-host` never reaches the host, which keeps a package's first
  definition, so such files name target symbols with package prefixes.
- The build never uses a host's definition of a standard macro for target
  code, and `defconstant` values are numbers, characters, or symbols.

## 4. Objects

vm.md sections 1 and 2 specify values and objects; this section gives the
reasons.

### 4.1 Values

A value is a 64-bit word, and a pointer is a machine address with a tag in
its low bits, so following one needs no decoding and the heap has no limit
but the machine's; 32-bit references would halve pointer-heavy data, but
would cap the heap and leave no room for immediate doubles.

- **Fixnums** are 62 bits with tag 0, so addition and subtraction work on
  tagged words, computed on `uint64_t` with overflow detected from the sign
  bits. `sxhash` values are `(unsigned-byte 61)`.
- **Single-floats** are immediate, and so are double-floats in the middle
  quarter of the exponent range (about 1.7e-77 to 2.3e77) and both zeros, as
  Ruby's *flonums*: rotating the bits left by 3 brings two redundant exponent
  bits to the bottom, where the tag goes. Other doubles are boxed. The
  encoding is canonical, so `eql` on flonums is word equality, and double
  arithmetic in the common range allocates nothing.
- **Bignums** are 64-bit two's complement digits, so an `(unsigned-byte 64)`
  takes at most two. C does the digit work, but instructions have fast paths
  only for fixnums and flonums, so arithmetic on bignums, ratios, and
  single-floats traps to Lisp (section 5.4).
- **NIL and T** are symbols whose addresses come from the image's roots, so
  relocating an image needs no special case.

### 4.2 Objects with headers

A header holds an 8-bit widetag, 8 flags (large, pinned, ASCII, indirect, and
a weak vector's kind), and a 48-bit info field: a vector's length, so
vectors need no length word, a symbol's name hash and thread-local index, or
an array's rank. A **template** is compiled code: its name, frame size,
bytecode length, debug info, and flags, then its constants and bytecode,
inline, so a function without free variables is one object. A **closure** is
a template and the values it closed over, and a **value cell** holds a
variable that is captured and assigned. Structures have no raw slots, since
a `double-float` slot usually holds a flonum, and hash tables, packages,
streams, pathnames, and readtables are structures and instances defined in
Lisp. layout.lisp marks each word of each layout as tagged, raw, untraced, or
weak, which drives the collector, card scanning, relocation, and saving.

### 4.3 Strings

Strings are UTF-8, extended to surrogates (WTF-8), which are characters.
There is one representation: `base-char` is `character`, and every
string is a `(vector character)`. An **ASCII** string, flagged in its header,
is its bytes and a zero byte, so `(char s i)` reads byte `i`; nearly all
strings are ASCII. A **non-ASCII** string adds its byte length and an index
word, and the VM finds a character by walking from the start or from one of
two positions that each thread remembers, so reading in order decodes each
character once. The index of every 32nd character that vm.md specifies is
never built (section 13.2). A store that changes the byte layout makes the
string **indirect**, pointing to a separate buffer with room to spare, so the
object never moves. `string=` compares bytes, `equal` tables hash them, and
system calls get a zero-terminated copy, converted to UTF-16 on Windows.
Strings take a quarter of the space of 32-bit characters, at the cost of
slower random access into long non-ASCII strings.

## 5. The virtual machine

### 5.1 The machine

The VM is a register machine with an accumulator, as V8's Ignition is: a
frame has a fixed number of registers, and most instructions name one
register and use the accumulator (`ADD r` is acc := r + acc), which executes
fewer instructions than a stack machine and is denser than three-address
code. Opcodes and register and constant operands are one byte; wide forms
such as `LDA-W` take 16-bit operands, and `JUMP-W` a 32-bit offset. There are
125 opcodes, and `CALL-PRIM` calls 144 C primitives.
`(defun fact (n) (if (<= n 1) 1 (* n (fact (- n 1)))))` disassembles as

```
; FACT: a frame of 5, 25 bytes of bytecode, 1 constants
     0  entry-exact 1
     2  lda-fixnum 1
     4  less-eq 0
     6  jump-if-nil 12
     9  lda-fixnum 1
    11  return
    12  lda 0
    14  add-fixnum -1
    16  sta 4
    18  call-global 0 FACT 4 1
    22  mul 0
    24  return
```

The argument of the recursive call goes in register 4, three registers above
the live ones, which leaves room for the callee's frame header (section 5.2).
Every register holds a tagged value, so the collector scans frames without
stack maps. Dispatch is a `switch` in a `for` loop, keeping the accumulator,
`pc`, and `fp` in locals; computed `goto` would need a GCC extension and
gains little. Instructions handle fixnums, flonums, and simple vectors
inline. The interpreter does not recurse: a Lisp call pushes a frame on the
VM's stack and continues in the same loop, so non-local exits need no
`longjmp`, the debugger can walk every frame, and the C stack stays shallow.
The only reentry is a foreign callback, which runs Lisp above a new base
frame. Per-thread state is a `struct thread`, and process state a
`struct vm` (`src/vm/miser.h`).

### 5.2 Calls and closures

A frame's three-word header, below its registers, holds the caller's
function, return address, and frame pointer. A caller computes arguments into
an *outgoing area* three registers above every register live across the call,
and the call stores the header in those three and makes the first argument
the callee's register 0, so arguments are never copied. `ENTRY` parses a
general lambda list from a descriptor, in C, and a bytecode prologue
evaluates defaults that are not constant and binds special parameters, so C
never calls Lisp. Global calls go through the symbol's function slot, which
for an undefined function holds the root `UNDEFINED-FUNCTION`, whose call
traps, and a `(setf f)` function lives in a *function cell*, the
`setf-function-cell` property of `f`.

Closures are flat, and a variable that is captured and assigned lives in a
value cell. A local function is its template when it has no free variables
and a closure otherwise, unless `compiler/contify.lisp` compiles it into its
parent, entered by jumps. That happens to a group of local functions from one
`flet` or `labels`, with only required, non-special parameters and used only
in calls, when every call within the group is a tail call and every call from
outside returns to the same place: all are tail calls from the parent's body,
or there is only one. Loops and state machines then need no frames. Likewise,
a `block` or `tagbody` that no closure can leave is just labels.

### 5.3 Proper tail calls

A call in tail position reuses its caller's frame at every `optimize`
setting, whatever the callee: a global function, even redefined while it
runs; a closure called by `funcall`, `apply`, or `multiple-value-call`; a
local function; or a generic function, whose discriminator tail-calls its
effective method. Tail position is lexical. It flows from a function's body
into the last form of `progn`, `let`, `let*`, `flet`, `labels`, `macrolet`,
`symbol-macrolet`, `locally`, and `block`, both branches of `if`, the last
form of `and` and `or`, and `return-from` a block in tail position. It stops
inside a binding of a special variable (by `let`, `let*`, `progv`, or a
lambda list), `catch`, `unwind-protect`, `handler-bind`, `restart-bind`, and
what is built on them; inside a `block` or `tagbody` that a closure can
leave; in a `tagbody`, which returns NIL; and in the first form of
`multiple-value-prog1`, `(values form)`, a `setq`, or an argument.
`dynamic-extent` is ignored.

`TAIL-CALL`, `TAIL-CALL-GLOBAL`, `TAIL-APPLY`, and `TAIL-MV-CALL` compute
the arguments as ordinary calls do, move them down with an overlap-safe copy,
keep the frame header, and jump to the callee. One that traps does so before
it moves anything, and a handler's value falls through, so the compiler
follows each tail call with `RETURN-MV`. `the` in tail position is not
checked, as the standard permits, which is safe because the compiler relies
only on types it has checked (section 7.2). `tests/vm/test_vm.c` runs
tail-call loops ten million times on a 64 KB stack.

### 5.4 Dynamic state, threads, and traps

**Special variables** are bound shallowly, per thread: a symbol's first
`BIND` gives it one of 65,535 thread-local indexes, kept in its header, while
its value slot holds the global value, the only one an image keeps.
**Handlers and restarts** are lists in the special variables
`*handler-clusters*` and `*restart-clusters*`, so a thread pool
can capture the handlers of the thread that submits a task. Interrupts wait
while a thread runs an `unwind-protect` cleanup (vm.md section 5).

**Threads** are native, each with its own stacks and allocation regions.
The world's control stack size, which `save-the-world` records and the bare
VM's `--control-stack-size` overrides, is the main thread's register stack
reservation (default 224 MB), and a new thread takes its creator's; the
binding and control stacks reserve 16 MB each. All
three grow in 64 KB steps. A collection, an image save, and handing out
a thread-local index *stop the world* at each
running thread's next safepoint: a backward jump, a function entry, or the
allocation of a new region. A thread blocked in the system or in foreign code
is *safe*, and nothing waits for it. Mutexes, condition variables, and
semaphores are Lisp over the futex-like `PARK` and `UNPARK` and
compare-and-swap (vm.md section 10).

A **trap** calls a Lisp handler from the trap vector as an ordinary call, and
its value becomes the accumulator. Slow paths are traps (`ADD` on bignums
traps `GENERIC-ADD`, whose handler calls `+`), and so are errors:
`kernel/traps.lisp` turns them into the conditions of the standard.
**Interrupts** (Ctrl-C, `interrupt-thread`, stopping the world, finalizers)
set bits that safepoints test. **Float exceptions** cost nothing on the fast
path, since an infinity or a NaN is never a flonum; the slow path signals
overflow, invalid operation, or division by zero unless the thread's mask
disables it. Underflow and inexact are always masked and rounding is always
to nearest, since controlling them portably needs `#pragma STDC FENV_ACCESS`,
which GCC does not implement.

## 6. Memory

### 6.1 The heap and the collector

A copying collector needs a reserve as large as the live data, and a single
heap reservation imposes a limit, so Miser's collector is precise,
non-moving, and stop-the-world, and marks regions as Immix does. The heap is
made of 32 KB blocks of 128-byte lines, aligned so that masking an address
finds the block's header, which holds a mark bit for each word and a mark
byte for each line. Blocks come in chunks of 256 KB to 2 MB, reserved whole
and committed a block at a time. Linux marks reservations `MADV_NOHUGEPAGE`,
since a huge page would make 2 MB resident for one touched page. Each thread
bump-allocates without locking through regions of its own for small objects,
medium objects, and conses, which have blocks of their own; only a new region
takes the world lock. Objects of 8 KB and more get their own allocation.

A collection marks from the roots and sweeps: unmarked lines become holes.
It releases empty chunks and keeps at most four empty blocks committed in
the remaining chunks, unless a system page spans multiple blocks. A partly
used block keeps its free pages for reuse unless live data shrinks or a
collection is explicitly requested, as at the idle REPL. An automatic
collection starts when the
allocation since the last one exceeds a share of the live data, or 1 MB,
whichever is more. The share is half the live data, and rises to all of
it while collections take more than about 8% of run time.
It falls back when they take under 4%, and returns to half after an explicit
or idle collection, so large compiles collect less often without letting a
small heap grow. The REPL collects before it waits for input if more than 32 KB
was allocated, so the last form's garbage is not resident while it waits.
Without generations, stores into the heap need no barrier. Since objects
never move, `eq` hash tables do not rehash after a collection, foreign code
can use a vector's data, and a string whose bytes outgrow it gets a new
buffer instead of a new address.

### 6.2 Images

```mermaid
flowchart TB
    subgraph file["world file"]
        direction LR
        hdr["header<br/>and roots"] --- objs["object<br/>segment"] --- conses["cons<br/>segment"] --- starts["object-start<br/>table"] --- cold["cold<br/>section"]
    end
    subgraph mem["process memory"]
        direction LR
        stacks["thread stacks:<br/>register, binding,<br/>control"]
        heap["heap: 32 KB blocks<br/>of 128-byte lines,<br/>collected"]
        image["image: copy-on-write<br/>at the preferred base,<br/>never collected"]
    end
    file -->|"segments mapped,<br/>cold section on demand"| mem
    stacks -->|"roots"| heap
    image -->|"dirty cards<br/>are roots"| heap
```

A *world* is a file, `.mir` by convention, that holds an image: a 64-word
header holding the roots, an object segment aligned to 64 KB, a cons segment
starting on the next free 512-byte card, an *object-start table*, and the
*cold section* (vm.md section 8). The VM maps the segments copy-on-write at
the preferred base, `#x1000000000`, so processes share the pages until they
write them, and untouched pages are never read. If that address is taken,
the VM maps them elsewhere and relocates every pointer, and a relocation
counter makes address-based hash tables rehash on their next use.

Image objects are immortal: an ordinary collection never traces them. A store
into one marks its 512-byte card, and a collection scans the dirty cards,
finding their objects through the object-start table and tracing their tagged
words, so clean image pages are never touched. `(gc :full t)` traces the
image too, so that saving and stripping leave out what is unreachable.
SAVE-THE-WORLD checks that only one thread runs, calls `*save-hooks*` and then
Miser's own save functions,
collects fully, drops hash tables' address-derived indexes, and writes what
the roots reach, breadth-first, so the same heap always gives the same bytes.
On Linux, the release build (`make release-world`) then lays its world out
again, without running it, with the objects that the REPL session that
measures its memory used first (section 11).
Since writing changes nothing in the heap, the program can go on: unless
asked to exit, SAVE-THE-WORLD then sets Miser up again and calls
`*init-hooks*` to redo what the save
hooks undid, and returns. It signals WORLD-SAVE-ERROR, with the program as it
was, if other threads run or the file cannot be written.

The **cold section** holds byte records that objects refer to by offset: each
function's debug info (its name, the source file and position of its
definition, its lambda list, a macro's own for its expander, and its
docstring) and, in worlds from genesis, other docstrings, those of packages
among them. `documentation`, `function-debug-info`, and MISER-EXT's
`function-lambda-list` and `definition-source` read the records, nothing else
touches the section, and a world stripped of both debug info and docstrings
leaves it out (section 10).

An **executable** is the VM with an image in it, in a container of the
executable's format that signing and `strip` keep (section 10), at a
multiple of 64 KB, so that it is mapped from the executable as from a world
file. The VM finds it from its own file's headers when it starts, and
leaves every command-line argument to the program; only the bare VM,
`miser-vm`, takes options and the name of a world file. The `miser`
executable holds the release world, whose toplevel runs another world named
on its command line through `run-world`. That replaces the world in the same
process: the VM frees the heap and the image and loads the new world as at
startup. Since the VM and its world come in one file, nothing has to find a
separate world, and an ABI fingerprint in the image header, a hash of the
generated headers, keeps a VM from running a world of another build (vm.md
section 8).

### 6.3 Weak objects and finalization

A weak hash table's entries are *ephemerons*, so an entry whose value refers to
its own key can still die. A collection marks from the roots and dirty cards,
deferring weak slots; processes the weak tables as ephemerons, marking the
value of each entry whose key is marked, as the key is marked, so that a
chain of entries takes time in proportion to its length; and then clears dead weak pointers, turns dead entries
into tombstones that Lisp removes on the table's next access, and, if a weak
pointer died, marks finalizers pending on the collecting thread. Finalizers
run in Lisp, never in the collector: from the `FINALIZERS-PENDING` trap at
that thread's next safepoint outside cleanups, after `gc`, and before each
REPL prompt. Hash tables keep their entries in insertion order, with an index
of 8-, 16-, or 32-bit entries, so a saved table does not depend on addresses.

## 7. The compiler

The same compiler runs in Miser, for `compile`, `compile-file`, and `eval`,
and in a host as the cross-compiler (section 3.1); `#+miser-xc-host` selects
the few differences, and each side implements the `%global-` functions
through which it reaches the global environment.

```mermaid
flowchart TD
    subgraph front["front end"]
        direction LR
        read["reader/"] --> convert["convert.lisp, env.lisp:<br/>macros, inlining,<br/>the IR of ir.lisp"] --> analyze["contify.lisp,<br/>analyze.lisp: local<br/>functions, closures"]
    end
    subgraph back["back end"]
        direction LR
        gen["codegen.lisp:<br/>instructions on<br/>virtual registers"] --> ra["regalloc.lisp:<br/>linear scan"] --> asm["assemble.lisp:<br/>peephole, wide forms"]
    end
    front --> back
    back --> tmpl["template"]
    tmpl -->|"compile, eval"| fn["function"]
    tmpl -->|"compile-file:<br/>tape.lisp"| tape[("tape")]
    tape -->|"load.lisp"| loaded["loaded code"]
    tape -->|"genesis"| coldworld[("cold world")]
```

### 7.1 Pipeline

1. **Read** with Miser's reader.
2. **Convert** (`convert.lisp`, with lexical environments in `env.lisp`):
   expand macros, symbol macros, and compiler macros (TYPEP, FORMAT, and
   SLOT-VALUE have them), inline `inline` functions whose lambda lists have
   only required parameters, turn `((lambda ...) ...)` into `let`, and
   convert the 25 special operators into an IR of 25 node types (`ir.lisp`).
   Declarations become type checks (section 7.2), and structure accessors
   become `STRUCT-REF`, `STRUCT-SET`, and `STRUCT-TYPEP` instructions.
3. **Analyze** (`contify.lisp`, then `analyze.lisp`): choose the local
   functions compiled as jumps (section 5.2), and find captured, assigned,
   and free variables, local functions that need no closure, and exits that
   closures can reach.
4. **Generate** (`codegen.lisp`): emit instructions on virtual registers, for
   effect, a value, multiple values, or tail position, which places the tail
   calls. About 85 functions are open-coded (the table `*primitives*`), and
   the rest are calls. Debug info is attached unless `debug` is 0.
5. **Allocate registers** (`regalloc.lisp`): give each virtual register a live
   interval and assign registers by a first-fit linear scan, with each call's
   outgoing area above the registers live across it.
6. **Assemble** (`assemble.lisp`): remove jumps to jumps, dead code, and
   redundant loads and stores; choose narrow or wide forms; relax jumps; and
   build the template.

There is no optimizer: no constant folding, no type inference, and no typed
or fused instructions (section 13.2). Compilation speed matters as much,
since systems such as Coalton compile much of their code at load time.

### 7.2 Evaluation and safety

There is no interpreter: `eval` compiles, so evaluated and compiled code
cannot disagree. `eval` processes `progn`, `locally`, `macrolet`,
`symbol-macrolet`, and `eval-when` one subform at a time, as at top level, and
evaluates calls whose arguments are constants or variables without compiling
them, after checking that no symbol is a symbol macro, as Coalton's global
values are. `compile` uses literal objects as they are, never copying them.
`compile-file` processes one top-level form at a time, following section
3.2.3.1 of the standard. The VM checks operand types at every safety level,
so no declaration can corrupt memory. At safety 1 and above, the compiler
checks declared types where variables are bound or assigned, and a type is
*verified* when every binding and assignment of its variable was checked;
verified types serve only to drop `the` checks that already hold. At safety 0
the checks are omitted. `ftype` and result type declarations are not checked,
though an `ftype` proclamation declares that its functions exist.

The compiler warns of an undefined variable where it is used. Undefined
functions are reported with style warnings at the end of the
compilation unit, a call of `compile` or `compile-file` or an outermost
`with-compilation-unit`: each function that the unit's code calls or takes and
that is still undefined, unless the unit compiled its definition by `defun`,
`defstruct`, `defgeneric`, `defmethod`, `defclass`, or `define-condition`. The
cross-compiler, which does not know which functions the target defines, makes
no compilation units.

Compiling a `defclass` defines nothing, but for the rest of the file its name
stands for a forward-referenced class that FIND-CLASS, TYPEP, and SUBTYPEP see
when given a macro's environment, which macros get even at top level.

### 7.3 Tape files

A *tape*, the `.tape` file that `compile-file` writes, is a program for a
small stack machine with an object table, which `tape.lisp` writes and
`load.lisp` runs: thunks and calls of global
functions with constant arguments, after the operations that build their
objects. Objects used more than once go in the table, so sharing,
circularity, and the identity of uninterned symbols survive. Symbols are
resolved when their operation runs, since an earlier form may make the
package, integers are LEB128 varints, and floats are their IEEE bits.
A structure whose `make-load-form` is `make-load-form-saving-slots` is
written as its layout's name and the saved slots' values: loading allocates
the instance without a constructor and fills the slots, instead of compiling
and calling two thunks. Other load forms still run as code. A hash table is
written as its test and size, from which loading makes an empty table, and
then its entries, which it stores once the objects they refer to are built,
so that they can refer to the table itself.
Loading needs no compiler, and genesis reads the same format. A tape is about
the size of its source.

Each tape starts with a header: the magic `MISERTAP`, the format's version
(3), the ABI fingerprint of `src/vm/abi.h`, and Miser's version, as a
string. The cross-compiler reads the fingerprint from `abi.h`, which the VM is
built from, and the version from the build's `MISER_VERSION` (section 3), which
the VM is built with, so both hosts write the same bytes, and the target's
`load.lisp` holds them as constants.
`load` and `concatenate-tapes` signal `miser-ext:invalid-tape`, a
`file-error`, for a tape whose header differs in any of them: a tape loads
only in the Miser that wrote it, since a public macro may expand into
internal functions that another build lacks or defines differently.

A tape file may hold several tapes in a row, each with its own header and
object table, so that tape files concatenate byte for byte. Loading starts
each tape with the `*package*` and `*readtable*` that `load` bound, as if
each were loaded from its own file. `miser-ext:concatenate-tapes` (output
inputs &key if-exists) checks that each input is a tape that this Miser wrote
and writes them in order; ASDF's `compile-bundle-op` and
`monolithic-compile-bundle-op` use it to make one tape of a system, or
of a system and everything it depends on.

## 8. CLOS and the type system

### 8.1 Generic functions

A generic function is a funcallable instance whose function, its
*discriminator*, is a Lisp closure over the argument positions its methods
specialize and a cache. For exactly one or two arguments the discriminator
checks arity without counting the arguments. If no position is specialized,
it can call the sole cached effective method directly. If just one position
is specialized, it looks up the key itself for fixed arities of one and two
and for one required argument followed by a rest list.

Each specialized argument's key is its class's wrapper or the EQL specializer
it matches. An instance's header holds its wrapper, a structure's layout
keeps it once CLOS has looked the structure up, and a table keeps it by type
code for other objects. A one-entry cache
is compared directly; a larger one is probed by a hash each wrapper carries,
grows on demand up to 128 entries, and tail-calls the effective method on a
hit. Adding or removing a method clears the cache, and redefining a class
clears every cache. CLOS has no instructions of its own.

An effective method whose form uses only `call-method`, `make-method`, and a
few simple operators becomes closures without the compiler. A lone
`call-method` captures its applicability context in the call's own closure.
Method functions take the argument list and the list of next methods, so escaping
`call-next-method` closures keep working; a method makes those closures only
if its body uses them. `slot-value` and `slot-boundp` with constant slot names,
and each accessor method `defclass` makes, cache the slot's location for up to
two wrappers. Finalizing a class or changing the slot-access methods
invalidates those caches. Apart from effective methods that must be compiled,
the runtime needs the compiler only for `compile`, `compile-file`, `eval`,
loading source, and coercing a lambda expression to a function: accessors
are closures, and `format` and `typep` interpret what is not constant. A
one-method call takes about 0.17 µs.

Repeated `make-instance` calls with a quoted class name and literal keywords
can cache the wrapper and the slot location for each argument. This requires
an ordinary standard class, only the kernel methods, and a one-to-one mapping
from supplied keys to local slots, with no defaults or initforms to run.
The values are evaluated once, in order, before checking the cache. A class
rebinding, layout change or change to the initialization protocol invalidates
the plan. Other calls run the full protocol, as do calls through `notinline`.

### 8.2 The type system

`types/ctype.lisp` parses type specifiers into canonical types, structures
that divide the universe by kind (member sets, numeric and character
intervals, float and symbol sets, array slices, class clauses, and cons
types), and SUBTYPEP is boolean algebra over them. TYPEP interprets types
that are not constant, and its compiler macro in `types/deftype.lisp`
open-codes constant ones with the VM's type tests; that file is the only part
of the type system in the cross-compiler (section 3.5 gives the caveat). The
type system precedes CLOS, which it reaches through hooks that CLOS sets.
Class objects skip type expansion. For an ordinary instance, TYPEP looks for
the class in the instance's class precedence list. Each call with a quoted
user class name gets a cache. The first test looks up the class at run time;
rebinding or removing the name invalidates the lookup, without affecting a
test against the old class object. A derived type, structure layout, or
condition definition on the symbol takes precedence over the cache.

The cache remembers two wrappers for each answer. The position records the
answer, so a thread can replace a wrapper in one store. The references are
weak so that testing an object does not keep its class alive during stripping.
Changing a class precedence list invalidates the results before any methods
that compute slots run. TYPEP need not migrate an obsolete instance: even
its old wrapper points to the class with the new precedence list.

The type system replaces the quick UPGRADED-ARRAY-ELEMENT-TYPE of
`arrays/storage.lisp` with its own.

## 9. Extensions and libraries

Miser's extensions are in its own packages. It has no `:sbcl` feature and no
`SB-` packages.

| Package | Contents |
|---|---|
| `MISER-EXT` | Package locks and local nicknames; weak pointers, weak vectors, weak hash tables, and finalizers; custom and synchronized hash tables; float bits, infinities, and traps; debugger hooks and backtraces; `with-timeout`; the lambda lists and source files of functions; module providers |
| `MISER-EXE` | Saving worlds and executables, and stripping them (sections 6.2 and 10); the save hooks |
| `MISER-THREAD` | Threads, mutexes, condition variables, semaphores, interrupt control, and atomic updates of places |
| `MISER-MOP` | The metaobject protocol |
| `MISER-GRAY` | Gray streams |
| `MISER-SYS` | The command line and the program's arguments, environment variables, the process and its current directory, native file names, deleting directories, running programs, exiting, the init and exit hooks, and interrupts |

Package locks make the undefined consequences of section 11.1.2.1.2 of the
standard continuable errors, and every program, the REPL or a saved world's
own, starts with COMMON-LISP, the `miser-internal/` packages, and the packages above
locked. The built-in streams are structures that the standard
functions handle without generic function calls, and external formats are
UTF-8 (the default), Latin-1, ASCII, and UTF-16 and UTF-32 in both byte
orders, with LF or CRLF line endings.

The default world's command line is in the manual (section 1). Its FILE is
told apart by its first bytes, so a script needs no type. Only a session that
runs the REPL has the debugger; elsewhere an unhandled error prints a
backtrace and exits with status 1, so scripts fail without waiting for
input. Only such a session loads the file that `MISER_PRELOAD` names, so that
scripts and `-e` runs are reproducible and no saved program runs code that
its environment names; there are no init files. REQUIRE finds a module
through `*module-provider-functions*`, by default as a tape or source file in
`*module-directories*`, which starts with `modules/` next to the executable.

Libraries load through ASDF 3.3.7 with a
port, `tools/asdf-3.3.7.patch`, which gives UIOP a Miser branch wherever it has
one for another implementation: the command line, environment variables, the
current directory, native namestrings, deleting directories, running
programs, backtraces, dumping images, and REQUIRE. `tools/asdf-master.patch`
makes the same changes to ASDF's own sources, to be offered upstream.
`tools/libraries.lisp` fetches pinned commits and loads them that way
(testing.md), and `tools/patches/` holds the `#+miser` branches of
closer-mop, float-features, trivial-features, trivial-garbage, and
trivial-gray-streams until upstream takes them, with a NOTICE of the libraries'
licenses; Coalton supports Miser upstream. Foreign
functions and sockets exist so far only as VM primitives (section 13.2).

An incompatible `defstruct` redefinition is a continuable error. Its CONTINUE
restart, which Coalton's tests invoke, gives the structure a new layout, which
the old instances lack; UPDATE-LAYOUT, offered if the number of slots is
unchanged, changes the layout in place instead.

## 10. Stripping and executables

```mermaid
flowchart LR
    running[("running world")] --> features["remove features,<br/>by level and<br/>:keep- options"]
    features --> level{"level 3 or 4?"}
    level -->|"yes"| shake["delete miser-internal/ packages<br/>and dropped ones,<br/>weaken package tables,<br/>class links, and methods,<br/>collect from the program's roots,<br/>rebuild them"]
    level -->|"no"| save["write the image"]
    shake --> save
    save -->|"SAVE-THE-WORLD"| world[("world")]
    save -->|"SAVE-EXECUTABLE"| program[("VM with the image<br/>in a PE overlay, ELF note,<br/>or signed Mach-O segment")]
```

`miser-exe:save-the-world` and `miser-exe:save-executable` can strip the
world of what a program does not need before they save it: a level sets what
to remove, and options override it, as in
`(miser-exe:save-executable "my-app" :toplevel 'my-app:main :level 3)`. Stripping is Lisp
(`ext/stripping.lisp`), with one mode of the collector of its own,
`WEAKEN-FROM-ROOTS`, and both functions share it. It removes *features*,
which `define-executable-feature` defines with a level, the packages a
feature owns, and a hook that cuts the links to it; the compiler's entry
points become stubs whose errors name the option that keeps them. Saving
without the compiler signals `world-save-error`, which `continue` overrides,
before anything else if a generic function has a method combination whose
effective methods may need the compiler: any but the standard one and
short-form ones whose operator is a function, `and`, `or`, or `progn`.
At level 3 it deletes the implementation packages, and the packages that
`:drop-packages` names, whose symbols lose their definitions first; makes the
other packages' tables, the `find-class` namespace, the list of condition
types, and classes' lists of their direct methods and subclasses weak; makes
each generic function hold each of its methods, and the pretty printer's
dispatch table each entry for a class, only through ephemerons keyed on the
method's specializers or the class's name; and clears what weak objects hold
of what the saved program's roots do not reach, which the threads' stacks,
such as the frames of the script that saves it, do not keep. A generic
function then remains only if something but its classes refers to it, and
keeps only the methods whose specializers something else refers to: a method
for a class that nothing can make an instance of goes, with what only its
code refers to. Packages left with no symbols of their own go too.

| Level | Removes |
|---|---|
| 0 | Nothing but what is unreachable |
| 1 | Docstrings (`:documentation`) |
| 2 | Also the compiler (`:compiler`), except tape loading; the debugger (`:debugger`), so an unhandled error prints a backtrace and exits with status 1; debug info (`:debug-info`), and with it an ELF executable's VM symbol table; and MISER-EXE, saving itself (`:exe`) |
| 3, 4 | Also the `miser-internal/` implementation packages, unreferenced symbols, and packages left with no symbols of their own; the classes, condition types, and generic functions that only each other reach; the methods and pretty-printer entries for classes that nothing else refers to; and the packages that `:drop-packages` names, with their symbols' definitions |

Options keep a feature (`:keep-compiler`, `:keep-debugger`, and so on) or
what a program finds by name (`:keep-packages`, `:keep-symbols`,
`:keep-functions`, `:keep-classes`). At level 3, a plug-in tape that names a
removed package fails to load. Saving needs MISER-EXE until the end, so
`:exe` is removed *late*: its definitions are taken out only while the image
is written, and put back after, and its external functions are stubs in the
image. Removing debug info changes nothing either but what is written. Any
other removal leaves the running Lisp unable to go on, so `save-the-world`
signals an error, before doing anything, if it is asked to strip so without
`:exit t`; `save-executable` always exits.

Level 3 cannot tell a library's run-time state from what it needs only to
compile: whatever a global variable holds stays while the program can reach
the variable, even only through a method that prints or documents an object.
A readtable registry, for example, reaches every registered readtable, its
reader macros, and what they call, such as a whole compiler and its
environment. `:drop-packages` names such libraries: their definitions go
before the collection, which then removes whatever only they reached, and the
`:report` lists the dropped definitions that the saved program still refers
to, which fail if they are called.

`save-executable` makes its executable from the running VM, without the
world that VM's file may hold, or from another platform's bare VM that
`:platform` names, so that any platform makes executables for any other.
The release build makes the `miser` executable the same way, from the bare VM
and the release world. Executables are made to be signed by their publisher
afterwards: Miser never runs a linker, `codesign`, or any other tool to make
one, and edits the containers itself, in Lisp (`ext/executables.lisp`, vm.md
section 8):

- **Windows**: the image is the PE overlay, after the sections, and the
  trailer ends the file, which is a multiple of 8 bytes long, so that
  `signtool` or `osslsigncode` puts the certificate table right after it,
  where the VM looks. The template's signature is dropped and the checksum
  recomputed.
- **Linux**: the image is aligned to 64 KB inside the 8-byte-aligned SHT_NOTE
  section `.note.miser`. `strip`, `eu-strip`, and distribution packaging
  keep notes but would drop appended bytes.
- **macOS**: the VM is linked with a placeholder segment `__MISER` before
  `__LINKEDIT` (`-sectcreate`), which grows to hold the image, moving
  `__LINKEDIT` and the offsets into it. Apple's tools require `__LINKEDIT`
  to end the file, and arm64 requires a signature, so the executable is
  signed ad hoc, in the format of Apple's linker: SHA-256 hashes of every
  4 KB page, the last one partial. `codesign` can then sign it with a
  Developer ID, for notarization. Executables are for one architecture.

`make test-stripping` saves a test program stripped at level 2 as a world and
at level 3 as an executable, both from the `miser` executable. CI saves an
executable on every platform, for every platform, runs each where it
belongs, checks macOS signatures with `codesign --verify --strict`, and runs
stripped Linux executables and Windows ones signed with Authenticode, whose
signatures it verifies. A "hello, world"
executable at level 3 is 1.2 MB on Linux x86-64, or 1.3 MB from the static
`miser` of a `-musl` zip.

## 11. Memory footprint

The goal is an idle REPL of the full world under 5 MB of resident memory on
Linux x86-64, measured as `Rss` in `/proc/PID/smaps_rollup` after the warm-up
of `tools/warm-repl.lisp` (testing.md). The `miser` of a `-musl` release zip,
linked statically against musl, takes about 1.4 MB:

| Part | Resident |
|---|---|
| The executable: the VM, musl, and the pages of the image that the session used | about 0.9 MB |
| Anonymous memory: the heap, stacks, card table, thread state, and C allocations | about 0.45 MB |

Linked dynamically against glibc, as the other Linux zips are, the same REPL
takes about 3.5 MB, 2.4 MB of it glibc, libm, and the dynamic loader. The
live Lisp heap after a
collection is only tens of KB. CI measures only a trivial C program linked
like the VM (`make rss-baseline`), not the REPL. The release world is 3.1 MB,
with a cold section of about 900 KB that is not resident. The Linux release
build lays out the rest by use (vm.md section 8): the objects that the
measured session wrote or read come first, so the pages of the others stay
out of memory until something uses them. Measured before the latest
slimming, the image divides roughly as follows:

| Subsystem | Share |
|---|---|
| Compiler and reader | 17% |
| CLOS and Gray streams | 16% |
| Kernel | 15% |
| Package symbol tables | 14% |
| Types | 7% |
| Streams and pathnames | 7% |
| Numbers, arrays, sequences, and LOOP | 7% |
| COMMON-LISP and keyword symbols | 5% |
| FORMAT, the pretty printer, and the printer | 5% |
| Conditions | 4% |
| Other | 4% |

By kind of object, code templates take 35%, simple vectors 20%, conses 17%,
symbols 13%, and strings 10%. What keeps the footprint small is compact
bytecode, UTF-8 strings, immediate floats, a collector without a copy reserve
that runs when the REPL is idle, an image that the collector leaves alone, a
cold section read only on demand, and stacks committed only as they grow.

## 12. Platforms and building

### 12.1 Platforms

CI builds and tests the VM on Linux and Windows on x86-64 and arm64 and on
macOS on arm64. The VM reaches the system only through `os.h`, about 80
functions that `os_posix.c` implements for Linux, macOS, and the BSDs and
`os_win32.c` for Windows, which maps images with copy-on-write views, passes
paths to the wide-character functions as UTF-16, and reads and writes the
console in UTF-16. One `miser.mir` runs on every platform, since all are
64-bit and little-endian and an image holds only bytecode and data: what
depends on the platform is decided at startup, never when the world is built.
REINITIALIZE adds the architecture (`:x86-64` or `:arm64`) and the system
(`:win32` and `:windows`; `:unix` and `:linux`; or `:unix`, `:bsd`, and
`:darwin` or another BSD) to `*features*`, and pathname syntax follows them,
since the world holds both parsers. Line endings are LF unless an external
format says `:crlf`, and Miser's own sources never test the operating system
with `#+`.

### 12.2 The C dialect

The VM is ISO C11, with no compiler extensions, builtins, `#pragma`s, VLAs,
`_Generic`, or `<threads.h>`; it uses `<stdatomic.h>` and `_Thread_local`.
Only the OS layer calls POSIX or Win32. Tagged arithmetic is done on
`uint64_t`, so nothing relies on signed overflow, and bits are reinterpreted
with `memcpy`, even `dlsym`'s result as a function pointer, which POSIX
guarantees though ISO C forbids the cast. `port.h` asserts statically what
Miser assumes (8-bit bytes, 64-bit pointers, arithmetic right shifts, IEEE
formats), and startup checks for little-endianness. Every build fails on any
warning or pedantic diagnostic:

| Compiler | Flags |
|---|---|
| GCC and Clang | `-std=c11 -Wall -Wextra -pedantic-errors -Werror` |
| MSVC | `/std:c11 /experimental:c11atomics /W4 /WX` |
| clang-cl | `/std:c11 /W4 /WX /clang:-pedantic-errors` |

### 12.3 Building and linking

The VM needs no configure script and no build tool: platform detection uses
predefined macros such as `_WIN32`, and each OS file compiles to a
placeholder declaration on the other platform, so one compiler command builds
`src/vm/*.c` anywhere. The Makefile and `build.bat` are conveniences.

| Platform | Linking |
|---|---|
| Linux | Dynamic against glibc (`-ldl -lm -lpthread`), or fully static against musl (`make CC=musl-gcc LDFLAGS=-static`); releases have both |
| macOS | Dynamic against libSystem, with the placeholder segment `__MISER` (`-sectcreate`) that executables hold their worlds in |
| Windows | The static C runtime (`/MT`), importing only system DLLs |

By default the VM is built without libffi (`MISER_NO_FFI`) and calls foreign
functions through a fixed table of signatures, without callbacks;
`make FFI=1` links libffi (vm.md section 11). A fully static build cannot
open shared libraries. CI builds the VM with gcc, clang, static musl, and
libffi on Linux and with MSVC and clang-cl on Windows, and one Linux job runs
the Lisp checks: the generated headers, the cross-compiler's tests, the cold
and release worlds, the Lisp tests, stripping, self-hosting, and the ANSI
suite, which reports without failing the build. Another builds the release
world once, with which every platform's job makes and checks the `miser`
executable and saves executables for every platform (section 10).

A release is a zip for each of Linux on x86-64 and arm64, twice, macOS on
arm64, and Windows on x86-64 and arm64, named as
`miser-linux-x86_64-v0.1.0.zip`, whose
directory `miser/` holds a README, the `miser` executable, its license,
`modules/asdf.tape` (the pinned ASDF, ported and compiled) with ASDF's
license, and `toolkit/`, which holds the bare
VM and the release world as `cl.mir`. The Build workflow makes the zips on
every push as a development build of the commit, which reports the version
`dev+1a2b3c4`, named as `miser-linux-x86_64-dev-1a2b3c4.zip`.
One Linux job builds the world, which every zip holds alike, and ports ASDF;
each platform's own runner builds its VM with the toolchain above, makes
`miser` with it, compiles ASDF with that `miser`, since UIOP decides at
compile time which system it is on, and packages and checks its zip
(`tools/release.sh`). Each Linux architecture has two zips, whose `miser`
and the executables it saves run on different distributions:
`linux-ARCH`'s VM is compiled in a manylinux2014 container, CentOS 7, and so
links against glibc 2.17, which nearly every distribution but Alpine has or
outdoes, and can open shared libraries; `linux-ARCH-musl`'s is linked
statically against musl, and so runs on any distribution, Alpine included,
but opens no shared libraries and is a little slower. The job checks that
the glibc VM needs no glibc symbol newer than 2.17, and runs each zip's
`miser` and the executable it saved in CentOS 7 or Alpine. The
Release workflow, run by hand with a commit and a tag, `v` and the version,
such as `v0.1.0`, or `v0.1.0-rc1` for a prerelease, builds the same zips with
the tag's version, checks that `miser` and `miser-vm` both report it, and
creates the release and its tag; with `dry_run` it shows the release instead.

## 13. Status and directions

### 13.1 Roadmap

| Milestone | Status |
|---|---|
| 1. Layout and VM | Done: layout.lisp and the generated headers, the interpreter, the allocator, the collector with weak objects and ephemerons, image loading, and both OS layers, built and tested by CI on every platform. |
| 2. Cross-compiler and genesis | Done: the host phase, MISER-XC, and the build stages. SBCL and Clozure CL both build the cold world. |
| 3. Interactive Lisp | Done: the reader, the printer, `eval`, the REPL, `load`, `compile-file`, batch mode, package-local nicknames, and package locks. |
| 4. Self-hosting | Done: stages 1, 2, and 3 are byte-identical. |
| 5. ANSI completeness | Mostly done: CLOS, conditions, `format`, `loop`, pathnames, the type system, streams, weak and custom hash tables, and finalizers, with 99.77% of ansi-test passing. The release world is saved warm, with debug info in the cold section, and on Linux laid out by use. To do: the remaining failures (ansi.md). |
| 6. Extensions and real programs | In progress: threads, Gray streams, the MOP, MISER-EXT, and MISER-SYS, which runs programs, and ASDF with a small port loads the libraries of `tools/libraries.lisp`, including Coalton's compiler and standard library. With Miser as its host, SBCL's build cross-compiles all of SBCL (section 13.2). To do: the Lisp side of the FFI (on the `stylewarning-ffi-layer` branch), sockets (the VM has the primitives), Coalton's test suite in CI, and a complete build of SBCL. |
| 7. Stripping and executables | Mostly done: stripping levels, options, hooks, and reports, for worlds and executables, and `miser` itself as one executable with its world. Executables keep their worlds in PE overlays, ELF notes, and Mach-O segments, which signing and `strip` keep, macOS ones are signed ad hoc, and any platform saves executables for any other. Generic functions, methods, and classes that only classes reach are shaken out, and so are the methods specialized on classes or EQL specializers that nothing else uses. To do: signing release builds with the project's own certificates. |
| 8. Performance | In progress: generic function dispatch, slot access, tape structure dumping, and GC pacing are done, which made a clean build of Coalton about 6 times faster (45 to 7 minutes on Windows). Next: compiling large macro-heavy systems such as Coalton, where coalton/library/seq.ct alone is about a third of the build. Then superinstructions, inline caches, typed instructions, and, if measurements call for them, generational collection and defragmentation. |

### 13.2 Open questions and directions

**Speed.**
- **Generic functions** are slow, about 0.17 µs for a one-method call:
  method functions still take argument lists, and the cache lookup is in
  Lisp. The direction is method functions with ordinary lambda lists, and
  a cache lookup in the VM if Lisp stays too slow.
- **Compiling large systems.** Alexandria and CL-PPCRE compile in under a
  second, but Coalton takes about 7 minutes. Known superlinear spots are
  free-variable propagation in `analyze.lisp`, liveness over bignum masks in
  `regalloc.lisp`, the assembler's repeated passes, patch bookkeeping in
  `tape.lisp`, and environments kept as lists. Profile Coalton's build first.
- **Ordinary code** runs as bytecode, with no native code. In order of
  expected payoff: superinstructions chosen by profiling, typed instructions
  selected by checked types, fast paths for single-floats, and modular
  `(unsigned-byte 64)` arithmetic for the code that Coalton generates.

**Memory.**
- **Image layout.** The release world is laid out by one recorded REPL
  session (section 11), which only `make` on Linux records. Worlds that
  programs save are still breadth-first; a save could keep the loaded
  world's order for the objects it shares with it. An object that the
  session did not use costs a 64 KB window of fault-around when it is used;
  the session's own terminal code was one. Saving could also drop the
  internal symbols that compiled code no longer needs, as stripping does,
  since package tables are 14% of the image.
- **The collector** always collects the whole heap. Generational collection
  with sticky mark bits, which needs a barrier on heap stores, and evacuating
  sparse blocks wait for measurements that call for them. Large heaps also
  lose transparent huge pages.

**Missing functionality.**
- **Lisp interfaces to VM primitives**: foreign functions (the Lisp side and
  a CFFI backend are on the `stylewarning-ffi-layer` branch) and sockets,
  which CFFI and usocket need.
- **Extensions that libraries use**: timers and mailboxes, CLtL2 environment
  access, and `defglobal`.
- **Unicode**: case and alphabetic properties cover only Latin-1, and
  character names only ASCII; compact two-stage tables would cover the rest.
  **Strings**: the index of every 32nd character (vm.md section 2) is never
  built, so random access into a long non-ASCII string walks from its start
  or a remembered position.
- **Debugging**: debug info has no local variable names and no map from code
  to source; `step` only evaluates, and `inspect` only describes. There is no
  Swank backend for SLIME and SLY yet; `function-lambda-list` and
  `definition-source` give it lambda lists and source files.
- **Stripping** keeps a method specialized on a built-in class while its
  generic function remains, since numbers, conses, and other such objects do
  not refer to their classes, and level 4 is level 3. A macOS
  executable's `__MISER` segment is mapped by dyld as well as by the VM,
  which costs address space but no memory; a segment that the loader never
  maps (`vmsize` 0, as `__LLVM` is) is untried. Universal macOS binaries are
  not supported.

**Real programs and portability.**
- **Coalton** loads its compiler and standard library, but its test suite does
  not run in CI, and it has no threads backend for Miser.
- **SBCL's build**, of SBCL 2.6.0 with Miser as its host, runs `make-host-1`
  in about 95 seconds, and `make-host-2` cross-compiles all 306 of SBCL's
  files in about 39 minutes. A complete build has not yet been confirmed:
  the step that writes the core failed on a bug in FORMAT's `~S`, since
  fixed.
