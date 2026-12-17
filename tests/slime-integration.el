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

(defvar miser-slime-debugger nil)

(defun miser-slime-call-with-session (fn)
  (let* ((process-environment (copy-sequence process-environment))
         (home (expand-file-name "build/slime-home"))
         (connected nil)
         (miser-slime-debugger nil)
         (slime-connected-hook (cons (lambda () (setq connected t)) slime-connected-hook))
         (sldb-hook (list (lambda () (setq miser-slime-debugger (current-buffer))))))
    (make-directory home t)
    (setenv "HOME" home)
    (setenv "USERPROFILE" home)
    (setenv "MISER_PRELOAD" nil)
    (unwind-protect
        (progn
          (slime-start :program (expand-file-name
                                 (if (eq system-type 'windows-nt) "build/miser.exe" "build/miser")))
          (miser-slime-wait (lambda () connected))
          (funcall fn))
      (ignore-errors (slime-disconnect-all))
      (dolist (buffer (buffer-list))
        (when (string-match-p "\\`\\*\\(?:inferior-lisp\\|slime-repl\\|sldb\\)" (buffer-name buffer))
          (let ((process (get-buffer-process buffer)))
            (when process (delete-process process)))
          (kill-buffer buffer))))))

(ert-deftest miser-slime-debugging ()
  (miser-slime-call-with-session
   (lambda ()
     (let ((reply nil)
           (source "(defun probe (x) (flet ((inner (y) (break) (list x y))) (inner (+ x 1))))"))
       (should (eq :error (car (miser-slime-eval '(swank:find-definition-for-thing 42) t))))
       (miser-slime-compile source)
       (slime-rex () ('(cl-user::probe 4) "CL-USER" t)
         ((:ok values) (setq reply values))
         ((:abort condition) (setq reply (list :abort condition))))
       (miser-slime-wait (lambda () (or miser-slime-debugger reply)))
       (should (buffer-live-p miser-slime-debugger))
       (with-current-buffer miser-slime-debugger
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
       (setq miser-slime-debugger nil reply nil)
       (miser-slime-compile "(defun probe (x) (error 'division-by-zero :operands (list x 0)))")
       (slime-rex () ('(cl-user::probe 7) "CL-USER" t)
         ((:ok value) (setq reply value))
         ((:abort condition) (setq reply (list :abort condition))))
       (miser-slime-wait (lambda () (or miser-slime-debugger reply)))
       (should (buffer-live-p miser-slime-debugger))
       (with-current-buffer miser-slime-debugger
         (should (plist-get (miser-slime-eval '(swank:inspect-current-condition)) :title))
         (let ((frame (miser-slime-frame)))
           (miser-slime-compile "(defun probe (x) (* x x))")
           (slime-rex () ((list 'swank:restart-frame frame))
             ((:ok value) (setq reply (list :unexpected-return value)))
             ((:abort _)))))
       (miser-slime-wait (lambda () reply))
       (should (equal reply 49))))))

(ert-deftest miser-slime-repl ()
  (miser-slime-call-with-session
   (lambda ()
     (with-current-buffer (slime-output-buffer)
       ;; Simple completion-at-point must work without loading slime-c-p-c.
       (goto-char (point-max))
       (insert "(multiple-value-b")
       (completion-at-point)
       (should (equal (buffer-substring-no-properties slime-repl-input-start-mark (point-max))
                      "(multiple-value-bind"))
       (delete-region slime-repl-input-start-mark (point-max))

       (insert "(miser-ext:abi-f")
       (completion-at-point)
       (should (equal (buffer-substring-no-properties slime-repl-input-start-mark (point-max))
                      "(miser-ext:abi-fingerprint"))
       (delete-region slime-repl-input-start-mark (point-max))

       ;; C-c C-c (slime-interrupt) must interrupt both busy loops and sleeps
       ;; on the REPL thread and leave the REPL usable after aborting SLDB.
       (miser-slime-eval '(cl:defparameter cl-user::*slime-repl-test-state* nil) t)
       (dolist (case '((:loop . "(progn (setq *slime-repl-test-state* ':loop) (loop))")
                       (:sleep . "(progn (setq *slime-repl-test-state* ':sleep) (sleep 10))")))
         (setq miser-slime-debugger nil)
         (goto-char (point-max))
         (insert (cdr case))
         (slime-repl-return)
         (miser-slime-wait
          (lambda () (eq (car case) (miser-slime-eval 'cl-user::*slime-repl-test-state* t))))
         (call-interactively (key-binding (kbd "C-c C-c")))
         (miser-slime-wait (lambda () miser-slime-debugger))
         (should (buffer-live-p miser-slime-debugger))
         (with-current-buffer miser-slime-debugger
           (sldb-abort))
         (miser-slime-wait (lambda () (not (buffer-live-p miser-slime-debugger))))
         (should (eql 42 (miser-slime-eval '(cl:+ 20 22) :repl-thread))))))))
