(eval-when (:compile-toplevel :load-toplevel :execute)
  (require "miser-gray"))

(defpackage #:jffi/console
  (:use #:cl #:jffi)
  (:shadowing-import-from #:jffi #:eval #:lambda)
  (:local-nicknames (#:gray #:miser-gray))
  (:import-from #:miser-ext #:lock-package #:unlock-package))

(in-package #:jffi/console)

;; Both CONSOLE-STREAM and *CONSOLE* belong to JFFI. DEFVAR proclaims
;; *CONSOLE* special at compile time, before the console tape is loaded.
(eval-when (:compile-toplevel :load-toplevel :execute)
  (unlock-package "JFFI"))

(defclass console-stream (gray:fundamental-character-output-stream)
  ((line :initform (make-string-output-stream) :reader line-buffer)
   (column :initform 0 :accessor column)))

(defun flush-line (stream)
  (let ((line (get-output-stream-string (line-buffer stream))))
    (setf (column stream) 0)
    (j:call (j:oget (j:oget jffi/core::*global* "console") "log") line))
  nil)

(defmethod gray:stream-write-char ((stream console-stream) character)
  (if (char= character #\Newline)
      (flush-line stream)
      (progn (write-char character (line-buffer stream)) (incf (column stream))))
  character)

(defmethod gray:stream-write-string ((stream console-stream) string &optional (start 0) end)
  (loop :for nl := (position #\Newline string :start start :end end)
        :for stop := (or nl end (length string))
        :do (write-string string (line-buffer stream) :start start :end stop)
            (incf (column stream) (- stop start))
        :while nl
        :do (flush-line stream)
            (setf start (1+ nl)))
  string)

(defmethod gray:stream-line-column ((stream console-stream)) (column stream))

(defmethod gray:stream-finish-output ((stream console-stream))
  (unless (zerop (column stream))
    (flush-line stream)))

(defmethod gray:stream-force-output ((stream console-stream))
  (gray:stream-finish-output stream))

(defmethod gray:stream-clear-output ((stream console-stream))
  (get-output-stream-string (line-buffer stream))
  (setf (column stream) 0)
  nil)

(declaim (type console-stream *console*))
(defvar *console* (make-instance 'console-stream)
  "The default `console-stream' that writes to console. ")

(defun finish-console-output ()
  (finish-output *console*))

(when jffi/core::*available*
  ;; PRINT starts a line but does not end it.
  (pushnew 'finish-console-output miser-sys:*exit-hooks*)
  ;; The debugger also reads commands, so keep the original input side.
  (unless (and (typep *debug-io* 'two-way-stream)
               (eq (two-way-stream-output-stream *debug-io*) *console*))
    (setf *debug-io* (make-two-way-stream *debug-io* *console*))))

(eval-when (:compile-toplevel :load-toplevel :execute)
  (lock-package "JFFI"))
(provide "jffi")
(provide "JFFI")
