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
FRAME-SOURCE-LOCATION returns the file and position of the defining form
when available."))
