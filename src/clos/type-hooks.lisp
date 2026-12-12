(defpackage #:miser-internal/clos/type-hooks
  (:use #:cl #:miser-internal/clos/metaobjects)
  (:import-from #:miser-mop #:classp)
  (:local-nicknames (#:types #:miser-internal/types/classes))
  (:export #:install)
  (:documentation "Connect the type system's class queries after the class graph exists."))

(in-package #:miser-internal/clos/type-hooks)

(defun install ()
  "Install the type system's class queries over the bootstrapped CLOS namespace."
  (types:register-class-hooks
   :find-class (lambda (name &optional environment) (find-class name nil environment))
   :classp #'classp
   :class-name #'c-name
   :subclassp (lambda (sub super) (and (classp sub) (subclassp sub super)))
   :class-typep (lambda (object designator)
                  (let ((class (if (symbolp designator) (find-class designator nil) designator)))
                    (and class (subclassp (class-of object) class))))
   :class-of-name (lambda (object)
                    (let* ((class (class-of object)) (name (c-name class)))
                      (if (and name (eq class (find-class name nil))) name class)))))
