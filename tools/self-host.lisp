(defpackage #:miser-internal/tools/self-host
  (:use #:cl)
  (:documentation
   "Build a world of Miser with the Lisp that runs this file: stage 1 of the
self-build with SBCL, and later stages with Miser itself.

Run from the repository's directory, naming the world to write last:

  sbcl --script tools/self-host.lisp build/stage1.mir
  build/miser-vm build/stage1.mir tools/self-host.lisp build/stage2.mir
  build/miser-vm build/stage2.mir tools/self-host.lisp build/stage3.mir

make self-host runs these and checks that the three worlds are identical.

SBCL cross-compiles the target files of src/build-order.lisp. Miser compiles
them with its own COMPILE-FILE, as the cross-compiler does: with the same
reader settings, without the features of the platform, and with package
locks off, after loading src/layout.lisp, which the files read, the build
order, and genesis. The tapes go to a directory named after the world, such as
build/stage2/. Genesis then writes the world from them, with a last call of
TOPLEVEL, so that the world starts as Miser does and can run this file.

Every stage gets its version from the environment variable MISER_VERSION, or
is dev without it, not from the Lisp that builds it, so the stages of one
environment are identical."))

(in-package #:miser-internal/tools/self-host)

(defparameter *root* (truename "./")
  "The repository's directory.")

(defparameter *output*
  (let ((name (car (last #+miser miser-sys:*command-line* #+sbcl sb-ext:*posix-argv*))))
    ;; Without an output argument, the last one is this file, which would be
    ;; overwritten.
    (unless (equal (pathname-type name) "mir")
      (error "The last argument must name the world to write, a .mir file, not ~A." name))
    (merge-pathnames name *root*))
  "The world to write, the last command-line argument.")

(defparameter *tape-directory*
  (make-pathname :directory (append (pathname-directory *output*) (list (pathname-name *output*)))
                 :name nil :type nil :defaults *output*)
  "The directory of the tapes, named after the world.")

;;;; Cross-compiling, in a host Lisp

#-miser
(with-standard-io-syntax
  (load (merge-pathnames "src/build-order.lisp" *root*))
  (load (merge-pathnames "src/bootstrap/host.lisp" *root*)))

#-miser
(miser-internal/bootstrap/host:load-cross-compiler *root*)

#-miser
(defun %compile-target-files ()
  "Cross-compile the target files and return their tapes' paths."
  (miser-internal/bootstrap/build:cross-compile :root *root* :output *tape-directory*))

;;;; Compiling, in Miser

#+miser
(with-standard-io-syntax
  (dolist (package (list-all-packages))
    (miser-ext:unlock-package package))
  (load (merge-pathnames "src/layout.lisp" *root*))
  (load (merge-pathnames "src/build-order.lisp" *root*))
  (load (merge-pathnames "src/bootstrap/genesis.lisp" *root*)))

#+miser
(defun %directories (file skip)
  "Return the directories of the path of FILE after the repository's and SKIP more."
  (nthcdr (+ (length (pathname-directory *root*)) skip) (pathname-directory file)))

#+miser
(defun %compile (file features)
  "Compile FILE, a target file, binding what the cross-compiler binds, and
*FEATURES* to FEATURES, and return its tape's path, which is FILE's path under
src/ in the tape directory. The debug info names FILE relative to the
repository."
  (let ((name (format nil "~{~A/~}~A.~A"
                      (%directories file 0) (pathname-name file) (pathname-type file)))
        (tape (merge-pathnames (make-pathname :directory (cons ':relative (%directories file 1))
                                              :name (pathname-name file) :type "tape")
                               *tape-directory*))
        (*default-pathname-defaults* *root*)
        (*package* (find-package '#:common-lisp-user))
        (*readtable* (copy-readtable nil))
        (*features* features))
    (ensure-directories-exist tape)
    (when (nth-value 2 (compile-file name :output-file tape))
      (error "Compiling ~A failed." name))
    tape))

#+miser
(defun %compile-target-files ()
  "Compile the target files and return their tapes' paths. They are read
without the features of the platform, which Miser adds when it starts."
  (let ((features (remove-if (lambda (feature)
                               (member feature miser-internal/kernel/system:*platform-features*))
                             *features*)))
    (with-standard-io-syntax
      (mapcar (lambda (file) (%compile file features))
              (miser-internal/build-order:build-files *root* :target t)))))

;;;; Genesis

(defparameter *tapes* (%compile-target-files)
  "The tapes of the target files, in build order.")

(miser-internal/bootstrap/genesis:write-world
 (miser-internal/bootstrap/genesis:genesis *tapes* '((:call miser-internal/kernel/repl:toplevel)))
 *output*)

(format t "~&; wrote ~A~%" (enough-namestring *output* *root*))
