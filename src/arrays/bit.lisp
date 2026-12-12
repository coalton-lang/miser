(defpackage #:miser-internal/arrays/bit
  (:use #:cl #:miser-internal/kernel/primitives #:miser-internal/arrays/storage)
  (:documentation
   "The logical operations on arrays of bits (CLHS 15): BIT-AND, BIT-ANDC1,
BIT-ANDC2, BIT-EQV, BIT-IOR, BIT-NAND, BIT-NOR, BIT-ORC1, BIT-ORC2, BIT-XOR, and
BIT-NOT."))

(in-package #:miser-internal/arrays/bit)

(defun %check-bit-array (array dimensions)
  "Signal an error unless ARRAY is an array of bits with DIMENSIONS."
  (unless (bit-array-p array)
    (error 'type-error :datum array :expected-type '(array bit)))
  (unless (equal (array-dimensions array) dimensions)
    (error "~S does not have the dimensions ~S." array dimensions)))

(defun %bit-operation (operation array-1 array-2 result)
  "Store the BOOLE OPERATION of the corresponding bits of ARRAY-1 and ARRAY-2 in
RESULT, a new array if it is NIL and ARRAY-1 if it is T, and return it."
  (let ((dimensions (and (arrayp array-1) (array-dimensions array-1))))
    (%check-bit-array array-1 dimensions)
    (%check-bit-array array-2 dimensions)
    (let ((result (cond ((null result) (make-array dimensions :element-type 'bit))
                        ((eq result t) array-1)
                        (t (%check-bit-array result dimensions) result))))
      (multiple-value-bind (data-1 offset-1) (array-data array-1)
        (multiple-value-bind (data-2 offset-2) (array-data array-2)
          (multiple-value-bind (data offset) (array-data result)
            (cond ((= offset offset-1 offset-2 0)
                   ;; The VM combines the bits of whole words at a time.
                   (let ((table 0))
                     (dotimes (a 2)
                       (dotimes (b 2)
                         (when (logbitp 0 (boole operation a b))
                           (setq table (logior table (ash 1 (+ (* 2 a) b)))))))
                     (%primitive 'bit-boole table data data-1 data-2 (total-size result)))
                   result)
                  (t (dotimes (i (total-size result) result)
                       (%set-aref1 data (+ offset i)
                                   (logand 1 (boole operation
                                                    (%aref1 data-1 (+ offset-1 i))
                                                    (%aref1 data-2 (+ offset-2 i))))))))))))))

(defun bit-and (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise AND of two arrays of bits, stored as OPT-ARG says: in a new
array if it is NIL, in BIT-ARRAY-1 if it is T, or else in OPT-ARG."
  (%bit-operation boole-and bit-array-1 bit-array-2 opt-arg))

(defun bit-andc1 (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise AND of the complement of BIT-ARRAY-1 and BIT-ARRAY-2, stored
as for BIT-AND."
  (%bit-operation boole-andc1 bit-array-1 bit-array-2 opt-arg))

(defun bit-andc2 (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise AND of BIT-ARRAY-1 and the complement of BIT-ARRAY-2, stored
as for BIT-AND."
  (%bit-operation boole-andc2 bit-array-1 bit-array-2 opt-arg))

(defun bit-eqv (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise equivalence of two arrays of bits, stored as for BIT-AND."
  (%bit-operation boole-eqv bit-array-1 bit-array-2 opt-arg))

(defun bit-ior (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise inclusive OR of two arrays of bits, stored as for BIT-AND."
  (%bit-operation boole-ior bit-array-1 bit-array-2 opt-arg))

(defun bit-nand (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the complement of the bitwise AND of two arrays of bits, stored as for
BIT-AND."
  (%bit-operation boole-nand bit-array-1 bit-array-2 opt-arg))

(defun bit-nor (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the complement of the bitwise inclusive OR of two arrays of bits, stored
as for BIT-AND."
  (%bit-operation boole-nor bit-array-1 bit-array-2 opt-arg))

(defun bit-orc1 (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise inclusive OR of the complement of BIT-ARRAY-1 and
BIT-ARRAY-2, stored as for BIT-AND."
  (%bit-operation boole-orc1 bit-array-1 bit-array-2 opt-arg))

(defun bit-orc2 (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise inclusive OR of BIT-ARRAY-1 and the complement of
BIT-ARRAY-2, stored as for BIT-AND."
  (%bit-operation boole-orc2 bit-array-1 bit-array-2 opt-arg))

(defun bit-xor (bit-array-1 bit-array-2 &optional opt-arg)
  "Return the bitwise exclusive OR of two arrays of bits, stored as for BIT-AND."
  (%bit-operation boole-xor bit-array-1 bit-array-2 opt-arg))

(defun bit-not (bit-array &optional opt-arg)
  "Return the bitwise complement of an array of bits, stored as for BIT-AND."
  (%bit-operation boole-c1 bit-array bit-array opt-arg))
