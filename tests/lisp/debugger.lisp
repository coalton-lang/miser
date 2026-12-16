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
