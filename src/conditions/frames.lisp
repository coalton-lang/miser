(defpackage #:miser-internal/conditions/frames
  (:use #:cl #:miser-internal/kernel/primitives #:miser-internal/kernel/widetags)
  (:import-from #:miser-debug
                #:call-with-debugging-environment #:compute-backtrace
                #:frame #:frame-p #:frame-function #:frame-name #:frame-pc
                #:frame-source-location #:print-frame)
  (:import-from #:miser-ext #:definition-source #:simple-control-error)
  (:export #:%function-name #:stack-start)
  (:documentation
   "An indexed snapshot of the current thread's stack. The VM supplies pairs
of functions and return PCs. Replace the function in each pair by its frame
as the debugger asks for it, so even a deep stack needs few frame objects."))

(in-package #:miser-internal/conditions/frames)

(defstruct (frame (:constructor %make-frame (function pc)) (:copier nil))
  "One invocation on the stack of a debugging environment."
  (function nil :read-only t)
  (pc nil :read-only t))

(%set-documentation 'frame-p 'function (%cold-string "True if OBJECT is a stack frame."))
(%set-documentation 'frame-function 'function
                    (%cold-string "Return the function running in FRAME, even if since redefined."))
(%set-documentation 'frame-pc 'function
                    (%cold-string "Return the byte offset of the instruction following the one in FRAME."))

(defun %function-name (function)
  "Return the name of FUNCTION's template, or NIL."
  (let ((template (cond ((= (%type-code function) +widetag-closure+)
                         (%object-ref function ':closure ':template))
                        (t function))))
    (cond ((= (%type-code template) +widetag-template+) (%object-ref template ':template ':name))
          (t nil))))

(defun frame-name (frame)
  "Return the name of FRAME's function, or NIL for an anonymous function."
  (%function-name (frame-function frame)))

(defun frame-source-location (frame)
  "Return the source file and file position of the top-level form defining
FRAME's function, or NIL and NIL when unknown."
  (definition-source (frame-function frame)))

(defun print-frame (frame &optional (stream *debug-io*))
  "Print FRAME on STREAM without its index or a newline. Return no values."
  (prin1 (or (frame-name frame) '(lambda)) stream)
  (values))

(defvar *stack* nil)
(defvar *start* 0)

(defun stack-start (stack)
  "Return the index of the first frame below INVOKE-DEBUGGER, or zero."
  (do ((i 0 (+ i 2)))
      ((>= i (%header-info stack)) 0)
    (when (eq (svref stack i) #'invoke-debugger)
      (return (1+ (ash i -1))))))

(defun call-with-debugging-environment (function &key skip)
  "Call FUNCTION with no arguments and return its values. During the call,
COMPUTE-BACKTRACE sees the stack starting with the caller of INVOKE-DEBUGGER,
or with the caller of CALL-WITH-DEBUGGING-ENVIRONMENT if not in the debugger.
An explicit SKIP instead skips that many frames starting with the latter
caller, useful for a debugger entered directly by an interrupt."
  (check-type skip (or null (integer 0 *)))
  (let* ((*stack* (%primitive 'frames 1 most-positive-fixnum))
         (*start* (or skip (stack-start *stack*))))
    (funcall function)))

(defun compute-backtrace (&optional (start 0) end)
  "Return a list of frames from START inclusive to END exclusive, innermost
first and numbered from zero. NIL for END means through the oldest frame.
Successive queries in one debugging environment return the same frame objects."
  (unless *stack*
    (error 'simple-control-error :format-control "No debugging environment is active."))
  (check-type start (integer 0 *))
  (check-type end (or null (integer 0 *)))
  (let ((limit (- (ash (length *stack*) -1) *start*)))
    (loop for i from start below (min limit (or end limit))
          for index = (* 2 (+ *start* i))
          for entry = (svref *stack* index)
          collect (cond ((frame-p entry) entry)
                        (t (setf (svref *stack* index)
                                 (%make-frame entry (svref *stack* (1+ index)))))))))
