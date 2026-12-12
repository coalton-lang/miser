(defpackage #:miser-internal/numbers/real
  (:use #:cl)
  (:local-nicknames (#:rep #:miser-internal/numbers/representation)
                    (#:ar #:miser-internal/numbers/arithmetic)
                    (#:prim #:miser-internal/kernel/primitives))
  (:documentation
   "Real quotient/remainder operations, exact integer algorithms, float
inquiry, and interval-based rationalization. Floating quotients follow float
contagion; rational quotients and their rounding are exact."))

(in-package #:miser-internal/numbers/real)

(defun floor (number &optional (divisor 1))
  "Return the quotient rounded down and NUMBER minus quotient times DIVISOR."
  (cond ((and (prim:%typep number ':fixnum) (prim:%typep divisor ':fixnum) (> divisor 0))
         (let ((q (prim:%quotient number divisor))
               (r (rem number divisor)))
           (cond ((< r 0) (values (- q 1) (+ r divisor)))
                 (t (values q r)))))
        (t (ar:quotient-remainder 'floor number divisor))))

(defun ceiling (number &optional (divisor 1))
  "Return the quotient rounded up and NUMBER minus quotient times DIVISOR."
  (cond ((and (prim:%typep number ':fixnum) (prim:%typep divisor ':fixnum) (> divisor 0))
         (let ((q (prim:%quotient number divisor))
               (r (rem number divisor)))
           (cond ((> r 0) (values (+ q 1) (- r divisor)))
                 (t (values q r)))))
        (t (ar:quotient-remainder 'ceiling number divisor))))

(defun truncate (number &optional (divisor 1))
  "Return the quotient rounded toward zero and its remainder."
  (cond ((and (prim:%typep number ':fixnum) (prim:%typep divisor ':fixnum) (> divisor 0))
         (values (prim:%quotient number divisor) (rem number divisor)))
        (t (ar:quotient-remainder 'truncate number divisor))))

(defun round (number &optional (divisor 1))
  "Return the nearest integer quotient, ties to even, and its remainder."
  (ar:quotient-remainder 'round number divisor))

(defun %floating-quotient (operation number divisor)
  (ar:quotient-remainder operation number divisor t))

(defun ffloor (number &optional (divisor 1))
  "Return FLOOR's quotient as a float, and its remainder."
  (%floating-quotient 'floor number divisor))

(defun fceiling (number &optional (divisor 1))
  "Return CEILING's quotient as a float, and its remainder."
  (%floating-quotient 'ceiling number divisor))

(defun ftruncate (number &optional (divisor 1))
  "Return TRUNCATE's quotient as a float, and its remainder."
  (%floating-quotient 'truncate number divisor))

(defun fround (number &optional (divisor 1))
  "Return ROUND's quotient as a float, and its remainder."
  (%floating-quotient 'round number divisor))

(defun mod (number divisor)
  "Return FLOOR's remainder, with DIVISOR's sign unless zero."
  (cond ((and (prim:%typep number ':fixnum) (prim:%typep divisor ':fixnum) (> divisor 0))
         (let ((r (rem number divisor)))
           (cond ((< r 0) (+ r divisor))
                 (t r))))
        (t (multiple-value-bind (q r) (ar:quotient-remainder 'floor number divisor)
             (declare (ignore q))
             r))))

(defun rem (number divisor)
  "Return TRUNCATE's remainder, with NUMBER's sign unless zero."
  (multiple-value-bind (q r) (ar:quotient-remainder 'truncate number divisor)
    (declare (ignore q))
    r))

(defun gcd (&rest integers)
  "Return the nonnegative greatest common divisor, or zero with no arguments."
  (let ((result 0))
    (dolist (x integers result)
      (setq result (rep:i-gcd result (rep:check-integer x))))))

(defun lcm (&rest integers)
  "Return the nonnegative least common multiple, or one with no arguments."
  (let ((result 1))
    (dolist (x integers result)
      (rep:check-integer x)
      (setq result (if (or (eql x 0) (eql result 0)) 0
                      (rep:i-abs (rep:i* (rep:i-divide result (rep:i-gcd result x)) x)))))))

(defun isqrt (integer)
  "Return the floor of the square root of the nonnegative INTEGER."
  (rep:check-integer integer)
  (when (minusp integer)
    (error 'type-error :datum integer :expected-type '(integer 0 *)))
  (cond ((< integer 2) integer)
        (t (let ((x (rep:i-ash 1 (rep:i-ash (rep:i+ (integer-length integer) 1) -1))))
             (loop
               (let ((next (rep:i-ash (rep:i+ x (rep:i-divide integer x)) -1)))
                 (when (not (eql (rep:i-compare next x) -1))
                   (return x))
                 (setq x next)))))))

(defun integer-decode-float (float)
  "Return FLOAT's integer significand, binary exponent, and sign.
Subnormal significands are not left-normalized; the exponent accounts for it."
  (let ((parts (prim:%primitive 'float-decode float)))
    (values (svref parts 0) (svref parts 1) (svref parts 2))))

(defun decode-float (float)
  "Return FLOAT's nonnegative normalized fraction, exponent, and float sign."
  (multiple-value-bind (significand exponent sign) (integer-decode-float float)
    (let ((length (integer-length significand)))
      (values (scale-float (float significand float) (- length))
              (if (eql significand 0) 0 (+ exponent length))
              (float sign float)))))

(defun scale-float (float integer)
  "Multiply FLOAT by two to the INTEGER power, retaining its format."
  (prim:%primitive 'float-scale float integer))

(defun float-radix (float)
  "Return the binary radix of FLOAT."
  (rep:check-float float)
  2)

(defun float-digits (float)
  "Return FLOAT's normal significand width."
  (rep:check-float float)
  (if (eql (rep:kind float) 2) 24 53))

(defun float-precision (float)
  "Return FLOAT's actual significand width, including subnormals and zeros."
  (integer-length (svref (prim:%primitive 'float-decode float) 0)))

(defun %simplest (low high closed)
  (let ((integer (ceiling low)))
    (when (and (not closed) (= integer low))
      (setq integer (1+ integer)))
    (cond ((or (< integer high) (and closed (= integer high))) integer)
          (t (let* ((whole (floor low))
                    (a (- low whole)) (b (- high whole))
                    (reciprocal (/ 1 b)))
               (+ whole
                  (/ 1 (cond ((zerop a)
                              (let ((n (ceiling reciprocal)))
                                (if (and (not closed) (= n reciprocal)) (1+ n) n)))
                             (t (%simplest reciprocal (/ 1 a) closed))))))))))

(defun rationalize (real)
  "Return the simplest rational in REAL's round-to-nearest rounding interval."
  (rep:check-real real)
  (cond ((rationalp real) real)
        ((zerop real) 0)
        ((> (rep:float-category real) 2) (rational real))
        ((not (minusp (svref (prim:%primitive 'float-decode real) 1))) (rational real))
        (t
         (let* ((negative (minusp real))
                (x (abs real)) (single (eql (rep:kind x) 2))
                (bits (if single (prim:%primitive 'single-bits x)
                          (prim:%primitive 'double-bits x)))
                (before (if single (prim:%primitive 'bits-single (rep:i- bits 1))
                            (prim:%primitive 'bits-double (rep:i- bits 1))))
                (after (if single (prim:%primitive 'bits-single (rep:i+ bits 1))
                           (prim:%primitive 'bits-double (rep:i+ bits 1))))
                (exact (rational x))
                (lower (/ (+ exact (rational before)) 2))
                (upper (if (eql (rep:float-category after) 3)
                           (+ exact (/ (- exact (rational before)) 2))
                           (/ (+ exact (rational after)) 2)))
                (result (%simplest lower upper (evenp bits))))
           (if negative (- result) result)))))
