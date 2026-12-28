(eval-when (:compile-toplevel :load-toplevel :execute)
  (require "jffi")
  ;; Allow explicit reloads of the DOM tape.
  (when (find-package :jffi/dom) (miser-ext:unlock-package :jffi/dom)))

(defpackage #:jffi/dom
  (:nicknames #:dom)
  (:use #:cl)
  (:export
   #:dom
   #:create-element
   #:create-div
   #:create-img
   #:create-button
   #:create-span
   #:query-select
   #:?
   #:query-select-all
   #:query-select-all!
   #:?!
   #:parent
   #:id
   #:inner-html
   #:style
   #:width
   #:height
   #:left
   #:top
   #:margin
   #:margin-left
   #:margin-right
   #:margin-top
   #:margin-bottom
   #:padding
   #:padding-left
   #:padding-right
   #:padding-top
   #:padding-bottom
   #:visiblep
   #:show
   #:hide))

(in-package #:jffi/dom)

;; Reuse the same GC-managed wire as the underlying JS object. Elements
;; can be used directly in the core API without a second host reference.
(defstruct (dom (:include jffi/core::reference) (:constructor %dom (wire))))

(defun element (ref)
  (unless (eq ref j:+null+) (%dom (jffi/core::reference-wire ref))))

(defun document () (j:oget jffi/core::*global* "document"))

(defun create-element (tag &key parent id class text src)
  "Create an element.

Parameters:
+ TAG: create a <TAG>...</TAG>;
+ PARENT: if given, attach created element as PARENT child;
+ ID: if given, the id of DOM element;
+ CLASS: CSS class;
+ TEXT: textContent of element;
+ SRC: the src attribute
"
  (let ((node (element (j:call (j:oget (document) "createElement") tag))))
    (when id     (setf (j:oget node "id")          id))
    (when class  (setf (j:oget node "className")   class))
    (when text   (setf (j:oget node "textContent") text))
    (when src    (setf (j:oget node "src")         src))
    (when parent (j:call (j:oget parent "appendChild") node))
    node))

(defmacro define-creator (name tag)
  ;; parent, id, class, text and src give hints in editors
  `(defun ,name (&rest keys
                 &key parent id class text src styles
                 &allow-other-keys)
     ,(format nil "Create <~A>...</~A>.
See also `create-element'. "
              tag tag)
     (declare (ignore parent id class text src))
     (let ((node (apply #'create-element ,tag keys)))
       (when style
         (loop :for (style . value) :in styles
               :do (setf (style node style) value)))
       node)))

(define-creator create-div    "div")
(define-creator create-img    "img")
(define-creator create-button "button")
(define-creator create-span   "span")

(defun query-select (query &optional (root (document)))
  (element (j:call (j:oget root "querySelector") query)))

(defun ? (query &optional (root (document))) (query-select query root))

(defun query-select-all (query &optional (root (document)))
  "Return the native static NodeList.
Use QUERY-SELECT-ALL! for a Lisp list."
  (j:call (j:oget root "querySelectorAll") query))

(defun query-select-all! (query &optional (root (document)))
  (let ((nodes (query-select-all query root)))
    (loop :for i :below (j:oget nodes "length")
          :collect (element (j:oget nodes i)))))

(defun ?! (query &optional (root (document))) (query-select-all! query root))

(defun parent (node) (element (j:oget node "parentElement")))

(defun id (node)
  "Return NODE's id attribute. "
  (declare (type dom node))
  (j:oget node "id"))

(defun (setf id) (value node)
  (declare (type dom node)
           (type string value))
  (setf (j:oget node "id") value))

(defun inner-html (node)
  "Return NODE's raw HTML content. "
  (declare (type dom node))
  (j:oget node "innerHTML"))

(defun (setf inner-html) (value node)
  (declare (type dom node)
           (type string value))
  (setf (j:oget node "innerHTML") value))

(defun style (node property)
  (j:call (j:oget node "style" "getPropertyValue") property))

(defun (setf style) (value node property)
  (j:call (j:oget node "style" "setProperty") property value)
  value)

(defun %css-unit-name (unit)
  (case unit
    (:px "px")
    (:em "em")
    (:vh "vh")
    (:vw "vw")
    (otherwise
     (error "Unsupported CSS unit: ~S" unit))))

;; Return CSS text for VALUE in UNIT.
;; With UNIT NIL, VALUE is already text.
(defun %value-to-unit (value unit)
  (if (null unit)
      (progn
        (unless (stringp value)
          (error 'type-error :datum value :expected-type 'string))
        value)
      (progn
        (unless (realp value)
          (error 'type-error :datum value :expected-type 'real))
        (let ((number (if (integerp value)
                          (format nil "~D" value)
                          (format nil "~F" value))))
          (concatenate 'string number (%css-unit-name unit))))))

(defun %css-number-text-p (text)
  (and (plusp (length text))
       (every (lambda (character)
                (or (digit-char-p character)
                    (find character "+-.eE")))
              text)
       (let ((first (char text 0)))
         (or (digit-char-p first)
             (find first "+-.")))))

(defun %unit-to-value (value unit)
  "Parse CSS text VALUE into a number in UNIT. With UNIT NIL, return text."
  (unless (stringp value)
    (error 'type-error :datum value :expected-type 'string))
  (let ((text (string-trim '(#\Space #\Tab #\Newline #\Return) value)))
    (if (null unit)
        text
        (when (plusp (length text))
          (let* ((suffix (%css-unit-name unit))
                 (suffix-length (length suffix))
                 (length (length text)))
            (when (or (< length suffix-length)
                      (not (string= suffix text
                                    :start2 (- length suffix-length))))
              (error "CSS value ~S is not in unit ~A." value suffix))
            (let ((number-text (subseq text 0 (- length suffix-length))))
              (unless (%css-number-text-p number-text)
                (error "Invalid CSS value ~S." value))
              (let ((number (let ((*read-eval* nil))
                              (read-from-string number-text))))
                (unless (realp number)
                  (error "Invalid CSS value ~S." value))
                number)))))))

(defmacro define-style (name property)
  `(progn
     (defun ,name (node &optional unit)
       (declare (type dom node))
       (%unit-to-value (style node ,property) unit))
     (defun (setf ,name) (value node &optional unit)
       (declare (type dom node))
       (setf (style node ,property) (%value-to-unit value unit))
       value)))

(define-style width  "width")
(define-style height "height")
(define-style left   "left")
(define-style top    "top")

(define-style margin        "margin")
(define-style margin-left   "margin-left")
(define-style margin-right  "margin-right")
(define-style margin-top    "margin-top")
(define-style margin-bottom "margin-bottom")

(define-style padding        "padding")
(define-style padding-left   "padding-left")
(define-style padding-right  "padding-right")
(define-style padding-top    "padding-top")
(define-style padding-bottom "padding-bottom")

(defun visiblep (node)
  "Test if NODE is visible. "
  (declare (type dom node))
  (not (j:oget node "hidden")))

(defun (setf visiblep) (value node)
  (declare (type dom node))
  (let ((visible (not (null value))))
    (setf (j:oget node "hidden") (not visible))
    visible))

(defun show (node) (setf (visiblep node) t))
(defun hide (node) (setf (visiblep node) nil))

(miser-ext:lock-package :jffi/dom)
(provide "jffi-dom")
