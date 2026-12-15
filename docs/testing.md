# Testing Miser

Every target below assumes SBCL and a C11 compiler; `make` works on Linux,
macOS, and the BSDs. On Windows, `build.bat [msvc|clang-cl] TARGET` supports
`test`, `bench`, `release-world`, `release`, and `ansi-test`; the Lisp-level
tests run with the same `sbcl`, `build\miser-vm.exe`, and `build\miser.exe`
commands that the Makefile uses. `build/miser-vm` is the bare VM, which runs
the world its command line names, and `build/miser` the `miser` executable,
the bare VM with the release world in it (`make release`).

## Test suites

| Target | What it checks |
|---|---|
| `make test` | The C VM's unit tests (`tests/vm/`). |
| `make test-xc` | The reader, the cross-compiler, tapes, and genesis, in SBCL. |
| `make test-host` | Array and sequence functions against the host's own. |
| `make test-loop`, `test-format`, `test-pprint` | LOOP expansion, FORMAT's decimal output, and pretty-printer layout, in SBCL. |
| `make test-lisp` | The Lisp tests of `tests/lisp/`, built into `build/test.mir` and run on the VM. |
| `make test-stripping` | Saving a program stripped at level 2 as a world and at level 3 as an executable. |
| `sh tools/check-executables.sh` | Making `miser` from `build/miser-vm` and `build/miser.mir`, saving a "hello, world" executable from it, and checking with `build/miser-test` that the VM maps both images without copying. CI also saves executables for every platform on every other, and checks signatures (docs/design.md section 10). |
| `make self-host` | Miser rebuilds itself twice; the three worlds must be byte-identical. |
| `make test-libraries` | Loading the pinned libraries of `tools/libraries.lisp` through ASDF, or only some with `SYSTEMS="alexandria cl-ppcre"`; then `tools/uiop-check.lisp` checks ASDF's `program-op` output name and UIOP's interface to the system: the environment, the current directory, native namestrings, deleting directories, running programs, backtraces, `require`, quitting, and dumping images. |
| `sh tools/release.sh check ZIP VERSION` | A release's zip, which `make release-world`, `sbcl --script tools/libraries.lisp asdf`, and `sh tools/release.sh package PLATFORM VERSION ASSET-VERSION` make, with `MISER_VERSION` set to VERSION: running `miser` and the bare VM, which must both report VERSION, loading ASDF from `modules/` and a system with it, and saving an executable (docs/design.md section 12.3). The package workflow also runs each Linux zip's `miser` and saved executable in the oldest distribution it is for: CentOS 7 (glibc 2.17) for `linux-ARCH`, Alpine for `linux-ARCH-musl`. |
| `make check-headers` | `src/vm/layout.h`, `src/vm/opcodes.h`, and their fingerprint, `src/vm/abi.h`, match `src/layout.lisp`. |

`test-libraries` fetches pinned checkouts into `build/libraries/` (it needs Git
and curl); nothing is vendored.

## The ANSI test suite

[ansi.md](ansi.md) gives the current results by chapter, the deliberate
deviations from the standard, and the known issues.

Run `make ansi-test`, or `build.bat msvc ansi-test` on Windows. The runner
fetches a pinned ansi-test checkout into `build/ansi-test/` and runs each test
file in its own Miser process, with the upstream RT harness in EVAL mode.
Select files by prefix with `make ansi-test ANSI_FILES="numbers/plus.lsp"` or
`build.bat msvc ansi-test numbers/plus.lsp`. `MISER_ANSI_TIMEOUT` sets the
per-file timeout in seconds (default 60).

Results go to `build/ansi-test-summary.md` and `build/ansi-test-results.tsv`,
with a log per file in `build/ansi-test-results/`. Pass rates count completed,
registered tests; files that fail to load or don't finish are reported
separately. CI reports the results without gating the build on them.

## Speed and memory

- `make bench` times the interpreter's dispatch on a fixnum loop and `fib`.
- `make bench-lisp` runs `tools/benchmark.lisp` on Miser and SBCL.
- `build/miser tools/benchmark-allocation.lisp blocks source format` measures
  selected library workloads. Omit the names for all the small workloads, or
  pass `self build/bench.mir` for a self-build. Run from the repository root.
  Each small workload runs once before timing. The CSV reports elapsed and GC
  microseconds, allocated bytes (as in `get-bytes-consed`), collections, live
  bytes before and after the workload, final committed heap, and the result.
  Both live samples follow two full collections. These are not process RSS.
  For comparisons use the same input files and a fresh process per sample.
- `sh tools/measure-rss.sh --warmup tools/warm-repl.lisp build/miser`
  measures the REPL's resident memory after a warm-up on Linux. Read the
  executable once first (`cat build/miser >/dev/null`) so its pages are cached.
  The world is mapped from the executable as from `build/miser.mir`, so
  `build/miser-vm build/miser.mir` gives the same figure.
  `MISER_RSS_REPORT=build/repl` also saves the output and `/proc` snapshots.
  On Windows, use `tools\measure-rss.ps1 -Program build\miser.exe -Warmup tools\warm-repl.lisp`.
  Both clear `MISER_PRELOAD`, so that the REPL loads only the warm-up.
- `compile-file` with `:print t` (or `*compile-print*`) reports each file's
  compile time and tape size, and `load` with `:print t` (or `*load-print*`)
  reports each file's load time.
- The environment variable `MISER_GC_VERBOSE` makes the VM print a line to
  standard error at each collection: its time, the bytes
  allocated since the last one, freed, and live, and the size of the heap.
  `time` and `room` also report the time spent collecting and the heap size.

## Comparing with other Lisps

The README's tables were measured on one Linux x86-64 machine with each Lisp's
release build and default settings, in single runs unless noted. A megabyte
(MB) there is 2^20 bytes.

- **Size on disk**: the executable plus the image it loads: `miser`, which
  holds its world; `sbcl` and `sbcl.core`; `lx86cl64` and its image; CLISP's
  `lisp.run` and `lispinit.mem`; `ecl` and `libecl.so` (ECL also needs the
  shared Boehm GC and GMP libraries).
- **"Hello, world" executable**: `miser-exe:save-executable` at level 0, the default, which keeps the whole world, and at level 3, which removes the compiler, the debugger, documentation, debug info, and unreferenced symbols;
  `save-lisp-and-die :executable t` in SBCL, with and without `:compression`;
  `save-application :prepend-kernel t` in CCL; `saveinitmem :executable t` in
  CLISP; `c:build-program` in ECL, which links `libecl.so` dynamically.
- **Idle REPL memory**: resident set size one second after the REPL starts
  (`tools/measure-rss.sh` without `--warmup`), and one second after it loads a
  small, portable warm-up file (a function, a class and a method, FORMAT,
  LOOP, a handled error, printing).
- **Compiling**: the total `compile-file` time of every file of Alexandria and
  CL-PPCRE, in `.asd` order, loading each compiled file before compiling the
  next; for CLISP, the best of three runs. ECL compiles through gcc.
- **Speed**: the run time of each workload of `tools/benchmark.lisp`, after
  compiling the file with `compile-file`.
- **Real programs** (the memory chart, medians of three runs): the
  resident set size after two full collections at the end of the run, and
  the peak (`/usr/bin/time -f %M`), of five programs with warm compiled-file
  caches: an idle REPL; parsing a 9 MB access log with CL-PPCRE and counting
  in hash tables; compiling CL-PPCRE with ASDF; building an inverted index of
  300,000 tokens and a breadth-first search of a 200,000-node graph, then
  dropping them; and loading Coalton and running a small Coalton program.
  Compiling Coalton from an empty cache is measured by its peak alone.