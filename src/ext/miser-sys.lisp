(defpackage #:miser-sys
  (:use)
  (:export
   #:*command-line*
   #:program-arguments
   #:getenv
   #:getpid
   #:executable-pathname
   #:current-directory
   #:native-namestring
   #:parse-native-namestring
   #:delete-directory
   #:run-program
   #:process
   #:processp
   #:process-pid
   #:process-status
   #:process-exit-code
   #:process-wait
   #:process-alive-p
   #:process-kill
   #:process-input
   #:process-output
   #:process-error
   #:process-close
   #:program-not-found
   #:exit
   #:*init-hooks*
   #:*exit-hooks*
   #:interactive-interrupt
   #:control-stack-exhausted
   #:without-interrupts
   #:with-interrupts
   #:allow-with-interrupts
   #:with-local-interrupts)
  (:documentation
   "Miser's interface to the operating system: the command line and the
program's arguments, environment variables, the process and its current
directory, native file names, deleting directories, running other programs,
exiting, the hooks of starting and exiting, the conditions of an interrupt and
of exhausting the control stack, and deferring interrupts."))
