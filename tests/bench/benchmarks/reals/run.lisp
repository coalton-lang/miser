(defpackage #:miser-bench/reals
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/reals)

(defun run ()
  (let* ((x (cr:exp-r (cr:*r cr:+pi-r+ (cr:sqrt-r 163))))
         (value (cr:rational-approx-r x 32768)))
    (unless (and (= (floor (* value (expt 10 20))) 26253741264076874399999999999925007259)
                 (= (mod (floor (* value (expt 10 9800))) (expt 10 16)) 4578918325428548))
      (error "Incorrect approximation of Ramanujan's constant."))))
