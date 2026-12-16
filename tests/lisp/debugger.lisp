(defpackage #:miser-internal/tests/lisp/debugger
  (:use #:cl #:miser-internal/tests/lisp/harness #:miser-debug)
  (:documentation "Tests of stack inspection and debugger control."))

(in-package #:miser-internal/tests/lisp/debugger)

(defun %capture (function)
  (multiple-value-prog1 (call-with-debugging-environment function :skip 0)
    (finish-output)))

(deftest stack-snapshots
  (check (typep (nth-value 1 (ignore-errors (compute-backtrace))) 'control-error))
  (check
   (equal '(1 2)
          (multiple-value-list
           (%capture
            (lambda ()
              (let* ((frames (compute-backtrace))
                     (frame (first frames)))
                (check (frame-p frame))
                (check (eq #'%capture (frame-function frame)))
                (check (eq '%capture (frame-name frame)))
                (check (plusp (frame-pc frame)))
                (multiple-value-bind (file position exact) (frame-source-location frame)
                  (check (not exact))
                  (check (equal (list file position)
                                (multiple-value-list (miser-ext:definition-source #'%capture)))))
                (check (equal (rest frames) (compute-backtrace 1)))
                (check (null (compute-backtrace (length frames))))
                (%capture (lambda () (check (not (eq frame (first (compute-backtrace)))))))
                (check (equal (list frame) (compute-backtrace 0 1)))
                (values 1 2))))))))

(defun %stop ()
  (invoke-debugger (make-condition 'simple-condition))
  nil)

(deftest stack-from-debugger-hook
  (let ((miser-ext:*invoke-debugger-hook*
          (lambda (condition hook)
            (declare (ignore condition hook))
            (call-with-debugging-environment
             (lambda ()
               (check (eq '%stop (frame-name (first (compute-backtrace)))))
               (continue))))))
    (with-simple-restart (continue "Resume.")
      (%stop))))

(defun %argument-frame (x &optional (y 9) &rest rest &key z &allow-other-keys)
  (declare (optimize (debug 2)) (ignore z))
  (setq x (+ x y))
  (when rest (setf (car rest) nil))
  (call-with-debugging-environment
   (lambda () (frame-arguments (first (compute-backtrace)))) :skip 0))

(deftest preserved-arguments
  (check (equal '(3) (%argument-frame 3)))
  (check (equal '(1 2 :z 5 :z 4 :other nil)
                (apply #'%argument-frame '(1 2 :z 5 :z 4 :other nil)))))

(defun %inspect-site (x)
  (declare (optimize (debug 3)))
  (catch 'outer
    (let ((y (+ x 1)))
      (catch 'inner
        (setq x (* x 2))
        (call-with-debugging-environment
         (lambda () (first (compute-backtrace))) :skip 0)))))

(deftest debug-sites
  (let* ((frame (%inspect-site 5))
         (locals (frame-locals frame)))
    (check (eq '%inspect-site (frame-name frame)))
    (check (eq 'call-with-debugging-environment (frame-operator frame)))
    (check (equal '(inner outer) (frame-catch-tags frame)))
    (check (equal '(5) (frame-arguments frame)))
    (check (equal '(6 10) (mapcar (lambda (local) (getf local ':value)) locals)))
    (let ((x (find 'x locals :key (lambda (local) (getf local ':name)))))
      (check (= 10 (frame-local-value frame (getf x ':id)))))
    (multiple-value-bind (file offset exact) (frame-source-location frame)
      (check exact)
      (check (stringp file))
      (check (> offset (nth-value 1 (miser-ext:definition-source #'%inspect-site))))
      (with-open-file (input file)
        (file-position input offset)
        (let ((*package* (symbol-package '%inspect-site)))
          (check (eq 'call-with-debugging-environment (car (read input)))))))))

(defun %debug-recurse (n)
  (declare (optimize (debug 2)))
  (cond ((zerop n)
         (call-with-debugging-environment
          (lambda () (mapcar 'frame-arguments (compute-backtrace 0 3))) :skip 0))
        (t (%debug-recurse (1- n)))))

(deftest debug-tail-calls
  (check (equal '((0) (1) (2)) (%debug-recurse 2))))

(deftest debug-inlined-scopes
  (let* ((function
           (compile nil
                    '(lambda (x)
                       (declare (optimize (debug 3)))
                       (flet ((inner (y)
                                (progn 1)
                                (symbol-macrolet ((x 42))
                                  (when y
                                    (call-with-debugging-environment
                                     (lambda () (first (compute-backtrace))) :skip 0)))))
                         (declare (inline inner))
                         (inner x)))))
         (frame (funcall function 17)))
    (check (eq 'call-with-debugging-environment (frame-operator frame)))
    (check (equal '((:name y :id 0 :value 17)) (frame-locals frame)))))

(deftest mixed-debug-inlining
  (let ((caller
          (compile nil
                   '(lambda (x)
                      (declare (optimize (debug 1)))
                      (flet ((inner (y)
                               (declare (optimize (debug 3)))
                               (list (1+ y)
                                     (call-with-debugging-environment
                                      (lambda () (frame-arguments (first (compute-backtrace))))
                                      :skip 0))))
                        (declare (inline inner))
                        (inner x))))))
    (check (equal '(6 (5)) (funcall caller 5)))))

(defun %with-live-frame (x function)
  (declare (optimize (debug 3)) (type integer x))
  (let ((read-x (lambda () x)))
    (call-with-debugging-environment
     (lambda () (funcall function (first (compute-backtrace)))) :skip 0)
    (funcall read-x)))

(deftest evaluating-in-frame
  (let ((saved nil))
    (check (= 8 (%with-live-frame
                 7 (lambda (frame)
                     (setq saved frame)
                     (check (frame-restartable-p frame))
                     (check (equal '(7 8) (multiple-value-list
                                           (eval-in-frame '(values x (incf x)) frame))))
                     (check (typep (nth-value 1 (ignore-errors (eval-in-frame '(setq x nil) frame)))
                                   'type-error))))))
    (check (not (frame-restartable-p saved)))
    (check (typep (nth-value 1 (ignore-errors (restart-frame saved))) 'control-error))
    (check (typep (nth-value 1 (ignore-errors (eval-in-frame 'x saved))) 'control-error))))

(deftest frame-function-types
  (declare (optimize (debug 3)))
  (let ((f #'1+)
        (g nil))
    (declare (type (function (integer) integer) f)
             (type (or null (function (integer) integer)) g))
    (call-with-debugging-environment
     (lambda ()
       (let ((frame (first (compute-backtrace))))
         (eval-in-frame '(setq f #'1- g f) frame)
         (check (handler-case (progn (eval-in-frame '(setq g 42) frame) nil)
                  (type-error (condition) (eql 42 (type-error-datum condition)))))))
     :skip 0)
    (check (= 5 (funcall f 6)))
    (check (= 7 (funcall g 8)))))

(defvar *events* nil)

(defun %transfer (x function)
  (declare (optimize (debug 3)))
  (unwind-protect
       (let ((x (1+ x)))
         (call-with-debugging-environment
          (lambda () (funcall function (first (compute-backtrace)))) :skip 0)
         x)
    (push 'cleanup *events*)))

(deftest returning-from-frame
  (let ((*events* '()))
    (check (equal '(4 5) (multiple-value-list
                          (%transfer 3 (lambda (frame)
                                         (return-from-frame frame '(values x (1+ x))))))))
    (check (equal '(cleanup) *events*))))

(deftest restarting-frame
  (let ((*events* '())
        (original #'%transfer))
    (unwind-protect
         (check (= 7 (%transfer
                      7 (lambda (frame)
                          (setf (fdefinition '%transfer)
                                (lambda (x function)
                                  (declare (ignore function))
                                  (push 'retry *events*)
                                  x))
                          (restart-frame frame)))))
      (setf (fdefinition '%transfer) original))
    (check (equal '(retry cleanup) *events*))))

(defun %squared (x)
  (declare (optimize (debug 3)))
  (values (* x x) x))

(deftest function-breakpoints
  (let* ((events '())
         (point (set-breakpoint '%squared
                                :test (lambda (frame) (evenp (car (frame-arguments frame)))))))
    (unwind-protect
         (handler-bind
             ((debug-stop
                (lambda (condition)
                  (let ((frame (first (compute-backtrace))))
                    (check (eq '%squared (frame-name frame)))
                    (push (debug-stop-reason condition) events)
                    (when (eq (debug-stop-reason condition) ':entry)
                      (check (eq point (debug-stop-breakpoint condition)))
                      (break-on-return frame)))
                  (continue))))
           (check (= 9 (%squared 3)))
           (check (equal '(16 4) (multiple-value-list (%squared 4)))))
      (clear-breakpoint point))
    (check (not (member point (list-breakpoints))))
    (check (equal '(:return :entry) events))))

(deftest expression-breakpoints
  (let* ((offset (nth-value 1 (frame-source-location (%inspect-site 3))))
         (point (set-breakpoint #'%inspect-site :position offset))
         (stops 0)
         (miser-ext:*invoke-debugger-hook*
           (lambda (condition hook)
             (declare (ignore hook))
             (check (eq condition *current-condition*))
             (check (eq ':expression (debug-stop-reason condition)))
             (call-with-debugging-environment
              (lambda ()
                (let ((frame (first (compute-backtrace))))
                  (incf stops)
                  (check (eq '%inspect-site (frame-name frame)))
                  (check (= 6 (eval-in-frame 'x frame))))
                (continue))))))
    (unwind-protect (%inspect-site 3)
      (clear-breakpoint point))
    (check (= 1 stops))))

(deftest stepping
  (let ((events '()))
    (handler-bind
        ((debug-stop
           (lambda (condition)
             (declare (ignore condition))
             (let ((frame (first (compute-backtrace))))
               (push (frame-operator frame) events)
               (case (length events)
                 ((1 2) (invoke-restart 'step-into))
                 ((3) (invoke-restart 'step-out))
                 ((4) (invoke-restart 'step-next))
                 (otherwise (continue)))))))
      (check (equal '(5 6)
                    (multiple-value-list
                     (eval '(step (progn (%squared 2) (+ 1 (%squared 3)) (values 5 6))))))))
    (check (equal '(progn %squared values + values) (reverse events)))))

(deftest stepping-through-cleanup
  (let ((events '()))
    (handler-bind
        ((debug-stop
           (lambda (condition)
             (when (eq ':expression (debug-stop-reason condition))
               (push (frame-operator (first (compute-backtrace))) events))
             (invoke-restart 'step-into))))
      (check (equal '(4 5)
                    (multiple-value-list
                     (eval '(step (unwind-protect
                                      (multiple-value-prog1 (values 4 5) (identity 6))
                                    (identity 7))))))))
    (check (equal '(unwind-protect multiple-value-prog1 values identity identity)
                  (reverse events)))))

(deftest stepping-through-returns
  ;; The outer call starts immediately after its argument returns, with no
  ;; expression event in the caller between the two invocations.
  (let ((calls '()))
    (handler-bind
        ((debug-stop
           (lambda (condition)
             (let ((frame (first (compute-backtrace))))
               (when (and (eq ':return (debug-stop-reason condition))
                          (eq '%squared (frame-name frame)))
                 (push (frame-arguments frame) calls))
               (step-into frame)
               (continue)))))
      (check (= 81 (eval '(step (%squared (%squared 3)))))))
    (check (equal '((9) (3)) calls))))
