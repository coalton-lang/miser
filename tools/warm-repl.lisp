(defpackage #:miser-internal/tools/warm-repl
  (:use #:cl)
  (:documentation
   "Exercise the development REPL before measuring it.
The final error deliberately returns through the REPL's ABORT restart."))

(in-package #:miser-internal/tools/warm-repl)

(defun square (x) (* x x))
(square 12)
(cond
  ((and (macro-function 'defclass) (macro-function 'defgeneric) (macro-function 'defmethod))
   (eval '(defclass point () ((x :initarg :x :reader point-x))))
   (eval '(defgeneric norm (p)))
   (eval '(defmethod norm ((p point)) (abs (point-x p))))
   (eval '(norm (make-instance 'point :x -3))))
  (t #-miser-no-clos (write-line "; CLOS unavailable: this is not the complete warm-up.")))
(format nil "~A ~S ~,3F" "hello" '(1 #\a "b") pi)
#-miser-no-loop (loop :for i :below 10 :collect (* i 1.5d0))
#+miser-no-loop (mapcar (lambda (i) (* i 1.5d0)) '(0 1 2 3 4 5 6 7 8 9))
(fresh-line)
(write-line "MISER-WARMUP-COMPLETE")
(car 1)
