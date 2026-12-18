Derive the Schwarzschild solution with Maxima's `share/tensor/schwarz.dem`
through the geodesic calculation, without plotting. Check the field equations,
scalar curvature and Kretschmann invariant.
**Categories:** symbolic algebra, differential equations, tensor calculus.

## Running Maxima outside the benchmark

The benchmark loads Maxima through ASDF. To build an executable instead,
apply [miser.patch](../../deps/maxima/miser.patch) to a clean checkout of
the [pinned Maxima revision](../../deps/maxima/source.txt). With `miser`
on `PATH` and its `modules/` directory beside it, run from the Maxima root:

```sh
miser -l configure.lisp -e '(configure :interactive nil)'
cd src
miser -l maxima-build.lisp -e '(maxima-compile)'
miser -l maxima-build.lisp -e '(maxima-load)' -e '(maxima-dump)'
sh maxima --no-init
```

On Windows, add `:is-win32 t` to `configure` and run
`.\binary-miser\maxima.exe --no-init` instead of `sh maxima`.
This Lisp-only build uses the source tree for share packages and tests.
It doesn't build the help indexes, so Maxima warns at startup.

At the Maxima prompt, `run_testsuite();` runs the core tests and
`run_testsuite(share_tests=only);` runs the share tests. Plotting, including
the `draw` tests, needs Gnuplot on `PATH`. Maxima aliases `lambda` to
`CL:LAMBDA`; anonymous functions work, but assigning a value to that symbol
is an error on Miser.
