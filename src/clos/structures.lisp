(defpackage #:miser-internal/clos/structures
  (:use #:cl #:miser-internal/clos/storage #:miser-internal/clos/metaobjects)
  (:import-from #:miser-internal/kernel/objects #:allocate-structure)
  (:local-nicknames (#:st #:miser-internal/kernel/defstruct) (#:classes #:miser-internal/clos/classes)
                    (#:mop #:miser-mop))
  (:export #:structure-class-for #:read-location #:write-location #:allocate-structure-instance)
  (:documentation "Realize a DEFSTRUCT layout's class on first use, not once per layout at cold init."))

(in-package #:miser-internal/clos/structures)

(defun %slot-args (description)
  (list ':name (st:slot-description-name description)
        ':type (st:slot-description-type description)
        ':initform (st:slot-description-initform description)
        ':readers (list (st:slot-description-accessor description))))

(defun %layout-class (layout)
  (or (st:layout-class layout)
      (setf (st:layout-class layout)
            (let ((class (gethash (st:layout-name layout) *classes*)))
              (cond ((null class) (%realize-layout layout nil))
                    ;; A structure redefined with a new layout has the same
                    ;; class, made again from that layout.
                    ((and (eq (class-of class) (find-class 'structure-class))
                          (not (%realizes-p class layout)))
                     (%realize-layout layout class))
                    (t class))))))

(defun %realizes-p (class layout)
  "True if the structure class CLASS has the parent and the slots of LAYOUT."
  (let ((wrapper (c-wrapper class))
        (parent (st:layout-parent layout))
        (descriptions (st:layout-slots layout)))
    (and wrapper
         (or (null parent) (equal (c-supers class) (list (%layout-class parent))))
         (= (length (wrapper-slots wrapper)) (length descriptions))
         (every (lambda (description)
                  (let ((slot (find (st:slot-description-name description) (wrapper-slots wrapper)
                                    :key #'s-name)))
                    (and slot (eql (s-location slot) (st:slot-description-index description)))))
                descriptions))))

(defun %realize-layout (layout class)
  "Make the structure class of LAYOUT, or remake CLASS as that class."
  (let* ((name (st:layout-name layout))
         (class (cond (class
                       (dolist (super (c-supers class))
                         (mop:remove-direct-subclass super class))
                       class)
                      (t (classes:empty-class name (find-class 'structure-class)))))
         (parent-layout (st:layout-parent layout))
         (parent (%layout-class parent-layout))
         (inherited (st:layout-length parent-layout))
         (descriptions (st:layout-slots layout))
         (direct nil))
    (dolist (d descriptions)
      (when (>= (st:slot-description-index d) inherited)
        (push (classes:new-slot class (%slot-args d) t) direct)))
    (setf (c-supers class) (list parent)
          (c-direct-slots class) (nreverse direct))
    (classes:finalize-class class)
    (dolist (s (wrapper-slots (c-wrapper class)))
      (let ((d (find (s-name s) descriptions :key #'st:slot-description-name)))
        (setf (s-location s) (st:slot-description-index d))))
    (mop:add-direct-subclass parent class)
    (setf (gethash name *classes*) class)))

(defun structure-class-for (name object)
  "Find the structure class of OBJECT, or that of a named structure when OBJECT is NIL.
Record the class's wrapper in OBJECT's layout, where CLASS-OF finds it next time."
  (let* ((layout (if object (st:layout-of object) (st:find-layout name)))
         (class (and layout (%layout-class layout))))
    (when (and class object)
      (setf (st:layout-wrapper layout) (c-wrapper class)))
    class))

(defun read-location (object index)
  "Read physical structure slot INDEX of OBJECT."
  (st:structure-ref object index))

(defun write-location (object index value)
  "Store VALUE in physical structure slot INDEX of OBJECT."
  (setf (st:structure-ref object index) value))

(defun allocate-structure-instance (class)
  "Allocate fresh storage using CLASS's native structure layout, without running a constructor."
  (allocate-structure (c-name class)))
