;;; -*- lexical-binding: t; -*-
;; From the repository root, after building Miser and preparing the SLIME port:
;; emacs -Q --batch -l tests/slime-integration.el -f ert-run-tests-batch-and-exit

(require 'ert)
(add-to-list 'load-path (expand-file-name "build/libraries/miser-slime"))
(require 'slime)
(slime-setup '(slime-repl))

(defun miser-slime-wait (predicate)
  (let ((deadline (+ (float-time) 45)))
    (while (and (not (funcall predicate)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (unless (funcall predicate)
      (ert-fail (with-current-buffer "*inferior-lisp*" (buffer-string))))))

;; A synchronous slime-eval enters a recursive edit on an unexpected stop.
;; Keep every request bounded, including compilation and frame inspection.
(defun miser-slime-eval (form &optional thread)
  (let (response)
    (slime-rex () (form "CL-USER" (or thread slime-current-thread))
      ((:ok value) (setq response (cons :ok value)))
      ((:abort condition) (setq response (cons :abort condition))))
    (miser-slime-wait (lambda () response))
    (should (eq :ok (car response)))
    (cdr response)))

(defun miser-slime-compile (source)
  (let ((compilation
         (miser-slime-eval `(swank:compile-string-for-emacs
                             ,source "sample.lisp" '((:position 23)) nil '((cl:debug . 3)))
                           t)))
    (should (slime-compilation-result.successp compilation))))

(defun miser-slime-frame ()
  (let ((frames (miser-slime-eval '(swank:backtrace 0 10))))
    (car (should (cl-find-if (lambda (f) (plist-get (nth 2 f) :restartable)) frames)))))

(ert-deftest miser-slime-debugging ()
  (let* ((process-environment (copy-sequence process-environment))
         (home (expand-file-name "build/slime-home"))
         (connected nil)
         (debugger nil)
         (reply nil)
         (slime-connected-hook (cons (lambda () (setq connected t)) slime-connected-hook))
         (sldb-hook (list (lambda () (setq debugger (current-buffer)))))
         (source "(defun probe (x) (flet ((inner (y) (break) (list x y))) (inner (+ x 1))))"))
    (make-directory home t)
    (setenv "HOME" home)
    (setenv "USERPROFILE" home)
    (setenv "MISER_PRELOAD" nil)
    (unwind-protect
        (progn
          (slime-start :program (expand-file-name
                                 (if (eq system-type 'windows-nt) "build/miser.exe" "build/miser")))
          (miser-slime-wait (lambda () connected))
          (should (eq :error (car (miser-slime-eval '(swank:find-definition-for-thing 42) t))))
          (miser-slime-compile source)
          (slime-rex () ('(cl-user::probe 4) "CL-USER" t)
            ((:ok values) (setq reply values))
            ((:abort condition) (setq reply (list :abort condition))))
          (miser-slime-wait (lambda () (or debugger reply)))
          (should (buffer-live-p debugger))
          (with-current-buffer debugger
            (let* ((frame (miser-slime-frame))
                   (locals (car (miser-slime-eval `(swank:frame-locals-and-catch-tags ,frame)))))
              (should (equal '("X" "Y") (sort (mapcar (lambda (v) (plist-get v :name)) locals)
                                               #'string<)))
              (should (equal (miser-slime-eval `(swank:frame-source-location ,frame))
                             `(:location (:buffer "sample.lisp")
                                         (:offset 23 ,(string-match "(break)" source)) nil)))
              (miser-slime-eval `(swank:eval-string-in-frame "(incf x 2)" ,frame "CL-USER" 10 80))
              (sldb-continue)))
          (miser-slime-wait (lambda () reply))
          (should (equal reply '(6 5)))

          ;; An unhandled error goes through the standard hook, unlike BREAK.
          ;; Replace the definition while its frame is still suspended.
          (setq debugger nil reply nil)
          (miser-slime-compile "(defun probe (x) (error 'division-by-zero :operands (list x 0)))")
          (slime-rex () ('(cl-user::probe 7) "CL-USER" t)
            ((:ok value) (setq reply value))
            ((:abort condition) (setq reply (list :abort condition))))
          (miser-slime-wait (lambda () (or debugger reply)))
          (should (buffer-live-p debugger))
          (with-current-buffer debugger
            (should (plist-get (miser-slime-eval '(swank:inspect-current-condition)) :title))
            (let ((frame (miser-slime-frame)))
              (miser-slime-compile "(defun probe (x) (* x x))")
              (slime-rex () ((list 'swank:restart-frame frame))
                ((:ok value) (setq reply (list :unexpected-return value)))
                ((:abort _)))))
          (miser-slime-wait (lambda () reply))
          (should (equal reply 49)))
      (slime-disconnect-all)
      (when (get-buffer "*inferior-lisp*")
        (let ((process (get-buffer-process "*inferior-lisp*")))
          (when process (delete-process process)))))))
