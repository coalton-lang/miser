;; DEFPACKAGE shadows EVAL and LAMBDA even on an explicit reload.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (when (find-package :jffi) (miser-ext:unlock-package :jffi)))

(defpackage #:jffi
  (:use #:cl)
  (:shadow #:eval #:lambda)
  (:nicknames #:j)
  ;; core
  (:export
   #:eval
   #:oget
   #:call
   #:new
   #:typeof
   #:instanceof
   #:in
   #:js-eq
   #:callback
   #:lambda
   #:release
   #:js-error
   #:+null+
   #:+undefined+)
  ;; console
  (:export
   #:*console*
   #:console-stream))

(defpackage #:jffi/core
  (:use #:cl #:jffi)
  (:shadowing-import-from #:jffi #:eval #:lambda)
  (:import-from #:miser-internal/kernel/primitives #:%primitive))

(in-package #:jffi/core)

;; The host loads this module for its reader and macros, not to execute JS.
;; Mask 32 is CAP_JFFI in src/vm/ffi.c. Never probe with an invalid FFI call.
(defparameter *available* (logtest 32 (svref (%primitive 'ffi-info) 0)))

(defun %jffi-call (operation arguments)
  (unless *available*
    (error 'js-error :message "This VM has no JavaScript backend"))
  (%primitive 'foreign-call "%JFFI-CALL" operation arguments))

;; Keep in sync with JS_OP_* in src/wasm/jffi.c.
(defconstant +js-init+ 0)
(defconstant +js-eval+ 1)
(defconstant +js-global+ 2)
(defconstant +js-oget+ 3)
(defconstant +js-set+ 4)
(defconstant +js-call+ 5)
(defconstant +js-new+ 6)
(defconstant +js-typeof+ 7)
(defconstant +js-instanceof+ 8)
(defconstant +js-in+ 9)
(defconstant +js-release+ 10)
(defconstant +js-callback+ 11)
(defconstant +js-callback-arg+ 12)
(defconstant +js-callback-reply+ 13)
(defconstant +js-callback-error+ 14)
(defconstant +js-eq+ 15)
(defconstant +js-method-call+ 16)
(defconstant +js-callback-args+ 17)

(eval-when (:compile-toplevel :load-toplevel :execute)
  ;; Flatten (OGET (OGET ... KEYS) MORE) into its root object and all keys,
  ;; matching the compiler macro of OGET.
  (defun %oget-path (form)
    (when (and (consp form) (eq (first form) 'oget) (rest form))
      (let ((inner (rest form)))
        (let ((base (first inner))
              (keys (rest inner)))
          (loop :while (and (consp base) (eq (first base) 'oget) (rest base))
                :do (let ((sub (rest base)))
                      (setf keys (append (rest sub) keys)
                            base (first sub))))
          (values base keys)))))

  ;; A constant or a plain variable read has no evaluation effects.
  ;; Symbol macros are left to the conservative receiver-before-arguments path.
  (defun %simple-call-argument-p (form environment)
    (cond ((constantp form environment) t)
          ((symbolp form)
           (not (nth-value 1 (macroexpand-1 form environment))))
          (t nil))))

(define-condition js-error (error)
  ((message :initarg :message :reader %message))
  (:report (cl:lambda (condition stream)
             (format stream "JavaScript: ~A" (%message condition)))))

;; The wire cons, not the wrapper, owns the JS handle: it can still be
;; in an argument vector after the caller's last use of the wrapper.
(defstruct (reference (:constructor %reference (wire))) wire callback)

(defvar +null+
  (%reference '(0))
  "JavaScript null value. ")

(defvar +undefined+
  (%reference '(1))
  "JavaScript undefined value. ")

(defvar *global* nil)

;; Map monotonically increasing callback IDs to Lisp functions. ID zero
;; is reserved for the JS finalizer's removal notifications.
(defvar *callbacks* (make-hash-table))
(defvar *next-callback* 0)

(defun %drop (id)
  (%jffi-call +js-release+ (vector id)))

(defun %decode (value)
  (if (consp value)
      (let ((id (car value)))
        (case id
          ((nil) (error 'js-error :message (cdr value)))
          (0 +null+)
          (1 +undefined+)
          (otherwise
           (miser-ext:finalize value (cl:lambda () (%drop id)) :dont-save t)
           (%reference value))))
      value))

(defun %encode (value)
  (typecase value
    (reference
     (or (reference-wire value)
         (error 'js-error :message "Released reference")))
    ((or boolean float simple-string)             value)
    ((integer -9007199254740991 9007199254740991) value)
    (string (coerce value 'simple-string))
    (otherwise
     (error "Cannot pass ~S to JavaScript." value))))

(defun %js (operation &rest arguments)
  (declare (optimize (speed 3)))
  (let ((v (make-array (length arguments))))
    (loop :for arg :in arguments
          :for i :from 0
          :do (setf (svref v i) (%encode arg)))
    (%decode (%jffi-call operation v))))

;; At known arities build the argument vector directly, without an &REST
;; list and a second traversal. Keep %JS callable by APPLY as well.
(define-compiler-macro %js (operation &rest arguments)
  `(%decode
    (%jffi-call ,operation
     (vector ,@(mapcar (cl:lambda (arg) `(%encode ,arg)) arguments)))))

(defun eval (expression)
  "Evaluate JavaScript EXPRESSION.
Return the JS result as lisp values.

Parameters:
+ EXPRESSION: string of JS expression
"
  (declare (type string expression))
  (%js +js-eval+ expression))

(defun oget (object &rest properties)
  "Read consecutive JS PROPERTIES of OBJECT.
Return the JS result as lisp values.

Parameters:
+ OBJECT: the JS object
+ PROPERTIES:
  + string: like (oget *document* \"title\")
  + integer: like (oget js-arr 0)

  the properties getter can be chained, so

      (oget (oget obj prop1) prop2)

  is equal to calling

      (oget obj prop1 prop2)
"
  (declare (type reference object))
  (if properties (apply #'%js +js-oget+ object properties) object))

(define-compiler-macro oget (object &rest properties)
  (multiple-value-bind (base keys)
      (%oget-path (list* 'oget object properties))
    (if keys
        ;; Flatten (oget (oget ... PROPS) PROPS) into one property chain.
        `(%js +js-oget+ ,base ,@keys)
        object)))

(defun (setf oget) (value object &rest keys)
  (unless keys (error "Missing JavaScript property."))
  (%js +js-set+
       (if (cdr keys)
           (apply #'oget object (butlast keys))
           object)
       (car (last keys))
       value)
  value)

(defun call (function &rest args)
  "Call a JS FUNCTION with ARGS.
Return the JS result as lisp value.
If FUNCTION is not a JFFI reference, call it as a Lisp function with FUNCALL."
  (if (reference-p function)
      (apply #'%js +js-call+ function +undefined+ args)
      (apply #'funcall function args)))

(define-compiler-macro call (function &rest args &environment environment)
  (if (and (consp function) (eq (car function) 'oget) (cddr function))
      (multiple-value-bind (base keys) (%oget-path function)
        (if (and keys
                 (every (cl:lambda (arg)
                          (%simple-call-argument-p arg environment))
                        args))
            ;; Constants and plain variable reads have no evaluation effects:
            ;; bind them in source order, then traverse the path and invoke in
            ;; one transition without allocating receiver handles.
            (let ((bindings '()))
              (flet ((bind (form)
                       (if (constantp form environment)
                           form
                           (let ((temp (gensym "VALUE")))
                             (push (list temp form) bindings)
                             temp))))
                (let* ((base-var (bind base))
                       (key-vars (mapcar #'bind keys))
                       (arg-vars (mapcar #'bind args))
                       (form `(%js +js-method-call+
                                    ,(length keys)
                                    ,base-var ,@key-vars ,@arg-vars)))
                  (if bindings
                      `(let* ,(nreverse bindings) ,form)
                      form))))
            ;; General arguments need the receiver resolved before they run.
            (let* ((prefix (if (cdr keys)
                               `(oget ,base ,@(butlast keys))
                               base))
                   (receiver (gensym "RECEIVER")))
              `(let ((,receiver ,prefix))
                 (%js +js-call+
                      (oget ,receiver ,(car (last keys)))
                      ,receiver
                      ,@args)))))
      (let ((callee (gensym "CALLEE")))
        `(let ((,callee ,function))
           (if (reference-p ,callee)
               (%js +js-call+ ,callee +undefined+ ,@args)
               (funcall ,callee ,@args))))))

(defun new (constructor &rest args)
  "Construct a new JS object via CONSTRUCTOR with ARGS.
Return the JS result as lisp value.

Parameters:
+ CONSTRUCTOR: a JS value
+ ARGS: arguments passed to construct the JS result
"
  (declare (type reference constructor))
  (apply #'%js +js-new+ constructor args))

(define-compiler-macro new (constructor &rest args)
  `(%js +js-new+ ,constructor ,@args))

(defun typeof (object)
  "JS typeof for references, Lisp type for values already converted to Lisp."
  (typecase object
    (reference (%js +js-typeof+ object))
    (otherwise (type-of object))))

(defun instanceof (object constructor) (%js +js-instanceof+ object constructor))
(defun in (key object) (%js +js-in+ key object))
(defun js-eq (a b) (%js +js-eq+ a b))

(defun release (reference)
  "Drop a JS handle and unregister its callback, if any. Idempotent."
  (let ((wire (reference-wire reference)))
    (when (and wire (> (car wire) 1))
      (when (reference-callback reference)
        (remhash (reference-callback reference) *callbacks*))
      ;; Drop directly; the eventual finalizer's duplicate drop is harmless.
      ;; Cancelling here would rescan the global finalizer list per release.
      (%drop (car wire))
      (setf (reference-wire reference) nil)))
  nil)

(defun %callback-args (count)
  ;; The primitive returns raw wire values; decode each one so references
  ;; keep their wrappers and finalizers.
  (mapcar #'%decode (%jffi-call +js-callback-args+ (vector count))))

(defun %dispatch (id count)
  ;; A collected JS function can no longer call its Lisp closure. ID zero
  ;; is reserved for these notifications; COUNT then names the callback.
  (when (zerop id)
    (return-from %dispatch (remhash count *callbacks*)))
  ;; Never unwind a Lisp error through a JS frame. JS throws it at the
  ;; callback boundary, where an enclosing J:CALL can catch it normally.
  (handler-case
      (let ((function (or (gethash id *callbacks*)
                          (error "Released Lisp callback."))))
        (%js +js-callback-reply+
             (apply function (%callback-args count))))
    (error (e) (%js +js-callback-error+ (princ-to-string e)))))

(defun callback (function)
  "Return a stable JS function. Call RELEASE after removing its listeners."
  (check-type function function)
  (let* ((id  (incf *next-callback*))
         (ref (%js +js-callback+ id)))
    (setf (gethash id *callbacks*) function (reference-callback ref) id)
    ref))

(defmacro lambda (lambda-list &body body)
  "Syntax sugar for (callback (lambda LAMBDA-LIST . BODY)). "
  `(callback (cl:lambda ,lambda-list ,@body)))

(defun %read-path (stream subchar prefix)
  (declare (ignore subchar))
  (let ((keys nil))
    (loop while (eql (peek-char nil stream nil) #\:) do
      (read-char stream)
      (let ((part (with-output-to-string (out)
                    (loop :for c := (peek-char nil stream nil)
                          :while (and c
                                      (or (alphanumericp c)
                                          (find c "_$-")))
                          :do (write-char (read-char stream) out)))))
        (unless *read-suppress*
          (when (zerop (length part)) (error "Empty #j property."))
          (push (if (every #'digit-char-p part)
                    (parse-integer part)
                    part)
                keys))))
    (unless *read-suppress*
      (when (or prefix (null keys)) (error "Expected #j:property."))
      `(oget *global* ,@(nreverse keys)))))

(defun %initialize ()
  (%jffi-call +js-init+ #'%dispatch)
  (setf *global* (%js +js-global+)))

;; #j: expands into Lisp code even when compiling without a JS runtime.
(set-dispatch-macro-character #\# #\j #'%read-path)

(when *available* (%initialize))

;; Console completes the public API before providing the module.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (miser-ext:lock-package "JFFI"))
