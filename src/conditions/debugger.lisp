(defpackage #:miser-internal/conditions/debugger
  (:use #:cl #:miser-internal/kernel/primitives #:miser-internal/kernel/widetags)
  (:import-from #:miser-internal/kernel/symbols #:function-defined-p)
  (:import-from #:miser-internal/conditions/types
                #:conditionp #:condition-of-type-p #:condition-type-name)
  (:import-from #:miser-internal/conditions/signals #:*handler-clusters*)
  (:import-from #:miser-ext
                #:*invoke-debugger-hook* #:disable-debugger #:enable-debugger #:backtrace)
  (:documentation
   "The debugger: INVOKE-DEBUGGER, BREAK, and the standard debugger, which
reports a condition and its restarts on *DEBUG-IO* and reads commands from it
until one transfers control. A restart's number, or its name as a keyword,
invokes it; :BACKTRACE shows the innermost frames of the stack; anything else
is a form to evaluate, in a nested debugger if it signals an error.

INVOKE-DEBUGGER calls *INVOKE-DEBUGGER-HOOK* before *DEBUGGER-HOOK*.
DISABLE-DEBUGGER sets it to report the condition and a
backtrace on *ERROR-OUTPUT* and exit with status 1. INVOKE-DEBUGGER does the
same once stripping has removed the standard debugger, the executable feature
:DEBUGGER.

Reports bind *PRINT-PRETTY* to NIL. If a report cannot be printed, as while
Miser initializes, the debugger writes the type of the condition and the
names of the functions on the stack without the printer, and exits with
status 1."))

(in-package #:miser-internal/conditions/debugger)

(defvar *debugger-hook* nil
  "NIL, or a function of a condition and itself that INVOKE-DEBUGGER calls, with
this variable bound to NIL, before it enters the debugger.")

(defvar *invoke-debugger-hook* nil
  "NIL, or a function of a condition and itself that INVOKE-DEBUGGER calls, with
this variable bound to NIL, before *DEBUGGER-HOOK*; BREAK does not rebind it.")

(defvar *debug-level* 0
  "The number of debuggers that are running.")

(defvar *nesting* 0
  "The number of calls of INVOKE-DEBUGGER that are active.")

(defvar *first-condition* nil
  "The condition of the outermost active call of INVOKE-DEBUGGER.")

(defconstant +nesting-limit+ 10
  "The number of nested calls of INVOKE-DEBUGGER after which it gives up, which
an error in the debugger itself causes.")

;;;; Backtraces

(defun %function-name (function)
  "Return the name of FUNCTION's template, or NIL."
  (let ((template (cond ((= (%type-code function) +widetag-closure+)
                         (%object-ref function ':closure ':template))
                        (t function))))
    (cond ((= (%type-code template) +widetag-template+) (%object-ref template ':template ':name))
          (t nil))))

(defun %frames (count)
  "Return the functions of up to COUNT frames, innermost first, from the frame
below that of INVOKE-DEBUGGER, or if it has none, from the caller's caller."
  (let* ((top (%primitive 'frames 2 64))
         (start (do ((i 0 (+ i 2)))
                    ((>= i (%header-info top)) 2)
                  (when (eq (svref top i) #'invoke-debugger)
                    (return (+ 3 (ash i -1))))))
         (frames (%primitive 'frames start count))
         (functions '()))
    (do ((i (- (%header-info frames) 2) (- i 2)))
        ((< i 0) functions)
      (push (svref frames i) functions))))

(defun backtrace (&key (count 20) (stream *debug-io*))
  "Print the names of the functions of the innermost COUNT frames of the stack,
from the frame that entered the debugger or else from the caller, on STREAM,
and return no values. The format of what is printed may change."
  (let ((index 0))
    (dolist (function (%frames count))
      (format stream "~&~4D: ~S~%" index (or (%function-name function) '(lambda)))
      (setq index (+ index 1))))
  (values))

;;;; Reporting without the printer

(defun %write-raw (string)
  (%write-bytes 2 string 0 (%byte-length string)))

(defun %write-raw-name (name)
  "Write NAME, a symbol or a list such as (SETF FOO), on file descriptor 2 by
the names of its symbols."
  (cond ((symbolp name) (%write-raw (%object-ref name ':symbol ':name)))
        ((consp name)
         (%write-raw "(")
         (do ((tail name (cdr tail)))
             ((not (consp tail)))
           (%write-raw-name (car tail))
           (when (consp (cdr tail))
             (%write-raw " ")))
         (%write-raw ")"))
        (t (%write-raw "?"))))

(defun %write-raw-condition (condition)
  "Write the type of CONDITION, and its name if it is a cell error that has
one, on file descriptor 2."
  (cond ((conditionp condition)
         (%write-raw-name (condition-type-name condition))
         (let ((name (and (condition-of-type-p condition 'cell-error)
                          (ignore-errors (cell-error-name condition)))))
           (when name
             (%write-raw " for ")
             (%write-raw-name name))))
        (t (%write-raw "?"))))

(defun %raw-report (condition)
  "Report CONDITION and the names of the functions on the stack on file
descriptor 2 with neither the printer nor FORMAT, which may be what failed
or may not be set up yet."
  (%write-raw #.(format nil "~%Unhandled "))
  (%write-raw-condition condition)
  (%write-raw #.(format nil ", which could not be printed.~%Backtrace:~%"))
  (dolist (function (%frames 20))
    (%write-raw "  ")
    (%write-raw-name (or (%function-name function) '(lambda)))
    (%write-raw #.(string #\Newline))))

;;;; The standard debugger

(defun %quit (code)
  (finish-output *standard-output*)
  (finish-output *error-output*)
  (%exit code))

(defun %princ-safely (object stream)
  "Write OBJECT to STREAM as PRINC does, or a note if that signals an error."
  (handler-case (princ object stream)
    (error ()
      (write-string "#<error printing a " stream)
      (prin1 (type-of object) stream)
      (write-string ">" stream))))

(defun %banner (condition restarts stream)
  "Report CONDITION and RESTARTS on STREAM, and return STREAM."
  (let ((*print-pretty* nil))
    (format stream "~&~%debugger invoked on ~S:~%  " (type-of condition))
    (%princ-safely condition stream)
    (format stream "~%~%Restarts:~%")
    (let ((index 0))
      (dolist (restart restarts)
        (format stream "  ~D: [~A] " index (restart-name restart))
        (%princ-safely restart stream)
        (terpri stream)
        (setq index (+ index 1))))
    (format stream "~%Type a restart's number or name, such as :abort, or :help.~%"))
  stream)

(defun %read-line (stream)
  "Return a line read from STREAM; exit with status 1 at the end of the input."
  (let ((line (read-line stream nil nil)))
    (when (null line)
      (format stream "~&End of input in the debugger.~%")
      (%quit 1))
    line))

(defun %named-restart (name restarts)
  (dolist (restart restarts nil)
    (when (and (restart-name restart) (string= name (symbol-name (restart-name restart))))
      (return restart))))

(defun %invoke (restart stream)
  (cond (restart (invoke-restart-interactively restart))
        (t (format stream "~&There is no such restart.~%"))))

(defun %evaluate (text stream)
  "Evaluate the form that the line TEXT starts, reading the rest of it from
STREAM if it continues, and print its values."
  (let ((form (read (make-concatenated-stream
                     (make-string-input-stream (concatenate 'string text (string #\Newline)))
                     stream))))
    (dolist (value (multiple-value-list (eval form)))
      (fresh-line stream)
      (prin1 value stream))
    (fresh-line stream)))

(defun %command (restarts stream)
  "Read a line of input from STREAM and run it as a debugger command."
  (let ((text (string-trim '(#\Space #\Tab #\Return) (%read-line stream))))
    (multiple-value-bind (number stop) (parse-integer text :junk-allowed t)
      (cond ((= (length text) 0) nil)
            ((and number (= stop (length text)))
             (%invoke (and (>= number 0) (nth number restarts)) stream))
            ((char= (char text 0) #\:)
             (let* ((end (or (position #\Space text) (length text)))
                    (name (string-upcase (subseq text 1 end))))
               (cond ((member name '("BACKTRACE" "BT") :test 'string=)
                      (backtrace :count (or (parse-integer text :start end :junk-allowed t) 20)
                                 :stream stream))
                     ((string= name "HELP")
                      (format stream "~&A restart's number, or its name as in :abort, invokes it. ~
                                      :backtrace [count]~%shows the innermost frames of the stack. ~
                                      Anything else is a form to evaluate.~%"))
                     (t (%invoke (%named-restart name restarts) stream)))))
            (t (%evaluate text stream))))))

(defun %debugger (condition)
  "Run the standard debugger for CONDITION: report it and its restarts on
*DEBUG-IO*, and run commands until one of them transfers control. The
commands run with no handlers active, so that an error in one enters a nested
debugger. If the report cannot be printed, report CONDITION without the
printer and exit with status 1."
  (let* ((*debug-level* (+ *debug-level* 1))
         (*handler-clusters* '())
         (*print-readably* nil)
         (level *debug-level*)
         (restarts (compute-restarts condition))
         (stream (handler-case (%banner condition restarts *debug-io*)
                   (serious-condition ()
                     (%raw-report condition)
                     (%exit 1)))))
    ;; The commands run outside any cleanup that the error interrupted, where
    ;; the VM would hold Ctrl-C back; leaving the debugger, which is always a
    ;; transfer of control, restores the cleanup depth where it lands.
    (%primitive 'set-cleanup-depth 0)
    (loop
      (with-simple-restart (abort "Return to debug level ~D." level)
        (format stream "~&~D] " level)
        (finish-output stream)
        (%command restarts stream)))))

;;;; Entering the debugger

(defun %report-and-quit (condition hook)
  "Report CONDITION and a backtrace on *ERROR-OUTPUT*, after the output so far on
*STANDARD-OUTPUT*, or if that fails, without the printer, and exit with
status 1."
  (declare (ignore hook))
  (ignore-errors (finish-output *standard-output*))
  (handler-case (let ((stream *error-output*)
                      (*print-pretty* nil)
                      (*print-readably* nil))
                  (format stream "~&Unhandled ~S: " (type-of condition))
                  (%princ-safely condition stream)
                  (format stream "~%Backtrace:~%")
                  (backtrace :stream stream)
                  (finish-output stream))
    (serious-condition ()
      (%raw-report condition)))
  (%exit 1))

(defun disable-debugger ()
  "Make INVOKE-DEBUGGER report the condition and a backtrace on *ERROR-OUTPUT*
and exit with status 1 instead of entering the debugger, by setting
*INVOKE-DEBUGGER-HOOK*. Return NIL."
  (setq *invoke-debugger-hook* '%report-and-quit)
  nil)

(defun enable-debugger ()
  "Undo DISABLE-DEBUGGER. Return NIL."
  (setq *invoke-debugger-hook* nil)
  nil)

(defun %give-up (condition)
  "Report the types of the first and last of the nested conditions, the last
being CONDITION, on file descriptor 2 without the printer, which may be what
fails, and exit with status 70."
  (%write-raw "Fatal error: too many nested errors, the first of type ")
  (%write-raw-condition *first-condition*)
  (%write-raw " and the last of type ")
  (%write-raw-condition condition)
  (%write-raw #.(string #\Newline))
  (%exit 70))

(defun invoke-debugger (condition)
  "Call *INVOKE-DEBUGGER-HOOK* and then *DEBUGGER-HOOK* with CONDITION and the
hook, each with its variable bound to NIL, unless it is NIL. If they return,
enter the standard debugger, which leaves only by transferring control, or
if stripping removed it, report CONDITION and exit with status 1."
  (let* ((*nesting* (+ *nesting* 1))
         (*first-condition* (cond ((= *nesting* 1) condition)
                                  (t *first-condition*))))
    (when (> *nesting* +nesting-limit+)
      (%give-up condition))
    (let ((hook *invoke-debugger-hook*))
      (when hook
        (let ((*invoke-debugger-hook* nil))
          (funcall hook condition hook))))
    (let ((hook *debugger-hook*))
      (when hook
        (let ((*debugger-hook* nil))
          (funcall hook condition hook))))
    (cond ((function-defined-p '%debugger) (%debugger condition))
          (t (%report-and-quit condition nil)))))

(defun break (&optional (format-control "Break") &rest format-arguments)
  "Enter the debugger for a SIMPLE-CONDITION that FORMAT-CONTROL and
FORMAT-ARGUMENTS describe, with *DEBUGGER-HOOK* bound to NIL, and a CONTINUE
restart that returns NIL from BREAK."
  (with-simple-restart (continue "Return from BREAK.")
    (let ((*debugger-hook* nil))
      (invoke-debugger (make-condition 'simple-condition ':format-control format-control
                                                         ':format-arguments format-arguments))))
  nil)
