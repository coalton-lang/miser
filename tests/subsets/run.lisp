(defpackage #:miser-internal/tests/subsets/run
  (:use #:cl)
  (:documentation
   "Run with sbcl --script tests/subsets/run.lisp after building the bare VM.
Each target needs a fresh cross-compiler and each tape is loaded in a new VM."))

(in-package #:miser-internal/tests/subsets/run)

(require :asdf)

(defun run (&rest command)
  (uiop:run-program command :output t :error-output t))

(defun build (subset &rest options)
  (apply 'run (namestring sb-ext:*runtime-pathname*) "--script" "tools/build-world.lisp"
         "--implementation-subset" subset options))

(defun start (world &optional action)
  (apply 'run #+win32 "build/miser-vm.exe" #-win32 "build/miser-vm"
         (format nil "build/subsets/~A.mir" world)
         (when action (list "tests/subsets/check.lisp" action))))

(build "microcl")
(start "microcl" "compile")
(start "loader")
(build "microcl" "--strip")
(start "microcl.stripped" "load")
(build "complete" "--strip")
(start "complete.stripped" "reject")
(build "tests/subsets/minimal-clos.sexp")
(start "minimal-clos" "gray")
(build "tools/worker.sexp")
(start "worker" "worker")
(start "microcl" "deliver")
(run #+win32 "build/subsets/program.exe" #-win32 "build/subsets/program")
(write-line "Implementation subset checks passed.")
