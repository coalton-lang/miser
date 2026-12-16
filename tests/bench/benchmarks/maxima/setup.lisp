(defpackage #:miser-bench/maxima/setup
  (:use #:cl))

(in-package #:miser-bench/maxima/setup)

(when (string= (uiop:getenv "BENCH_MODE") "prepare")
  (let ((*default-pathname-defaults* (truename "deps/maxima/")))
    (load "configure.lisp")
    (funcall (symbol-function 'configure) :interactive nil
             :maxima-directory (string-right-trim "/" (namestring *default-pathname-defaults*)))))

(let ((*read-default-float-format* 'double-float))
  (asdf:load-asd (truename "deps/maxima/src/maxima.asd"))
  (asdf:load-system "maxima"))

(let ((*package* (find-package "MAXIMA"))
      (*debugger-hook* nil)
      (*load-verbose* nil)
      (*print-length* *print-length*)
      (*print-level* *print-level*)
      (*print-circle* *print-circle*))
  (maxima::initialize-runtime-globals))
