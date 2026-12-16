;;;; style-check: package-name MISER-XC

(defpackage #:miser-xc
  (:use #:cl)
  (:shadow
   ;; Definers whose definitions must reach the cross-compiler's environment.
   #:defmacro #:define-compiler-macro #:define-symbol-macro #:defconstant #:deftype
   #:defvar #:defparameter #:declaim
   ;; Defined by the compiler.
   #:compile-file #:macroexpand #:macroexpand-1 #:macro-function
   #:compiler-macro-function #:*macroexpand-hook* #:constantp #:special-operator-p
   ;; Defined by the bootstrap over the cross-compiler's environment.
   #:proclaim #:find-package #:package-name #:progv #:makunbound #:eval
   ;; Defined by the reader.
   #:*readtable* #:readtable #:readtablep #:copy-readtable #:readtable-case #:read
   #:read-preserving-whitespace #:read-from-string #:read-delimited-list
   #:set-macro-character #:get-macro-character #:make-dispatch-macro-character
   #:set-dispatch-macro-character #:get-dispatch-macro-character #:set-syntax-from-char
   ;; Values that are Miser's own.
   #:*features* #:*gensym-counter* #:gensym #:fixnum #:bignum #:lambda-list-keywords #:pi
   #:most-positive-fixnum #:most-negative-fixnum #:char-code-limit
   #:multiple-values-limit #:call-arguments-limit #:lambda-parameters-limit
   #:array-dimension-limit #:array-rank-limit #:array-total-size-limit
   #:internal-time-units-per-second
   #:boole-clr #:boole-set #:boole-1 #:boole-2 #:boole-c1 #:boole-c2 #:boole-and
   #:boole-ior #:boole-xor #:boole-eqv #:boole-nand #:boole-nor #:boole-andc1
   #:boole-andc2 #:boole-orc1 #:boole-orc2
   #:most-positive-short-float #:least-positive-short-float
   #:least-positive-normalized-short-float #:most-negative-short-float
   #:least-negative-short-float #:least-negative-normalized-short-float
   #:most-positive-single-float #:least-positive-single-float
   #:least-positive-normalized-single-float #:most-negative-single-float
   #:least-negative-single-float #:least-negative-normalized-single-float
   #:most-positive-double-float #:least-positive-double-float
   #:least-positive-normalized-double-float #:most-negative-double-float
   #:least-negative-double-float #:least-negative-normalized-double-float
   #:most-positive-long-float #:least-positive-long-float
   #:least-positive-normalized-long-float #:most-negative-long-float
   #:least-negative-long-float #:least-negative-normalized-long-float
   #:short-float-epsilon #:short-float-negative-epsilon #:single-float-epsilon
   #:single-float-negative-epsilon #:double-float-epsilon #:double-float-negative-epsilon
   #:long-float-epsilon #:long-float-negative-epsilon)
  (:documentation
   "The host's stand-in for Miser's COMMON-LISP package.

MISER-XC exports every external symbol of the host's COMMON-LISP. Those
whose meaning must be Miser's are shadowed: definers, whose host macros
here also record definitions in the cross-compiler's environment; functions
and variables that Miser's reader and compiler define; and constants and
types whose values are Miser's. In the host, Miser's packages use MISER-XC
instead of COMMON-LISP, and the package MISER-XC-USER, which uses MISER-XC,
stands for COMMON-LISP-USER. Genesis writes the symbols of both MISER-XC
and the host's COMMON-LISP as symbols of Miser's COMMON-LISP."))

(in-package #:miser-xc)

(let ((package (cl:find-package '#:miser-xc)))
  (do-external-symbols (symbol '#:common-lisp)
    (export (list (find-symbol (symbol-name symbol) package)) package)))

(unless (cl:find-package '#:miser-xc-user)
  (make-package '#:miser-xc-user :use '(#:miser-xc)))

(cl:deftype fixnum ()
  "Miser's fixnums."
  `(integer ,(miser-internal/layout:constant-value 'cl:most-negative-fixnum)
            ,(miser-internal/layout:constant-value 'cl:most-positive-fixnum)))

(cl:deftype bignum ()
  "Miser's bignums."
  '(and integer (not fixnum)))

(cl:defvar *features*
  '(:miser :ansi-cl :common-lisp :64-bit :little-endian :ieee-floating-point
    :package-local-nicknames :unicode)
  "The features of the target. The operating system and architecture are
added at startup, never when the world is built.")

(cl:defvar *gensym-counter* 0
  "The target's counter, independent of gensyms used by the host's compiler.")

(defun gensym (&optional (x "G"))
  "Make a gensym using the target's counter, including during read-time evaluation."
  (let ((cl:*gensym-counter* *gensym-counter*))
    (prog1 (cl:gensym x)
      (setf *gensym-counter* cl:*gensym-counter*))))

(cl:defconstant lambda-list-keywords
  '(&allow-other-keys &aux &body &environment &key &optional &rest &whole)
  "Miser's lambda list keywords.")

(cl:defconstant most-positive-fixnum (miser-internal/layout:constant-value 'cl:most-positive-fixnum)
  "Miser's largest fixnum.")

(cl:defconstant most-negative-fixnum (miser-internal/layout:constant-value 'cl:most-negative-fixnum)
  "Miser's smallest fixnum.")

(cl:defconstant char-code-limit (miser-internal/layout:constant-value 'cl:char-code-limit)
  "One more than Miser's largest character code.")

(cl:defconstant multiple-values-limit (miser-internal/layout:constant-value 'cl:multiple-values-limit)
  "Miser's exclusive bound on the number of values.")

(cl:defconstant call-arguments-limit (miser-internal/layout:constant-value 'cl:call-arguments-limit)
  "Miser's exclusive bound on the number of arguments.")

(cl:defconstant lambda-parameters-limit
  (miser-internal/layout:constant-value 'cl:lambda-parameters-limit)
  "Miser's exclusive bound on the number of parameters.")

(cl:defconstant array-dimension-limit
  (expt 2 (miser-internal/layout:constant-value 'miser-internal/layout::header-info-bits))
  "Miser's exclusive bound on array dimensions, which the 48-bit info field of a
header holds.")

(cl:defconstant array-total-size-limit array-dimension-limit
  "Miser's exclusive bound on the size of an array.")

(cl:defconstant array-rank-limit 256
  "Miser's exclusive bound on the rank of an array.")

(cl:defconstant internal-time-units-per-second 1000000
  "Miser's internal time units per second.")

(let ((number 0))
  (dolist (name '(boole-clr boole-set boole-1 boole-2 boole-c1 boole-c2 boole-and
                  boole-ior boole-xor boole-eqv boole-nand boole-nor boole-andc1
                  boole-andc2 boole-orc1 boole-orc2))
    (cl:eval `(cl:defconstant ,name ,number))
    (incf number)))
