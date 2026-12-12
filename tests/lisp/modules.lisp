(defpackage #:miser-internal/tests/lisp/modules
  (:use #:cl #:miser-internal/tests/lisp/harness)
  (:import-from #:miser-internal/kernel/primitives #:%primitive)
  (:import-from #:miser-internal/pathnames/pathnames #:native-namestring #:parse-native-namestring)
  (:local-nicknames (#:exe #:miser-exe)
                    (#:ext #:miser-ext)
                    (#:sys #:miser-sys))
  (:documentation
   "Tests of how REQUIRE finds a module: its provider functions, the default
one, which looks in *MODULE-DIRECTORIES*, and the directory modules/ next to
the executable, with files in build/lisp-test-modules/."))

(in-package #:miser-internal/tests/lisp/modules)

(defparameter *directory* "build/lisp-test-modules/")

(defvar *loaded* nil
  "What the module files of these tests loaded, latest first.")

(defun %file (name)
  "Return the absolute pathname of the file NAME in the test directory."
  (merge-pathnames (merge-pathnames name *directory*)))

(defun %write-file (name &rest lines)
  "Write LINES to the file NAME in the test directory."
  (with-open-file (stream (ensure-directories-exist (%file name))
                          :direction ':output :if-exists ':supersede)
    (dolist (line lines)
      (write-line line stream))))

(deftest require-calls-module-providers
  (%write-file "modules/test-module-a.lisp"
               "(push :a-source miser-internal/tests/lisp/modules::*loaded*)")
  (%write-file "tape-b.lisp" "(push :b-tape miser-internal/tests/lisp/modules::*loaded*)")
  (let ((*compile-verbose* nil)
        (*compile-print* nil))
    (compile-file (%file "tape-b.lisp") :output-file (%file "modules/test-module-b.tape")))
  (%write-file "modules/test-module-b.lisp"
               "(push :b-source miser-internal/tests/lisp/modules::*loaded*)")
  (let ((*loaded* '())
        (*modules* '())
        (seen '())
        (ext:*module-directories* (list (%file "nowhere/") (%file "modules/"))))
    ;; The default provider finds the name in lowercase, preferring the tape.
    (require :test-module-a)
    (require "TEST-MODULE-B")
    (check (equal *loaded* '(:b-tape :a-source)))
    ;; Providers are called in order until one returns true, and not for a
    ;; module that has been provided.
    (let ((ext:*module-provider-functions*
            (list (lambda (name) (push name seen) nil)
                  (lambda (name) (provide name) t))))
      (require "TEST-MODULE-A")
      (check (equal seen '("TEST-MODULE-A")))
      (provide "TEST-MODULE-C")
      (require "TEST-MODULE-C")
      (check (equal seen '("TEST-MODULE-A"))))
    (check (handler-case (progn (require "TEST-MODULE-MISSING") nil) (error () t)))
    (check (equal *loaded* '(:b-tape :a-source)))))

(defun %require-toplevel ()
  "The toplevel of a saved world: require a module whose file exits with
status 42, or exit with status 1."
  (require :test-module-d)
  (sys:exit :code 1))

(defun %copy-file (from to)
  (with-open-file (input from :element-type '(unsigned-byte 8))
    (with-open-file (output to :direction ':output :element-type '(unsigned-byte 8)
                               :if-exists ':supersede)
      (let ((bytes (make-array (file-length input) :element-type '(unsigned-byte 8))))
        (read-sequence bytes input)
        (write-sequence bytes output)))))

(deftest modules-next-to-the-executable
  ;; A world finds the directory modules/ next to the VM that runs it, which
  ;; it looks for when it starts, even if the program cleared *INIT-HOOKS*.
  (let* ((vm (%primitive 'os-executable-path))
         (copy (%file (concatenate 'string "bin/" (file-namestring (parse-native-namestring vm)))))
         (hooks sys:*init-hooks*)
         (world (unwind-protect
                     (progn (setq sys:*init-hooks* '())
                            (exe:save-the-world (%file "finder") :toplevel '%require-toplevel))
                  (setq sys:*init-hooks* hooks))))
    (%copy-file vm (ensure-directories-exist copy))
    (%primitive 'os-make-executable (native-namestring copy))
    (%write-file "bin/modules/test-module-d.lisp" "(miser-sys:exit :code 42)")
    (check (eql (sys:process-exit-code
                 (sys:run-program (list (native-namestring copy) (native-namestring world))
                                  :input t :output t :error t))
                42))
    (delete-file copy)
    (delete-file world)))
