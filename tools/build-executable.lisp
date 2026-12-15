(defpackage #:miser-internal/tools/build-executable
  (:use #:cl)
  (:documentation
   "Combine a world and a VM into one executable. The release build uses
this to make build/miser from the unstripped release world.

Run as: build/miser-vm build/miser.mir tools/build-executable.lisp OUTPUT WORLD VM

OUTPUT, WORLD, and VM are native file names; VM may be another
platform's bare VM."))

(in-package #:miser-internal/tools/build-executable)

(destructuring-bind (output world vm) (miser-sys:program-arguments)
  (miser-internal/ext/executables:write-program output world vm)
  (format t "~&; wrote ~A~%" output))
