(defpackage #:miser-internal/kernel/widetags
  (:use #:cl)
  #.(cons ':export
          (append (mapcar (lambda (name) (format nil "+WIDETAG-~A+" name))
                          miser-internal/layout:*widetags*)
                  (mapcar (lambda (name) (format nil "+TYPE-CODE-~A+" name))
                          miser-internal/layout:*immediate-type-codes*)))
  (:documentation
   "Constants for the widetags and immediate type codes of src/layout.lisp,
computed when this file is read: +WIDETAG-name+ for each widetag, such as
+WIDETAG-U8-VECTOR+, and +TYPE-CODE-name+ for each type code of an object
without a header, such as +TYPE-CODE-FIXNUM+. %TYPE-CODE returns a headered
object's widetag or another object's type code."))

(in-package #:miser-internal/kernel/widetags)

(macrolet ((define-type-codes ()
             (flet ((constant (prefix name value)
                      `(defconstant ,(intern (format nil "+~A-~A+" prefix name)
                                             '#:miser-internal/kernel/widetags)
                         ,value)))
               `(progn
                  ,@(mapcar (lambda (name) (constant "WIDETAG" name (miser-internal/layout:widetag name)))
                            miser-internal/layout:*widetags*)
                  ,@(mapcar (lambda (name)
                              (constant "TYPE-CODE" name (miser-internal/layout:type-code name)))
                            miser-internal/layout:*immediate-type-codes*)))))
  (define-type-codes))
