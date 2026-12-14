# The Miser virtual machine

This document specifies the behavior that the C VM and the Lisp side
(compiler, genesis, and runtime) must agree on. `src/layout.lisp` gives the
numbers: tags, widetags, object layouts, opcodes and operands, traps,
primitives, roots, and the image header. This document gives the meaning.
`docs/design.md` explains the reasons. When they disagree, `layout.lisp` and
this document win, and the design is corrected.

Both are changed only append-only within a release (see the docstring of
`miser-internal/layout`), and a change to either is a change to both sides.

## 1. Values

A value is a 64-bit word (section 4.1 of the design):

| Low bits | Value | Encoding |
|---|---|---|
| `00` | fixnum | value `<< 2` |
| `10` | flonum | the double's bits rotated left 3, low bits replaced by `10`; `+0.0` is `FLONUM-POSITIVE-ZERO`, `-0.0` is `FLONUM-NEGATIVE-ZERO`; doubles whose bits without the sign are `FLONUM-EXCLUDED-BITS` are boxed |
| `001` | cons | address `| 1` |
| `011` | headered object | address `| 3` |
| `101` | immediate | low byte `CHARACTER-SUBTAG` with the code `<< 32`; `SINGLE-FLOAT-SUBTAG` with the float's bits `<< 32`; or exactly `UNBOUND-MARKER` or `TOMBSTONE-MARKER` |
| `111` | function | address `| 7` of a template, closure, or funcallable instance |

A double is a flonum exactly when its biased exponent's top three bits are
`011` or `100` and it is not excluded, or it is a zero. Every other double
is a boxed `double-float` object. `NIL` and `T` are symbols; their addresses
come from the image roots.

## 2. Objects

A headered object starts with a header word: widetag in bits 0-7, flags in
bits 8-15, info in bits 16-63. Objects are 8-byte aligned and their size is
rounded up to a multiple of 8. Conses have no header and live in cons-only
blocks and segments.

**Symbols.** The info field is the symbol name's hash: 32-bit FNV-1a over the
UTF-8 bytes of the name (offset basis `2166136261`, prime `16777619`). The
function slot of a symbol without a global function holds the template that
is root `UNDEFINED-FUNCTION`. The value slot of an unbound symbol holds
`UNBOUND-MARKER`. The package slot holds the home package or `NIL`.

**Strings.** The info field is the length in characters. Flag `FLAG-ASCII`
is set when every character is below 128; the bytes then follow the header
directly, followed by a zero byte. Otherwise the first data word is the byte
length as a fixnum, the second is the index word, and the UTF-8 bytes and a
zero byte follow. The index word holds the string's *layout*: `NIL`, or a
fixnum that changes whenever the byte offsets of its characters may change.
It is reserved for an index, a `u64-vector` of the byte offsets of characters
0, 32, 64, ..., which the VM would use, but nothing builds one. With
`FLAG-INDIRECT`, the first data word is a `string-buffer`, which holds the
byte length, index word, and bytes. An indirect
string is two words long: whatever makes a string indirect fills the rest of
its old space with a `u8-vector` that nothing refers to, so that the objects
stay parseable. Characters are encoded in UTF-8, extended to
surrogate code points (WTF-8). A store of characters whose encodings are
longer or shorter than those they replace (by `SET-AREF1`, `FILL-VECTOR`, or
`REPLACE-VECTOR`) moves the string's bytes into a string buffer whose
capacity exceeds the new byte length, or within the buffer the string
already has if it is large enough; it gives the string a new layout and
clears `FLAG-ASCII`. A store that keeps the byte layout changes the bytes in
place, but gives the string a new layout if it replaces more than one
character. Each thread remembers the last characters it found in two
non-ASCII strings, as (string, layout, character index, byte offset), and
walks forward or back from the nearest of them and the string's start,
using a position only while the string keeps the layout recorded with it;
a store into a string updates its position, and every collection forgets
them.

**Arrays.** A *data vector* is a simple vector, a string, or a vector whose
widetag runs from `bit-vector` to `double-float-vector`; it holds the
elements of an array. Bit `i` of a bit vector is bit `i mod 8` of byte
`i / 8`; the integer vectors hold two's complement, and the float vectors
IEEE values, of their width, little-endian. A simple one-dimensional array
is a data vector; any other array is an `array-header`, whose info field is
its rank and whose dimensions, fixnums, follow its fixed words:

| Word | Contents |
|---|---|
| `data` | the data vector, or the array that the array is displaced to, or `NIL` if its element type is `NIL` |
| `fill-pointer` | the fill pointer, a fixnum, or `NIL` |
| `displacement` | `NIL` if the array is simple, `T` if it is not but `data` is its own, else the fixnum index in `data` of its first element |

Element `k`, in row-major order, of a header is element `k` plus its
displacement, if a fixnum, of its `data`, found the same way if `data` is a
header. `AREF1 r` and `SET-AREF1 r1 r2` access element `acc` (or `r2`) of
a vector, a data vector or a header of rank 1, through any number of
headers of any rank; at each header the element must be below the product
of its dimensions, and in the data vector below its length. The fill
pointer is not a bound.

**Templates.** A template is a function with no free variables, or the code
of a closure. Its fixed words are `name`, `frame-size` (fixnum: the number of
registers, including the outgoing areas), `bytecode-length` (fixnum: bytes),
`debug-info` (fixnum offset into the cold section, or `NIL`; code compiled at
run time may hold a `u8-vector` record, which saving moves into the cold
section, section 8), and `flags` (fixnum, currently 0). The info field is the
number of constants, which follow the fixed words. The bytecode follows the
constants, padded to a word with zero bytes. Execution starts at the first
byte of the bytecode, which is always `ENTRY-EXACT` or `ENTRY`.
`MAKE-TEMPLATE` makes a template at run time, with `debug-info` `NIL`.
`BYTE-REF` and `BYTE-LENGTH` read a template's bytecode, as `DISASSEMBLE` does;
nothing writes it.

**Closures** hold a template and the closed-over values. `LDA-CLOSED n`
reads value `n` of the current function, which must be a closure.

**Weak objects.** A weak pointer's and a weak vector's link word belongs to
the collector and is 0 outside a collection. When a referent dies, the
collector sets a weak pointer's value to `UNBOUND-MARKER`; in a weak vector
of kind element, it sets the dead element to `NIL`; in the other kinds,
whose elements are key and value pairs, it sets both words of a dead pair to
`TOMBSTONE-MARKER`. It adds the number of entries it clears to the
dead-entry count.

**Allocation.** `ALLOCATE w` and `ALLOCATE-VECTOR w` make an object of
widetag `w` whose info field is the fixnum `acc` and whose size follows from
its layout, with every tagged word `NIL` and every other word zero, except
that a weak vector's dead-entry count is 0. A string is ASCII, of `acc` zero
bytes.

**Structures.** A structure instance's info field is its number of slots,
its `layout` word holds its layout, and slot `i` is word `i + 2`. A layout is
itself a structure instance; its slots `LAYOUT-NAME-SLOT`,
`LAYOUT-INHERITS-SLOT`, and `LAYOUT-LENGTH-SLOT` hold the structure's name,
a simple vector of the layouts of the structures it includes and of itself,
and the number of slots of the structure's instances. `STRUCT-REF`,
`STRUCT-SET`, and `STRUCT-TYPEP` take a structure's name, a symbol. An
object is an instance of the structure if its layout, or one of the layouts
it inherits, has that name. `STRUCT-REF` and `STRUCT-SET` also require the
slot to be below the layout's length and the instance's number of slots, and
trap `STRUCTURE-TYPE-ERROR` otherwise. The VM checks the type of each object
it reads on the way, so a malformed layout fails the test.

## 3. Registers, frames, and calls

Each thread has a register stack of words. `fp` points at register 0 of the
current frame. The three words below it are the frame header:

| Register | Contents |
|---|---|
| `fp[-3]` | the caller's function (a function object, or `NIL` for the VM's base frame) |
| `fp[-2]` | the return pc: a fixnum byte offset from the start of the caller's bytecode |
| `fp[-1]` | the caller's `fp`: a fixnum word index from the base of the register stack |

Every word of a frame and its header is a tagged value, so the collector
scans the register stack from its base to `sp` without any maps. The
`FRAMES` primitive follows the headers outward for backtraces.

**Calling.** A call instruction names a function and `count` arguments in
registers `first` through `first + count - 1` of the current frame. The
compiler guarantees that `first >= 3`, that registers `first - 3` through
`first - 1` are free, and that no register at or above `first - 3` is live
across the call. Only those three registers and the arguments need lie
within the caller's frame, so a call without arguments may have `first`
equal to the frame size. The instruction stores the frame header in those three
registers, sets the thread's argument count `nargs` to `count`, makes
`&fp[first]` the new `fp`, and starts the callee. The callee's frame may
extend beyond the caller's frame; the stack above the caller's frame is free.

**Resolving the callee.** A template is its own code. A closure's code is its
template. A funcallable instance is replaced by its `function` slot and
resolved again. A symbol, which `CALL` accepts for `funcall` of a symbol, is
replaced by its function slot, and so is a function cell, which `CALL-GLOBAL`
and `LDA-FUNCTION` accept as a constant. If the code is the
`UNDEFINED-FUNCTION` template, the call traps `UNDEFINED-FUNCTION` with the
symbol or function name being called, if known, or `NIL`. Anything else
traps `NOT-A-FUNCTION`. `fn` becomes the function object (the closure, or
the template itself).

**Entry.** `ENTRY-EXACT n` checks `nargs == n`, else traps
`WRONG-ARGUMENT-COUNT`. `ENTRY d` parses the arguments as its docstring in
`layout.lisp` says; for keywords, the leftmost occurrence wins,
`:allow-other-keys` (root `ALLOW-OTHER-KEYS`) with a true value permits
unknown keywords, and violations trap `ODD-KEYWORD-ARGUMENTS` or
`UNKNOWN-KEYWORD-ARGUMENT`. Both then check that `fp + frame-size` fits
below the stack limit, else trap `CONTROL-STACK-EXHAUSTED`; set every
register from the last parameter to `frame-size - 1` to `NIL`; and set
`sp = fp + frame-size`. They set up the frame before they trap, with missing
parameters `NIL` or their defaults, so the function continues safely if the
handler returns. Supplied-p variables are not parameters: a parameter that
has one gets the unbound marker as its default, and the prologue tests it
with `JUMP-IF-UNBOUND`.

**Return.** `RETURN` sets `mv_count = 1` and returns `acc`. `RETURN-MV`
leaves the values as they are. Both restore `fn`, `fp`, and `pc` from the
frame header and set `sp` to the caller's `fp + frame-size`. The caller's
registers above the end of the returning frame were above `sp`, and so not
scanned, while it ran, so they become `NIL`, as they do when a nonlocal
exit lands in a frame (section 5); they are dead, since they are at or
above `first - 3`. When the caller
is `NIL`, the VM's base frame, the VM exits with status 0.

**Tail calls.** `TAIL-CALL`, `TAIL-CALL-GLOBAL`, `TAIL-APPLY`, and
`TAIL-MV-CALL` gather the arguments as their non-tail forms do (spreading a
list or appending values above the outgoing area, after checking the list is
proper and fits), move them down to the current `fp` with an overlap-safe
copy, keep the current frame header, set `nargs`, and start the callee. The
callee therefore returns directly to the caller's caller. A tail call that
traps does so before it moves anything, and if the handler returns, execution
continues after the instruction like any trap's, so the compiler follows each
tail call with `RETURN-MV`.

**Apply and values.** `APPLY` and `TAIL-APPLY` spread their last argument, a
proper list, as further arguments. An improper list traps `TYPE-ERROR`, and
a circular list, or one that would make `CALL-ARGUMENTS-LIMIT` arguments or
more, traps `TOO-MANY-ARGUMENTS`. If the `ENTRY` descriptor gives a rest
register number and the fixed arguments fill all earlier registers, the VM
leaves the checked list in the last argument register instead of spreading
it. `ENTRY` then conses only the excess fixed arguments onto that list.
Descriptors with `T` instead of a register number always build a fresh list,
as `list`, `list*`, and keyword parsing require.
`MV-CALL` and `TAIL-MV-CALL` append the
current values after the `count` fixed arguments.

**Wide forms.** An instruction whose name ends in `-W` is a wide form of the
one without: its register and constant operands have 16 bits, as does
`MAKE-CLOSURE-W`'s count, and `JUMP-W`'s offset has 32. Other instructions
reach only the first 256 registers, so for a larger frame the compiler moves
their operands through low registers with `MOVE-W` (section 5.1 of the
design). `ENTRY`, the only instruction with a constant operand and no wide
form, names its template's first constant. `CATCH`, `PROTECT`, and
`EXIT-POINT` have 16-bit offsets only; one whose target is farther lands on
a `JUMP-W` to it.

## 4. Multiple values

`acc` holds the first value. `mv_count` is the number of values;
`mv_buf[0 .. mv_count - 2]` hold the second and later values. `(values)`
sets `acc = NIL` and `mv_count = 0`. Only `RETURN`, `RETURN-MV`, `VALUES`,
`VALUES-LIST`, and the arrival at a nonlocal exit's landing point set
`mv_count` and `mv_buf`, and no other instruction changes them, so the
values survive `STA`, `MOVE`, jumps, `UNBIND`, `UNCATCH`, `UNPROTECT`, and
`EXIT-POINT-END`. After other instructions that set `acc`, `mv_count` is
meaningless.
The collector scans `mv_buf[0 .. mv_count - 2]` when `mv_count > 1`.
There are fewer than `MULTIPLE-VALUES-LIMIT` values: `VALUES-LIST` of a list
of that many conses or more traps `TOO-MANY-VALUES`, and of an improper
list, `TYPE-ERROR`.

## 5. Dynamic state and nonlocal exits

Each thread has a binding stack of (symbol, old value) pairs and a control
stack of entries. An entry records its kind (catch, unwind-protect, or exit
point), the `fp`, `fn`, landing pc, binding stack depth, and cleanup depth
(below) at the time it was established, and a kind-specific word: the catch
tag, the register that receives a pending exit, or the exit point token.

- `BIND` pushes the symbol's current value and stores `acc` in its value
  slot. `UNBIND n` pops `n` pairs, restoring the values. `BIND-X` binds the
  symbol in a register, for `progv`; if the register holds no symbol, it
  traps `TYPE-ERROR` without binding, so its handler must not return.
- `THROW` searches the control stack for the innermost catch entry whose tag
  is `EQ` to the register's value, and `EXIT-TO` finds the entry recorded in
  the token. A token whose entry is gone traps `INVALID-EXIT`. A throw to a
  missing tag traps `INVALID-EXIT` with the tag.
- To exit, the VM pops the entries above the target. Whenever it pops an
  unwind-protect entry, it restores that entry's `fp`, `fn`, and binding
  depth, allocates a *pending exit*, a simple vector
  `#(target-kind target values-list)`, stores it in the entry's register,
  and jumps to the cleanup code. The target kind (0 for a catch, 2 for an
  exit point) and target (the entry's control stack index) are fixnums.
  `CLEANUP-END` with a pending exit in its register continues that exit.
- On arriving at the target, the VM restores its `fp`, `fn`, `sp`, and
  binding depth, unbinding as needed, sets the values, and continues at the
  landing pc. The target's own entry stays established, and the landing
  code removes it: `catch` compiles to `CATCH r L; body; L: UNCATCH`, and a
  block to `EXIT-POINT t L; body; L: EXIT-POINT-END t`. A `tagbody` keeps
  its exit point after a `GO` lands, so further `GO`s to it work.
- `EXIT-POINT` allocates an `exit-point` object whose `entry` is the control
  stack index of the new entry and whose `state` is `T`. `EXIT-POINT-END`
  and any exit past the entry set `state` to `NIL`.

**Cleanups.** A thread's *cleanup depth* counts the unwind-protect cleanups
it is running; it is 0 when the thread starts. `UNPROTECT`, and an exit when
it enters a cleanup, make the depth one more than the depth recorded in the
unwind-protect's entry, and `CLEANUP-END` decreases it, unless it is 0. An
exit restores the depth recorded in the entry where it lands, so a throw out
of a cleanup leaves it. While the depth is above 0, safepoints leave
`INTERRUPT` and `FINALIZERS-PENDING` pending (section 6), and an interrupt
does not end a `PARK` (section 10), so that no Lisp code runs
asynchronously in a cleanup. A `CLEANUP-END` that makes the depth 0 is a
safepoint, which takes them before it continues a pending exit.
`CLEANUP-DEPTH` and `SET-CLEANUP-DEPTH` read and set the depth, as for a
debugger that runs a REPL in a cleanup.

## 6. Traps

A trap calls the function at the trap's number in the trap vector (root
`TRAP-VECTOR`) with the arguments listed in `*traps*`, as an ordinary call
whose frame is placed above the current frame's `sp`. Its return pc is the
instruction after the trapping one. If the handler returns, its value becomes
`acc` and execution continues there. This is how slow paths work: `ADD` on
two bignums traps `GENERIC-ADD`, and the handler returns the sum. The traps
taken at safepoints, `INTERRUPT` and `FINALIZERS-PENDING`, are the exception:
they leave `acc` and the values as they were, and wait while the thread's
cleanup depth is above 0 (section 5). A collection in which the
object of a weak pointer dies makes the thread that collected trap
`FINALIZERS-PENDING` at its next safepoint, if the trap has a handler, so
that Lisp runs the finalizers of dead objects outside the collector
(docs/design.md section 6.3). A trap whose handler's frame
would pass the stack limit raises `CONTROL-STACK-EXHAUSTED` in its place,
which takes no arguments and whose handler runs in the stack's reserve
zone; at a safepoint, it too leaves `acc` and the values as they were, and
the pending work waits for a later safepoint. If the
trap vector is `NIL` or not yet filled in, the VM prints the trap's name and
arguments to standard error and exits with status 70.

Fast paths: `ADD`, `SUB`, `MUL`, `ADD-FIXNUM`, and the comparisons handle
two fixnums and two flonums, including the float exception rules of section
5.4 of the design; everything else, including a fixnum result that
overflows, traps to the generic handler. A float exception trap's operation
is the opcode as a fixnum. (Flonum operands cannot overflow these
operations, whose results outside the flonum range are boxed.) `CAR` and
`CDR` accept conses and `NIL`. `SVREF`, `SET-SVREF`, and `SCHAR` check the
type and the index (`INDEX-OUT-OF-BOUNDS`). Type errors trap `TYPE-ERROR`
with the datum and the type class number. `AREF1` and `SET-AREF1` handle a
simple vector inline and other vectors out of line (section 2); they trap
`TYPE-ERROR` with class `VECTOR` for an object that is not a vector or that
reaches a header whose `data` is not an array, `INDEX-OUT-OF-BOUNDS` with
the vector, the index, and its limit, and, for a value that the data vector cannot hold,
`ELEMENT-TYPE-ERROR` with the value and the data vector. A 64-bit integer
element outside the fixnums is read as a new bignum, and a double-float
element outside the flonums as a new boxed double.

Each thread has a mask of the float traps that are enabled, made of the
`FLOAT-TRAP-` bits, with all three set when the thread starts; the
`FLOAT-TRAPS` primitive reads and sets it. A float result that overflows, is
an invalid operation, or divides by zero is, when its bit is clear, the IEEE
result, an infinity or a NaN, instead of a trap. Integer division by zero and
converting an infinity or a NaN to an integer trap whatever the mask, and
underflow and inexact results never trap.

`INDEX-OUT-OF-BOUNDS` passes the object, the index, and a limit: the
object's indices are the integers from 0 below the limit, which counts what
the index counts, such as the bytes of a string for `BYTE-REF`. Of a range
from a start to an end in n elements, the trap blames the start, with limit
n + 1, unless it is an integer from 0 to n; then the end, likewise; and then
the start, with limit end + 1, if the end is less than it. Through a
displaced array, the limit is what the arrays it reaches leave of it. Word
indices of an object with a header (section 10) start at 1, not 0.

`OBJECT-REF`, `OBJECT-SET`, and their `-X` forms trap `INDEX-OUT-OF-BOUNDS`
with the object, the word number, and limit 0 when the object has no header,
such as a cons or a fixnum, and, in the `-X` forms, with the object's size in
words as the limit when the word number is not a fixnum. They do not check
that the word is one of the object's, except when the environment variable
`MISER_GC_VERIFY` is set: then a word number outside 1 to the size less 1
traps likewise. `HEADER-INFO` traps `TYPE-ERROR` with class `HEADERED` for
an object without a header.

## 7. Primitives

`CALL-PRIM p first n` calls C primitive `p` with the `n` registers starting
at `first`, and stores its result in `acc`. A primitive may allocate, but it
never calls Lisp, except that a foreign function that `FOREIGN-CALL` calls
can call back into it (section 11). `WRITE-BYTES`, `READ-BYTES`, and the `OS-` primitives return a
negative error code when the system fails them (section 9), and
`EXIT` uses the low 8 bits of its code. `SAVE-IMAGE` exits with status 0
once the image is written, and returns -1 if it cannot be; `WRITE-IMAGE`
returns 0 or the error code instead (section 8).
`FILL-VECTOR` and `REPLACE-VECTOR` work on data vectors, whose ranges they
check as `AREF1` checks an index. `REPLACE-BYTES` copies bytes into a u8-vector,
from another or from the UTF-8 encoding of a string, as `memmove` does, with
the source's range in bytes. `REPLACE-VECTOR` copies between vectors of
any kinds, element by element unless the kinds are the same, and a copy
within one vector behaves as if through a temporary vector. Either may
store part of a range before it traps `ELEMENT-TYPE-ERROR`, except that a
string is changed only after every character to be stored in it is
checked.

## 8. Images

A world file, `.mir` by convention, holds an image. It starts with
`IMAGE-HEADER-WORDS` little-endian words, whose fields are listed in
`*image-header*`. The object segment is mapped at the
preferred base, and the cons segment at the preferred base plus
`conses-offset`. The preferred base and the object segment's file offset are
multiples of `SEGMENT-ALIGNMENT`. Both segments share one mapping, so the cons
segment need only start on a fresh `CARD-BYTES` boundary.
Tagged words in the segments and the roots are valid
when the image is mapped at the preferred base; if it is mapped elsewhere,
the loader adds the difference to every word that `layout.lisp` marks as
tagged (or weak) and that points into the image.

The object-start table has one little-endian `u32` per `CARD-BYTES` of the
object segment: the number of words from the start of the card back to the
header of the object covering it, 0 if an object starts there. The cons
segment needs no table.

The loader refuses an image whose sections do not lie within the file, or
whose NIL and T are not symbols in its object segment. When it relocates
the image, which reads every object, it first checks the objects'
structure: that they fill the object segment exactly, with lengths that
fit them, that the object-start table agrees with them, and that every word
that holds a value, and every root, is an immediate or points to the start
of an object of the image or to a cons of its cons segment. At the
preferred base it reads only what it uses, and a collection stops the VM
if a table entry or an object that it uses is out of range. `RUN-WORLD`
and `--relayout` check the structure of the whole image first. A world is
code that the VM trusts: these checks reject a damaged file, not one made
to misbehave.

The cold section holds byte records that objects refer to by their offset
in it, such as a template's `debug-info`. A record's encoding says where it
ends. The VM maps the cold section when it loads the image, and copies it
into the images it saves. `COLD-BYTES` copies a range of it into a new
`u8-vector`, for Lisp to read records with.

At startup the VM loads the image, sets up the main thread, and calls root
`INITIAL-FUNCTION` with no arguments from its base frame. It opens the file
once, and finds, reads, and maps the image only through that descriptor, so
that a file renamed over it meanwhile cannot mix two images.

**The ABI fingerprint.** The header's `abi` field is the fingerprint of the
VM the image is for, `MISER_ABI_FINGERPRINT` in `src/vm/abi.h`:
`tools/gen-headers.lisp` writes it as the 64-bit FNV-1a hash of the
`layout.h` and `opcodes.h` that it generates, so it changes whenever an
opcode, primitive, trap, root, object layout, or header field does. Genesis
reads it from `abi.h`, and the VM writes its own into the images it saves.
The loader refuses an image with another fingerprint, naming both, rather
than run code whose numbers mean something else to it; a VM rebuilt without
such a change still loads the worlds of the one before.

**Programs.** A program file is an executable of the VM with an image in
it, which Miser writes at a multiple of `SEGMENT-ALIGNMENT` in the file, so
that the VM maps it
copy-on-write as it maps a world file; the offsets in the image's header are
from its start. A trailer of `PROGRAM-TRAILER-WORDS` little-endian words
follows the image: `PROGRAM-MAGIC`, and the distance in bytes from the start
of the image to the trailer. Where they are depends on
the executable's format, so that the platform's tools can sign and strip the
program (`src/ext/executables.lisp` writes them):

| Format | Where the image and trailer are | Signing and stripping |
|---|---|---|
| PE (Windows) | The overlay after the last section; the file is a multiple of 8 bytes long | Authenticode appends the certificate table right after the trailer. The VM's own certificate table is dropped, and the checksum computed again |
| ELF (Linux) | The 8-byte-aligned SHT_NOTE section `.note.miser`, named `Miser`, with padding after the note header and name to align the image; the trailer ends it | GNU `strip` and `eu-strip` keep notes, but can move the section to another multiple of 8 bytes, and then the VM reads the image into memory rather than map it |
| Mach-O (macOS) | Section `__miser` of segment `__MISER`, which the VM is linked with as a placeholder before `__LINKEDIT`; the trailer ends the section | `__LINKEDIT` and the offsets into it move as the segment grows or shrinks, and the program is signed ad hoc, as Apple's linker signs: a CodeDirectory of SHA-256 hashes of every 4 KB page before the signature, the last one partial. `codesign` can sign it again |
| Other | After the VM, at the end of the file | None |

To find an image in its own file (`OS-EXECUTABLE-PATH`), the VM reads the
file's headers, whatever the platform: a PE's Security data directory, and if
it is set, the trailer just before the certificate table; an ELF's section
headers, for `.note.miser`; a Mach-O's load commands, for `__MISER,__miser`.
Failing that, it looks for a trailer at the end of the file. A program, the
`miser` executable included, takes no options: every argument on the command
line is the program's.

The bare VM, whose file holds no image, takes options, a world's name, and
the program's arguments. A name that names no file and whose last component
has no extension stands for the name with `.mir` added, if that names a
file. Its options are `--version` and `--control-stack-size MEGABYTES`;
without a name it exits with status 1. With `--relayout PROFILE OUTPUT`, it
loads the world and saves it to `OUTPUT` without running it, laid out by
`PROFILE` (below). The VM tells a world by
`IMAGE-MAGIC`, never by its name. `IMAGE-ARGUMENTS` returns the program's
arguments either way. `SHA256` hashes bytes, for the signatures of macOS
programs.

The main thread's control stack is the image header's `control-stack-size`
megabytes, or 224 if it is 0, unless the bare VM's option gives a size.
`WRITE-IMAGE` records the size it is given.

**Running another world.** `RUN-WORLD` checks that a world file holds an
image that this VM can load: its magic, its ABI fingerprint, its sections,
and the structure of its objects, in a mapping of its own. If it does, no
other thread is listed, and no foreign function that called Lisp is still
running, it ends the running world, keeping the file open: `vm_call`
returns to `main`, which frees the main thread, the heap, and the image,
starts the VM afresh, and loads the new world from that descriptor as at
startup, with the command line the VM's name, the world's file, and the
arguments that `RUN-WORLD` was given, and with the control stack that it
was given or that the new world records. Descriptors that the old world
opened stay open.

**Saving.** `SAVE-IMAGE` writes the objects reachable from the roots, with
its function as root `INITIAL-FUNCTION`, to a world file. It lays them out
at the loaded image's preferred base (genesis's, `#x1000000000`, without an
image): objects in the object segment and conses in the cons segment, each
in the order a breadth-first traversal finds them, which starts from the
roots in order and visits the words of each object and cons in order,
objects before conses. The traversal treats weak objects as a collection
does (section 6.3 of the design): an object that only weak objects refer to
is not saved, and their entries for it are cleared. A symbol is saved with
its global value and without a thread-local index (section 10); a foreign
pointer's address is saved as 0; and a template's `u8-vector` debug-info
record is appended to the cold section, and its offset there replaces it.
The image therefore depends only on the objects, not on their addresses,
and two saves of the same heap give the same bytes. The saver writes the
file under a temporary name and then renames it, and does not change the
heap, so a failed save leaves no partial image and the program can go on.
`GC` with `FULL` true traces the image's objects as it does the heap's,
instead of treating them as live, so weak objects lose their entries for
image objects that nothing else refers to, and a save that follows leaves
those objects out. Their memory is not reused, and they lose their
references to the heap, which the collection may free.
`WEAKEN-FROM-ROOTS` first marks only what the roots reach, with its argument
in place of root `INITIAL-FUNCTION`, as the next save will, and clears what
weak vectors hold of the rest, though the threads' stacks refer to it, and
then collects as `GC` with `FULL` true does; weak pointers keep their
objects, so no finalizer runs early. Stripping uses it so that what only the
program saving a world refers to does not stay in the world's packages.
`WRITE-IMAGE` writes the same file and returns 0, or the system's error code
(section 9), instead of exiting. With flag `IMAGE-OMIT-COLD`, it writes an
empty cold section, and every template's `debug-info` as `NIL`; offsets into
the cold section that Lisp keeps elsewhere are not changed, and
`COLD-BYTES` returns `NIL` for them.

**Profiles.** A VM compiled with `MISER_PROFILE_IMAGE` defined (`make
build/miser-profile-vm`) records, when the environment variable
`MISER_PROFILE_IMAGE` names a file and the image is at its preferred base,
which objects of the image the program reads, as the VM finds them from
values, and which words of it the program writes, through the write
barrier or otherwise, and writes them to that file when the program exits:
three words, the magic `MISERPRF`, the image's span, and a hash of the
image as loaded, then a bit per word of the image for the objects read, set
at their first words, and a bit per word for the words written. Saving with
a profile of the loaded image, as `--relayout` does, lays out in each
segment the objects that the session wrote, then those it only read, then
the others, each group in breadth-first order; the hash keeps a profile from
laying out another image. On Linux, the release build records the session
that measures the REPL's memory (design section 11), so that an idle REPL
touches few pages of the release world.

**The relocation counter.** Objects keep their addresses for the life of a
process, but they have new ones in a saved image, and when the loader
relocates an image. `RELOCATION-COUNTER` returns a fixnum that changes in
both cases: root `RELOCATION-COUNTER` (0 from genesis), plus 1 if the loader
relocated the image. A saved image's root is the loaded image's plus 2, so a
process never sees a value recorded before the save, and the saved bytes do
not depend on relocation. An address-based hash table records the counter
when it hashes its keys, and rehashes them on first use after the counter
changes. So that saving stays deterministic, such a table keeps its entries
in an order that does not depend on addresses, such as insertion order, and
drops its address-derived index before a save.

## 9. The system interface

The `OS-` primitives, with `READ-BYTES` and `WRITE-BYTES`, are the Lisp
runtime's whole interface to the operating system; `*primitives*` lists
their arguments and results. They share these conventions.

**Errors.** A primitive that the system fails returns a negative fixnum:
the platform's error number (`errno`, or `GetLastError` on Windows),
negated. `OS-ERROR-MESSAGE` returns the system's description of such a
code. The numbers differ between platforms, so Lisp reports the message
rather than interpreting the number. Where a missing file is an ordinary
answer, the answer is `NIL` instead: `OS-STAT` and `OS-LIST-DIRECTORY` of a
name that does not exist, `OS-SPAWN` of a program that does not, and `OS-OPEN` when its `OPEN-NIL-IF-MISSING` or
`OPEN-NIL-IF-EXISTS` flag applies.

**Strings.** Paths, environment variables, and command-line arguments pass
as the UTF-8 bytes of a string; a string with a zero character in it names
nothing, and fails. Bytes from the system that are not UTF-8, such as a
POSIX file name in another encoding, come back with each invalid byte b as
the character U+DC00 + b, which goes back to the system as the byte b, so
every name round trips. On Windows, strings are converted to UTF-16 and
back as WTF-8, so a name with a lone surrogate comes back with it as a
character and round trips too, and paths are passed on as they are, so drive letters, UNC paths
(`\\server\share\file`), and both slashes mean what Windows says they do.
Directory names come back as the system gives them, without a trailing
separator except at a root; `OS-TRUENAME` never returns a `\\?\` name.
`OS-LIST-DIRECTORY` returns the names in a directory, other than `.` and
`..`, in no particular order. `OS-COMMAND-LINE` starts with the program's
name, and `OS-EXECUTABLE-PATH` is the absolute name of the VM's own file.
`OS-DELETE-TREE` deletes a directory and everything in it without
following links: a symbolic link, or on Windows a junction or another
reparse point that stands for a name, is deleted itself, and the
directory named must not be one. `OS-SETENV` sets or removes an
environment variable of the VM's process, whose id `OS-PROCESS-ID`
returns. `OS-MAKE-EXECUTABLE` lets a file run as a program: on POSIX it allows
execution wherever reading is allowed, and on Windows, which runs a file
for its name, it only checks that the file exists. One world runs on every platform, so Lisp computes its features from
`OS-MACHINE-INFO`: the system is `"linux"`, `"darwin"`, `"windows"`, or
another kernel's name in lowercase, and the architecture is `"x86-64"`,
`"arm64"`, or the machine's own name for itself.

**Descriptors.** A descriptor is a fixnum: 0, 1, and 2 are standard input,
output, and error, and `OS-OPEN` returns the lowest free one above them. On
Windows, a console is read and written in UTF-16 and anything else as
bytes (section 12.1 of the design), so the bytes are UTF-8 either way.
`OS-OPEN` takes the logical or of `OPEN-` flags. Common Lisp's `open` maps
onto them like this; Lisp signals the errors and does `:rename` and
`:rename-and-delete` itself, with `OS-RENAME-FILE`, before opening. It
supersedes an existing regular file by writing a new file beside it, made
with `CREATE` + `EXCLUSIVE`, which `OS-REPLACE-FILE` puts in its place when
the stream is closed; it truncates any other file. Output to an appended
file starts at its end, but `file-position` can move it.

| `open` argument | Flags |
|---|---|
| `:direction` `:input`, `:output`, `:io` | `INPUT`, `OUTPUT`, `INPUT` + `OUTPUT` |
| `:if-does-not-exist` `:create`, `nil` | `CREATE`, `NIL-IF-MISSING` |
| `:if-exists` `:error`, `nil` | `EXCLUSIVE`, `EXCLUSIVE` + `NIL-IF-EXISTS` (with `CREATE`) |
| `:if-exists` `:supersede`, `:new-version` | a new file, or `TRUNCATE` |
| `:if-exists` `:append`, `:overwrite` | none |

**Processes.** `OS-SPAWN` runs a program with arguments, or a command
with the system's shell: `/bin/sh -c`, or on Windows `cmd.exe /d /s /c`
with the command in quotes, which runs it as it is. With its search
argument true, a program whose name has no directory is looked for as the
system looks for programs: in the VM's `PATH` on POSIX, where a file that
is not a program the system knows is run by `/bin/sh`, and on Windows
where `CreateProcess` looks, adding `.exe`; otherwise the name is the
file's. `OS-SPAWN` returns `NIL` if there is no such program. The process
gets the VM's environment, or a whole environment of `NAME=VALUE`
strings. On Windows, the arguments are quoted so that a program that
parses its command line as the C runtime does, or as
`CommandLineToArgvW` does, gets them back unchanged. The process
inherits its three standard streams and no other descriptor or handle of
the VM's. Each of the
process's standard streams is the VM's (`NIL`), a new pipe (`T`) whose
other end is a new descriptor of the VM's, the file of an open descriptor,
or the null device (`SPAWN-NULL`), and its error stream can go where its
output goes (`SPAWN-OUTPUT`). A program that cannot be run is an error of
`OS-SPAWN`'s own. `OS-WAIT` returns a process's exit status once, which
releases the process, so Lisp waits for every process it starts. The status
is the exit code, or 256 plus the number of the signal that ended the
process; a Windows process that `OS-KILL` ends exits with that status too.
Signal numbers are the ones every POSIX system shares, such as 9 for
`SIGKILL` and 15 for `SIGTERM`.

**Sockets.** A socket is a descriptor, which `READ-BYTES`, `WRITE-BYTES`,
and `OS-CLOSE` work on like any other. The primitives follow the BSD
socket interface: a client makes a socket with `OS-SOCKET` and connects it
with `OS-CONNECT`; a server binds one with `OS-BIND`, after setting
`SOCKET-REUSE-ADDRESS` with `OS-SOCKET-OPTION` if it wants to, listens with
`OS-LISTEN`, and takes connections with `OS-ACCEPT`; and a UDP socket sends
and receives datagrams with `OS-SEND-TO` and `OS-RECEIVE-FROM`, or, once
connected, with `WRITE-BYTES` and `READ-BYTES`. An address is a `u8-vector`
of 4 bytes for IPv4 or 16 for IPv6, in network order, with a port number.
`OS-LOOKUP` finds the addresses of a host's name, or of an address written
as text, such as `127.0.0.1` or `::1`. `OS-POLL` waits until any of
several descriptors has input, so that one thread can serve many sockets;
on Windows it takes only sockets. On Windows, Ctrl-C ends an `OS-POLL` but
not a read from a socket, so code that must stay interruptible polls first.

**Time.** `OS-UNIVERSAL-TIME` and the write date of `OS-STAT` are universal
times. `OS-REAL-TIME` and `OS-RUN-TIME` count microseconds, so
`internal-time-units-per-second` is 1000000. `OS-LOCAL-TIME-ZONE` gives the
local time zone at a universal time, as the seconds that local time was
behind UTC, counting daylight saving time, and whether daylight saving time
was in effect. Common Lisp's time zone does not count daylight saving time,
so it is those seconds plus 3600 if daylight saving time was in effect,
divided by 3600.

**Interrupts.** Ctrl-C (`SIGINT` on POSIX; Ctrl-C or Ctrl-Break at a
Windows console) sets the main thread's pending interrupt, which its next
safepoint takes (section 6), with the argument `T` to tell the `INTERRUPT`
trap that Ctrl-C caused it. It also ends a wait in the system: a
`READ-BYTES`, `OS-ACCEPT`, or `OS-RECEIVE-FROM` that has received nothing, and
an `OS-WAIT` or `OS-POLL` that is waiting, returns `NIL`, and `OS-SLEEP`
returns early. Other signals can do the same, so after the safepoint Lisp
tries again, and sleeps again until its deadline.

## 10. Threads

**Special variables.** Each thread has its own bindings of special
variables. The first `BIND` of a symbol gives it a *thread-local index*,
which it keeps in bits 32 to 47 of its info field (`TLS-INDEX-SHIFT`), above
its name hash. Every thread has a slot for each index, which holds its
innermost binding of the symbol, or `NO-BINDING-MARKER` if it has none. A
symbol's `value` slot holds its global value, which a thread without a
binding of it sees. `LDA-SPECIAL` and `STA-SPECIAL` use the thread's binding
if there is one and the global value otherwise, and `BIND` and `UNBIND`
change only the thread's slot, so the binding stack holds each symbol with
the thread's previous value for it. Lisp code that reads or sets the value
of a symbol it is given, such as `symbol-value`, `set`, `boundp`, and
`makunbound`, uses the primitives `SYMBOL-VALUE` and `SET-SYMBOL-VALUE`,
which follow the same rule; `OBJECT-REF` of the `value` slot gives the
global value. There are 65535 indices, and when they run out, `BIND` traps
`SPECIAL-VARIABLES-EXHAUSTED`, whose handler must not return. A saved image
keeps only global values, and its symbols have no indices.

**Threads.** `MAKE-THREAD` starts a native thread that calls a function. It
has its own stacks, allocation regions, and bindings, and shares the heap
and global values. `--control-stack-size` sets the usable register stack
size in MB for every thread, including the initial thread; it does not
change the binding or control stack. Thread ids are fixnums, which
`CURRENT-THREAD` returns.
`JOIN-THREAD` waits for a thread to end and releases it, and every thread
must be joined. Lisp records a thread's values and conditions itself, with
a function that wraps the one the thread runs. `EXIT`, or a trap that has
no handler, ends the program in any thread. `INTERRUPT-THREAD` makes a
thread take the `INTERRUPT` trap at its next safepoint outside cleanups
(section 5), as Ctrl-C does for the main thread, so Lisp keeps a queue of
functions for the handler to run. One trap can stand for several
interrupts; its argument is `T` if a Ctrl-C was among them, and `NIL` if
not.

**Stopping the world.** A collection, an image save, and giving a symbol a
thread-local index need the other threads to stand still. The thread that
stops the world stops each thread that runs Lisp at its next safepoint: a
backward jump, a function entry, or an allocation that takes a new hole or
block. It does not wait for threads that are *safe*, blocked in the system
in a primitive such as `READ-BYTES`, `OS-SLEEP`, `OS-WAIT`, `OS-ACCEPT`,
`OS-POLL`, `PARK`, or `JOIN-THREAD`. A safe thread has saved its registers
and touches no Lisp object, and when the system returns, it waits while the
world is stopped. A primitive that runs long in C without blocking delays
the other threads' collections.

**Waiting.** `PARK` waits while a word of an object holds a given value, and
`UNPARK` wakes the threads that wait for that word, as futexes do. A thread
parks in one of a fixed number of buckets, chosen by the word's address, so
that no system object belongs to a Lisp object. An interrupt ends a `PARK`
outside cleanups, and `PARK` can return for no reason, so Lisp waits in a
loop that tests its condition. `OS-SLEEP` waits in a bucket too, so that
an interrupt ends it as it ends a `PARK`, and Lisp sleeps again until its
deadline once the interrupt is handled. Mutexes,
condition variables, semaphores, and joins with timeouts are written in
Lisp with `PARK`, `UNPARK`, and compare-and-swap. A mutex is a word that
holds `NIL` or its owner: a thread takes it with compare-and-swap, parks
while another thread holds it, and unparks it when it lets it go. A
condition variable is a counter: a waiter reads it, releases the mutex,
parks while the counter keeps the value it read, and takes the mutex again,
and a notifier increments the counter and unparks it.

**Atomic operations.** `COMPARE-AND-SWAP` sets a word of an object if it
holds a given value, and `CAS-SYMBOL-VALUE` does the same to a symbol's
value as `SYMBOL-VALUE` finds it. Both return the word's previous value,
which is the given one if the word was set. `ATOMIC-ADD` adds to a fixnum
word, wrapping around, and `MEMORY-BARRIER` orders every memory access
before it before every one after it. These cover `compare-and-swap` on
`car`, `cdr`, `svref`, `symbol-value`, and the slots of structures and
standard instances, and `atomic-incf` and `atomic-decf` (section 9 of the
design). `COMPARE-AND-SWAP` and `ATOMIC-ADD` change only a word that the
collector traces as a value and that the VM does not rely on: not a word of
a string, a string buffer, a template, or an exit point, nor a closure's
template. Another word traps `INDEX-OUT-OF-BOUNDS` with limit 0. The VM
reads and writes the words of objects that hold values, and their headers,
as relaxed atomic accesses, so a read of a word that another thread changes
at the same time sees a whole value, the old one or the new one; but nothing
orders it with other accesses, so a thread that must see what another did
before it changed a word synchronizes with it, through a mutex,
compare-and-swap, `ATOMIC-ADD`, or `PARK`. The read-modify-write operations
are sequentially consistent. The bytes of strings and of specialized vectors
are not accessed atomically, and threads that change them while others read
them must synchronize.

## 11. Foreign functions

**Libraries.** `FOREIGN-LIBRARY-OPEN` opens a shared library by the name the
system's loader looks for, or, given `NIL`, the program itself with the
libraries it was linked with, and returns a foreign pointer to it, or a
string that says why it cannot. `FOREIGN-LIBRARY-SYMBOL` returns a foreign
pointer to a symbol of a library, or `NIL`. A fully static build opens no
libraries (section 12.3 of the design). A Windows program does not export
the C library, whose functions are in `ucrtbase.dll`.

**Foreign pointers and memory.** A foreign pointer holds an address, which
an image saves as 0 (section 8). `FOREIGN-REF` and `FOREIGN-SET` read and
write a value of a foreign type at a byte offset from a foreign pointer, as
the elements of specialized vectors are read and written. The integer
types are those of the integer vectors, in the same order, `FLOAT` and
`DOUBLE` are those of the float vectors, and `POINTER` is an address, which
Lisp sees as a new foreign pointer. Memory is read and written in the
platform's byte order, little-endian, at any alignment. A value that its
type cannot hold traps `FOREIGN-VALUE-ERROR`, and so does reading or writing
through a foreign pointer whose address is 0. `FOREIGN-ALLOC` and
`FOREIGN-FREE` give out and take back foreign memory, as `malloc` and `free`
do.

**Lisp data.** `VECTOR-DATA-POINTER` returns a foreign pointer to the
elements of a specialized vector, or to the UTF-8 bytes of a string, which
end with a zero byte. The address is valid while Lisp keeps the vector
live, since the collector does not move objects, except that a string's
bytes move when Lisp stores a character whose encoding is longer or
shorter than that of the one it replaces. The vector is also marked pinned,
which a collector that moved objects would honor, and it stays so, since
nothing counts its users. Foreign code must not change a string's bytes.

**Calls.** `FOREIGN-CALL` calls a foreign function with a simple vector of
arguments, as a signature says: a u8-vector of the foreign type of the
result, or `VOID`, and then those of the arguments. An integer argument must
be in its type's range, and passes extended to 64 bits as its type says; an
integer result is taken from as many low bytes as its type has, and
extended the same way. A thread in a foreign call is safe (section 10), so
the call may block or run long without delaying collections, and the
foreign code must touch no Lisp object except the data that
`VECTOR-DATA-POINTER` gave it. Variadic functions and structures passed by
value cannot be called.

A VM with libffi calls functions of any signature. One built without it,
with `MISER_NO_FFI` defined, as `Makefile` does unless `FFI=1` and
`build.bat` always does, calls through a table of signatures, whose
arguments are up to six integers or pointers, or up to four that mix them
with doubles, and whose result is `VOID`, an integer or a pointer, or a
double. Every supported ABI passes an integer of up to 64 bits, extended as
its type says, or a pointer, as it passes a 64-bit integer, so those share
the table's entries. Another signature, such as one with a `FLOAT`, traps
`UNSUPPORTED-FOREIGN-TYPE`.

**Callbacks.** With libffi, `FOREIGN-CALLBACK` returns a foreign pointer to
a new foreign function of a signature, which calls a Lisp function with its
arguments converted as `FOREIGN-REF` converts them, and returns the Lisp
function's value converted as `FOREIGN-SET` converts it. A callback and its
Lisp function last as long as the VM. A callback may be called only on a
thread in a foreign call, by the function that `FOREIGN-CALL` called or by
those it calls. It runs as `vm_call` does, on the frames of the code that
called `FOREIGN-CALL`, which it leaves as they were. An exit cannot leave a
callback: a throw or a return to code outside it traps `INVALID-EXIT`, so
Lisp handles its conditions inside the callback. `EXIT` in a callback ends
the program, and so does a value that does not fit the callback's result
type. Without libffi, `FOREIGN-CALLBACK` returns `NIL`.
