(defpackage #:miser-internal/ext/float
  (:use #:cl)
  (:local-nicknames (#:prim #:miser-internal/kernel/primitives)
                    (#:rep #:miser-internal/numbers/representation))
  (:import-from #:miser-ext
                #:single-float-positive-infinity #:single-float-negative-infinity
                #:double-float-positive-infinity #:double-float-negative-infinity
                #:float-infinity-p #:float-nan-p #:single-float-bits #:double-float-bits
                #:make-single-float #:make-double-float #:get-floating-point-modes
                #:set-floating-point-modes #:with-float-traps-masked)
  (:documentation
   "Float bit access and per-thread trap control.
Bit readers return signed 32/64-bit integers; MAKE-DOUBLE-FLOAT takes a signed
high word and an unsigned low word. Overflow, invalid operation, and division
by zero are the supported traps. The modes are :TRAPS and :ROUNDING-MODE,
which is always :NEAREST; underflow and inexact remain masked. New
threads and restarted worlds start with all three traps enabled, rather than
inheriting the caller's or saved world's mask."))

(in-package #:miser-internal/ext/float)

(defun single-float-bits (float)
  "Return the single FLOAT's bits as a signed 32-bit integer."
  (let ((bits (prim:%primitive 'single-bits float)))
    (if (logbitp 31 bits) (- bits #x100000000) bits)))

(defun double-float-bits (float)
  "Return the double FLOAT's bits as a signed 64-bit integer."
  (let ((bits (prim:%primitive 'double-bits float)))
    (if (logbitp 63 bits) (- bits #x10000000000000000) bits)))

(defun make-single-float (bits)
  "Return the single float whose signed 32-bit representation is BITS."
  (check-type bits (signed-byte 32))
  (prim:%primitive 'bits-single (logand bits #xffffffff)))

(defun make-double-float (high-bits low-bits)
  "Return the double float with signed HIGH-BITS and unsigned LOW-BITS words."
  (check-type high-bits (signed-byte 32))
  (check-type low-bits (unsigned-byte 32))
  (prim:%primitive 'bits-double
                   (logior (ash (logand high-bits #xffffffff) 32) low-bits)))

;; Keep initialization out of compile-time evaluation on the host.
(let ()
  (defconstant single-float-positive-infinity (make-single-float #x7f800000)
    "Positive single-float infinity.")
  (defconstant single-float-negative-infinity (make-single-float (- #x800000))
    "Negative single-float infinity.")
  (defconstant double-float-positive-infinity (make-double-float #x7ff00000 0)
    "Positive double-float infinity.")
  (defconstant double-float-negative-infinity (make-double-float (- #x100000) 0)
    "Negative double-float infinity."))

(defun float-infinity-p (float)
  "Return true if FLOAT is either infinity."
  (eql (rep:float-category (rep:check-float float)) 3))

(defun float-nan-p (float)
  "Return true if FLOAT is a quiet or signaling NaN."
  (eql (rep:float-category (rep:check-float float)) 4))

(defun %trap-mask (traps masking)
  (unless (list-length traps)
    (error "A floating-point trap list must not be circular."))
  (let ((mask 0))
    (dolist (trap traps mask)
      (let ((bit (case trap
                   ((:overflow) 1)
                   ((:invalid) 2)
                   ((:divide-by-zero) 4))))
        (cond (bit (setq mask (logior mask bit)))
              ((and masking (member trap '(:underflow :inexact :denormalized-operand))))
              (t (error 'type-error :datum trap
                        :expected-type
                        (if masking
                            '(member :overflow :invalid :divide-by-zero
                                     :underflow :inexact :denormalized-operand)
                            '(member :overflow :invalid :divide-by-zero)))))))))

(defun get-floating-point-modes ()
  "Return the floating-point modes of the current thread as a property list
that SET-FLOATING-POINT-MODES accepts: :TRAPS, the list of the enabled traps,
and :ROUNDING-MODE, which is always :NEAREST."
  (let ((mask (prim:%primitive 'float-traps nil))
        (traps '()))
    (when (logtest mask 4) (push ':divide-by-zero traps))
    (when (logtest mask 2) (push ':invalid traps))
    (when (logtest mask 1) (push ':overflow traps))
    (list ':traps traps ':rounding-mode ':nearest)))

(defun set-floating-point-modes (&key (traps nil traps-p) (rounding-mode ':nearest))
  "Set the floating-point modes of the current thread, and return no values.
TRAPS, if given, replaces the enabled traps: of :OVERFLOW, :INVALID, and
:DIVIDE-BY-ZERO, the others are disabled. ROUNDING-MODE must be :NEAREST,
since rounding is always to nearest, ties to even."
  (unless (eq rounding-mode ':nearest)
    (error 'type-error :datum rounding-mode :expected-type '(member :nearest)))
  (when traps-p
    (prim:%primitive 'float-traps (%trap-mask traps nil)))
  (values))

(defmacro with-float-traps-masked (traps &body body)
  "Run BODY with the named traps masked, restoring the mask on every exit.
Masking underflow, inexact, or denormalized operands is a no-op."
  (let ((old (gensym "FLOAT-TRAPS")))
    `(let ((,old (prim:%primitive 'float-traps nil)))
       (unwind-protect
            (progn
              (prim:%primitive 'float-traps (logandc2 ,old (%trap-mask ',traps t)))
              (locally ,@body))
         (prim:%primitive 'float-traps ,old)))))
