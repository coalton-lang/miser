;;;; Run unchanged under build/miser and sbcl --script.
#+(and sbcl (or arm64 x86-64)) (require :sb-simd)

(defpackage #:miser-bench/integer-columns
  (:use #:cl)
  #+miser (:local-nicknames (#:prim #:miser-internal/kernel/primitives))
  #+(and sbcl arm64) (:local-nicknames (#:neon #:sb-simd-neon))
  #+(and sbcl x86-64) (:local-nicknames (#:avx #:sb-simd-avx2)))

(in-package #:miser-bench/integer-columns)

(defconstant +size+ 32768)
(defconstant +passes+ 1024)

(defun now ()
  #+(and sbcl (not win32))
  (multiple-value-bind (seconds ns) (sb-unix:clock-gettime sb-unix:clock-monotonic)
    (+ (* seconds 1000000000) ns))
  #-(and sbcl (not win32))
  (round (* (get-internal-real-time) 1000000000) internal-time-units-per-second))

(defun measure (name op dst update)
  (funcall update)
  (let ((start (now)))
    (dotimes (pass +passes+) (funcall update))
    (let ((elapsed (- (now) start)))
      (dotimes (i +size+)
        (assert (= (aref dst i) (funcall op (mod i 8) 4))))
      (format t "~A ~A ~,6F ns/record, checksum ~D~%"
              name op (/ elapsed 1d0 +size+ +passes+) (reduce #'+ dst)))))

#+miser
(miser-ext:defvalue row (x (signed-byte 32)) (y (signed-byte 32)) (out (signed-byte 32)))

#+miser
(let* ((rows (miser-ext:make-value-array 'row +size+ :layout ':soa))
       (x (miser-ext:value-slice rows '(x)))
       (y (miser-ext:value-slice rows '(y)))
       (dst (miser-ext:value-slice rows '(out))))
  (dotimes (i +size+)
    (setf (aref x i) (mod i 8) (aref y i) 4))
  (dolist (op '(+ - *))
    (measure "Miser" op dst (lambda () (miser-ext:value-map! rows '(out) op '(x) '(y))))
    ;; Isolate the bounded VM calls with columns resolved before timing.
    (let ((k (position op '(+ - *))))
      (measure "Kernel" op dst
               (lambda ()
                 (loop for i from 0 below +size+ by 4096
                       do (unless (= 4096 (prim:%primitive
                                           'numeric-map dst x y i 4096 k))
                            (error "Overflow"))))))))

#+sbcl
(deftype column () '(simple-array (signed-byte 32) (*)))

#+sbcl
(defmacro scalar (name op)
  `(defun ,name (dst x y &optional (start 0))
     (declare (type column dst x y) (type fixnum start)
              (optimize (speed 3) (safety 0) (debug 0)))
     (loop for i of-type fixnum from start below +size+
           for z = (,op (aref x i) (aref y i))
           do (unless (typep z '(signed-byte 32)) (error "Overflow at ~D" i))
              (setf (aref dst i) z))))

#+sbcl (scalar add +)
#+sbcl (scalar subtract -)
#+sbcl (scalar multiply *)

#+(and sbcl arm64)
(defmacro vector-loop (name op fallback)
  `(defun ,name (dst x y)
     (declare (type column dst x y) (optimize (speed 3) (safety 0) (debug 0)))
     (loop for i of-type fixnum from 0 below +size+ by 4
           for a = (neon:s32.4-aref x i)
           for b = (neon:s32.4-aref y i)
           for z = (,op a b)
           for flags = (neon:s32.4-and (neon:s32.4-xor a z)
                                       ,(if (eq fallback 'add)
                                            '(neon:s32.4-xor b z)
                                            '(neon:s32.4-xor a b)))
           do (when (minusp (neon:s32.4-horizontal-min flags))
                (return (,fallback dst x y i)))
              (setf (neon:s32.4-aref dst i) z))))

#+(and sbcl arm64) (vector-loop add4 neon:s32.4+ add)
#+(and sbcl arm64) (vector-loop subtract4 neon:s32.4- subtract)

#+(and sbcl x86-64)
(defmacro vector-loop (name op fallback)
  `(defun ,name (dst x y)
     (declare (type column dst x y) (optimize (speed 3) (safety 0) (debug 0)))
     (loop for i of-type fixnum from 0 below +size+ by 8
           for a = (avx:s32.8-aref x i)
           for b = (avx:s32.8-aref y i)
           for z = (,op a b)
           for flags = (avx:s32.8-and (avx:s32.8-xor a z)
                                      ,(if (eq fallback 'add)
                                           '(avx:s32.8-xor b z)
                                           '(avx:s32.8-xor a b)))
           do (unless (zerop (avx:s32.8-movemask flags))
                (return (,fallback dst x y i)))
              (setf (avx:s32.8-aref dst i) z))))

#+(and sbcl x86-64) (vector-loop add8 avx:s32.8+ add)
#+(and sbcl x86-64) (vector-loop subtract8 avx:s32.8- subtract)

#+(and sbcl x86-64)
(defun multiply8 (dst x y)
  (declare (type column dst x y) (optimize (speed 3) (safety 0) (debug 0)))
  ;; VPMULDQ widens the low signed 32 bits in each 64-bit lane.
  (flet ((bad (p)
           (avx:u64.4-or (avx:s64.4> p 2147483647) (avx:s64.4< p -2147483648))))
    (declare (inline bad))
    (loop for i of-type fixnum from 0 below +size+ by 8
          for a = (avx:s32.8-aref x i)
          for b = (avx:s32.8-aref y i)
          for u = (avx:s64.4! a)
          for v = (avx:s64.4! b)
          for even = (avx:s64.4-mul u v)
          for odd = (avx:s64.4-mul (avx:s64.4-shiftr u 32) (avx:s64.4-shiftr v 32))
          do (unless (zerop (avx:u64.4-movemask (avx:u64.4-or (bad even) (bad odd))))
               (return (multiply dst x y i)))
             (setf (avx:s32.8-aref dst i) (avx:s32.8-mullo a b)))))

#+sbcl
(let* ((dst (make-array +size+ :element-type '(signed-byte 32)))
       (x (make-array +size+ :element-type '(signed-byte 32)))
       (y (make-array +size+ :element-type '(signed-byte 32) :initial-element 4)))
  (dotimes (i +size+) (setf (aref x i) (mod i 8)))
  (measure "SBCL" '+ dst (lambda () (add dst x y)))
  (measure "SBCL" '- dst (lambda () (subtract dst x y)))
  (measure "SBCL" '* dst (lambda () (multiply dst x y)))
  #+arm64 (measure "NEON" '+ dst (lambda () (add4 dst x y)))
  #+arm64 (measure "NEON" '- dst (lambda () (subtract4 dst x y)))
  #+x86-64
  (when (sb-simd-internals:avx2-supported-p)
    (measure "AVX2" '+ dst (lambda () (add8 dst x y)))
    (measure "AVX2" '- dst (lambda () (subtract8 dst x y)))
    (measure "AVX2" '* dst (lambda () (multiply8 dst x y)))))
