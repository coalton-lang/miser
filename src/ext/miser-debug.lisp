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
   #:print-frame)
  (:documentation
   "Examining the Lisp stack.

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
Pass the frame and the :ID to FRAME-LOCAL-VALUE to read the value again."))
