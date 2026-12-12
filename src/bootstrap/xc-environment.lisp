(defpackage #:miser-internal/bootstrap/xc-environment
  (:use #:cl)
  (:local-nicknames (#:prim #:miser-internal/kernel/primitives)
                    (#:host #:miser-internal/bootstrap/host))
  (:export #:target-cl-symbol-p)
  (:documentation
   "The cross-compiler's global environment.

The cross-compiler never consults the host's definitions for target code.
This file keeps target macros, compiler macros, symbol macros, special
proclamations, and constants in tables of its own, and implements the
definition and query functions of MISER-INTERNAL/KERNEL/PRIMITIVES over them. It
also defines MISER-XC's shadowed definers as host macros, so that files
loaded into the host record their definitions here too.

A definition of a symbol that is not one of Miser's COMMON-LISP symbols is
also made in the host, so that the host can evaluate target code that uses
it at compile time."))

(in-package #:miser-internal/bootstrap/xc-environment)

(defvar *macros* (make-hash-table :test 'eq)
  "Global macro expanders, by name.")

(defvar *compiler-macros* (make-hash-table :test 'equal)
  "Global compiler macro expanders, by function name: a symbol or (setf symbol).")

(defvar *symbol-macros* (make-hash-table :test 'eq)
  "Global symbol macro expansions, by name.")

(defvar *specials* (make-hash-table :test 'eq)
  "Symbols proclaimed special.")

(defvar *constants* (make-hash-table :test 'eq)
  "Values of constants, by name.")

(defvar *inline* (make-hash-table :test 'equal)
  "INLINE or NOTINLINE, by function name, for functions proclaimed so.")

(defvar *inline-expansions* (make-hash-table :test 'equal)
  "Lambda expressions that inline functions, by function name.")

(defvar *ftypes* (make-hash-table :test 'equal)
  "The types that FTYPE proclamations give functions, by function name.")

(defvar *policy* '()
  "The proclaimed optimize qualities, as (quality . value) entries.")

(defun target-cl-symbol-p (symbol)
  "True if SYMBOL is one of Miser's COMMON-LISP symbols in the host: a symbol of
the host's COMMON-LISP or of MISER-XC."
  (let ((package (symbol-package symbol)))
    (and package
         (or (eq package (find-package '#:common-lisp))
             (eq package (find-package '#:miser-xc))))))

(defun %host-symbol-p (name)
  "True if NAME is a symbol that the host may also define."
  (and (symbolp name) (not (target-cl-symbol-p name)) (not (keywordp name))))

;;;; Queries

(defun prim:%global-macro (name)
  (values (gethash name *macros*)))

(defun prim:%global-compiler-macro (name)
  (values (gethash name *compiler-macros*)))

(defun prim:%global-symbol-macro (name)
  (gethash name *symbol-macros*))

(defun %earmuffed-p (symbol)
  (let ((name (symbol-name symbol)))
    (and (> (length name) 2)
         (char= (char name 0) #\*)
         (char= (char name (1- (length name))) #\*))))

(defun prim:%global-special-p (name)
  (or (gethash name *specials*)
      (and (target-cl-symbol-p name) (%earmuffed-p name))))

(defun prim:%global-constant (name)
  (multiple-value-bind (value foundp) (gethash name *constants*)
    (cond (foundp (values value t))
          ((or (keywordp name) (eq name t) (eq name nil)) (values name t))
          ((and (target-cl-symbol-p name) (constantp name) (boundp name))
           (values (symbol-value name) t))
          (t (values nil nil)))))

(defun prim:%global-inline (name)
  (values (gethash name *inline*)))

(defun prim:%set-global-inline (name status)
  (setf (gethash name *inline*) status)
  name)

(defun prim:%global-inline-expansion (name)
  (values (gethash name *inline-expansions*)))

(defun prim:%set-inline-expansion (name expression)
  (setf (gethash name *inline-expansions*) expression)
  name)

(defun prim:%global-ftype (name)
  (values (gethash name *ftypes*)))

(defun prim:%set-global-ftype (name type)
  (setf (gethash name *ftypes*) type)
  name)

(defun prim:%global-policy ()
  *policy*)

(defun prim:%set-global-policy (policy)
  (setf *policy* policy))

;;;; Definitions

(defun %host-macro (expander)
  "Return a host macro function that expands with EXPANDER in a null environment."
  (lambda (form environment)
    (declare (ignore environment))
    (funcall expander form nil)))

(defun prim:%defmacro (name expander)
  (setf (gethash name *macros*) expander)
  (when (%host-symbol-p name)
    (setf (macro-function name) (%host-macro expander)))
  name)

(defun prim:%define-compiler-macro (name expander)
  (setf (gethash name *compiler-macros*) expander)
  name)

(defun prim:%define-symbol-macro (name expansion)
  (setf (gethash name *symbol-macros*) expansion)
  (when (%host-symbol-p name)
    (eval `(define-symbol-macro ,name ,expansion)))
  name)

(defun prim:%defconstant (name value)
  (setf (gethash name *constants*) value)
  ;; Read-time evaluation needs the shadowed MISER-XC constants as well.
  (when (and (not (boundp name)) (not (eq (symbol-package name) (find-package '#:common-lisp))))
    (eval `(defconstant ,name ',value)))
  name)

(defun prim:%proclaim-special (name)
  (setf (gethash name *specials*) t)
  (when (%host-symbol-p name)
    (proclaim `(special ,name)))
  name)

(defun prim:%defun (name function)
  (remhash name *macros*)
  (when (%host-symbol-p name)
    (setf (fdefinition name) function))
  name)

(defun %quality (entry)
  "Return the optimize ENTRY, a quality or (quality value), as (quality . value)."
  (cond ((consp entry) (cons (first entry) (second entry)))
        (t (cons entry 3))))

(defun miser-xc:proclaim (specification)
  "Proclaim SPECIFICATION in the cross-compiler's environment."
  (case (first specification)
    ((special)
     (dolist (name (rest specification))
       (prim:%proclaim-special name)))
    ((inline notinline)
     (dolist (name (rest specification))
       (prim:%set-global-inline name (first specification))))
    ((ftype)
     (dolist (name (cddr specification))
       (prim:%set-global-ftype name (second specification))))
    ((optimize)
     (let ((policy (prim:%global-policy)))
       (dolist (entry (rest specification))
         (let ((quality (%quality entry)))
           (setf policy (cons quality (remove (car quality) policy :key 'car)))))
       (prim:%set-global-policy policy)))
    (otherwise nil))
  nil)

(defun miser-xc:find-package (designator)
  "Return the host package that the target package DESIGNATOR stands for."
  (cond ((packagep designator) designator)
        (t (find-package (host:host-package-name designator)))))

(defun miser-xc:package-name (package)
  "Return the name of the target package that the host PACKAGE stands for."
  (let ((name (package-name (cond ((packagep package) package)
                                   (t (miser-xc:find-package package))))))
    (cond ((string= name "MISER-XC") "COMMON-LISP")
          ((string= name "MISER-XC-USER") "COMMON-LISP-USER")
          (t name))))

(defun prim:%defpackage (name options)
  "Define the host package that stands for the package NAME, unless it exists:
the host has then loaded the same definition, or for a file that the host
loads before MISER-XC exists, such as src/layout.lisp, its own version.
OPTIONS is the plist of normalized options that Miser's DEFPACKAGE makes."
  (let ((host-name (host:host-package-name name)))
    (unless (find-package host-name)
      (eval (host:rewrite-defpackage
             (list* 'defpackage host-name
                    (loop :for (key value) :on options :by #'cddr
                          :collect (case key
                                     ((:documentation :size) (list key value))
                                     (otherwise (cons key value)))))))))
  name)

(defun prim:%in-package (name)
  (setf *package* (or (miser-xc:find-package name)
                      (error "There is no package named ~S." name)))
  name)

;;;; Host macros for MISER-XC's definers

(defun %expander (name lambda-list body &optional compiler-macro-p)
  "Return the form of the expander of a macro, or of a compiler macro if
COMPILER-MACRO-P, with NAME, LAMBDA-LIST, and BODY, as Miser's own DEFMACRO
makes it. MISER-INTERNAL/KERNEL/EARLY-MACROS, which defines that, is loaded after this
file and before the first definition."
  (funcall (find-symbol "MACRO-EXPANDER" '#:miser-internal/kernel/early-macros)
           name lambda-list body compiler-macro-p))

(defmacro miser-xc:defmacro (name lambda-list &body body)
  "Define NAME as a macro in the cross-compiler's environment, and in the host
if NAME is not a COMMON-LISP symbol."
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (prim:%defmacro ',name ,(%expander name lambda-list body))))

(defmacro miser-xc:define-compiler-macro (name lambda-list &body body)
  "Define NAME's compiler macro in the cross-compiler's environment."
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (prim:%define-compiler-macro ',name ,(%expander name lambda-list body t))))

(defmacro miser-xc:define-symbol-macro (name expansion)
  "Define NAME as a symbol macro in the cross-compiler's environment, and in the
host if NAME is not a COMMON-LISP symbol."
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (prim:%define-symbol-macro ',name ',expansion)))

(defmacro miser-xc:defconstant (name value &optional documentation)
  "Define NAME as a constant in the cross-compiler's environment, and in the
host if NAME is not a COMMON-LISP symbol."
  (declare (ignore documentation))
  `(eval-when (:compile-toplevel :load-toplevel :execute)
     (prim:%defconstant ',name ,value)))

(defmacro miser-xc:deftype (name lambda-list &body body)
  "Define NAME as a type in the host, if it is not a COMMON-LISP symbol."
  (when (%host-symbol-p name)
    `(deftype ,name ,lambda-list ,@body)))

(defmacro prim:named-lambda (name lambda-list &body body)
  "In the host, a lambda expression; NAME names the function in Miser only."
  (declare (ignore name))
  `(lambda ,lambda-list ,@body))
