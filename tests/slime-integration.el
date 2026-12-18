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
(defun miser-slime-eval (form &optional thread package)
  (let (response)
    (slime-rex () (form (or package "CL-USER") (or thread slime-current-thread))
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

(defun miser-slime-definition-line (name &optional package)
  "Look up NAME through Swank and return the text at its target location."
  (let* ((defs (miser-slime-eval `(swank:find-definitions-for-emacs ,name) t package))
         (loc (and defs (cadr (car defs)))))
    (should defs)
    (should (eq :location (car loc)))
    (save-window-excursion
      (slime-goto-source-location loc)
      (buffer-substring-no-properties (point) (line-end-position)))))

(ert-deftest miser-slime-find-definitions ()
  (let* ((dir (make-temp-file "miser-slime-defs-" t))
         (sample (expand-file-name "sample.lisp" dir))
         (source "(in-package :cl-user)

;; Comment before variable
(defvar *sample-count* 0)
;; Comment before class
(defclass sample-item ()
  ((name :reader sample-item-name)))
;; Comment before structure
(defstruct sample-record value)
;; Comment before generic function
(defgeneric sample-value (item))
;; Comment before method
(defmethod sample-value ((item sample-item))
  (sample-item-name item))

;; A comment before the definition
(defun sample-function () 42)
"))
    (unwind-protect
        (progn
          (with-temp-file sample
            (set-buffer-file-coding-system 'utf-8-unix)
            (insert source))
          ;; 1. Compiled and loaded with C-c C-k, then C-c C-c from a buffer.
          (miser-slime-call-with-session
           (lambda ()
             (let ((result (miser-slime-eval
                            `(swank:compile-file-for-emacs ,sample t) t)))
               (should (slime-compilation-result.successp result))
               (miser-slime-eval
                `(swank:load-file ,(slime-compilation-result.faslfile result)) t))
             (should (equal (miser-slime-definition-line "*sample-count*")
                            "(defvar *sample-count* 0)"))
             (should (equal (miser-slime-definition-line "sample-item")
                            "(defclass sample-item ()"))
             (should (equal (miser-slime-definition-line "sample-item-name")
                            "(defclass sample-item ()"))
             (should (equal (miser-slime-definition-line "sample-record")
                            "(defstruct sample-record value)"))
             (should (equal (miser-slime-definition-line "sample-record-value")
                            "(defstruct sample-record value)"))
             (should (equal (miser-slime-definition-line "sample-function")
                            "(defun sample-function () 42)"))
             (let ((gf-defs (miser-slime-eval
                             '(swank:find-definitions-for-emacs "sample-value") t)))
               (should (= 2 (length gf-defs)))
               (dolist (def gf-defs)
                 (should (eq :location (car (cadr def))))))
             (dolist (expr '("#'sample-value"
                             "#'sample-item-name"
                             "(find-class 'sample-item)"
                             "(make-instance 'sample-item)"
                             "(make-sample-record :value 1)"))
               (let ((loc (miser-slime-eval
                           `(swank:find-source-location-for-emacs '(:string ,expr "CL-USER")) t)))
                 (should (eq :location (car loc)))))

             ;; C-c C-c (swank:compile-string-for-emacs) on non-function definitions
             ;; and a commented function in an editor buffer.
             (with-temp-buffer
               (rename-buffer "*miser-slime-defs-scratch*" t)
               (let ((buf-src ";; Buffer comment\n(defvar *buf-var* 1)\n(defclass buf-class () ())\n(defstruct buf-rec x)\n(defgeneric buf-gf (a))\n;; Comment before buf-fn\n(defun buf-fn () 7)\n"))
                 (insert buf-src)
                 (let ((res (miser-slime-eval
                             `(swank:compile-string-for-emacs
                               ,buf-src ,(buffer-name) '((:position 1)) nil nil)
                             t)))
                   (should (slime-compilation-result.successp res)))
                 (should (equal (miser-slime-definition-line "*buf-var*")
                                "(defvar *buf-var* 1)"))
                 (should (equal (miser-slime-definition-line "buf-class")
                                "(defclass buf-class () ())"))
                 (should (equal (miser-slime-definition-line "buf-rec")
                                "(defstruct buf-rec x)"))
                 (should (equal (miser-slime-definition-line "buf-gf")
                                "(defgeneric buf-gf (a))"))
                 (should (equal (miser-slime-definition-line "buf-fn")
                                "(defun buf-fn () 7)"))))))

          ;; 2. Fresh session: source LOAD via C-c C-l (swank:load-file) without compiling,
          ;; plus CRLF + multibyte UTF-8 navigation and package-local nicknames.
          (let ((tape (concat (file-name-sans-extension sample) ".tape"))
                (crlf-sample (expand-file-name "crlf-sample.lisp" dir))
                (nick-sample (expand-file-name "nick-sample.lisp" dir)))
            (when (file-exists-p tape) (delete-file tape))
            (with-temp-file crlf-sample
              (set-buffer-file-coding-system 'utf-8-dos)
              (insert "(in-package :cl-user)\n")
              (dotimes (_ 55)
                (insert ";; λ multibyte CRLF line\n"))
              (insert "(defvar *crlf-var* 1)\n(defclass crlf-class () ())\n;; λ before fn\n(defun crlf-fn () 99)\n"))
            (with-temp-file nick-sample
              (set-buffer-file-coding-system 'utf-8-unix)
              (insert "(defpackage #:slime-global-shadow (:use #:cl))\n")
              (insert "(defpackage #:slime-local-target (:use #:cl))\n")
              (insert "(defpackage #:slime-nick-host (:use #:cl)\n")
              (insert "  (:local-nicknames (#:slime-global-shadow #:slime-local-target)))\n"))
            (miser-slime-call-with-session
             (lambda ()
               (miser-slime-eval `(swank:load-file ,sample) t)
               (should (equal (miser-slime-definition-line "*sample-count*")
                              "(defvar *sample-count* 0)"))
               (should (equal (miser-slime-definition-line "sample-item")
                              "(defclass sample-item ()"))
               (should (equal (miser-slime-definition-line "sample-record")
                              "(defstruct sample-record value)"))
               (should (equal (miser-slime-definition-line "sample-function")
                              "(defun sample-function () 42)"))
               (let ((gf-defs (miser-slime-eval
                               '(swank:find-definitions-for-emacs "sample-value") t)))
                 (should (= 2 (length gf-defs)))
                 (dolist (def gf-defs)
                   (should (eq :location (car (cadr def))))))
               ;; CRLF + multibyte UTF-8 file navigation after 55 CRLF lines.
               (miser-slime-eval `(swank:load-file ,crlf-sample) t)
               (should (equal (miser-slime-definition-line "*crlf-var*")
                              "(defvar *crlf-var* 1)"))
               (should (equal (miser-slime-definition-line "crlf-class")
                              "(defclass crlf-class () ())"))
               (should (equal (miser-slime-definition-line "crlf-fn")
                              "(defun crlf-fn () 99)"))
               ;; Package-local nickname resolves in *buffer-package*, not ambient *package*.
               (miser-slime-eval `(swank:load-file ,nick-sample) t)
               (should (equal (miser-slime-definition-line "slime-global-shadow" "SLIME-NICK-HOST")
                              "(defpackage #:slime-local-target (:use #:cl))"))
               ;; BOM-less UTF-16LE and Latin-1 files return exact character offsets through Swank.
               (let ((utf16-sample (expand-file-name "utf16-sample.lisp" dir))
                     (latin1-sample (expand-file-name "latin1-sample.lisp" dir)))
                 (with-temp-file utf16-sample
                   (set-buffer-file-coding-system 'utf-16le-unix)
                   (insert "(in-package :cl-user)\n;; comment\n(defun utf16-slime-fn () 1)\n"))
                 (miser-slime-eval `(cl:load ,utf16-sample :external-format ':utf-16le) t)
                 (let* ((defs (miser-slime-eval
                               '(swank:find-definitions-for-emacs "utf16-slime-fn") t))
                        (loc (cadr (car defs))))
                   (should (equal (nth 2 loc) '(:offset 1 33))))
                 (with-temp-file latin1-sample
                   (set-buffer-file-coding-system 'iso-latin-1-unix)
                   (insert "(in-package :cl-user)\n;\u00e9\n(defun latin1-slime-fn () 1)\n"))
                 (miser-slime-eval `(cl:load ,latin1-sample :external-format ':latin-1) t)
                 (let* ((defs (miser-slime-eval
                               '(swank:find-definitions-for-emacs "latin1-slime-fn") t))
                        (loc (cadr (car defs))))
                   (should (equal (nth 2 loc) '(:offset 1 25)))))
               ;; Write-time *source-tracking-translations* + read-time *source-lookup-translations*.
               (let ((mapped-sample (expand-file-name "mapped-sample.lisp" dir)))
                 (with-temp-file mapped-sample
                   (set-buffer-file-coding-system 'utf-8-unix)
                   (insert "(in-package :cl-user)\n;; mapped comment\n(defun mapped-slime-fn () 123)\n"))
                 (miser-slime-eval
                  `(cl:let ((miser-ext:*source-tracking-translations*
                             (cl:list (cl:cons (cl:truename ,dir) "virtual-app/"))))
                     (cl:load ,mapped-sample))
                  t)
                 (should (equal (miser-slime-eval '(miser-ext:definition-source 'cl-user::mapped-slime-fn) t)
                                "virtual-app/mapped-sample.lisp"))
                 (miser-slime-eval
                  `(cl:progn
                     (cl:setq miser-ext:*source-lookup-translations*
                              (cl:list (cl:cons "virtual-app/" (cl:truename ,dir))))
                     nil)
                  t)
                 (should (equal (miser-slime-definition-line "mapped-slime-fn")
                                "(defun mapped-slime-fn () 123)"))
                 ;; Logical pathname lookup target translates to a native physical file for Emacs.
                 (miser-slime-eval
                  `(cl:progn
                     (cl:setf (cl:logical-pathname-translations "SLIMEMAP")
                              (cl:list (cl:list "SLIMEMAP:**;*.*"
                                                (cl:merge-pathnames "**/*.*" (cl:truename ,dir)))))
                     (cl:setq miser-ext:*source-lookup-translations*
                              (cl:list (cl:cons "virtual-app/" "SLIMEMAP:")))
                     nil)
                  t)
                 (should (equal (miser-slime-definition-line "mapped-slime-fn")
                                "(defun mapped-slime-fn () 123)")))))))
      (ignore-errors (delete-directory dir t)))))
