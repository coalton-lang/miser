(defpackage #:miser-internal/clos/type-hooks
  (:use #:cl #:miser-internal/clos/metaobjects)
  (:import-from #:miser-internal/clos/storage #:*constructor-epoch*)
  (:import-from #:miser-internal/types/deftype #:cached-typep)
  (:import-from #:miser-mop #:classp)
  (:local-nicknames (#:types #:miser-internal/types/classes))
  (:export #:install)
  (:documentation "Connect the type system's class queries after the class graph exists."))

(in-package #:miser-internal/clos/type-hooks)

(defun %find-class (name &optional environment)
  (find-class name nil environment))

(defun %class-typep (object designator)
  (let ((class (if (symbolp designator) (find-class designator nil) designator)))
    (and class (subclassp (class-of object) class))))

(defun %cache-class (name cache)
  (let ((epoch *constructor-epoch*)
        (class (find-class name nil)))
    (when class
      (setf (car cache) (cons epoch class)))
    class))

(defun cached-typep (object name cache)
  "Test OBJECT against the constant NAME, caching its class until FIND-CLASS
changes. Other meanings of NAME still go through TYPEP."
  (let* ((entry (car cache))
         (class (and (types:class-type-name-p name)
                     (eq types:*find-class-hook* #'%find-class)
                     (eq types:*class-typep-hook* #'%class-typep)
                     (if (eq (car entry) *constructor-epoch*)
                         (cdr entry)
                         (%cache-class name cache)))))
    (if class
        (and (subclassp (class-of object) class) t)
        (typep object name))))

(defun install ()
  "Install the type system's class queries over the bootstrapped CLOS namespace."
  (types:register-class-hooks
   :find-class #'%find-class
   :classp #'classp
   :class-name #'c-name
   :subclassp (lambda (sub super) (and (classp sub) (subclassp sub super)))
   :class-typep #'%class-typep
   :class-of-name (lambda (object)
                    (let* ((class (class-of object)) (name (c-name class)))
                      (if (and name (eq class (find-class name nil))) name class)))))
