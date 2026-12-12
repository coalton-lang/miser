@comment This is the README.md of a release zip, which tools/release.sh makes
@comment for each platform: it replaces @VERSION@ (the version that miser
@comment reports, such as 0.1.0), @SYSTEM@, @MISER@, @EXE@
@comment (.exe on Windows), @RUN@ (the command that runs miser), @VM@ and
@comment @WORLD@ (the bare VM and the world, as a command names them), and
@comment @VMFILE@ (the bare VM, as Lisp names it), and keeps the lines between
@comment "@if NAME" and "@end" only on the system NAME (linux, macos, or
@comment windows), or, on Linux, for the C library NAME (glibc or musl). These
@comment lines are dropped.
# Miser @VERSION@ for @SYSTEM@

Miser is an economical 64-bit implementation of ANSI Common Lisp. Its
compiler, standard library, and runtime need nothing beyond the operating
system's C library, and compile Lisp programs to a compact, portable bytecode
that a small virtual machine runs. Miser is distributed under the MIT
license, comes with no warranty, and lives at
<https://github.com/coalton-lang/miser>, with its manual and issues.

## What's here

| File | What it is |
|---|---|
| `@MISER@` | Miser: the REPL, the compiler, and the runtime, with its world inside. It is the only file you need. |
| `modules/asdf.tape` | ASDF 3.3.7, ported to Miser and compiled. |
| `@VMFILE@` | The bare virtual machine, which runs the world that its command line names. |
| `toolkit/cl.mir` | The world inside `@MISER@`, as a file of its own. |
| `LICENSE` | Miser's license, MIT. |
| `modules/asdf-LICENSE` | ASDF's license, MIT, from its source. |

## Running Miser

@if windows
Unpack the zip, open a terminal in the `miser` folder, and run `miser`:
@end
@if linux
Unpack the zip and run `miser` from the `miser` directory, or put that
directory on your `PATH`:
@end
@if macos
Unpack the zip and run `miser` from the `miser` directory, or put that
directory on your `PATH`:
@end

```
@RUN@                    # the REPL; (miser-sys:exit) leaves it
@RUN@ hello.lisp a b     # run a program with arguments a and b, and exit
@RUN@ -i hello.lisp      # load a program, then run the REPL
@RUN@ --help             # the options
```

A program finds its arguments with `(miser-sys:program-arguments)`. The file
can be Lisp source, a compiled tape, or a saved world.

A program can save itself as a standalone executable, stripped of what it
doesn't need at a level from 0 to 4:

```lisp
(defun main () (write-line "Hello, world!"))
(miser-exe:save-executable "hello@EXE@" :toplevel 'main :level 3)
```

@if linux
## glibc or musl

There are two zips for each processor. This one's programs, `miser`, the
bare VM, and the executables that it saves, are
@end
@if glibc
linked against glibc 2.17, so they run on any distribution with glibc 2.17
or later, which is nearly all but Alpine. They are a little faster than the
static ones, and can load shared libraries. Take the `-musl` zip to run on
Alpine or another distribution without glibc.
@end
@if musl
linked statically against musl, so they need no C library of the system's
and run on any Linux distribution, Alpine included. They cannot load shared
libraries, and are a little slower than those of the zip without `-musl`,
which needs glibc 2.17 or later.
@end
@if linux

@end
## ASDF

ASDF builds and loads systems of Lisp files. `(require "asdf")` loads it from
`modules/`, next to `@MISER@`, so keep the two together if you move them:

```lisp
(require "asdf")
(asdf:load-system "my-system")
```

## The toolkit

`@VM@ @WORLD@` runs the same Miser as `@MISER@`, from the world
file, and takes the same options and files after it, as in
`@VM@ @WORLD@ hello.lisp`. It has no `modules/` next to it, so there
ASDF is loaded by its name, as `(load "modules/asdf.tape")` from the `miser`
directory. The bare VM also runs a world that a program saved with
`(miser-exe:save-the-world "app")`, as `@VM@ app.mir`, and it lets a Miser on
another platform make executables for this one, with
`(miser-exe:save-executable "hello@EXE@" :toplevel 'main :level 3 :platform "@VMFILE@")`.
@if macos

## Running an unsigned download

These programs are signed ad hoc, not by a registered developer, so macOS
refuses to run them when a web browser downloaded the zip. Remove the
quarantine from the unpacked directory first:

```
xattr -dr com.apple.quarantine miser
```

Executables that Miser saves are signed ad hoc too; `codesign` can sign them
with your own identity.
@end
@if windows

## Running an unsigned download

These programs are not signed. Before unpacking the zip, unblock it, so that
Windows doesn't warn about every program in it: open its Properties and check
Unblock, or in PowerShell run `Unblock-File` on it. If SmartScreen still says
"Windows protected your PC", choose More info, then Run anyway. Smart App
Control, if it is on, blocks unsigned programs altogether.
@end
