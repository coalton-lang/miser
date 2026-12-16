(defpackage #:miser-internal/arrays/access
  (:use #:cl #:miser-internal/kernel/primitives #:miser-internal/arrays/storage)
  (:documentation
   "Access to the elements of arrays (CLHS 15): AREF, ROW-MAJOR-AREF,
ARRAY-ROW-MAJOR-INDEX, ARRAY-IN-BOUNDS-P, SVREF, SCHAR, CHAR, BIT, and SBIT, and
their SETF functions.

The AREF1 and SET-AREF1 instructions, %AREF1 and %SET-AREF1 in Lisp, reach the
elements of any vector through its data and displacement, so an access with
one subscript is one instruction; other arrays compute a row-major index and
use their data vector. AREF and its SETF function take their first two
subscripts as optional parameters, so that an access with two subscripts
conses no list of them, and read the dimensions and data of an array of rank 2
from its header."))

(in-package #:miser-internal/arrays/access)

(defun %wrong-subscripts (array count)
  (error "~D subscripts given for an array of rank ~D: ~S" count (array-rank array) array))

(defun %subscript-error (subscript dimension)
  "Signal a type error: SUBSCRIPT is not a subscript of an axis of DIMENSION."
  (error 'type-error :datum subscript :expected-type `(integer 0 (,dimension))))

(defun %row-major-index (array subscripts)
  "Return the row-major index in ARRAY of the list SUBSCRIPTS, signaling an error
unless they are valid."
  (unless (= (length subscripts) (array-rank array))
    (%wrong-subscripts array (length subscripts)))
  (let ((index 0)
        (axis 0))
    (dolist (subscript subscripts index)
      (let ((dimension (array-dimension array axis)))
        (unless (and (integerp subscript) (<= 0 subscript) (< subscript dimension))
          (%subscript-error subscript dimension))
        (setq index (+ (* index dimension) subscript)
              axis (1+ axis))))))

(defun %check-row-major-index (array index)
  (let ((size (array-total-size array)))
    (unless (and (integerp index) (<= 0 index) (< index size))
      (error 'type-error :datum index :expected-type `(integer 0 (,size))))))

(defun %row-major-ref (array index)
  (multiple-value-bind (data offset) (array-data array)
    (%aref1 data (+ offset index))))

(defun %row-major-set (value array index)
  (multiple-value-bind (data offset) (array-data array)
    (%set-aref1 data (+ offset index) value)))

(defun array-row-major-index (array &rest subscripts)
  "Return the index in row-major order of the element of ARRAY at SUBSCRIPTS."
  (%row-major-index array subscripts))

(defun array-in-bounds-p (array &rest subscripts)
  "True if SUBSCRIPTS are valid subscripts of ARRAY."
  (unless (= (length subscripts) (array-rank array))
    (%wrong-subscripts array (length subscripts)))
  (let ((axis 0))
    (dolist (subscript subscripts t)
      (unless (integerp subscript)
        (error 'type-error :datum subscript :expected-type 'integer))
      (unless (and (<= 0 subscript) (< subscript (array-dimension array axis)))
        (return nil))
      (setq axis (1+ axis)))))

(declaim (inline %rank-2-p %rank-2-data))

(defun %rank-2-p (object)
  "True if OBJECT is an array of rank 2."
  (and (header-p object) (= (%header-info object) 2)))

(defun %rank-2-data (array subscript-0 subscript-1)
  "Return the data vector that holds the elements of ARRAY, an array of rank 2,
and the index in it of the element at SUBSCRIPT-0 and SUBSCRIPT-1, signaling a
type error unless each is a subscript of its axis."
  (let ((dimension-0 (header-dimension array 0))
        (dimension-1 (header-dimension array 1)))
    (unless (and (integerp subscript-0) (<= 0 subscript-0) (< subscript-0 dimension-0))
      (%subscript-error subscript-0 dimension-0))
    (unless (and (integerp subscript-1) (<= 0 subscript-1) (< subscript-1 dimension-1))
      (%subscript-error subscript-1 dimension-1))
    (let ((index (+ (* subscript-0 dimension-1) subscript-1)))
      (cond ((integerp (header-displacement array))
             (multiple-value-bind (data offset) (array-data array)
               (values data (+ offset index))))
            (t (values (header-data array) index))))))

(defun %subscripts (subscript-0 subscript-0-p subscript-1 subscript-1-p more-subscripts)
  "Return the list of the subscripts given to AREF or its SETF function: SUBSCRIPT-0
and SUBSCRIPT-1 if they were supplied, then MORE-SUBSCRIPTS."
  (cond (subscript-1-p (list* subscript-0 subscript-1 more-subscripts))
        (subscript-0-p (list subscript-0))
        (t '())))

;;; Debug info gives AREF and its SETF function their standard lambda lists.
;;; The host Lisp that runs tests/host/ does not know the declaration.

(defun aref (array &optional (subscript-0 nil subscript-0-p) (subscript-1 nil subscript-1-p)
             &rest more-subscripts)
  "Return the element of ARRAY at SUBSCRIPTS."
  #+miser (declare (miser-internal/kernel/early-macros:debug-lambda-list (array &rest subscripts)))
  (cond ((and subscript-1-p (null more-subscripts) (%rank-2-p array))
         (multiple-value-bind (data index) (%rank-2-data array subscript-0 subscript-1)
           (%aref1 data index)))
        ((and subscript-0-p (not subscript-1-p) (vectorp array))
         (%aref1 array subscript-0))
        (t (let ((subscripts (%subscripts subscript-0 subscript-0-p subscript-1 subscript-1-p
                                          more-subscripts)))
             (%row-major-ref array (%row-major-index array subscripts))))))

(defun (setf aref) (new-element array &optional (subscript-0 nil subscript-0-p)
                    (subscript-1 nil subscript-1-p) &rest more-subscripts)
  "Store NEW-ELEMENT in ARRAY at SUBSCRIPTS."
  #+miser (declare (miser-internal/kernel/early-macros:debug-lambda-list
                    (new-element array &rest subscripts)))
  (cond ((and subscript-1-p (null more-subscripts) (%rank-2-p array))
         (multiple-value-bind (data index) (%rank-2-data array subscript-0 subscript-1)
           (%set-aref1 data index new-element)))
        ((and subscript-0-p (not subscript-1-p) (vectorp array))
         (%set-aref1 array subscript-0 new-element))
        (t (let ((subscripts (%subscripts subscript-0 subscript-0-p subscript-1 subscript-1-p
                                          more-subscripts)))
             (%row-major-set new-element array (%row-major-index array subscripts))))))

(defun row-major-aref (array index)
  "Return the element of ARRAY at INDEX in row-major order."
  (cond ((vectorp array) (%aref1 array index))
        (t (%check-row-major-index array index)
           (%row-major-ref array index))))

(defun (setf row-major-aref) (new-element array index)
  "Store NEW-ELEMENT in ARRAY at INDEX in row-major order."
  (cond ((vectorp array) (%set-aref1 array index new-element))
        (t (%check-row-major-index array index)
           (%row-major-set new-element array index))))

(defun %check-type (object type predicate)
  (unless (funcall predicate object)
    (error 'type-error :datum object :expected-type type)))

(defun svref (simple-vector index)
  "Return the element of SIMPLE-VECTOR at INDEX."
  (%check-type simple-vector 'simple-vector 'simple-vector-p)
  (%aref1 simple-vector index))

(defun (setf svref) (new-element simple-vector index)
  "Store NEW-ELEMENT in SIMPLE-VECTOR at INDEX."
  (%check-type simple-vector 'simple-vector 'simple-vector-p)
  (%set-aref1 simple-vector index new-element))

(defun schar (string index)
  "Return the character of the simple string STRING at INDEX."
  (%check-type string 'simple-string 'simple-string-p)
  (%aref1 string index))

(defun (setf schar) (new-character string index)
  "Store NEW-CHARACTER in the simple string STRING at INDEX."
  (%check-type string 'simple-string 'simple-string-p)
  (%set-aref1 string index new-character))

(defun char (string index)
  "Return the character of STRING at INDEX, ignoring any fill pointer."
  (%check-type string 'string 'stringp)
  (%aref1 string index))

(defun (setf char) (new-character string index)
  "Store NEW-CHARACTER in STRING at INDEX."
  (%check-type string 'string 'stringp)
  (%set-aref1 string index new-character))

(defun %simple-bit-array-p (object)
  (and (simple-array-p object) (bit-array-p object)))

(defun bit (bit-array &rest subscripts)
  "Return the bit of BIT-ARRAY at SUBSCRIPTS."
  (%check-type bit-array '(array bit) 'bit-array-p)
  (%row-major-ref bit-array (%row-major-index bit-array subscripts)))

(defun (setf bit) (new-bit bit-array &rest subscripts)
  "Store NEW-BIT in BIT-ARRAY at SUBSCRIPTS."
  (%check-type bit-array '(array bit) 'bit-array-p)
  (%row-major-set new-bit bit-array (%row-major-index bit-array subscripts)))

(defun sbit (bit-array &rest subscripts)
  "Return the bit of the simple BIT-ARRAY at SUBSCRIPTS."
  (%check-type bit-array '(simple-array bit) '%simple-bit-array-p)
  (%row-major-ref bit-array (%row-major-index bit-array subscripts)))

(defun (setf sbit) (new-bit bit-array &rest subscripts)
  "Store NEW-BIT in the simple BIT-ARRAY at SUBSCRIPTS."
  (%check-type bit-array '(simple-array bit) '%simple-bit-array-p)
  (%row-major-set new-bit bit-array (%row-major-index bit-array subscripts)))
