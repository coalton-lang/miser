(defpackage #:miser-internal/threads/fibers
  (:use #:cl #:miser-internal/kernel/primitives)
  ;; *CURRENT-THREAD* is defined there, and a thread holds its main fiber.
  (:import-from #:miser-internal/threads/threads #:thread-fiber #:%abort-thread)
  (:import-from #:miser-internal/kernel/setf #:vm-root)
  (:import-from #:miser-internal/compiler/target #:*exchange-failures*)
  (:import-from #:miser-internal/conditions/signals #:*handler-clusters*)
  (:import-from #:miser-internal/conditions/restarts #:*restart-clusters*)
  (:import-from #:miser-thread #:*current-thread* #:threadp)
  (:import-from #:miser-fiber
                #:fiber #:fiberp #:*default-fiber-stack-size* #:current-fiber #:make-fiber
                #:make-main-fiber #:with-fiber-thread #:with-fiber #:release-fiber
                #:fiber-name #:fiber-thread #:fiber-return-fiber #:fiber-state
                #:fiber-alive-p #:fiber-main-p #:fiber-released-p #:switch-fiber
                #:resume-fiber #:yield-fiber #:join-fiber #:interrupt-fiber
                #:with-fiber-pinned #:fiber-pinned-p #:fiber-pin-count #:fiber-migrate
                #:fiber-error #:fiber-error-fiber #:dead-fiber-error #:pinned-fiber-error
                #:pinned-fiber-error-depth #:fiber-thread-mismatch-error
                #:fiber-thread-mismatch-error-role #:fiber-state-error
                #:fiber-state-error-state #:fiber-state-error-expected
                #:no-current-fiber-error #:no-current-fiber-error-operation
                #:current-fiber-error #:current-fiber-error-operation
                #:fiber-callback-error #:fiber-storage-error #:fiber-return-error
                #:fiber-return-error-target)
  (:documentation
   "Fibers, made of the VM's EXCHANGE-STACK and RELEASE-STACK.

EXCHANGE-STACK suspends the stacks that a thread runs on, a register, a
binding, and a control stack, into a cell, and continues the stacks that the
cell held, or starts new ones for a function there. Everything else is here:
which fiber a thread runs, the states of the fibers, the fiber to return to,
a condition to signal on the next resume, and the pin count.

A suspended fiber holds the cell that its stacks are in. A switch to it
exchanges through that cell, which then holds the stacks of the fiber that
switched. That fiber cannot record this itself, since it no longer runs, so
every switch delivers a message, the fiber that switched and the values for
the fiber it continues, and the fiber that continues records it. Only then
is the other runnable, so that no thread takes a cell's stacks for another
fiber's. There is a cell for each fiber but the main fibers, made with it,
and there are as many suspended stacks.

The function of new stacks must not return, so %ENTRY ends every fiber by
switching to its return fiber for the last time, which releases its stacks.

A thread's own stacks are a main fiber, which the thread holds. Its special
bindings stay in place while the thread runs other fibers, which therefore
see them under their own; a fiber's own bindings leave the thread when it is
suspended."))

(in-package #:miser-internal/threads/fibers)

(defvar *default-fiber-stack-size* nil
  "The size in bytes of the register stack of a fiber that MAKE-FIBER makes,
or NIL for the VM's default, 8 MB. A stack commits the memory that it uses,
not its size.")

(defvar *fiber* nil
  "The fiber whose function the current stacks run, which binds it, or NIL on
a thread's own stacks.")

(defstruct (fiber (:constructor %make-fiber (function name thread status))
                  (:predicate fiberp)
                  (:copier nil)
                  (:print-object %print-fiber))
  "A stack that a thread can switch to."
  ;; :NEW, :RUNNABLE, :RUNNING, :ENDING, :DEAD, or :RELEASED. A thread takes a
  ;; fiber up, or releases it, by changing this with compare-and-swap. A fiber
  ;; is :ENDING from its last switch until the fiber it continues has released
  ;; its stacks.
  (status ':new)
  ;; The conditions for the fiber to signal when it runs, the newest first,
  ;; which INTERRUPT-FIBER adds to with compare-and-swap.
  (pending '())
  (function nil :read-only t)
  (name nil :read-only t)
  (thread nil)
  (return-fiber nil)
  ;; The cell that holds the fiber's stacks while it is new or runnable.
  (cell nil)
  ;; The serious condition that ended the fiber, or %ABORT-THREAD, for the
  ;; fiber it returns to.
  (escape-condition nil)
  (pin-count 0)
  ;; The image root RELOCATION-COUNTER when the fiber was made. A saved world
  ;; has another, and the VM that runs it has none of the fiber's stacks.
  (world (vm-root relocation-counter) :read-only t))

(defconstant +fiber-status+ 2
  "The word of a fiber that holds its status.")

(defconstant +fiber-pending+ 3
  "The word of a fiber that holds its pending conditions.")

(defun %claim (fiber old new)
  "Make the status of FIBER NEW if it is OLD, and return true if it was."
  (eq (%primitive 'compare-and-swap fiber +fiber-status+ old new) old))

;;;; Conditions

(define-condition fiber-error (error)
  ((fiber :initarg :fiber :initform nil :reader fiber-error-fiber))
  (:documentation "An error that concerns a fiber."))

(define-condition dead-fiber-error (fiber-error) ()
  (:report (lambda (condition stream)
             (format stream "~S has ended or was released." (fiber-error-fiber condition))))
  (:documentation "Signaled by an operation on a fiber that has ended or was released."))

(define-condition pinned-fiber-error (fiber-error)
  ((depth :initarg :depth :reader pinned-fiber-error-depth))
  (:report (lambda (condition stream)
             (format stream "~S is pinned ~D deep, and cannot be suspended."
                     (fiber-error-fiber condition) (pinned-fiber-error-depth condition))))
  (:documentation "Signaled when a pinned fiber is asked to switch away."))

(define-condition fiber-thread-mismatch-error (fiber-error)
  ((role :initarg :role :reader fiber-thread-mismatch-error-role))
  (:report (lambda (condition stream)
             (format stream "~S, the fiber to switch ~(~A~), belongs to another thread; ~
                             FIBER-MIGRATE moves a suspended fiber."
                     (fiber-error-fiber condition)
                     (fiber-thread-mismatch-error-role condition))))
  (:documentation "Signaled when a switch names a fiber of another thread, with a role of
:FROM or :TO."))

(define-condition fiber-state-error (fiber-error)
  ((state :initarg :state :reader fiber-state-error-state)
   (expected :initarg :expected :reader fiber-state-error-expected))
  (:report (lambda (condition stream)
             (format stream "~S is ~(~A~), but must be ~{~(~A~)~^ or ~}."
                     (fiber-error-fiber condition) (fiber-state-error-state condition)
                     (fiber-state-error-expected condition))))
  (:documentation "Signaled when a fiber is not in a state that an operation accepts."))

(define-condition no-current-fiber-error (fiber-error)
  ((operation :initarg :operation :initform nil :reader no-current-fiber-error-operation))
  (:report (lambda (condition stream)
             (format stream "~@[~A: ~]the thread runs no fiber; MAKE-MAIN-FIBER or ~
                             WITH-FIBER-THREAD gives it one."
                     (no-current-fiber-error-operation condition))))
  (:documentation "Signaled by an operation that needs a current fiber on a thread without one."))

(define-condition current-fiber-error (fiber-error)
  ((operation :initarg :operation :initform nil :reader current-fiber-error-operation))
  (:report (lambda (condition stream)
             (format stream "~@[~A: ~]the thread already runs ~S."
                     (current-fiber-error-operation condition) (fiber-error-fiber condition))))
  (:documentation "Signaled by an operation that needs a thread without a current fiber."))

(define-condition fiber-callback-error (fiber-error) ()
  (:report (lambda (condition stream)
             (format stream "~S cannot be suspended inside a foreign callback."
                     (fiber-error-fiber condition))))
  (:documentation "Signaled when a fiber is asked to switch away while a foreign function
that it called is calling back into Lisp."))

(define-condition fiber-storage-error (fiber-error storage-condition) ()
  (:report (lambda (condition stream)
             (format stream "There is no memory for the stacks of ~S."
                     (fiber-error-fiber condition))))
  (:documentation "Signaled when the stacks of a new fiber cannot be made."))

(define-condition fiber-return-error (fiber-error)
  ((target :initarg :target :reader fiber-return-error-target)
   (code :initarg :code :initform nil :reader fiber-return-error-code))
  (:report (lambda (condition stream)
             (format stream "~S ended, but cannot return to ~S~@[ (the VM's code is ~D)~]."
                     (fiber-error-fiber condition) (fiber-return-error-target condition)
                     (fiber-return-error-code condition))))
  (:documentation "Signaled in a fiber that ended when the fiber that resumed it last
cannot be continued."))

;;;; The documentation of the accessors

(%set-documentation 'fiberp 'function
                    (%cold-string "True if OBJECT is a fiber."))
(%set-documentation 'fiber-name 'function
                    (%cold-string "Return the name of FIBER, or NIL if it has none."))
(%set-documentation 'fiber-thread 'function
                    (%cold-string "Return the thread that FIBER belongs to, or NIL if it was released."))
(%set-documentation 'fiber-return-fiber 'function
                    (%cold-string "Return the fiber that resumed FIBER last, or NIL if none has."))
(%set-documentation 'fiber-pin-count 'function
                    (%cold-string "Return how many WITH-FIBER-PINNED forms pin FIBER."))
(%set-documentation 'fiber-error-fiber 'function
                    (%cold-string "Return the fiber that the FIBER-ERROR concerns, or NIL."))
(%set-documentation 'pinned-fiber-error-depth 'function
                    (%cold-string "Return how many pins the fiber of the PINNED-FIBER-ERROR had."))
(%set-documentation 'fiber-thread-mismatch-error-role 'function
                    (%cold-string "Return which fiber of the switch belongs to another thread, :FROM or :TO."))
(%set-documentation 'fiber-state-error-state 'function
                    (%cold-string "Return the state that the fiber of the FIBER-STATE-ERROR was in."))
(%set-documentation 'fiber-state-error-expected 'function
                    (%cold-string "Return a list of the states that the operation accepts."))
(%set-documentation 'no-current-fiber-error-operation 'function
                    (%cold-string "Return the name of the operation that needed a current fiber, or NIL."))
(%set-documentation 'fiber-return-error-target 'function
                    (%cold-string "Return the fiber that the fiber of the FIBER-RETURN-ERROR could not return to."))
(%set-documentation 'current-fiber-error-operation 'function
                    (%cold-string "Return the name of the operation that needed a thread without a fiber, or NIL."))

;;;; The states

(defun %check-fiber (fiber)
  (unless (fiberp fiber)
    (error 'type-error :datum fiber :expected-type 'fiber)))

(defun fiber-released-p (fiber)
  "True if FIBER was released. The fibers of the process that saved a world
are released in the world."
  (%check-fiber fiber)
  (or (eq (fiber-status fiber) ':released)
      (not (eql (fiber-world fiber) (vm-root relocation-counter)))))

(defun current-fiber ()
  "Return the fiber that the current thread runs, or NIL if it runs none."
  (or *fiber*
      (let ((main (thread-fiber *current-thread*)))
        (and main (not (fiber-released-p main)) main))))

(defun fiber-main-p (fiber)
  "True if FIBER stands for a thread's own stacks."
  (%check-fiber fiber)
  (null (fiber-function fiber)))

(defun fiber-state (fiber)
  "Return the state of FIBER: :NEW, :RUNNABLE, :RUNNING, or :DEAD."
  (let ((released (fiber-released-p fiber))
        (status (fiber-status fiber)))
    (cond (released ':dead)
          ;; Its function has returned, but it still runs its last switch.
          ((eq status ':ending) ':running)
          (t status))))

(defun fiber-alive-p (fiber)
  "True if FIBER has not ended and was not released."
  (not (eq (fiber-state fiber) ':dead)))

(defun fiber-pinned-p (fiber)
  "True if FIBER is pinned, so that it cannot switch away."
  (%check-fiber fiber)
  (plusp (fiber-pin-count fiber)))

(defun %print-fiber (fiber stream)
  (print-unreadable-object (fiber stream :type t :identity t)
    (format stream "~@[~S ~]~(~A~)" (fiber-name fiber) (fiber-state fiber))))

;;;; Making and releasing

(defun %deliver-pending (fiber)
  "Signal the oldest condition that INTERRUPT-FIBER left for FIBER, which
runs. The others stay for the next time it is continued."
  (loop
    (let ((pending (fiber-pending fiber)))
      (when (null pending)
        (return))
      (when (eq (%primitive 'compare-and-swap fiber +fiber-pending+ pending (butlast pending))
                pending)
        (error (car (last pending)))))))

(defun %take (fiber)
  "Take FIBER up for the current thread, which makes it running, and return
the status it had, :NEW or :RUNNABLE; NIL if it has another, or belongs to
another thread. FIBER-MIGRATE holds a fiber as this does while it gives it
away, so the thread of a fiber that was taken up does not change."
  (let ((status (fiber-status fiber)))
    (and (member status '(:new :runnable))
         (%claim fiber status ':running)
         (or (eq (fiber-thread fiber) *current-thread*)
             (not (%claim fiber ':running status)))
         status)))

(defun %settle (cell message)
  "The current fiber was continued through CELL, where its stacks were, by
the fiber that MESSAGE comes from, whose stacks are there now. Record that,
which makes that fiber runnable, or release the stacks if it has ended.
Return that fiber."
  (let ((previous (car message)))
    (cond ((eq (fiber-status previous) ':ending)
           (%primitive 'release-stack cell)
           (setf (fiber-cell previous) nil)
           (%claim previous ':ending ':dead))
          (t
           (setf (fiber-cell previous) cell)
           ;; Last, since another thread may take a runnable fiber up at once.
           (%claim previous ':running ':runnable)))
    previous))

(defun %entry (fiber message)
  "The function of the stacks of FIBER, called with the message of the switch
that starts it. Call the function of FIBER, give its values to the fiber that
resumed it last, or keep the serious condition that left it for that fiber to
signal, and end FIBER by switching there. ABORT-THREAD throws to a tag of the
thread's own stacks, which FIBER cannot reach, so catch it and leave the fiber
it returns to to throw again. This never returns."
  (let ((*fiber* fiber)
        (*handler-clusters* '())
        (*restart-clusters* '()))
    (%settle (fiber-cell fiber) message)
    (let* ((values (block run
                     (catch '%abort-thread
                       (return-from run
                         (handler-case (multiple-value-list
                                        (progn (%deliver-pending fiber)
                                               (funcall (fiber-function fiber))))
                           ;; Not only errors: a fiber is most likely to end by
                           ;; using up its stack, which is a storage condition.
                           (serious-condition (condition)
                             (setf (fiber-escape-condition fiber) condition)
                             '()))))
                     (setf (fiber-escape-condition fiber) '%abort-thread)
                     '()))
           (target (fiber-return-fiber fiber))
           (status (%take target))
           (code nil))
      (when status
        (%claim fiber ':running ':ending)
        (setq code (%primitive 'exchange-stack (fiber-cell target) (cons fiber values)))
        ;; The exchange was not made.
        (%claim fiber ':ending ':running)
        (%claim target ':running status))
      (error 'fiber-return-error :fiber fiber :target target :code code))))

(defun make-main-fiber (&key name)
  "Make a fiber that stands for the current thread's own stacks, make it the
thread's current fiber, and return it. The thread must run no fiber."
  (let ((existing (current-fiber)))
    (when existing
      (error 'current-fiber-error :fiber existing :operation 'make-main-fiber)))
  (setf (thread-fiber *current-thread*) (%make-fiber nil name *current-thread* ':running)))

(defun make-fiber (function &key name (stack-size *default-fiber-stack-size*))
  "Make a fiber that calls FUNCTION, a function of no arguments or the name of
one, when it is first switched to, and return it. When FUNCTION returns, the
fiber is dead, and its values go to the fiber that resumed it last. If that
fiber cannot be continued, because it was released or given to another thread,
the fiber that ends signals FIBER-RETURN-ERROR on its own stacks, where nothing
handles it. The current thread must run a fiber: see MAKE-MAIN-FIBER and
WITH-FIBER-THREAD."
  (unless (current-fiber)
    (error 'no-current-fiber-error :operation 'make-fiber))
  (check-type stack-size (or null (and fixnum (integer 1))))
  (let ((fiber (%make-fiber function name *current-thread* ':new)))
    ;; The VM makes the stacks when the fiber is first switched to.
    (setf (fiber-cell fiber) (cons (lambda (message) (%entry fiber message)) stack-size))
    fiber))

(defun release-fiber (fiber)
  "Release FIBER, which is not running unless it is the current thread's main
fiber, and return T. The cleanup forms of UNWIND-PROTECT in a suspended fiber
do not run. Releasing a fiber twice does nothing."
  (unless (fiber-released-p fiber)
    (cond ((fiber-main-p fiber)
           (unless (and (null *fiber*) (eq fiber (thread-fiber *current-thread*)))
             (error 'fiber-state-error :fiber fiber :state (fiber-state fiber)
                                       :expected '(:current)))
           (setf (thread-fiber *current-thread*) nil
                 (fiber-status fiber) ':released))
          ((%claim fiber ':dead ':released))
          ((or (%claim fiber ':new ':released) (%claim fiber ':runnable ':released))
           (%primitive 'release-stack (fiber-cell fiber))
           (setf (fiber-cell fiber) nil))
          (t
           (error 'fiber-state-error :fiber fiber :state (fiber-state fiber)
                                     :expected '(:new :runnable :dead))))
    (setf (fiber-thread fiber) nil))
  t)

(defmacro with-fiber-thread ((&key name) &body body)
  "Evaluate BODY with a main fiber for the current thread, made here and
released afterwards unless the thread already runs a fiber."
  (let ((created (gensym "CREATED")))
    `(let ((,created (and (null (current-fiber)) (make-main-fiber :name ,name))))
       (unwind-protect (progn ,@body)
         (when ,created
           (release-fiber ,created))))))

(defmacro with-fiber ((variable function &rest arguments) &body body)
  "Evaluate BODY with VARIABLE bound to a fiber made of FUNCTION and
ARGUMENTS as MAKE-FIBER makes it, and release the fiber afterwards."
  `(let ((,variable (make-fiber ,function ,@arguments)))
     (unwind-protect (progn ,@body)
       (release-fiber ,variable))))

;;;; Switching

(defun %check-switch (from to)
  (unless (eq from (current-fiber))
    (cond ((fiber-released-p from)
           (error 'dead-fiber-error :fiber from))
          ((eq (fiber-thread from) *current-thread*)
           (error 'fiber-state-error :fiber from :state (fiber-state from)
                                     :expected '(:running)))
          (t
           (error 'fiber-thread-mismatch-error :fiber from :role ':from))))
  (when (fiber-released-p to)
    (error 'dead-fiber-error :fiber to))
  (unless (zerop (fiber-pin-count from))
    (error 'pinned-fiber-error :fiber from :depth (fiber-pin-count from))))

(defun %switch (from to values returnp)
  "Suspend FROM, which runs, and continue TO with VALUES. If RETURNP, TO
returns to FROM. Return the values that the switch back to FROM delivers."
  (%check-switch from to)
  (let ((status (%take to))
        (return-fiber (fiber-return-fiber to)))
    (unless status
      (if (eq (fiber-thread to) *current-thread*)
          (error 'fiber-state-error :fiber to :state (fiber-state to)
                                    :expected '(:runnable :new))
          (error 'fiber-thread-mismatch-error :fiber to :role ':to)))
    (when returnp
      (setf (fiber-return-fiber to) from))
    (let* ((cell (fiber-cell to))
           (message (%primitive 'exchange-stack cell (cons from values))))
      (when (integerp message)
        ;; The exchange was not made, and TO is as it was.
        (setf (fiber-return-fiber to) return-fiber)
        (%claim to ':running status)
        (case (nth (- -1 message) *exchange-failures*)
          (:no-memory
           (error 'fiber-storage-error :fiber to))
          (:in-callback
           (error 'fiber-callback-error :fiber from))
          (:other-thread
           (error 'fiber-thread-mismatch-error :fiber to :role ':to))
          ;; :NO-STACKS or :BUSY: TO was released or taken up since it was
          ;; claimed.
          (t
           (error 'fiber-state-error :fiber to :state (fiber-state to)
                                     :expected '(:runnable :new)))))
      ;; FROM runs again, perhaps on another thread.
      (let ((previous (%settle cell message)))
        ;; Before an interrupt, which stays for the next switch here.
        (let ((condition (fiber-escape-condition previous)))
          (when condition
            (setf (fiber-escape-condition previous) nil)
            (if (eq condition '%abort-thread)
                (throw '%abort-thread nil)
                (error condition))))
        (%deliver-pending from)
        (values-list (cdr message))))))

(defun switch-fiber (from to &rest values)
  "Suspend FROM, the current fiber, and continue TO, which gets VALUES as the
values of the switch that suspended it, and returns to FROM when it yields or
ends. Return the values that the next switch to FROM delivers."
  (%switch from to values t))

(defun resume-fiber (to &rest values)
  "Suspend the current fiber and continue TO, as SWITCH-FIBER does."
  (%switch (or (current-fiber) (error 'no-current-fiber-error :operation 'resume-fiber))
           to values t))

(defun yield-fiber (&rest values)
  "Suspend the current fiber and continue the fiber that resumed it last,
which gets VALUES. Return the values that the next switch here delivers."
  (let ((self (current-fiber)))
    (unless self
      (error 'no-current-fiber-error :operation 'yield-fiber))
    (let ((target (fiber-return-fiber self)))
      (unless target
        (error 'fiber-state-error :fiber self :state ':running :expected '(:resumed)))
      (%switch self target values nil))))

(defun join-fiber (fiber)
  "Resume FIBER until it ends, and return the values of its function."
  (let ((values '()))
    (loop
      (unless (fiber-alive-p fiber)
        (return (values-list values)))
      (setq values (multiple-value-list (resume-fiber fiber))))))

(defun interrupt-fiber (fiber condition)
  "Make FIBER signal CONDITION, as ERROR does, when it next runs: at its next
resume, or before its function if it is new. A fiber with several conditions
signals one each time it is continued, the oldest first. Any thread may call
this. Return FIBER."
  (check-type condition condition)
  (unless (fiber-alive-p fiber)
    (error 'dead-fiber-error :fiber fiber))
  (loop
    (let ((pending (fiber-pending fiber)))
      (when (eq (%primitive 'compare-and-swap fiber +fiber-pending+ pending
                            (cons condition pending))
                pending)
        (return fiber)))))

(defmacro with-fiber-pinned (() &body body)
  "Evaluate BODY with the current fiber pinned: a switch away from it signals
PINNED-FIBER-ERROR. Pins nest."
  (let ((fiber (gensym "FIBER")))
    `(let ((,fiber (or (current-fiber)
                       (error 'no-current-fiber-error :operation 'with-fiber-pinned))))
       (incf (fiber-pin-count ,fiber))
       (unwind-protect (progn ,@body)
         (decf (fiber-pin-count ,fiber))))))

(defun fiber-migrate (fiber thread)
  "Give FIBER, which is suspended and not a main fiber, to THREAD, which alone
can resume it from then on, and return FIBER."
  (unless (threadp thread)
    (error 'type-error :datum thread :expected-type 'miser-thread:thread))
  (when (fiber-released-p fiber)
    (error 'dead-fiber-error :fiber fiber))
  ;; Held as a switch holds it, so that no thread takes it up meanwhile.
  (unless (and (not (fiber-main-p fiber)) (%claim fiber ':runnable ':running))
    (error 'fiber-state-error :fiber fiber :state (fiber-state fiber) :expected '(:runnable)))
  (setf (fiber-thread fiber) thread)
  (%claim fiber ':running ':runnable)
  fiber)

(miser-ext:lock-package "MISER-FIBER")
(provide "miser-fiber")
(provide "MISER-FIBER")
