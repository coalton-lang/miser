# Application benchmarks

Run from the repository root on Linux with Python 3.9+, Git and GNU Make:

```sh
python3 tests/bench/run.py --runs 1 log fft       # two workloads on Miser
python3 tests/bench/run.py --lisp sbcl --lisp ccl maxima
python3 tests/bench/run.py --lisp all             # full comparison
```

The [runner](run.py) builds Miser from `HEAD`, not local edits, using
SBCL, a C11 compiler, the libffi development files and `tar`. It finds
`sbcl`, `ccl` (or `lx86cl64`), `clisp` and `ecl` on `PATH`. ECL needs
its C toolchain. The first run fetches [pinned sources](deps) into
`build/bench/`.

Each [workload](benchmarks) runs three times in fresh processes.
`build/bench/results.tsv` reports medians. A failed or unsupported workload
leaves its measurements blank; the runner continues and exits nonzero.
See `build/bench/LISP-NAME.log` for details.

To compare with Miser 0.0.1 or 0.1.0, copy this `tests/bench/` directory
into a fresh checkout of that release. Use `deps/maxima/miser.patch`
from `v0.1.0` there: those readers don't recognize `#\Vt`. For 0.0.1
also use `deps/trivial-gray-streams/miser.patch` from `cc64877`: Gray
streams were built in, not a module. Run the same command in both checkouts.

## Measurements

- **Time** includes the workload and result checks. Only `idle` measures
  startup, through the REPL's first response. Setup, execution and the
  return to idle each have a 300-second limit (`--timeout`).
- **Memory** covers the Lisp process, including application loading.
  Peak RSS is the largest of Linux's `VmHWM` and the two `smaps_rollup`
  readings: before two full collections and one second afterward, at idle.
- **Compilation** of ASDF and the drivers is untimed. `compile-coalton`
  starts with an empty cache. `load-coalton` reuses the last build or
  prepares one if run alone. If the build times out, the load is blocked.

## Chart

```sh
python3 tests/bench/chart.py                             # build/bench/results.tsv
python3 tests/bench/chart.py tests/bench/comparison.tsv  # saved results
```

The [generator](chart.py) writes an SVG beside the TSV. It needs a row
for each Lisp and workload, with the same timeout and sample count.
The [saved results](comparison.tsv) include the versions and platform
used for the [published chart](comparison.svg).
