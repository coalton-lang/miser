(defpackage #:miser-internal/tools/build-executable
  (:use #:cl)
  (:documentation
   "Make the miser executable of a world: the VM of an executable with the
world's image in it (docs/vm.md section 8), which gets every command-line
argument. The release build makes build/miser so, the way SAVE-EXECUTABLE
makes an executable, from the release world, unstripped.

Run as: build/miser-vm build/miser.mir tools/build-executable.lisp OUTPUT WORLD VM

OUTPUT, WORLD, and VM are native file names; VM may be another
platform's bare VM."))

(in-package #:miser-internal/tools/build-executable)

(destructuring-bind (output world vm) (miser-sys:program-arguments)
  (miser-internal/ext/executables:write-program output world vm)
  (format t "~&; wrote ~A~%" output))
