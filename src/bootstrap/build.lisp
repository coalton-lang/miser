(defpackage #:miser-internal/bootstrap/build
  (:use #:cl)
  (:local-nicknames (#:order #:miser-internal/build-order)
                    (#:host #:miser-internal/bootstrap/host)
                    (#:genesis #:miser-internal/bootstrap/genesis))
  (:export
   #:cross-compile-files
   #:cross-compile
   #:build-world)
  (:documentation
   "The target phase of the build and genesis.

CROSS-COMPILE compiles every file that src/build-order.lisp marks :target,
in build order, with the cross-compiler, to tapes under build/xc/. BUILD-WORLD
then runs genesis on them and writes the cold world, by default to
build/cold.mir."))

(in-package #:miser-internal/bootstrap/build)

(defun %tape-path (source root output)
  "Return the tape path under OUTPUT for SOURCE, named by its path relative to
ROOT/src/, or else to ROOT."
  (let* ((directory (pathname-directory (truename source)))
         (root-directory (pathname-directory root))
         (relative (nthcdr (length root-directory) directory)))
    (when (equal (first relative) "src")
      (setf relative (rest relative)))
    (merge-pathnames (make-pathname :directory (cons ':relative relative)
                                    :name (pathname-name source) :type "tape")
                     output)))

(defun %source-name (source root)
  "Return the path of SOURCE relative to ROOT, with slashes, as the debug info
records it, so that it does not depend on where the repository is."
  (let ((directory (nthcdr (length (pathname-directory root))
                           (pathname-directory (truename source)))))
    (format nil "~{~A/~}~A.~A" directory (pathname-name source) (pathname-type source))))

(defun cross-compile-files (sources &key (root host:*root*)
                                         (output (merge-pathnames "build/xc/" root)))
  "Cross-compile the source files SOURCES, in order, to tapes under OUTPUT, and
return the tapes' paths."
  (with-standard-io-syntax
    (loop :for source :in sources
          :collect (let ((tape (%tape-path source root output))
                         (*default-pathname-defaults* (pathname root))
                         (*package* (find-package '#:miser-xc-user))
                         (miser-xc:*readtable* (miser-xc:copy-readtable nil)))
                     (ensure-directories-exist tape)
                     (multiple-value-bind (truename warnings-p failure-p)
                         (miser-xc:compile-file (%source-name source root) :output-file tape
                                                                           :verbose nil)
                       (declare (ignore warnings-p))
                       (when failure-p
                         (error "Compiling ~A failed." (%source-name source root)))
                       truename)))))

(defun cross-compile (&key (root host:*root*) (output (merge-pathnames "build/xc/" root)))
  "Cross-compile the target files in build order and return their tape paths."
  (multiple-value-bind (files bootstrap)
      (with-standard-io-syntax (order:build-files root :target t))
    (loop :for source :in files
          :for tape :in (cross-compile-files files :root root :output output)
          :unless (member source bootstrap) :collect tape)))

(defun build-world (&key (root host:*root*) (output (merge-pathnames "build/cold.mir" root))
                         (tapes (cross-compile :root root)) operations)
  "Run genesis on TAPES, by default those of all the target files, which it
cross-compiles first, and then on the tape OPERATIONS, and write the cold world
to OUTPUT. Return OUTPUT."
  (ensure-directories-exist output)
  (genesis:write-world (genesis:genesis tapes operations) output)
  output)
