(defpackage #:miser-bench/measure
  (:use #:cl)
  (:export #:load-compiled))

(in-package #:miser-bench/measure)

;; ASDF and the drivers live outside the application's output translations.
(defun getenv (name)
  #+miser (miser-sys:getenv name)
  #+sbcl (sb-ext:posix-getenv name)
  #+ccl (ccl:getenv name)
  #+(or clisp ecl) (ext:getenv name))

(defparameter *mode* (getenv "BENCH_MODE"))

(defun load-compiled (source name)
  (let ((binary (compile-file-pathname
                 (merge-pathnames (make-pathname :name name :type "lisp")
                                  (getenv "BENCH_TOOLS")))))
    (unless (probe-file binary)
      (when (string= *mode* "run")
        (error "Missing prepared file ~A." binary))
      (multiple-value-bind (output warnings failure) (compile-file source :output-file binary)
        (declare (ignore warnings))
        (unless (and output (not failure))
          (error "Failed to compile ~A." source))))
    (load binary)))

(load-compiled "deps/asdf/build/asdf.lisp" "asdf")

(let ((name (uiop:getenv "BENCH_NAME"))
      (driver (uiop:getenv "BENCH_DRIVER"))
      (cache (uiop:getenv "BENCH_CACHE"))
      (dependencies (uiop:split-string (uiop:getenv "BENCH_DEPS"))))
  #+clisp
  (when (intersection dependencies '("trivial-glob" "coalton") :test #'string=)
    (handler-case
        (eval '(defpackage #:miser-bench/probe
                 (:use)
                 (:local-nicknames (#:probe #:common-lisp))))
      (program-error (condition)
        (format *error-output* "~&Package-local nicknames required: ~A~%" condition)
        (uiop:quit 77)))
    (delete-package "MISER-BENCH/PROBE"))
  (asdf:initialize-source-registry
   `(:source-registry
     ,@(loop for dep in dependencies
             collect (list ':directory (truename (format nil "deps/~A/" dep))))
     :ignore-inherited-configuration))
  (asdf:initialize-output-translations
   `(:output-translations
     (,(namestring (truename "deps/")) ,cache)
     :ignore-inherited-configuration))
  ;; Loading a dependency inside COMPILE-FILE can turn its warnings into
  ;; a compilation failure for an otherwise clean driver.
  (let ((setup (merge-pathnames "setup.lisp" driver)))
    (when (probe-file setup)
      (load setup)))
  (load-compiled driver (concatenate 'string "driver-" name))
  (unless (string= *mode* "prepare")
    (let* ((package (find-package (string-upcase (concatenate 'string "miser-bench/" name))))
           (run (symbol-function (find-symbol "RUN" package))))
      (when (string= *mode* "run")
        (format t "~&BENCH-READY~%")
        (finish-output)
        (unless (string= (read-line) "GO")
          (error "Expected the benchmark start signal.")))
      (funcall run)
      (format t "~&BENCH-DONE~%")
      (finish-output))))
