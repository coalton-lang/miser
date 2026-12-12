(defpackage #:miser-internal/tools/build-world
  (:use #:cl)
  (:documentation
   "Build the cold world of Miser with a host Lisp.

Run as: sbcl --script tools/build-world.lisp [--release]
or:     ccl --no-init --batch --load tools/build-world.lisp --eval '(quit)'

It writes build/cold.mir, and the cross-compiled tapes to build/xc/. With
--release, the cold world's last action saves the initialized REPL: running it
on the VM from the repository's directory writes build/miser.mir.
SAVE-THE-WORLD supplies the restart entry point. The world's version is the
environment variable MISER_VERSION, or dev without it, as the VM's is."))

(in-package #:miser-internal/tools/build-world)

(let ((root (merge-pathnames "../" (make-pathname :name nil :type nil :version nil
                                                  :defaults *load-truename*))))
  (with-standard-io-syntax
    (load (merge-pathnames "src/build-order.lisp" root))
    (load (merge-pathnames "src/bootstrap/host.lisp" root))))

(miser-internal/bootstrap/host:load-cross-compiler)

(defparameter *tapes* (miser-internal/bootstrap/build:cross-compile)
  "The tapes of the target files, whose packages exist from now on.")

(defparameter *release-p*
  (member "--release" (or #+sbcl sb-ext:*posix-argv* #+ccl ccl:*command-line-argument-list*)
          :test 'equal)
  "True if the cold world saves the release world.")

(format t "~&; wrote ~A~:[~;; run it to save build/miser.mir~]~%"
        (miser-internal/bootstrap/build:build-world
         :tapes *tapes*
         :operations (and *release-p*
                          '((:call miser-internal/kernel/system:reinitialize)
                            (:call miser-exe:save-the-world "build/miser.mir" :exit t))))
        *release-p*)
