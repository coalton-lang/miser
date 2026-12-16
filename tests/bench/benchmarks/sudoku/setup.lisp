(defpackage #:miser-bench/sudoku/setup
  (:use #:cl))

(in-package #:miser-bench/sudoku/setup)

(asdf:load-system "screamer")
(provide ':screamer)
(miser-bench/measure:load-compiled "deps/screamer/doc/examples/sudoku.lisp" "sudoku")
