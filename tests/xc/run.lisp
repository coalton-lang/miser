(defpackage #:miser-internal/tests/xc/run
  (:use #:cl)
  (:export
   #:deftest
   #:check
   #:read-target)
  (:documentation
   "The tests of the reader, the cross-compiler, tapes, and genesis, and the small
harness they use.

Run as: sbcl --script tests/xc/run.lisp
or:     ccl --no-init --batch --load tests/xc/run.lisp

The exit status is 0 if every test passes and 1 otherwise."))

(in-package #:miser-internal/tests/xc/run)

(defun %exit (code)
  "Exit the host Lisp with CODE."
  (let ((sbcl (and (find-package '#:sb-ext) (find-symbol "EXIT" '#:sb-ext)))
        (ccl (and (find-package '#:ccl) (find-symbol "QUIT" '#:ccl))))
    (cond (sbcl (funcall sbcl :code code :abort t))
          (ccl (funcall ccl code))
          (t (error "Do not know how to exit this Lisp.")))))

(defparameter *root*
  (merge-pathnames "../../" (make-pathname :name nil :type nil :version nil
                                           :defaults *load-truename*))
  "The repository directory.")

(handler-case
    (progn
      (load (merge-pathnames "src/build-order.lisp" *root*))
      (load (merge-pathnames "src/bootstrap/host.lisp" *root*))
      (funcall (find-symbol "LOAD-CROSS-COMPILER" '#:miser-internal/bootstrap/host) *root*))
  (error (condition)
    (format t "~&error: ~A~%" condition)
    (%exit 1)))

(defvar *tests* '()
  "The tests, in the order they were defined.")

(defvar *failures* '()
  "The failures of the test being run, latest first.")

(defmacro deftest (name &body body)
  "Define NAME as a test that runs BODY, which makes checks."
  `(progn
     (defun ,name () ,@body)
     (unless (member ',name *tests*)
       (setf *tests* (append *tests* (list ',name))))
     ',name))

(defun check (ok control &rest arguments)
  "Record a failure, described by CONTROL and ARGUMENTS, unless OK. Return OK."
  (unless ok
    (push (apply 'format nil control arguments) *failures*))
  ok)

(defun read-target (string)
  "Read the first form of STRING as target code, with Miser's reader in the
package that stands for COMMON-LISP-USER."
  (let ((*package* (find-package '#:miser-xc-user)))
    (values (miser-xc:read-from-string string))))

(defun %run-test (test)
  "Run TEST, print a line for it, and return true if it passed."
  (let ((*failures* '()))
    (handler-case (funcall test)
      (error (condition)
        (push (format nil "error: ~A" condition) *failures*)))
    (format t "~&~:[FAIL~;ok  ~] ~(~A~)~%" (null *failures*) test)
    (dolist (failure (reverse *failures*))
      (format t "~&       ~A~%" failure))
    (null *failures*)))

(%exit (handler-case
           (progn
             (dolist (name '("reader" "compiler" "image" "genesis"))
               (load (merge-pathnames (format nil "tests/xc/~A.lisp" name) *root*)))
             (let ((failed (count nil (mapcar '%run-test *tests*))))
               (format t "~&~D of ~D tests failed.~%" failed (length *tests*))
               (cond ((zerop failed) 0)
                     (t 1))))
         (error (condition)
           (format t "~&error: ~A~%" condition)
           1)))
