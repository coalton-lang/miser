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
   #:make-object
   #:alist-to-object
   #:plist-to-object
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
  (:import-from #:miser-internal/kernel/primitives #:%primitive #:%allocate-vector))

(in-package #:jffi/core)

;; The host loads this module for its reader and macros, not to execute JS.
;; Mask 32 is CAP_JFFI in src/vm/ffi.c. Never probe with an invalid FFI call.
(defparameter *available* (logtest 32 (svref (%primitive 'ffi-info) 0)))

(defun %jffi-call (operation arguments)
  (unless *available*
    (error 'js-error :message "This VM has no JavaScript backend"))
  (%primitive 'foreign-call "%JFFI-CALL" operation arguments))

;; Keep in sync with JS_OP_* in src/wasm/jffi.c.
(defconstant +js-init+            0)    ; (function)
(defconstant +js-eval+            1)    ; (expression[string])
(defconstant +js-global+          2)    ; ()
(defconstant +js-oget+            3)    ; (object[js-ref] &rest keys[string|integer])
(defconstant +js-set+             4)    ; (object[js-ref] key ... value[%encode])
(defconstant +js-call+            5)    ; (function[js-ref] this[js-ref] &rest args[%encode])
(defconstant +js-new+             6)    ; (constructor[js-ref] &rest args[%encode])
(defconstant +js-typeof+          7)    ; (object[js-ref])
(defconstant +js-instanceof+      8)    ; (object[js-ref] constructor[js-ref])
(defconstant +js-in+              9)    ; (key[string|integer] object[js-ref])
(defconstant +js-release+        10)    ; (id[integer])
(defconstant +js-callback+       11)    ; (id[integer])
(defconstant +js-callback-arg+   12)    ; (index[integer])
(defconstant +js-callback-reply+ 13)    ; (value[%encode])
(defconstant +js-callback-error+ 14)    ; (message[string])
(defconstant +js-eq+             15)    ; (a[js-ref] b[js-ref])
(defconstant +js-method-call+    16)    ; (object[js-ref] path-length[integer] &rest keys-and-args[%encode])
(defconstant +js-make-object+    17)    ; (&rest key-value-pairs[%encode])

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

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %camel-case (keyword)
    "Join the nonempty hyphen-separated words of KEYWORD in lower camel case."
    (let* ((name (symbol-name keyword))
           (result (make-string (- (length name) (count #\- name))))
           (i 0)
           (upper nil))
      (loop :for c :across name
            :do (if (char= c #\-)
                    (setf upper (plusp i))
                    (progn
                      (setf (char result i) (if upper (char-upcase c) (char-downcase c))
                            upper nil)
                      (incf i))))
      result)))

;; %encode lisp value -> js value
(defun %encode (value)
  (typecase value
    (reference
     (or (reference-wire value)
         (error 'js-error :message "Released reference")))
    ((or boolean float simple-string
         (integer -9007199254740991 9007199254740991))
     value)
    (keyword (%camel-case value))
    ((or string symbol) (coerce (string value) 'simple-string))
    (otherwise
     (error "Cannot pass ~S to JavaScript." value))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %literal-key-p (form)
    (typep form '(or simple-string keyword (integer -9007199254740991 9007199254740991))))

  (defun %wire-literal-p (form)
    (or (%literal-key-p form) (typep form '(or boolean float))))

  (defun %encode-literal (form)
    (if (keywordp form) (%camel-case form) form)))

(define-compiler-macro %encode (&whole form value)
  (if (%wire-literal-p value) (%encode-literal value) form))

(defun %js (operation &rest arguments)
  (%decode (%jffi-call operation (apply #'vector (mapcar #'%encode arguments)))))

(define-compiler-macro %js (operation &rest arguments)
  ;; A later operand may release a reference, or an earlier conversion may
  ;; signal. Finish evaluating the operands before encoding any of them.
  (let ((op (gensym "OP")))
    (loop :for arg :in arguments
          :for var := (unless (%wire-literal-p arg) (gensym "ARG"))
          :when var :collect (list var arg) :into bindings
          :collect (if var `(%encode ,var) (%encode-literal arg)) :into encoded
          :finally (return `(let* ((,op ,operation) ,@bindings)
                              (%decode (%jffi-call ,op (vector ,@encoded))))))))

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
  + keyword: like (oget node :text-content) for textContent
  + integer: like (oget js-arr 0)

  the properties getter can be chained; when all property names are literal
  simple strings, keywords or safe integers, the following is equivalent to the nested
  form above:

      (oget obj prop1 prop2)
"
  (if properties (apply #'%js +js-oget+ object properties) object))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defun %oget-form-p (form)
    (and (consp form) (eq (first form) 'oget) (cddr form)))

  ;; Moving an outer key before an inner getter is safe only for literals.
  ;; Stop at the first dynamic segment and never splice into the source form.
  (defun %flatten-oget-object (object properties)
    (loop :with keys := ()
          :with static := (every #'%literal-key-p properties)
          :while (and static (%oget-form-p object)
                      (every #'%literal-key-p (cddr object)))
          :do (setf keys (append (cddr object) keys)
                    object (second object))
          :finally (return (cons object keys)))))

(define-compiler-macro oget (&whole form object &rest properties)
  (let ((obj* (%flatten-oget-object object properties)))
    (if (and (endp (cdr obj*))          ; (oget (oget (oget FOO)))
             (endp properties))         ; obj*=(FOO) => FOO
        `(values ,object)
        `(%js +js-oget+ ,@obj* ,@properties))))

(defun (setf oget) (value object &rest keys)
  (unless keys (error "Missing JavaScript property."))
  (if (cdr keys)
      (let* ((n (length keys))
             (slots (%allocate-vector ':simple-vector (+ n 2))))
        (setf (svref slots 0) (%encode object))
        (loop :for key :in keys :for i :from 1
              :do (setf (svref slots i) (%encode key)))
        (setf (svref slots (1+ n)) (%encode value))
        (%decode (%jffi-call +js-set+ slots)))
      (%js +js-set+ object (car keys) value))
  value)

;; DEFSETF binds the place operands before the new value, but leaves literal
;; keywords visible to %JS for compile-time conversion. Don't flatten OBJECT:
;; a nested OGET must run its getters before the new value is evaluated.
(defsetf oget (object &rest keys) (value)
  (if keys
      `(progn (%js +js-set+ ,object ,@keys ,value) ,value)
      `(funcall #'(setf oget) ,value ,object)))

(defun call (function &rest args)
  "Call a JS FUNCTION with ARGS.
Return the JS result as a Lisp value.

Parameters:
+ FUNCTION:
  + JFFI reference: should be a reference to foreign JS function;
  + otherwise, call it as a Lisp function with `funcall';
+ ARGS: arguments used to call the function

Evaluation Notes:
For (j:call #j:foo:bar x y), first get #j:foo, then evaluate X and Y
left to right, then look up BAR and call it with that object as `this'.
For (j:call (j:oget object key) ...), evaluate KEY before the arguments.
With literal keys and only literal arguments (or none), the bridge can
pass the arguments first and resolve the whole path in one JS operation.
Avoid getters with side effects: the method getter runs after the arguments.
"
  (if (reference-p function)
      (apply #'%js +js-call+ function +undefined+ args)
      (apply #'funcall function args)))

(define-compiler-macro call (function &rest args)
  (if (%oget-form-p function)
      (let ((object (second function)) (keys (cddr function)))
        ;; Literal arguments cannot observe a getter. Traverse the whole path
        ;; in JS instead of returning an intermediate receiver to Lisp.
        (if (and (every #'%literal-key-p keys) (every #'%wire-literal-p args))
            (let ((path (%flatten-oget-object function ())))
              `(%js +js-method-call+ ,(first path) ,(length (rest path)) ,@(rest path) ,@args))
            (let ((receiver (if (cdr keys) `(oget ,object ,@(butlast keys)) object)))
              `(%js +js-method-call+ ,receiver 1 ,(car (last keys)) ,@args))))
      ;; Bind nonliteral forms once. Keep keywords visible to %JS for folding,
      ;; but pass the original Lisp values to FUNCALL.
      (let ((fn (gensym "FUNCTION")))
        (loop :for arg :in args
              :for var := (unless (%wire-literal-p arg) (gensym "ARG"))
              :when var :collect (list var arg) :into bindings
              :collect (or var arg) :into vars
              :finally (return `(let ((,fn ,function) ,@bindings)
                                  (if (reference-p ,fn)
                                      (%js +js-call+ ,fn +undefined+ ,@vars)
                                      (funcall ,fn ,@vars))))))))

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

;; Pack runtime lists directly into the wire vector, without a temporary
;; list of encoded values or an APPLY with one argument per key and value.
(defun %object-slots (items stride)
  (let ((n (or (list-length items) (error "Circular JavaScript property list."))))
    (%allocate-vector ':simple-vector (* stride n))))

(defun plist-to-object (plist)
  "Make a plain JS object from alternating keys and values in PLIST."
  (let ((slots (%object-slots plist 1)))
    (loop :for item :in plist :for i :from 0
          :do (setf (svref slots i) (%encode item)))
    (%decode (%jffi-call +js-make-object+ slots))))

(defun alist-to-object (alist)
  "Make a plain JS object from (key . value) pairs in ALIST."
  (let ((slots (%object-slots alist 2)))
    (loop :for pair :in alist :for i :from 0 :by 2
          :do (check-type pair cons)
              (setf (svref slots i) (%encode (car pair))
                    (svref slots (1+ i)) (%encode (cdr pair))))
    (%decode (%jffi-call +js-make-object+ slots))))

(defun make-object (&rest properties)
  "Make a plain JS object from alternating keys and values.
Each key defines an own data property. Later values replace earlier ones."
  (plist-to-object properties))

(define-compiler-macro make-object (&rest properties)
  `(%js +js-make-object+ ,@properties))

(defun typeof (object)
  "Return JS typeof for references.

Parameter:
+ OBJECT:
  + JS reference: return string of JS type
  + lisp values: same as `type-of'
"
  (if (reference-p object)
      (%js +js-typeof+ object)
      (type-of object)))

(defun instanceof (object constructor)
  "Test if OBJECT is type of JS CONSTRUCTOR type.
Return `t' for true, `nil' otherwise.

Parameters:
+ OBJECT: JS reference to object
+ CONSTRUCTOR: JS reference to the JS class (e.g. #j:Date)
"
  (declare (type reference object constructor))
  (the boolean (%js +js-instanceof+ object constructor)))

(defun in (key object)
  "Test if KEY is in OBJECT.
Return `t' for true, `nil' otherwise. "
  (declare (type reference object))
  (the boolean (%js +js-in+ key object)))

(defun js-eq (a b)
  "Test if two JS reference is strict equal (===).
Return `t' for true, `nil' otherwise. "
  (declare (type reference a b))
  (%js +js-eq+ a b))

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

(defun %dispatch (id count &optional a b c)
  ;; A collected JS function can no longer call its Lisp closure. ID zero
  ;; is reserved for these notifications; COUNT then names the callback.
  (when (zerop id)
    (return-from %dispatch (remhash count *callbacks*)))
  ;; Never unwind a Lisp error through a JS frame. JS throws it at the
  ;; callback boundary, where an enclosing J:CALL can catch it normally.
  (handler-case
      (let ((function (gethash id *callbacks*)))
        ;; The fast path already created handles for object arguments.
        ;; Register their finalizers even when the callback was released.
        (when (<= count 3)
          (setf a (%decode a)
                b (%decode b)
                c (%decode c)))
        (unless function
          (error "Released Lisp callback."))
        (case count
          (0 (%encode (funcall function)))
          (1 (%encode (funcall function a)))
          (2 (%encode (funcall function a b)))
          (3 (%encode (funcall function a b c)))
          (otherwise
           (%js +js-callback-reply+
                (apply function (loop :for i :below count
                                      :collect (%js +js-callback-arg+ i)))))))
    (error (e)
      (%js +js-callback-error+ (princ-to-string e))
      nil)))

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
  (let ((keys ()))
    (loop :while (eql (peek-char nil stream nil) #\:) :do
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
