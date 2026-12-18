;;;; Save a stripped program, and check it in the saved world.
;;;;
;;;; Run as: build/miser tests/stripping.lisp LEVEL FILE [FORMAT]
;;;; then:   build/miser-vm FILE x --y, or FILE x --y if FORMAT is executable
;;;;
;;;; The first command compiles a small plug-in to build/stripping-plugin.tape
;;;; and saves RUN-CHECKS to FILE stripped at LEVEL, 2 or 3, in FORMAT: world,
;;;; by default, with SAVE-THE-WORLD, or executable, with SAVE-EXECUTABLE; at
;;;; level 3 it drops the package STRIPPING-DROPPED. The stripped program
;;;; checks what a program without the compiler must still do, what level 3
;;;; removes, and that its arguments are x and --y, prints each failed check,
;;;; and exits with status 0 if there was none.

(defpackage #:miser-internal/tests/stripping
  (:use #:cl)
  (:documentation "A program to save stripped of the compiler, and its checks."))

(defpackage #:stripping-shaken
  (:use #:cl)
  (:documentation
   "A class and a method that the stripped program uses, and a class, a method,
a condition type, and an entry of the pretty printer's dispatch table that
nothing refers to but what level 3 makes weak."))

(defpackage #:stripping-dropped
  (:use #:cl)
  (:documentation "A library that the program saved at level 3 drops."))

(in-package #:miser-internal/tests/stripping)

(defclass stripping-shaken::used () ())
(defclass stripping-shaken::unused () ())
(defun %used-p (object) (typep object 'stripping-shaken::used))

;; A negative TYPEP result must not keep an otherwise unused class alive.
(%used-p (make-instance 'stripping-shaken::unused))

(defgeneric stripping-shaken::kind (object))
(defmethod stripping-shaken::kind ((object stripping-shaken::used)) ':used)
(defmethod stripping-shaken::kind ((object stripping-shaken::unused)) ':unused)
(defmethod stripping-shaken::kind ((object (eql (make-symbol "UNREACHABLE")))) ':unreachable)
(define-condition stripping-shaken::unused-condition (error) ())
(defclass stripping-shaken::unprinted () ())
(set-pprint-dispatch 'stripping-shaken::unprinted
                     (lambda (stream object)
                       (declare (ignore object))
                       (write-string "unprinted" stream)))
(defun stripping-dropped::helper () 42)
(miser-ext:defglobal stripping-dropped::**dropped-global** 1)

(defvar *retained-special* 1
  "A special variable never dynamically bound before stripping.")
(defvar *uninterned-source-var* 2)
(defparameter *held-uninterned-source-var* '*uninterned-source-var*)
(unintern '*uninterned-source-var*)
(defun %define-after-strip ()
  (defclass dynamic-after-strip () ())
  (defgeneric dynamic-gf-after-strip (x)))
(define-symbol-macro retained-symbol-macro nil)
(miser-ext:defglobal **retained-global** 42
  "A global variable retained across stripping.")

(define-method-combination wrapped ()
  ((primary ()))
  `(let ((value (call-method ,(first primary) ,(rest primary))))
     value))

(defgeneric wrapped (object)
  (:method-combination wrapped)
  (:documentation "A generic function whose method combination needs the compiler."))

(defmethod wrapped ((object integer))
  (* 2 object))

(defvar *level* nil
  "The level the program was stripped at.")

(defvar *save-error* nil
  "The error that saving signaled, since stripping removes the compiler that
WRAPPED needs, before it went on.")

(defvar *failures* 0
  "The number of checks that failed.")

(defparameter *plugin*
  '((defpackage #:stripping-plugin (:use #:cl))
    (in-package #:stripping-plugin)
    (defvar *greeting* "Hello" "How to greet.")
    (eval-when (:compile-toplevel :load-toplevel :execute)
      (defstruct point (x 0) (y 0)))
    (defun greet (name) (format nil "~A, ~A!" *greeting* name))
    (defun area (width height)
      (let ((point (make-point :x width :y height)))
        (* (point-x point) (point-y point)))))
  "The forms of a plug-in that the stripped program loads as a tape.")

(defmacro check (form)
  "Count and print a failure unless FORM is true."
  `(unless ,form
     (format t "FAIL ~S~%" ',form)
     (setq *failures* (+ *failures* 1))))

(defun %load-plugin ()
  "Load the plug-in and return what it computes, or the error that loading it
signals."
  (handler-case (progn
                  (load "build/stripping-plugin.tape")
                  (list (funcall (find-symbol "GREET" "STRIPPING-PLUGIN") "world")
                        (funcall (find-symbol "AREA" "STRIPPING-PLUGIN") 6 7)
                        (funcall (find-symbol "LITERAL-X" "STRIPPING-PLUGIN"))))
    (error (condition) condition)))

(defun %instrumented-throw (x)
  (declare (optimize (debug 3)))
  (throw nil (values x (1+ x))))

(defun %instrumented-call (x)
  (declare (optimize (debug 2)))
  (catch nil (step (%instrumented-throw x))))

(defun run-checks ()
  "Run the checks of the stripped program, and exit."
  (check (not (fboundp (gensym))))
  (check (fboundp 'car))
  (check (special-operator-p 'if))
  (check (equal (format nil "~A ~S ~D" "a" ':b 12) "a :B 12"))
  (check (handler-case (car (read-from-string "1")) (type-error () t)))
  (check (handler-case (progn (eval 1) nil) (error () t)))
  (check (not (fboundp 'miser-debug:compute-backtrace)))
  (check (not (fboundp 'miser-debug:set-breakpoint)))
  (check (equal '(7 8) (multiple-value-list (%instrumented-call 7))))
  (check (plusp (length (with-output-to-string (stream)
                          (miser-ext:backtrace :count 1 :stream stream)))))
  (check (search "frame" (with-output-to-string (*standard-output*) (disassemble 'car))))
  (check (equal (miser-sys:program-arguments) '("x" "--y")))
  ;; The program runs with an EXIT restart, which the debugger offers.
  (check (find-restart 'miser-sys:exit))
  ;; Code that WITH-COMPILATION-UNIT expanded into runs without the compiler.
  (check (eq (with-compilation-unit () ':unit) ':unit))
  ;; The program, saved with its own toplevel function, starts with the system
  ;; packages locked, but not CL-USER or the packages it makes.
  (check (miser-ext:package-locked-p "COMMON-LISP"))
  (check (miser-ext:package-locked-p "MISER-EXT"))
  (check (not (miser-ext:package-locked-p "COMMON-LISP-USER")))
  ;; A public symbol's home is its public package, which outlives the
  ;; implementation package that defines it, which level 3 deletes.
  (check (eq (symbol-package 'miser-ext:package-locked-p) (find-package "MISER-EXT")))
  (check (string= (let ((*package* (find-package "KEYWORD")))
                    (prin1-to-string 'miser-sys:exit))
                  "MISER-SYS:EXIT"))
  ;; Saving worlds and executables is gone.
  (check (handler-case (progn (miser-exe:save-the-world "build/stripped-never") nil)
           (error () t)))
  (check (let ((package (find-package "MISER-INTERNAL/EXT/EXECUTABLES")))
           (or (null package) (not (fboundp (find-symbol "%PE-PROGRAM" package))))))
  ;; Saving said that WRAPPED needs the compiler, which it does.
  (check (typep *save-error* 'miser-exe:world-save-error))
  (check (handler-case (progn (wrapped 21) nil) (error () t)))
  ;; At level 3, a generic function keeps only the methods whose specializers
  ;; something else refers to, such as an EQL specializer's object, and
  ;; condition types and the pretty printer's entries for classes go with their
  ;; names.
  (dotimes (i 3)
    (let ((object (make-instance 'stripping-shaken::used)))
      (check (%used-p object))
      (check (eq (stripping-shaken::kind object) ':used))))
  (check (= (length (miser-mop:generic-function-methods #'stripping-shaken::kind))
            (cond ((= *level* 3) 1)
                  (t 3))))
  (dolist (name '("UNUSED" "UNUSED-CONDITION" "UNPRINTED"))
    (check (eq (null (find-symbol name "STRIPPING-SHAKEN")) (= *level* 3))))
  ;; Level 3 drops the package STRIPPING-DROPPED, and its symbols' definitions.
  (check (eq (null (find-package "STRIPPING-DROPPED")) (= *level* 3)))
  (check (eq (not (fboundp 'stripping-dropped::helper)) (= *level* 3)))
  ;; Retained special, symbol-macro, and global declarations still enforce
  ;; DEFGLOBAL conflicts and protections after stripping.
  (check (handler-case
             (progn (miser-internal/kernel/primitives:%proclaim-global '*retained-special*) nil)
           (error () t)))
  (check (eql (progv '(*retained-special*) '(2) *retained-special*) 2))
  (check (handler-case
             (progn (miser-internal/kernel/primitives:%proclaim-global 'retained-symbol-macro) nil)
           (error () t)))
  (check (eql **retained-global** 42))
  (setf (symbol-plist '**retained-global**) nil)
  (dolist (thunk (list (lambda () (proclaim '(special **retained-global**)))
                       (lambda () (makunbound '**retained-global**))
                       (lambda () (progv '(**retained-global**) '(1) **retained-global**))))
    (check (handler-case (progn (funcall thunk) nil)
             (error () t))))
  ;; Stripping :DEBUG-INFO removes interned and uninterned definition sources
  ;; and keeps deferred definitions from recreating them.
  (check (null (miser-ext:definition-source '*retained-special* ':variable)))
  (check (null (miser-ext:definition-source *held-uninterned-source-var* ':variable)))
  (%define-after-strip)
  (check (null (miser-ext:definition-source 'dynamic-after-strip ':class)))
  (check (null (miser-ext:definition-source 'dynamic-gf-after-strip ':generic-function)))
  (let ((plugin (%load-plugin))
        (package (find-package "STRIPPING-PLUGIN")))
    (check (or (null package) (not (miser-ext:package-locked-p package))))
    (cond ((= *level* 2) (check (equal plugin '("Hello, world!" 42 17))))
          (t (check (and (typep plugin 'package-error)
                         (eql 0 (search "MISER-INTERNAL/"
                                        (string (package-error-package plugin)))))))))
  (format t "~D failed checks at level ~D.~%" *failures* *level*)
  (miser-sys:exit :code (cond ((= *failures* 0) 0) (t 1))))

(defun %write-plugin (file)
  "Write the forms of *PLUGIN* to FILE, and return FILE."
  (let ((*package* (find-package '#:miser-internal/tests/stripping)))
    (with-open-file (stream file :direction ':output :if-exists ':supersede)
      (dolist (form *plugin*)
        (prin1 form stream)
        (terpri stream))
      (write-line "(defun literal-x () (point-x #S(point :x 17)))" stream)))
  file)

(destructuring-bind (level file &optional (format "world")) (miser-sys:program-arguments)
  (setq *level* (parse-integer level))
  (let ((*compile-verbose* nil))
    (compile-file (%write-plugin "build/stripping-plugin.lisp")))
  (miser-debug:set-breakpoint '%instrumented-throw)
  (let ((options (and (= *level* 3) '(:drop-packages ("STRIPPING-DROPPED")))))
    (handler-bind ((miser-exe:world-save-error
                     (lambda (condition)
                       (setq *save-error* condition)
                       (continue condition))))
      (cond ((string= format "executable")
             (apply 'miser-exe:save-executable file :toplevel 'run-checks :level *level* options))
            (t (apply 'miser-exe:save-the-world file :toplevel 'run-checks :level *level* :exit t
                      options))))))
