# The Miser manual

This is the manual for using Miser. It is short on purpose: every exported
function, macro, and variable has a docstring, so `(describe 'name)` and
`(documentation 'name 'function)` give the details. `(describe (find-package
"MISER-EXT"))` lists a package's exports.

## 1. Running Miser

```
miser [OPTION...] [FILE [ARGUMENT...]]
```

`miser` is one file, which holds the VM and Miser's default world, and every
argument goes to that world. With no arguments, it runs the REPL, which reads
forms from standard input, evaluates them, and prints their values. It
prompts only when standard input is a terminal.

FILE is a Lisp source file, a tape (section 3), or a world, told apart by its
contents, not its name. Miser loads a source file or a tape and exits; a
world runs in place of the default one, with the ARGUMENTs. A first line of a
source file that starts with `#!` is skipped, so a script can start with
`#!/usr/bin/env miser`.

| Option | Meaning |
|---|---|
| `-e FORM`, `--eval FORM` | Evaluate FORM. |
| `-l FILE`, `--load FILE` | Load FILE, a source file or a tape. |
| `-i`, `--interactive` | Run the REPL after the other options and FILE. |
| `-h`, `--help` | Print usage and exit. |
| `--version` | Print the version and exit. |
| `--` | End the options, for a FILE whose name starts with `-`. |

Options come before FILE, and everything after FILE is the program's. `-e`
and `-l` can be repeated, and run in order, before FILE. Without FILE, Miser
runs them and exits, unless `-i` is given.

**Errors and exit status.** A session that runs the REPL, one without FILE,
`-e`, or `-l`, or with `-i`, has the debugger. Otherwise an unhandled error
prints a backtrace on standard error and exits with status 1. Miser exits
with status 0 when it is done, 1 after a mistake on the command line or an
unhandled error, the status given to `miser-sys:exit`, or 70 when it gives
up: when errors nest too deeply for the debugger to report them, or when an
error happens where nothing can handle it, as while Miser starts.

**Preloading.** A session that runs the REPL first loads the file, source or
tape, that the environment variable `MISER_PRELOAD` names, and says so on
standard error; if there is no such file, it warns and goes on. Other runs
never load it, nor do saved worlds and executables with their own toplevel.
Miser reads no init file.

**Environment variables.** Miser reads `MISER_PRELOAD`; `HOME`, or else
`USERPROFILE`, for `user-homedir-pathname`; and on Unix, `PATH`, to find its
own executable when it was started by a name without a directory. Setting
`MISER_GC_VERBOSE` prints a line on standard error for each garbage
collection; its format may change. Other `MISER_` variables are for
debugging Miser itself and may change or go away.

**Arguments.** `miser-sys:*command-line*` is the whole command line,
starting with the program; programs should not change it.
`(miser-sys:program-arguments)` returns the
program's arguments: those after FILE, or none without FILE. A world or
executable with its own toplevel gets all of its arguments.

**Modules.** `require` of a module without pathnames calls the functions of
`miser-ext:*module-provider-functions*` with its name until one returns true.
The one there to begin with loads `NAME.tape`, or else `NAME.lisp`, with the
name in lowercase, from the first directory of `miser-ext:*module-directories*`
that has either. That list starts with the directory `modules/` next to the
running executable, if there is one, and programs can add their own.

**Versions.** `miser --version` prints `miser` and the version, which
`lisp-implementation-version` returns. A release reports
*major*.*minor*.*patch*, such as `0.1.0`, or for a prerelease that, a hyphen,
and a label, such as `0.1.0-rc1`. A development build reports `dev`, or the
version that its build was given (see the README), such as `dev+1a2b3c4`
for a zip that CI built from a commit. `lisp-implementation-type` returns
`"Miser"`, `software-type` the operating system, as `"Windows"`, `"Linux"`,
`"Darwin"`, `"Freebsd"`, `"Netbsd"`, or `"Openbsd"`, and `machine-type` the
architecture, as `"X86-64"` or `"ARM64"`.

The bare VM, `miser-vm`, takes `--control-stack-size MEGABYTES` and the name
of a world file, and passes the arguments after it to that world: run with
`miser.mir`, it takes the command line above. `miser-vm --version` prints the
version too.

## 2. What Miser provides

### Common Lisp

Miser implements ANSI Common Lisp. [ansi.md](ansi.md) gives its results on
the ANSI test suite, its few deliberate deviations, and its known issues.
Strings are Unicode, stored as UTF-8, and `char-code-limit` is 1114112. There
is no interpreter: `eval` compiles. Fixnums are 62 bits, and `sxhash`
returns a nonnegative fixnum. The features include `:miser`, `:ansi-cl`,
`:common-lisp`, `:64-bit`, `:little-endian`, `:ieee-floating-point`,
`:package-local-nicknames`, `:unicode`, the architecture (`:x86-64` or
`:arm64`), and the system: `:win32` and `:windows`; `:unix` and `:linux`; or
`:unix`, `:bsd`, and `:darwin`, `:freebsd`, `:netbsd`, or `:openbsd`.

**Files.** `rename-file` replaces a file that has the new name.
`file-write-date` returns `nil` for a file that doesn't exist. `probe-file`
and `truename` resolve symbolic links, and return a directory in the form of
a directory, with no name or type, as `directory` does too; `directory` of a
pattern whose name and type are both `:wild` includes the subdirectories.
With `:resolve-symlinks nil`, `directory` returns the pathnames it found,
without resolving symbolic links. With `*default-pathname-defaults*` bound to
`#p""`, `(truename #p"./")` is the process's current directory.

### Extension packages

These packages are locked. Each exported function, macro, variable, and class
has a docstring with the details; this section gives what a program most
often needs to know.

**`MISER-EXT`**, general extensions:

| Topic | Exports |
|---|---|
| Tapes | `concatenate-tapes`, `invalid-tape`, `abi-fingerprint` |
| Garbage collection | `gc`, `get-bytes-consed`, `finalize`, `cancel-finalization` |
| Weak objects | `weak-pointer`, `make-weak-pointer`, `weak-pointer-p`, `weak-pointer-value`, `weak-vector`, `make-weak-vector`, `weak-vector-p`, `weak-vector-ref`, `weak-vector-length` |
| Hash tables | `define-hash-table-test`, `hash-table-weakness`, `hash-table-synchronized-p`, `with-locked-hash-table`; `make-hash-table` also takes `:weakness`, `:synchronized`, and `:hash-function` |
| Packages | `lock-package`, `unlock-package`, `package-locked-p`, `without-package-locks`, `with-unlocked-packages`, `package-locked-error`, `package-locked-error-operation`, `package-locked-error-name`, `add-package-local-nickname`, `remove-package-local-nickname`, `package-local-nicknames`, `package-locally-nicknamed-by-list` |
| Floats | `single-float-positive-infinity`, `single-float-negative-infinity`, `double-float-positive-infinity`, `double-float-negative-infinity`, `float-infinity-p`, `float-nan-p`, `single-float-bits`, `double-float-bits`, `make-single-float`, `make-double-float`, `get-floating-point-modes`, `set-floating-point-modes`, `with-float-traps-masked` |
| Debugging | `*invoke-debugger-hook*`, `disable-debugger`, `enable-debugger`, `backtrace`, `function-lambda-list`, `definition-source` |
| Time limits | `with-timeout`, `timeout`, `timeout-seconds` |
| Modules | `*module-provider-functions*`, `*module-directories*` (section 1) |
| Conditions | `simple-program-error`, `simple-control-error`, `simple-storage-condition`, `simple-package-error`, `simple-stream-error`, `simple-file-error`, `simple-reader-error`; `stream-encoding-error` and `stream-encoding-error-code`, `stream-decoding-error` and `stream-decoding-error-octets`, which a stream's external format signals unless it has a `:replacement` |

- `(gc :full t)` collects the saved world's image as well as what the
  program allocated since it started. `get-bytes-consed` returns the bytes
  allocated since the program started, a count that only grows.
- `(finalize object function :dont-save t)` registers a finalizer that a
  saved world doesn't keep. A finalizer must not refer to its object.
- `make-hash-table`'s `:weakness` is `nil`, `:key`, `:value`,
  `:key-and-value`, which keeps an entry while both its key and its value
  live, or `:key-or-value`, which keeps it while either does.
- `weak-pointer-value` returns the object and `t`, or `nil` and `nil` once
  the object is dead. A dead element of a weak vector reads as `nil`. Weak
  pointers and weak vectors have their own types and built-in classes,
  `weak-pointer` and `weak-vector`; a weak vector is not a vector.
- `single-float-bits` returns the bits of a single-float as a signed 32-bit
  integer, and `make-single-float` takes one. `double-float-bits` returns a
  signed 64-bit integer, and `make-double-float` takes the high 32 bits as a
  signed integer and the low 32 bits as an unsigned one.
- Floating-point traps are per thread, and a new thread or world starts with
  `:overflow`, `:invalid`, and `:divide-by-zero` enabled. `(get-floating-point-modes)`
  returns `(:traps traps :rounding-mode :nearest)`, which
  `set-floating-point-modes` accepts: `:traps` replaces the enabled traps,
  and `:rounding-mode` must be `:nearest`, the only rounding there is.
  `with-float-traps-masked` also accepts `:underflow`, `:inexact`, and
  `:denormalized-operand`, which are always masked.
- `(concatenate-tapes output inputs :if-exists :supersede)` passes
  `:if-exists` to `open`; it is `:error` by default.
- `(backtrace :count 20 :stream *debug-io*)` prints the innermost frames of
  the stack, which are those that called it, or those that entered the
  debugger. What it prints is for people to read, and may change.

**`MISER-SYS`**, the operating system:

| Topic | Exports |
|---|---|
| The command line | `*command-line*`, `program-arguments` |
| The environment | `getenv`, and `(setf getenv)`, where `nil` removes the variable |
| The process | `getpid`, `executable-pathname`, `current-directory` and `(setf current-directory)`, `exit`, `*init-hooks*`, `*exit-hooks*` |
| File names | `native-namestring`, `parse-native-namestring`, `delete-directory` |
| Other programs | `run-program`, `process`, `processp`, `process-pid`, `process-status`, `process-exit-code`, `process-wait`, `process-alive-p`, `process-kill`, `process-input`, `process-output`, `process-error`, `process-close`, `program-not-found` |
| Interrupts | `interactive-interrupt` (Ctrl-C), `control-stack-exhausted`, `without-interrupts`, `with-interrupts`, `allow-with-interrupts`, `with-local-interrupts` |

`(current-directory)` returns the process's current directory as an
absolute directory pathname, and `(setf (current-directory) directory)`
changes it, but not `*default-pathname-defaults*`, which is the current
directory when Miser starts and which Lisp merges pathnames with before
the system sees them. `executable-pathname` is the file the process runs:
`miser`, `miser-vm`, or a saved executable.

`(native-namestring pathname &key as-file)` returns the system's name for
a file, with `\` between directories on Windows; with `as-file`, a
directory's name has no final separator. `(parse-native-namestring name
&optional host defaults &key start end junk-allowed as-directory)` reads one
back: no character in it is a wildcard or an escape. `(delete-directory
pathspec &key recursive)` deletes a directory, which must be empty unless
`recursive` is true. A recursive delete never follows links: a symbolic link
in the tree, or on Windows a junction, is deleted itself, and the directory
itself must not be a link.

`(run-program command &key search directory environment input output error
if-input-does-not-exist if-output-exists if-error-exists wait element-type
external-format)` starts a program and returns a `process`. `command` is a
list of the program and its argument strings, or a string for the system's
shell (`/bin/sh -c`, or `cmd.exe /d /s /c` on Windows). A program whose name
has no directory is looked for in `PATH` (and with `.exe` on Windows) unless
`search` is false (it is true by default); otherwise it is merged with
`*default-pathname-defaults*`. A program that doesn't exist signals
`program-not-found`, a `file-error`. `directory` is where the program runs,
and `environment`, if given, is its whole environment, a list of
`"NAME=VALUE"` strings. On Windows, arguments are quoted so that the program
gets them back as given.

`input`, `output`, and `error` say where the process's standard streams go:

| Value | Meaning |
|---|---|
| `nil` (the default) | The null device |
| `t` | The Lisp process's own standard stream |
| `:stream` | A pipe; `process-input`, `process-output`, or `process-error` returns a Lisp stream of `element-type` (`character` by default) and `external-format` to its other end |
| A pathname designator | A file, opened as `open` would with `if-input-does-not-exist` (`:error`), `if-output-exists`, or `if-error-exists` (both `:supersede`) |
| A stream | A file stream is passed on as it is; any other stream is copied to or from through a pipe by a thread, and an error while copying, such as output that the external format can't decode, is signaled by `process-wait` |
| `:output` (`error` only) | Wherever the output goes, as does an `error` stream that is the `output` stream, or an `error` file that is the `output` file |

With `wait` true, the default, `run-program` returns once the process has
exited, so `wait` must be false if any stream is `:stream`.
`(process-wait process)` waits for the process to exit, and for any copying
to finish, and returns `process-exit-code`: the exit code, or the number of
the signal that ended the process, or `nil` while it runs.
`process-status` is `:running`, `:exited`, or `:signaled`, and
`process-alive-p` is true while it runs. `(process-kill process &optional
(signal 15))` sends a signal, returning `nil` if the process had already
exited; on Windows, any signal ends the process, which is then `:signaled`.
`process-close` closes the `:stream` streams. A process that has exited is
released when it is asked about or when `run-program` next runs, so the
system keeps none of them for long.

`(exit :code 0 :abort nil :timeout nil)` exits with the status `:code`. It
first unwinds, running `unwind-protect` cleanups, calls the `*exit-hooks*`,
and writes the standard streams' buffered output; with `:abort t` it does
none of that and exits at once. `:timeout` is accepted and ignored.

The hooks are lists of functions of no arguments, which are called in
order, so the one pushed last runs first. Miser needs none of them, so a
program may set them as it likes. When a world starts, Miser sets itself up,
with its threads, its streams, the command line, and `modules/`, and then
calls `*init-hooks*`. `exit` calls `*exit-hooks*`, unless it aborts.
Saving calls `miser-exe:*save-hooks*` (section 3).

**`MISER-EXE`**, saving and running worlds and executables (section 3):
`save-the-world`, `world-pathname`, `world-save-error`, `save-executable`,
`run-world`, `world-run-error`, `define-executable-feature`, and
`*save-hooks*`. Stripping at level 2 and above removes this package from the
saved world.

**`MISER-THREAD`**, threads. Threads are native, and
special bindings are per thread.

| Topic | Exports |
|---|---|
| Threads | `thread`, `threadp`, `make-thread`, `join-thread`, `thread-name`, `thread-alive-p`, `*current-thread*`, `main-thread`, `main-thread-p`, `list-all-threads`, `thread-yield`, `interrupt-thread`, `terminate-thread`, `abort-thread` |
| Errors | `thread-error`, `thread-error-thread`, `join-thread-error`, `join-thread-problem`, `interrupt-thread-error` |
| Mutexes | `mutex`, `mutexp`, `make-mutex`, `mutex-name`, `mutex-owner`, `grab-mutex`, `release-mutex`, `holding-mutex-p`, `with-mutex`, `with-recursive-lock` |
| Condition variables | `waitqueue`, `make-waitqueue`, `waitqueue-name`, `condition-wait`, `condition-notify`, `condition-broadcast` |
| Semaphores | `semaphore`, `semaphorep`, `make-semaphore`, `semaphore-name`, `semaphore-count`, `signal-semaphore`, `wait-on-semaphore`, `try-semaphore` |
| Atomic places | `compare-and-swap`, `atomic-incf`, `atomic-decf` |
| Interrupts | `without-interrupts`, `with-interrupts`, `allow-with-interrupts`, `with-local-interrupts` (the same symbols as in `MISER-SYS`) |

Timeouts are in seconds. `grab-mutex` takes `:waitp`, and `with-mutex`
`:wait-p`. `(compare-and-swap place old new)` stores `new` in `place` if it
holds an object `eq` to `old`, atomically, and returns what `place` held.
`(atomic-incf place delta)` and `(atomic-decf place delta)` add or subtract
the fixnum `delta`, 1 by default, to the fixnum in `place`, atomically,
wrapping around within the fixnums, and return what `place` held. Their
places are `(car x)`, `(cdr x)`, `(first x)`, `(rest x)`, `(svref v i)`,
`(symbol-value s)`, which is the symbol's value in the current thread, and
`(accessor x)` for a structure slot that is not read-only.

**`MISER-MOP`**, the metaobject protocol of *The Art of the Metaobject
Protocol*, all of it, with the Common Lisp symbols that belong to it, such as
`defclass`, `standard-class`, and `typep`. It also exports closer-mop's own
utilities, with closer-mop's meanings, so that closer-mop runs on it
unchanged: `classp`, `ensure-finalized`, `ensure-method`,
`fix-slot-initargs`, `required-args`, `subclassp`,
`warn-on-defmethod-without-generic-function`, and
`compute-effective-method-function`, which returns a function of the generic
function's ordinary arguments.

**`MISER-GRAY`**, Gray streams. A stream class inherits from
`fundamental-stream` and some of `fundamental-input-stream`,
`fundamental-output-stream`, `fundamental-character-stream`,
`fundamental-binary-stream`, `fundamental-character-input-stream`,
`fundamental-character-output-stream`, `fundamental-binary-input-stream`, and
`fundamental-binary-output-stream`, and defines methods on these generic
functions, which the standard stream functions call:

| Generic functions | Lambda list |
|---|---|
| `stream-read-char`, `stream-read-char-no-hang`, `stream-peek-char`, `stream-listen`, `stream-read-line`, `stream-clear-input`, `stream-read-byte`, `stream-line-column`, `stream-start-line-p`, `stream-terpri`, `stream-fresh-line`, `stream-finish-output`, `stream-force-output`, `stream-clear-output`, `stream-line-length` | `(stream)` |
| `stream-unread-char`, `stream-write-char` | `(stream character)` |
| `stream-write-byte` | `(stream integer)` |
| `stream-advance-to-column` | `(stream column)` |
| `stream-write-string` | `(stream string &optional start end)` |
| `stream-read-sequence`, `stream-write-sequence` | `(stream sequence &optional start end)` |
| `stream-file-position` | `(stream &optional position)` |

`close`, `open-stream-p`, `input-stream-p`, `output-stream-p`,
`interactive-stream-p`, and `stream-element-type` are generic functions too.

### Libraries

A release ships ASDF 3.3.7, ported to Miser, as `modules/asdf.tape`, which
`(require "asdf")` loads; it ships no other libraries. `tools/libraries.lisp`
fetches ASDF 3.3.7 and these libraries at pinned commits, applies small ports
where upstream lacks them, and loads them through ASDF:

Alexandria, split-sequence, trivial-features, trivial-gray-streams, Babel,
CL-PPCRE, closer-mop, Acclimation, Concrete-Syntax-Tree, Eclector,
trivial-indent, documentation-utils, float-features, MGL-PAX,
named-readtables, trivial-garbage, and Coalton.

Foreign functions and sockets are not available yet, so libraries that need
them, such as CFFI, don't load.

## 3. Making programs

### Compiled files: tapes

`compile-file` writes a *tape*, `NAME.tape`: compact bytecode about the size
of its source, which loads without the compiler. Given a name without a
type that names no file, `load` loads the newer of `NAME.lisp` and
`NAME.tape`. `load` knows a tape by its first bytes, whatever its type,
and a file of type `tape` must be one.
`(miser-ext:concatenate-tapes "all" '("a.tape" "b.tape"))` joins tapes into
one, which loads as each would in turn; ASDF's `compile-bundle-op` and
`monolithic-compile-bundle-op` use it to make one tape of a system.

A tape loads only in a Miser of the version and the VM that wrote it: its
header names both, and `load` and `concatenate-tapes` signal
`miser-ext:invalid-tape`, a `file-error`, for a tape that another Miser
wrote. Development builds, which share the version `dev`, are told apart only
by their VMs. `(miser-ext:abi-fingerprint)` returns the fingerprint of
Miser's VM, a 64-bit integer, which tapes carry with the version, so that a
program that keeps compiled files can keep each Miser's apart; ASDF names its
cache of compiled files with it, and recompiles a tape that it finds another
Miser wrote. Recompile tapes after upgrading Miser. Worlds are the same: they
run only on the VM that saved them. An executable carries its own VM, so it
runs anywhere its platform does.

### Worlds

A *world*, a `.mir` file, is the saved state of a running Lisp: everything
it has loaded and defined. `(miser-exe:save-the-world "app")` saves
`app.mir`, and the program goes on; with `:exit t` it exits instead, and with
`:toplevel 'main` the world calls `main` when it starts, instead of taking
the command line of section 1. `:control-stack-size` sets the megabytes of
its main thread's control stack, 224 by default. `save-the-world` signals
`world-save-error` if other threads are running, since a world can't keep
them, or if the file can't be written.

Saving calls `miser-exe:*save-hooks*`, in order, which may undo what can't
be saved, such as open files; then Miser leaves out of the world what belongs
to the saving process, and writes it. When the world starts, Miser sets
itself up again and calls `miser-sys:*init-hooks*`, in order. If the
program goes on after saving, Miser sets itself up and calls
`*init-hooks*` then too, to redo what the save hooks undid. `:run-hooks nil`
calls none of the hooks, though Miser still does its own work, and
`:verbose t` reports the world's size, the time taken, and the hooks called.

`(miser-exe:run-world "app" :arguments '("x"))` replaces the running world
with the one in `app.mir`, whose program gets the arguments, and never
returns; `miser app.mir x` does the same from the command line.
`:control-stack-size` overrides the size that the world records. It calls
`miser-sys:*exit-hooks*` first, and signals `world-run-error`, leaving the
program as it was, if other threads are running or the file holds no world
that this Miser can run.

A world with its own toplevel keeps the debugger's state: one saved while
the debugger is disabled, as it is in a script, starts with it disabled.
Call `(miser-ext:enable-debugger)` before saving to save it on.

### Stripping

`:level`, from 0 to 4, strips the world of what a program doesn't need before
it is saved. Each level removes more:

| Level | Removes |
|---|---|
| 0 | Nothing but what is unreachable |
| 1 | Docstrings |
| 2 | Also the compiler (`eval`, `compile`, `compile-file`, and the interactive prompts of restarts, which evaluate what they read; loading tapes still works), the interactive debugger (an unhandled error prints a backtrace and exits with status 1), debug info (and the VM's symbol table in a Linux executable), and `MISER-EXE` itself |
| 3 | Also Miser's internal packages, symbols that nothing refers to, packages left with no symbols of their own, the classes, condition types, and generic functions that nothing refers to but each other, and the methods and pretty-printer entries for classes that nothing else refers to |
| 4 | The same as level 3 so far |

Options override the level: `:keep-documentation`, `:keep-compiler` (also set
by `:keep-eval`), `:keep-debugger`, `:keep-debug-info`, and `:keep-exe` keep a
feature if true and remove it if false, and `:keep-packages`,
`:keep-symbols`, `:keep-functions`, and `:keep-classes`, lists of names or
`t`, keep what the program finds by name at levels 3 and 4, and
`:keep-all-methods` keeps every generic function, method, class, and
condition type.
`:report FILE`
writes a summary of what was removed, and how many symbols each package
keeps; its format may change. `define-executable-feature`, which is
experimental, defines
more features to remove, each with a `:keep-` option of its own. Stripping
anything but debug info and `MISER-EXE` leaves the running Lisp unable to go
on, so `save-the-world` needs `:exit t` then, as in
`(miser-exe:save-the-world "app" :toplevel 'main :level 3 :exit t)`.

Removing the compiler signals `miser-exe:world-save-error` before anything is
saved if a generic function uses a method combination other than the standard
one or a short-form one whose operator is a function, `and`, `or`, or `progn`:
such a combination may need the compiler to compute an effective method when
the generic function is called with arguments it hasn't met. Save with
`:keep-compiler t`, or invoke the `continue` restart to save anyway.

Level 3 keeps what a library holds in its global variables while the program
can reach it, even only to print or document something: a registry of
readtables, for example, keeps the reader macros of each one and whatever they
call, such as a compiler. `:drop-packages`, a list of package names, drops at
levels 3 and 4 the libraries that the program needs only to be built, such as
a build system, a compiler, or a readtable registry: it deletes those packages
and removes the definitions of their symbols, their functions, values,
property lists, and classes. A name that ends in `*` stands for every package
whose name starts with the rest, as in `"ASDF/*"`; locked packages, such as
Miser's own, and `KEYWORD` and `COMMON-LISP-USER` are never dropped. The
program fails if it calls what was dropped, so the report lists the dropped
definitions that the saved program still refers to.

### Executables

`(miser-exe:save-executable "app" :toplevel 'main :level 3)` saves one
executable file, `app.exe` on Windows, that holds the VM and the world
stripped at `:level`, 0 by default, whose program is `main`, or the REPL and
the command line of section 1 without `:toplevel`, and exits. It takes the
same stripping options and `:control-stack-size` as `save-the-world`, and the
program gets every command-line argument. A
"hello, world" executable at level 3 is 1.2 MB on Linux. With `:platform`
naming another platform's bare VM, `miser-vm` from Miser's build, it saves
an executable for that platform instead, with the `.exe` type if that VM has
it. The world goes where the platform's tools leave it alone: in a PE
overlay on Windows, an ELF note on Linux, and a Mach-O segment on macOS.
Executables can be signed like any other program, with `signtool` on
Windows or `codesign` on macOS, where `save-executable` signs them ad hoc so
that they run at once, and `strip` leaves them working on Linux.

## 4. Performance

Miser compiles everything to bytecode, with no native code, so it is not built
for raw speed; the README gives benchmark times. These notes say what is fast
and what isn't.

- **Numbers.** Fixnums are 62 bits. Single-floats are immediate, and so are
  double-floats in the usual range, about 1.7e-77 to 2.3e77, so arithmetic
  on them allocates nothing. Arithmetic on fixnums and these doubles is fast;
  on bignums, ratios, single-floats, and complex numbers it is slower.
- **Declarations** don't make code faster, with one exception: `inline`.
  Primitive operations check their operands whatever the declarations say. At
  safety 1 and above the compiler also checks declared types where variables
  are bound or assigned, and the types of `the` forms; safety 0 omits those
  checks. `speed`, `space`, `compilation-speed`, `ftype`, and function result
  types have no effect.
- **Inlining** saves a call. `(declaim (inline f))` before `(defun f ...)`
  makes later calls of `f` expand into its body, whether `f` was defined by
  `compile-file`, `load`, or the REPL; `notinline` makes a real call.
- **Generic functions** are much slower to call than ordinary functions. The
  first call after `defmethod` or a class redefinition is slower still.
- **Strings** are UTF-8. Indexing an ASCII string is direct; indexing a long
  non-ASCII string at random positions is slow, though reading it in order
  isn't.
- **Memory.** The collector doesn't move objects and has no generations, so
  each collection looks at the whole heap. Setting the environment variable
  `MISER_GC_VERBOSE` prints a line per collection; `time` and `room` report
  garbage collection time too. An idle REPL is about 3.5 MB resident on Linux.
- **Compiling** small libraries is quick: Alexandria takes 0.33 s and CL-PPCRE
  0.81 s. Large, macro-heavy systems compile much more slowly: Coalton takes
  about 7 minutes.

## 5. Stability

Within 0.x, the symbols that Miser's extension packages export, their lambda
lists, and the behavior this manual and their docstrings describe keep
working, and so do the features of section 2, the command line, exit
statuses, and environment variables of section 1, the formats of versions,
and the file types `.lisp`, `.tape`, and `.mir`, with `modules/NAME.tape` and
`modules/NAME.lisp`. New symbols, options, and features may be added.
Stripping keeps the options' names; levels 0 to 2 remove what section 3 says,
levels 3 and 4 remove at least that and may remove more, and the `:keep-`
options are always honored. Tapes and worlds load only in the Miser that
wrote them, so recompile after upgrading; executables carry their own VM.

These are experimental, and may change in any release:

- `miser-exe:define-executable-feature`, the format of `:report`, and
  stripping level 4.
- The text that `backtrace` prints, and which definitions
  `definition-source` finds and the positions it gives.
- The `MISER_GC_` environment variables other than `MISER_GC_VERBOSE`, the
  format of what that prints, and `miser-vm`'s options other than
  `--control-stack-size` and `--version`.
- That `with-timeout` times timeouts with a thread of its own, which
  `list-all-threads` lists while it runs.

Miser has no foreign function interface, sockets, inspection of stack frames,
timers, or environment access in the manner of
*Common Lisp: the Language*, 2nd edition, yet. They will come as new
packages or new symbols, and will not change what is described above.
