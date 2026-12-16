(defpackage #:miser-bench/load-coalton
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/load-coalton)

(defun run ()
  (asdf:load-system "coalton")
  (unless (and (find-package "COALTON") (find-package "COALTON/LIST"))
    (error "Coalton did not load its compiler and standard library.")))
