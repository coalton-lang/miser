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
                (check (equal (multiple-value-list (frame-source-location frame))
                              (multiple-value-list (miser-ext:definition-source #'%capture))))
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
