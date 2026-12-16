(defpackage #:miser-debug
  (:use)
  (:export
   #:call-with-debugging-environment
   #:compute-backtrace
   #:frame
   #:frame-p
   #:frame-function
   #:frame-name
   #:frame-pc
   #:frame-source-location
   #:frame-operator
   #:frame-arguments
   #:frame-locals
   #:frame-local-value
   #:frame-catch-tags
   #:print-frame
   #:*current-condition*
   #:eval-in-frame
   #:frame-restartable-p
   #:return-from-frame
   #:restart-frame
   #:break-on-return
   #:set-breakpoint
   #:clear-breakpoint
   #:list-breakpoints
   #:debug-stop
   #:debug-stop-reason
   #:debug-stop-breakpoint
   #:step-into
   #:step-next
   #:step-out)
  (:documentation
   "Inspecting and controlling live Lisp frames.

Examining the stack

  (miser-debug:call-with-debugging-environment
   (lambda ()
     (mapcar #'miser-debug:frame-name (miser-debug:compute-backtrace 0 10))))

COMPUTE-BACKTRACE returns the innermost frames first, starting at frame
zero and excluding the end index. Omit the end index for the rest of the
stack. Each thread and each nested debugging environment has its own
stable frame numbering.

To intercept both BREAK and INVOKE-DEBUGGER, bind MISER-EXT:*INVOKE-DEBUGGER-HOOK*
and establish the debugging environment in the hook. The first frame is
the caller of INVOKE-DEBUGGER. For a debugger entered directly, for example
by an interrupt, pass :SKIP 0 to start at the caller of
CALL-WITH-DEBUGGING-ENVIRONMENT instead.

FRAME-FUNCTION returns the running function even if it has since been
redefined. FRAME-PC is the byte offset after the suspended instruction.
FRAME-SOURCE-LOCATION returns a file and position when available. Its
third value is true for an expression position, false for a defining form.
COMPILE and EVAL have no file positions. FRAME-OPERATOR still names the
current operator when known.

Examining a frame

At DEBUG 2 and 3, FRAME-ARGUMENTS returns a fresh list of the original
arguments and true. It returns two NILs when the arguments are unavailable.
FRAME-CATCH-TAGS lists active user catches, innermost first.

At DEBUG 3, FRAME-LOCALS returns one property list per visible lexical
variable. Use :NAME to identify the variable and :VALUE for its value.
Pass the frame and the :ID to FRAME-LOCAL-VALUE to read the value again.

Evaluating and retrying

At a debugger prompt, *CURRENT-CONDITION* holds the condition being
debugged. To read a variable X in frame 1:

  (miser-debug:eval-in-frame 'x (first (miser-debug:compute-backtrace 1 2)))

EVAL-IN-FRAME shares lexical variables with the running program, so SETQ
changes what the program sees when it resumes. It uses the debugger's
dynamic bindings and does not recover local functions or macros.

When FRAME-RESTARTABLE-P is true, use RETURN-FROM-FRAME with a frame and
a form, in that order, or RESTART-FRAME with the frame alone. Both run
intervening UNWIND-PROTECT cleanups. A restart calls the current global
definition or the original local closure with the original arguments.
You can retain frames for inspection, but evaluation and control require
the current debugging environment.

Setting breakpoints

  (defun square (x)
    (declare (optimize (debug 3)))
    (* x x))

  (defparameter *point*
    (miser-debug:set-breakpoint 'square
      :test (lambda (frame) (minusp (first (miser-debug:frame-arguments frame))))))
  (square -2)
  ;; Choose :CONTINUE in the debugger.
  (miser-debug:clear-breakpoint *point*)

Omit :TEST to stop on every call. Entry breakpoints require DEBUG 2 or 3.
For a source breakpoint, supply :POSITION with an expression position
from FRAME-SOURCE-LOCATION at DEBUG 3. Breakpoints apply to that function
object in every thread, not to later redefinitions. LIST-BREAKPOINTS
returns the installed points. BREAK-ON-RETURN targets one live invocation.

Handling stops

Handle DEBUG-STOP or let it enter the debugger. DEBUG-STOP-REASON is
:ENTRY, :EXPRESSION or :RETURN. DEBUG-STOP-BREAKPOINT identifies the
triggering breakpoint, if any. STEP-INTO, STEP-NEXT and STEP-OUT arm a
live frame. Invoke a restart to resume execution."))
