(defpackage #:miser-internal/tests/subsets/library
  (:use #:cl)
  (:export #:probe))

(in-package #:miser-internal/tests/subsets/library)

(defmacro twice (form)
  `(+ ,form ,form))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defstruct point x))

(define-condition out-of-bounds (error)
  ((value :initarg :value :reader bad-value)))

(defun probe (x &key (scale 1))
  (let ((point (make-point :x x)))
    (unless (typep point 'point)
      (error "Wrong structure type."))
    (handler-case (error 'out-of-bounds :value (point-x point))
      (out-of-bounds (condition)
        (+ (point-x #S(point :x 2)) (* scale (twice (bad-value condition))))))))
