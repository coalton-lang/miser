(defpackage #:miser-internal/tests/lisp/threads-suite
  (:use #:cl #:miser-internal/tests/lisp/harness)
  (:local-nicknames (#:mt #:miser-thread))
  (:export #:run-thread-suite)
  (:documentation "Runtime test suite for the on-demand MISER-THREAD module."))

(in-package #:miser-internal/tests/lisp/threads-suite)

(defvar *special* ':global
  "A special variable for the tests.")

(miser-ext:defglobal **shared-global** 0
  "A global variable shared by all threads.")

(defun register-garbage (box)
  (miser-ext:finalize (list 1 2 3) (lambda () (setf (car box) ':finalized)))
  nil)

(defstruct (atomic-box (:constructor make-atomic-box (count)))
  count
  (fixed 0 :read-only t))

(defstruct (atomic-sub-box (:include atomic-box) (:constructor make-atomic-sub-box (count))))

(defvar *atomic-count* 0)

(defvar *published-cons* (cons 0 0))
(defvar *publish-stop* nil)

(defstruct (published-pair (:constructor make-published-pair (left right)))
  left
  right)

(defun %publish-objects (holder count)
  (declare (type simple-vector holder) (type fixnum count) (optimize (speed 3)))
  (loop :for i fixnum :from 1 :to count
        :do (setf (symbol-value '*published-cons*) (cons i (- i))
                  (svref holder 0) (vector i (1+ i))
                  (svref holder 1) (make-published-pair i (- i)))
            (when (zerop (logand i 255))
              (make-array 64 :element-type '(unsigned-byte 8) :initial-element 255))))

(defun %read-published-objects (holder)
  (declare (type simple-vector holder) (optimize (speed 3)))
  (let ((last-cons 0)
        (last-vec 0)
        (last-pair 0)
        (bad nil))
    (declare (type fixnum last-cons last-vec last-pair))
    (loop :until *publish-stop*
          :do (let ((c (symbol-value '*published-cons*))
                    (v (svref holder 0))
                    (p (svref holder 1)))
                (cond ((and (consp c)
                            (typep (car c) 'fixnum)
                            (eql (cdr c) (- (car c)))
                            (>= (car c) last-cons))
                       (setq last-cons (car c)))
                      (t (unless bad (setq bad (list ':cons last-cons c)))))
                (cond ((and (simple-vector-p v)
                            (= (length v) 2)
                            (typep (svref v 0) 'fixnum)
                            (eql (svref v 1) (1+ (svref v 0)))
                            (>= (svref v 0) last-vec))
                       (setq last-vec (svref v 0)))
                      (t (unless bad (setq bad (list ':vector last-vec v)))))
                (cond ((and (published-pair-p p)
                            (typep (published-pair-left p) 'fixnum)
                            (eql (published-pair-right p) (- (published-pair-left p)))
                            (>= (published-pair-left p) last-pair))
                       (setq last-pair (published-pair-left p)))
                      (t (unless bad (setq bad (list ':pair last-pair p)))))))
    bad))

(defun %seed-publication-holes ()
  (loop :for i :below 1024
        :collect (list (vector i (- i))
                       (make-array 32 :element-type '(unsigned-byte 64)
                                      :initial-element #xdeadbeef00000001)))
  nil)

(defun %check-object-publication ()
  ;; Populate and sweep holes with dead pointers and raw bytes before testing.
  (%seed-publication-holes)
  (miser-ext:gc :full t)
  (dolist (inhibit '(nil t))
    (let ((holder (vector (vector 0 1) (make-published-pair 0 0))))
      (setf (symbol-value '*published-cons*) (cons 0 0)
            (symbol-value '*publish-stop*) nil)
      (let ((reader (mt:make-thread
                     (lambda ()
                       (cond (inhibit (miser-jit:without-jit (%read-published-objects holder)))
                             (t (%read-published-objects holder)))))))
        (unwind-protect
             (cond (inhibit (miser-jit:without-jit (%publish-objects holder 40000)))
                   (t (%publish-objects holder 200000)))
          (setf (symbol-value '*publish-stop*) t))
        (check (null (mt:join-thread reader))))))
  ;; Cold call-site caches shared across threads creating thread-local instances.
  (let* ((class-name (gensym "PUBLISHED-ITEM"))
         (work (progn
                 (eval `(defclass ,class-name ()
                          ((left :initarg :left)
                           (right :initarg :right))))
                 (compile nil
                          `(lambda (start count)
                             (loop :for i :from start :below (+ start count)
                                   :for item := (make-instance ',class-name :left i :right (- i))
                                   :always (and (typep item ',class-name)
                                                (eql (slot-value item 'left) i)
                                                (eql (slot-value item 'right) (- i))))))))
         (ready (mt:make-semaphore))
         (go (mt:make-semaphore))
         (threads (loop :for k :below 4
                        :collect (mt:make-thread
                                  (lambda (offset)
                                    (mt:signal-semaphore ready)
                                    (mt:wait-on-semaphore go)
                                    (funcall work offset 2000))
                                  :arguments (list (* k 2000))))))
    (dotimes (i 4) (mt:wait-on-semaphore ready))
    (mt:signal-semaphore go 4)
    (dolist (thread threads)
      (check (eq (mt:join-thread thread) t)))))

(defun %snapshot (buffer depth)
  (miser-internal/kernel/primitives:%primitive 'thread-frames buffer depth))

(defun %wait-for-snapshot (ready done)
  (mt:without-interrupts
    (mt:signal-semaphore ready)
    (loop :until (mt:try-semaphore done))
    (mt:wait-on-semaphore done)))

(defun %check-thread-frames ()
  (let ((buffer (make-array 512)))
    (check (zerop (%snapshot buffer 1)))
    (check (handler-case (progn (%snapshot buffer 0) nil) (type-error () t)))
    (check (handler-case (progn (%snapshot "not a vector of objects" 1) nil) (type-error () t)))
    (let* ((ready (mt:make-semaphore))
           (done (mt:make-semaphore))
           (thread (mt:make-thread (lambda () (%wait-for-snapshot ready done)))))
      (unwind-protect
           (progn
             (mt:wait-on-semaphore ready)
             ;; Check the saved function on the first stop after READY.
             ;; A second stop can catch the worker before it resumes.
             (check (= 7 (%snapshot buffer 1)))
             (check (= (svref buffer 0) (miser-internal/threads/threads::thread-id thread)))
             (check (null (svref buffer 1)))
             (check (= -1 (svref buffer 2)))
             (check (functionp (svref buffer 3)))
             (check (typep (svref buffer 4) '(integer 0 *)))
             (check (null (%snapshot (make-array 6) 1)))
             ;; The same thread, first running with interrupts deferred, then parked.
             (mt:signal-semaphore done)
             (let ((limit (+ (get-internal-real-time) (* 5 internal-time-units-per-second))))
               (loop :until (and (%snapshot buffer 64) (svref buffer 1))
                     :do (when (> (get-internal-real-time) limit)
                           (error "The worker did not park."))
                         (mt:thread-yield)))
             (check (plusp (svref buffer 2)))
             (check (null (svref buffer 3)))
             (check (zerop (svref buffer 4)))
             (miser-ext:gc :full t)
             (check (loop :for i :from 5 :by 2 :repeat (svref buffer 2)
                          :thereis (eq (svref buffer i) #'%wait-for-snapshot)))
             (check (loop :for i :from 5 :by 2 :repeat (svref buffer 2)
                          :always (and (functionp (svref buffer i))
                                       (plusp (svref buffer (1+ i)))))))
        (mt:signal-semaphore done 2)
        (mt:join-thread thread)))
    (check (zerop (%snapshot buffer 1)))))

(defun %check-interrupted-wait-exit (notify)
  ;; Hold the queue lock so that the interrupt arrives after the wait has
  ;; succeeded or timed out, but before the waiter can leave the queue.
  (let* ((queue (mt:make-waitqueue))
         (guard (miser-internal/threads/threads::waitqueue-lock queue))
         (mutex (mt:make-mutex))
         (ready (mt:make-semaphore))
         (other nil))
    (flet ((start (timeout)
             (let ((thread
                     (mt:make-thread
                      (lambda ()
                        (mt:with-mutex (mutex)
                          (mt:signal-semaphore ready)
                          (let ((result (catch 'cancel
                                          (mt:condition-wait queue mutex :timeout timeout))))
                            (values result (mt:holding-mutex-p mutex))))))))
               (check (mt:wait-on-semaphore ready :timeout 2))
               thread)))
      (when notify
        (setq other (start 5)))
      (let ((target (start (if notify 5 0.25))))
        (mt:with-mutex (mutex)
          (when notify (mt:condition-notify queue))
          (mt:grab-mutex guard))
        (unwind-protect
             (let ((limit (+ (get-internal-real-time) (* 2 internal-time-units-per-second))))
               (loop :until (plusp (miser-internal/threads/threads::mutex-waiters guard))
                     :do (when (> (get-internal-real-time) limit)
                           (error "The waiter did not reach queue removal."))
                         (mt:thread-yield))
               (when (and notify (eq (mt:mutex-owner mutex) other))
                 (rotatef target other))
               (mt:interrupt-thread target (lambda () (throw 'cancel ':cancelled))))
          (mt:release-mutex guard))
        (check (equal (multiple-value-list (mt:join-thread target :timeout 2))
                      '(:cancelled t)))
        (when other
          (unwind-protect
               (check (eq t (mt:join-thread other :timeout 1 :default ':stuck)))
            (mt:condition-broadcast queue)
            (mt:join-thread other :timeout 2)))))))

(defun %check-condition-notifications ()
  (let ((mutex (mt:make-mutex))
        (queue (mt:make-waitqueue))
        (ready (mt:make-semaphore))
        (woken (mt:make-semaphore)))
    (check (handler-case (progn (mt:condition-notify queue -1) nil)
             (type-error (condition) (eql -1 (type-error-datum condition)))))
    ;; Once the caller takes MUTEX after READY, the waiter is on QUEUE.
    (flet ((start (&key (timeout 3) reacquire-on-timeout)
             (let ((thread
                     (mt:make-thread
                      (lambda ()
                        (mt:with-mutex (mutex)
                          (mt:signal-semaphore ready)
                          (catch 'cancel
                            (when (mt:condition-wait queue mutex :timeout timeout
                                                     :reacquire-on-timeout reacquire-on-timeout)
                              (mt:signal-semaphore woken)
                              t)))))))
               (check (mt:wait-on-semaphore ready :timeout 2))
               thread)))
      (let ((threads (loop :repeat 5 :collect (start))))
        (mt:with-mutex (mutex)
          (mt:condition-notify queue 0)
          (mt:condition-notify queue)
          (mt:condition-notify queue 2))
        (check (mt:wait-on-semaphore woken :n 3 :timeout 2))
        (check (null (mt:wait-on-semaphore woken :timeout 0.05)))
        (mt:condition-broadcast queue)
        (dolist (thread threads)
          (check (mt:join-thread thread))))

      ;; A timeout while retaking MUTEX must not cost the other waiter its wakeup.
      (let* ((other (start))
             (short (start :timeout 0.05)))
        (mt:with-mutex (mutex)
          (mt:condition-notify queue)
          (check (null (mt:join-thread short :timeout 1 :default ':stuck))))
        (check (mt:join-thread other)))

      ;; With unconditional reacquisition, a timely notification still
      ;; succeeds if the notifier holds MUTEX past the deadline.
      (let ((thread (start :timeout 0.25 :reacquire-on-timeout t)))
        (mt:with-mutex (mutex)
          (mt:condition-notify queue)
          (check (eq ':waiting (mt:join-thread thread :timeout 0.5 :default ':waiting))))
        (check (mt:join-thread thread :timeout 2)))

      ;; Cancel a waiter during a notification. Only the other original
      ;; waiter may consume it, not the one that arrives in the meantime.
      (let* ((other (start))
             (cancelled (start))
             (paused (mt:make-semaphore))
             (resume (mt:make-semaphore)))
        (mt:with-mutex (mutex)
          (mt:interrupt-thread cancelled
                               (lambda ()
                                 (mt:signal-semaphore paused)
                                 (mt:wait-on-semaphore resume :timeout 2)
                                 (throw 'cancel ':cancelled)))
          (check (mt:wait-on-semaphore paused :timeout 1))
          (mt:condition-notify queue))
        (let ((late (start :timeout 0.1)))
          (mt:with-mutex (mutex)
            (mt:signal-semaphore resume))
          (check (eq ':cancelled (mt:join-thread cancelled)))
          (check (mt:join-thread other))
          (check (null (mt:join-thread late))))))))

(defun run-thread-suite ()
  ;; Suppression is local to this thread and survives a nested unwind.
  (let ((enabled (miser-jit:jit-enabled-p)))
    (check (equal (multiple-value-list
                   (miser-jit:without-jit
                     (catch 'out (miser-jit:without-jit (throw 'out nil)))
                     (values (miser-jit:jit-enabled-p)
                             (mt:join-thread (mt:make-thread #'miser-jit:jit-enabled-p)))))
                  (list nil enabled)))
    (check (eq enabled (miser-jit:jit-enabled-p))))

  ;; thread-basics
  (let ((thread (mt:make-thread (lambda (a b) (values (+ a b) mt:*current-thread*))
                                :name "adder" :arguments '(1 2))))
    (multiple-value-bind (sum self) (mt:join-thread thread)
      (check (= sum 3))
      (check (eq self thread)))
    (check (equal "adder" (mt:thread-name thread)))
    (check (not (mt:thread-alive-p thread)))
    (check (not (member thread (mt:list-all-threads))))
    (check (mt:main-thread-p))
    (check (eq (mt:join-thread mt:*current-thread* :default ':self) ':self)))

  (check (null (mt:join-thread
                (mt:make-thread (lambda () (mt:thread-name mt:*current-thread*))))))
  (check (handler-case (mt:join-thread (mt:make-thread (lambda () nil) :name ':worker))
           (type-error (condition) (eq ':worker (type-error-datum condition)))))

  ;; thread-joining
  (let ((threads (loop :repeat 50
                       :collect (mt:make-thread
                                 (lambda () (miser-internal/threads/threads::thread-id mt:*current-thread*))))))
    (dolist (thread threads)
      (check (eql (mt:join-thread thread) (miser-internal/threads/threads::thread-id thread)))))
  (let ((thread (miser-internal/threads/threads::%make-thread "unstarted")))
    (check (null (miser-internal/threads/threads::%join thread)))
    (check (null (miser-internal/threads/threads::thread-joined thread))))

  (%check-thread-frames)

  ;; synchronized-hash-tables
  (let* ((table (make-hash-table :synchronized t))
         (threads (loop :for k :below 4
                        :collect (mt:make-thread (lambda (k)
                                                   (dotimes (i 2000)
                                                     (setf (gethash (+ (* k 2000) i) table) i)))
                                                 :arguments (list k)))))
    (mapc 'mt:join-thread threads)
    (check (miser-ext:hash-table-synchronized-p table))
    (check (= (hash-table-count table) 8000))
    (check (loop :for k :below 8000 :always (eql (gethash k table) (mod k 2000)))))
  (let* ((table (make-hash-table))
         (threads (loop :repeat 4
                        :collect (mt:make-thread (lambda ()
                                                   (dotimes (i 1000)
                                                     (miser-ext:with-locked-hash-table (table)
                                                       (incf (gethash 'count table 0)))))))))
    (mapc 'mt:join-thread threads)
    (check (not (miser-ext:hash-table-synchronized-p table)))
    (check (= (gethash 'count table) 4000)))

  ;; interrupt-causes
  (let ((log '())
        (self mt:*current-thread*)
        (handler miser-internal/threads/threads::*interactive-interrupt*))
    (setf miser-internal/threads/threads::*interactive-interrupt* (lambda () (push ':ctrl-c log)))
    (unwind-protect
         (progn
           (push (lambda () (push ':function log)) (miser-internal/threads/threads::thread-interrupts self))
           (mt:without-interrupts
             (miser-internal/threads/threads::%interrupt t)
             (check (null log)))
           (check (equal (reverse log) '(:function :ctrl-c))))
      (setf miser-internal/threads/threads::*interactive-interrupt* handler)))

  ;; deferred-finalizers
  (let ((box (list nil)))
    (mt:join-thread (mt:make-thread 'register-garbage :arguments (list box)))
    (mt:without-interrupts
      (miser-internal/kernel/primitives:%gc nil)
      (miser-internal/threads/threads::%finalizers-pending)
      (check (null (car box))))
    (check (eq (car box) ':finalized)))

  ;; thread-local-specials
  (let ((*special* ':outer))
    (check (eq (mt:join-thread (mt:make-thread (lambda () *special*))) ':global))
    (check (eq (mt:join-thread (mt:make-thread (lambda ()
                                                 (let ((*special* ':inner))
                                                   *special*))))
               ':inner))
    (check (eq *special* ':outer)))

  ;; shared-defglobal
  (setq **shared-global** ':initial)
  (check (eq (mt:join-thread (mt:make-thread (lambda ()
                                               (let ((seen **shared-global**))
                                                 (setq **shared-global** ':updated)
                                                 seen))))
             ':initial))
  (check (eq **shared-global** ':updated))
  (setq **shared-global** 0)
  (mapc 'mt:join-thread
        (loop :repeat 4
              :collect (mt:make-thread (lambda ()
                                         (dotimes (i 1000)
                                           (mt:atomic-incf (symbol-value '**shared-global**)))))))
  (check (eql **shared-global** 4000))
  ;; Concurrent DEFGLOBAL runs the initializer once and never overwrites a
  ;; published value.
  (let* ((sym (make-symbol "CONCURRENT-GLOBAL"))
         (entered (mt:make-semaphore))
         (release (mt:make-semaphore))
         (runs (list 0))
         (t1 (mt:make-thread
              (lambda ()
                (eval `(miser-ext:defglobal ,sym
                         (progn
                           (mt:atomic-incf (car ',runs))
                           (mt:signal-semaphore ,entered)
                           (mt:wait-on-semaphore ,release)
                           11))))))
         (t2 nil))
    (mt:wait-on-semaphore entered)
    (setq t2 (mt:make-thread
              (lambda ()
                (eval `(miser-ext:defglobal ,sym
                         (progn
                           (mt:atomic-incf (car ',runs))
                           22))))))
    (sleep 0.02)
    (mt:signal-semaphore release)
    (mt:join-thread t1)
    (mt:join-thread t2)
    (check (eql (car runs) 1))
    (check (eql (symbol-value sym) 11)))
  ;; Direct SET + update while another thread is inside DEFGLOBAL's initializer
  ;; is preserved by atomic publish-if-unbound.
  (let* ((sym (make-symbol "RACE-SET-GLOBAL"))
         (entered (mt:make-semaphore))
         (release (mt:make-semaphore))
         (t1 (mt:make-thread
              (lambda ()
                (eval `(miser-ext:defglobal ,sym
                         (progn
                           (mt:signal-semaphore ,entered)
                           (mt:wait-on-semaphore ,release)
                           1)))))))
    (mt:wait-on-semaphore entered)
    (set sym 20)
    (mt:atomic-incf (symbol-value sym))
    (mt:signal-semaphore release)
    (mt:join-thread t1)
    (check (eql (symbol-value sym) 21)))

  ;; mutexes
  (let ((mutex (mt:make-mutex :name "counter"))
        (count 0))
    (dolist (thread (loop :repeat 4
                          :collect (mt:make-thread (lambda ()
                                                     (dotimes (i 1000)
                                                       (mt:with-mutex (mutex)
                                                         (setq count (+ count 1))))))))
      (mt:join-thread thread))
    (check (= count 4000))
    (check (mt:grab-mutex mutex))
    (check (mt:holding-mutex-p mutex))
    (check (null (mt:join-thread (mt:make-thread (lambda () (mt:grab-mutex mutex :waitp nil))))))
    (check (null (mt:join-thread (mt:make-thread (lambda () (mt:grab-mutex mutex :timeout 0.01))))))
    (check (eq (mt:with-recursive-lock (mutex) (mt:with-recursive-lock (mutex) ':nested)) ':nested))
    (let ((waiter (mt:make-thread (lambda () (mt:with-mutex (mutex) ':taken)))))
      (sleep 0.05)
      (mt:terminate-thread waiter)
      (check (eq (mt:join-thread waiter :default ':aborted) ':aborted))
      (check (mt:holding-mutex-p mutex)))
    (mt:release-mutex mutex)
    (check (null (mt:mutex-owner mutex))))

  ;; A scoped acquisition releases only its own share, even on a nonlocal exit.
  (let ((lock (mt:make-recursive-lock)))
    (flet ((try-elsewhere ()
             (mt:join-thread
              (mt:make-thread (lambda () (mt:with-recursive-lock (lock :wait-p nil) t))))))
      (check (catch 'out
               (mt:with-recursive-lock (lock)
                 (check (mt:grab-recursive-lock lock :waitp nil))
                 (mt:with-recursive-lock (lock :timeout 0)
                   (throw 'out t)))))
      (check (not (try-elsewhere)))
      (check (mt:join-thread
              (mt:make-thread
               (lambda ()
                 (and (not (mt:grab-recursive-lock lock :timeout 0.01))
                      (handler-case (progn (mt:release-recursive-lock lock) nil)
                        (simple-error () t)))))))
      (check (not (try-elsewhere)))
      (mt:release-recursive-lock lock)
      (check (try-elsewhere))))

  ;; condition-variables
  (%check-condition-notifications)
  (%check-interrupted-wait-exit t)
  (%check-interrupted-wait-exit nil)
  (let ((mutex (mt:make-mutex))
        (queue (mt:make-waitqueue))
        (items '()))
    (let ((consumer (mt:make-thread (lambda ()
                                      (mt:with-mutex (mutex)
                                        (loop :until items
                                              :do (mt:condition-wait queue mutex))
                                        (pop items))))))
      (mt:with-mutex (mutex)
        (push ':item items)
        (mt:condition-notify queue))
      (check (eq (mt:join-thread consumer) ':item)))
    (mt:grab-mutex mutex)
    (check (null (mt:condition-wait queue mutex :timeout 0 :reacquire-on-timeout t)))
    (check (mt:holding-mutex-p mutex))
    (check (null (mt:condition-wait queue mutex :timeout 0.01)))
    (check (null (mt:mutex-owner mutex)))
    (check (handler-case (progn (mt:condition-wait queue mutex :timeout 0.01) nil)
             (error () t)))
    (let* ((ready (mt:make-semaphore))
           (held nil)
           (waiter (mt:make-thread
                    (lambda ()
                      (catch 'out
                        (mt:with-mutex (mutex)
                          (unwind-protect
                               (progn (mt:signal-semaphore ready)
                                      (mt:condition-wait queue mutex))
                            (setq held (mt:holding-mutex-p mutex)))))))))
      (mt:wait-on-semaphore ready)
      (mt:interrupt-thread waiter (lambda () (throw 'out nil)))
      (mt:join-thread waiter)
      (check held)
      (check (null (mt:mutex-owner mutex)))))

  ;; semaphores-and-timed-joins
  (let* ((semaphore (mt:make-semaphore :count 1))
         (thread (mt:make-thread (lambda () (mt:wait-on-semaphore semaphore :n 2)))))
    (check (eq (mt:join-thread thread :timeout 0.01 :default ':waiting) ':waiting))
    (check (null (mt:try-semaphore semaphore 2)))
    (mt:signal-semaphore semaphore)
    (check (eql (mt:join-thread thread) 0))
    (check (null (mt:wait-on-semaphore semaphore :timeout 0.01)))
    (mt:signal-semaphore semaphore 3)
    (check (eql (mt:try-semaphore semaphore 2) 1))
    (check (eql (mt:semaphore-count semaphore) 1)))
  (let ((semaphore (mt:make-semaphore :count most-positive-fixnum)))
    (check (handler-case (progn (mt:signal-semaphore semaphore) nil)
             (type-error () t)))
    (check (eql (mt:semaphore-count semaphore) most-positive-fixnum))
    (check (handler-case (progn (mt:make-semaphore :count (1+ most-positive-fixnum)) nil)
             (type-error () t)))
    (check (handler-case (progn (mt:try-semaphore semaphore -1) nil)
             (type-error () t))))

  ;; thread-operations-check-their-arguments
  (let ((vector (vector 10 20 30)))
    (dolist (function (list (lambda () (mt:condition-broadcast vector))
                            (lambda () (mt:signal-semaphore vector))
                            (lambda () (mt:try-semaphore vector))
                            (lambda () (mt:wait-on-semaphore vector))
                            (lambda () (mt:release-mutex vector))
                            (lambda () (mt:thread-alive-p vector))
                            (lambda () (mt:compare-and-swap (atomic-box-count vector) 20 21))))
      (check (handler-case (progn (funcall function) nil)
               (type-error (condition) (eq (type-error-datum condition) vector)))))
    (check (equalp vector #(10 20 30))))

  ;; interrupts
  (let* ((semaphore (mt:make-semaphore))
         (thread (mt:make-thread (lambda () (mt:wait-on-semaphore semaphore) ':woken))))
    (mt:interrupt-thread thread (lambda () (mt:signal-semaphore semaphore)))
    (check (eq (mt:join-thread thread) ':woken))
    (let ((waiter (mt:make-thread (lambda () (loop (mt:wait-on-semaphore semaphore))))))
      (mt:terminate-thread waiter)
      (check (eq (mt:join-thread waiter :default ':aborted) ':aborted))
      (check (handler-case (progn (mt:join-thread waiter) nil)
               (mt:join-thread-error (condition)
                 (eq (mt:join-thread-problem condition) ':abort))))))

  ;; deferred-interrupts
  (let ((events '()))
    (mt:without-interrupts
      (mt:interrupt-thread mt:*current-thread* (lambda () (push ':interrupt events)))
      (mt:thread-yield)
      (push ':body events))
    (check (equal events '(:interrupt :body)))
    (mt:without-interrupts
      (mt:interrupt-thread mt:*current-thread* (lambda () (push ':local events)))
      (mt:thread-yield)
      (mt:with-local-interrupts
        (push ':inside events)))
    (check (equal (subseq events 0 2) '(:inside :local))))
  (let ((events '()))
    (block out
      (mt:without-interrupts
        (mt:interrupt-thread mt:*current-thread* (lambda () (push ':interrupt events)))
        (mt:thread-yield)
        (return-from out)))
    (check (equal events '(:interrupt)))
    (catch 'out
      (mt:without-interrupts
        (mt:interrupt-thread mt:*current-thread* (lambda () (push ':thrown events)))
        (mt:thread-yield)
        (throw 'out nil)))
    (check (equal events '(:thrown :interrupt))))

  ;; timeouts
  (check (eq (mt:with-timeout 1 ':quick) ':quick))
  (check (eql (handler-case (mt:with-timeout 0.01
                              (loop (sleep 0.001)))
                (mt:timeout (condition) (mt:timeout-seconds condition)))
              0.01))
  (let ((start (get-internal-real-time)))
    (check (handler-case (progn (mt:with-timeout 0.05 (sleep 10)) nil)
             (mt:timeout () t)))
    (check (< (- (get-internal-real-time) start) (* 5 internal-time-units-per-second))))
  (mt:with-timeout 1
    (mt:with-timeout 1
      (check (= (count "timeout" (mt:list-all-threads) :key 'mt:thread-name :test 'equal) 1))))
  (check (null (funcall miser-internal/kernel/system:*other-threads-hook*)))
  (check (null miser-internal/threads/threads::*timer*))

  ;; atomic-places
  (let ((cons (cons 'a 'b))
        (vector (vector 1 2))
        (box (make-atomic-box 0))
        (sub (make-atomic-sub-box 5)))
    (check (eq (mt:compare-and-swap (car cons) 'a 'c) 'a))
    (check (eq (mt:compare-and-swap (cdr cons) 'x 'd) 'b))
    (check (equal cons '(c . b)))
    (check (eql (mt:compare-and-swap (svref vector 1) 2 3) 2))
    (check (equalp vector #(1 3)))
    (check (eql (mt:compare-and-swap (atomic-box-count box) 0 4) 0))
    (check (eql (atomic-box-count box) 4))
    (check (eql (mt:compare-and-swap (atomic-box-count sub) 5 6) 5))
    (check (eql (mt:compare-and-swap (atomic-sub-box-count sub) 6 7) 6))
    (check (eql (atomic-box-count sub) 7))
    (let ((*atomic-count* 1))
      (check (eql (mt:compare-and-swap (symbol-value '*atomic-count*) 1 2) 1))
      (check (eql *atomic-count* 2)))
    (check (eql *atomic-count* 0))
    (check (handler-case (progn (mt:compare-and-swap (atomic-box-fixed box) 0 1) nil)
             (error () t)))
    (check (handler-case (progn (mt:compare-and-swap (svref vector 2) 0 1) nil)
             (type-error () t)))
    (check (eql (mt:atomic-incf (atomic-box-count box)) 4))
    (check (eql (mt:atomic-decf (svref vector 1) 5) 3))
    (check (eql (svref vector 1) -2))
    (setf (car cons) most-positive-fixnum)
    (check (eql (mt:atomic-incf (car cons)) most-positive-fixnum))
    (check (eql (car cons) most-negative-fixnum))
    (check (eql (mt:atomic-incf (symbol-value '*atomic-count*) 3) 0))
    (setq *atomic-count* 0)
    (setf (atomic-box-count box) 0)
    (mapc 'mt:join-thread
          (loop :repeat 4
                :collect (mt:make-thread (lambda ()
                                           (dotimes (i 1000)
                                             (mt:atomic-incf (atomic-box-count box)))))))
    (check (eql (atomic-box-count box) 4000)))

  (%check-object-publication))
