(defpackage #:miser-internal/pprint/columns
  (:use #:cl)
  (:export
   #:output-stream
   #:column-after-string
   #:tab-width
   #:stream-line-length
   #:*stream-line-length-function*)
  (:documentation "Column arithmetic and stream margins shared by FORMAT and the pretty printer."))

(in-package #:miser-internal/pprint/columns)

(defvar *stream-line-length-function* nil
  "Optional stream-layer function (stream) -> positive line length or NIL if unknown.")

(defun output-stream (stream)
  (cond ((null stream) *standard-output*)
        ((eq stream t) *terminal-io*)
        (t stream)))

(defun column-after-string (column text)
  "Advance COLUMN across TEXT, treating tabs as eight-column stops."
  (loop :for character :across text
        :do (case character
              ((#\Newline #\Return #\Page) (setq column 0))
              ((#\Tab) (incf column (- 8 (mod column 8))))
              (otherwise (incf column))))
  column)

(defun stream-line-length (stream)
  "Ask the stream layer for STREAM's line length, or return NIL if unknown."
  (cond (*stream-line-length-function*
         (let ((length (funcall *stream-line-length-function* (output-stream stream))))
           (unless (or (null length) (and (integerp length) (plusp length)))
             (error "Invalid stream line length: ~S." length))
           length))
        (t nil)))

(defun tab-width (kind colnum colinc column section)
  "Return the number of spaces to the requested line or section tab stop."
  (let* ((origin (if (member kind '(:section :section-relative)) section 0))
         (relative (- column origin)))
    (cond
      ((member kind '(:line-relative :section-relative))
       (+ colnum (if (zerop colinc) 0 (mod (- (+ relative colnum)) colinc))))
      ((< relative colnum) (- colnum relative))
      ((zerop colinc) 0)
      (t (- colinc (mod (- relative colnum) colinc))))))
