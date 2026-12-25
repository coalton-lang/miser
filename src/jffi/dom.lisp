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
   #:create-src
   #:create-button
   #:create-span
   #:query-select
   #:?
   #:query-select-all
   #:query-select-all!
   #:?!
   #:parent
   #:style
   #:width
   #:height
   #:left
   #:top
   #:margin
   #:hide))

(in-package #:jffi/dom)

;; Reuse the same GC-managed wire as the underlying JS object. Elements
;; can be used directly in the core API without a second host reference.
(defstruct (dom (:include jffi/core::reference) (:constructor %dom (wire))))

(defun element (ref)
  (unless (eq ref j:+null+) (%dom (jffi/core::reference-wire ref))))

(defun document () (j:oget jffi/core::*global* "document"))

(defun create-element (tag &key parent id class text src)
  "Create an element, optionally attaching it to PARENT after setting its properties."
  (let ((node (element (j:call (j:oget (document) "createElement") tag))))
    (when id     (setf (j:oget node "id") id))
    (when class  (setf (j:oget node "className") class))
    (when text   (setf (j:oget node "textContent") text))
    (when src    (setf (j:oget node "src") src))
    (when parent (j:call (j:oget parent "appendChild") node))
    node))

(defmacro define-creator (name tag)
  `(defun ,name (&rest keys) (apply #'create-element ,tag keys)))

(define-creator create-div "div")
(define-creator create-img "img")
(define-creator create-src "source")
(define-creator create-button "button")
(define-creator create-span "span")

(defun query-select (query &optional (root (document)))
  (element (j:call (j:oget root "querySelector") query)))

(defun ? (query &optional (root (document))) (query-select query root))

(defun query-select-all (query &optional (root (document)))
  "Return the native static NodeList. Use QUERY-SELECT-ALL! for a Lisp list."
  (j:call (j:oget root "querySelectorAll") query))

(defun query-select-all! (query &optional (root (document)))
  (let ((nodes (query-select-all query root)))
    (loop :for i :below (j:oget nodes "length") :collect (element (j:oget nodes i)))))

(defun ?! (query &optional (root (document))) (query-select-all! query root))

(defun parent (node) (element (j:oget node "parentElement")))

(defun style (node property)
  (j:call (j:oget node "style" "getPropertyValue") property))

(defun (setf style) (value node property)
  (j:call (j:oget node "style" "setProperty") property value)
  value)

(defmacro define-style (name property)
  `(progn
     (defun ,name (node &optional (value nil supplied))
       (if supplied (setf (style node ,property) value) (style node ,property)))
     (defun (setf ,name) (value node) (setf (style node ,property) value))))

(define-style width "width")
(define-style height "height")
(define-style left "left")
(define-style top "top")
(define-style margin "margin")

(defun hide (node &optional (hidden t))
  (setf (j:oget node "hidden") (not (null hidden))))

(miser-ext:lock-package :jffi/dom)
(provide "jffi-dom")
