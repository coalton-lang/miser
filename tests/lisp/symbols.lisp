(defpackage #:miser-internal/tests/lisp/symbols
  (:use #:cl #:miser-internal/tests/lisp/harness)
  (:local-nicknames (#:h #:miser-internal/tests/lisp/harness))
  (:documentation "Tests of symbols, packages, and the global function namespace."))

(in-package #:miser-internal/tests/lisp/symbols)

(defvar *special* 1 "A special variable for the tests.")

(deftest symbols
  (let ((name (make-array 6 :element-type 'character :initial-contents "ABCDEF"
                            :fill-pointer 4)))
    (check (string= (symbol-name (make-symbol name)) "ABCD"))
    (check (eq (intern name "KEYWORD") ':abcd))
    (check (eq (find-symbol name "KEYWORD") ':abcd)))
  (let ((symbol (make-symbol "FRESH")))
    (check (null (symbol-package symbol)))
    (check (not (boundp symbol)))
    (setf (symbol-value symbol) 3)
    (check (= (symbol-value symbol) 3))
    (makunbound symbol)
    (check (not (boundp symbol)))
    (setf (get symbol 'color) 'red)
    (check (eq (get symbol 'color) 'red))
    (check (remprop symbol 'color))
    (check (null (symbol-plist symbol))))
  (check (string= (symbol-name (gensym "X")) "X" :end1 1))
  (check (keywordp ':key))
  (check (not (keywordp 'key)))
  (check (= (let ((*special* 2)) (symbol-value '*special*)) 2))
  (check (= (let ((*special* 3)) (symbol-value (copy-symbol '*special* t))) 3))
  (check (= *special* 1)))

(deftest functions
  (check (fboundp 'car))
  (check (fboundp 'when))
  (check (not (fboundp (gensym))))
  (let ((name (gensym)))
    (setf (fdefinition name) (lambda (x) (* x 2)))
    (check (= (funcall name 4) 8))
    (fmakunbound name)
    (check (not (fboundp name))))
  (check (= (apply '+ 1 2 '(3 4)) 10))
  (check (functionp (fdefinition 'when)))
  (check (handler-case (progn (funcall (symbol-function 'when) t) nil) (error () t)))
  (check (equal (multiple-value-list (values-list '(1 2))) '(1 2)))
  (check (eq (handler-case (multiple-value-list (values-list (make-list multiple-values-limit)))
               (program-error () ':too-many))
             ':too-many))
  ;; The expected type of the error excludes the datum.
  (check (handler-case (progn (fboundp '(setf)) nil)
           (type-error (condition)
             (not (typep (type-error-datum condition) (type-error-expected-type condition)))))))

(defun traced-function (x) (* x 2))

(deftest defvar-under-binding
  ;; DEFVAR leaves a dynamic binding alone, and sets a variable
  ;; that has no value.
  (let ((name (make-symbol "PROBE")))
    (proclaim `(special ,name))
    (check (eql (eval `(let ((,name 1)) (defvar ,name 2) ,name)) 1))
    (check (not (boundp name)))
    (eval `(defvar ,name 3))
    (check (eql (symbol-value name) 3))))

(defgeneric traced-generic (x))

(deftest tracing
  (let ((definition (fdefinition 'traced-function)))
    (trace traced-function traced-generic)
    (check (eq (fdefinition 'traced-function) definition))
    (check (search "returned 8" (with-output-to-string (*trace-output*)
                                  (traced-function 4))))
    (defmethod traced-generic ((x integer)) (+ x 1))
    (check (search "returned 2" (with-output-to-string (*trace-output*)
                                  (traced-generic 1))))
    (untrace)
    (check (equal "" (with-output-to-string (*trace-output*)
                       (traced-function 4))))))

(deftest property-names
  (check (null (compiler-macro-function '(setf car))))
  (let ((expander (lambda (form environment) (declare (ignore environment)) form)))
    (setf (compiler-macro-function '(setf traced-function)) expander)
    (check (eq (compiler-macro-function '(setf traced-function)) expander))
    (check (member expander (symbol-plist 'traced-function)))
    (check (null (compiler-macro-function 'traced-function)))
    (setf (compiler-macro-function '(setf traced-function)) nil))
  (check (handler-case (progn (compiler-macro-function 42) nil) (type-error () t)))
  (check (handler-case (progn (setf (get 42 'property) 1) nil) (type-error () t))))

(deftest packages
  (let ((package (make-package "MISER-TEST-PACKAGE" :use '("COMMON-LISP"))))
    (check (packagep package))
    (check (eq (find-package "MISER-TEST-PACKAGE") package))
    (multiple-value-bind (symbol status) (intern "NEW-ONE" package)
      (check (null status))
      (check (eq (symbol-package symbol) package))
      (check (equal (multiple-value-list (find-symbol "NEW-ONE" package))
                    (list symbol ':internal)))
      (export symbol package)
      (check (eq (nth-value 1 (find-symbol "NEW-ONE" package)) ':external)))
    (check (eq (nth-value 1 (find-symbol "CAR" package)) ':inherited))
    (check (eq (find-symbol "CAR" package) 'car))
    (check (eq (intern "KEY" "KEYWORD") ':key))
    (miser-ext:lock-package package)
    (check (miser-ext:package-locked-p package))
    (check (handler-case (progn (intern "LOCKED-OUT" package) nil)
             (miser-ext:package-locked-error () t)))
    (check (null (find-symbol "LOCKED-OUT" package)))
    (check (nth-value 1 (intern "NEW-ONE" package)))
    (check (eq (symbol-package (handler-bind ((miser-ext:package-locked-error
                                                'continue))
                                 (intern "CONTINUED" package)))
               package))
    (check (miser-ext:without-package-locks
             (intern "UNLOCKED" package)))
    (let ((name (find-symbol "NEW-ONE" package)))
      (check (handler-case (progn (setf (fdefinition name) (lambda () 1)) nil)
               (miser-ext:package-locked-error () t)))
      (check (not (fboundp name)))
      (check (handler-case (progn (miser-internal/kernel/setf::%define-setf-expander name nil) nil)
               (miser-ext:package-locked-error () t))))
    (miser-ext:with-unlocked-packages ("MISER-TEST-PACKAGE")
      (check (not (miser-ext:package-locked-p package))))
    (check (miser-ext:package-locked-p package))
    (miser-ext:unlock-package package)
    (let ((found '()))
      (with-package-iterator (next package :internal :external)
        (loop
          (multiple-value-bind (more symbol status from) (next)
            (unless more
              (return))
            (check (eq from package))
            (push (cons (symbol-name symbol) status) found))))
      (check (equal (assoc "NEW-ONE" found :test 'string=) '("NEW-ONE" . :external)))
      (check (equal (assoc "UNLOCKED" found :test 'string=) '("UNLOCKED" . :internal))))
    (check (= (let ((count 0))
                (do-external-symbols (symbol package count)
                  (declare (ignore symbol))
                  (incf count)))
              1))
    (check (delete-package package))    (check (null (find-package "MISER-TEST-PACKAGE"))))
  (check (eq (find-package '#:h) nil))
  (let ((*package* (find-package '#:miser-internal/tests/lisp/symbols)))
    (check (eq (find-package '#:h) (find-package '#:miser-internal/tests/lisp/harness)))
    (check (string= (prin1-to-string 'h::check) "CHECK"))))

(deftest local-nickname-prefixes
  ;; A symbol whose package's names the local nicknames of *PACKAGE* hide is
  ;; printed with a local nickname of its package.
  (let* ((target (make-package "MISER-TEST-TARGET" :use '()))
         (other (make-package "MISER-TEST-OTHER" :use '()))
         (viewer (make-package "MISER-TEST-VIEWER" :use '()))
         (symbol (intern "X" target)))
    (unwind-protect
         (progn
           (miser-ext:add-package-local-nickname "MISER-TEST-TARGET" other viewer)
           (miser-ext:add-package-local-nickname "TARGET" target viewer)
           (let ((*package* viewer))
             (check (equal (prin1-to-string symbol) "TARGET::X"))))
      (mapc 'delete-package (list viewer other target)))))

(deftest system-package-locks
  ;; Every program starts with COMMON-LISP, the MISER-INTERNAL/ packages, and the public
  ;; extension packages locked, but not CL-USER or a program's packages. The
  ;; tests run unlocked, so this one unlocks again what it locks.
  (let ((unlocked (remove-if 'miser-ext:package-locked-p (list-all-packages)))
        (program (make-package "MISER-TEST-PROGRAM" :use '())))
    (unwind-protect
         (progn
           (let ((miser-internal/kernel/packages::*system-packages-locked-p* nil))
             (miser-internal/kernel/packages:lock-system-packages))
           (dolist (name '("COMMON-LISP" "MISER-INTERNAL/KERNEL/PACKAGES" "MISER-EXT" "MISER-SYS"
                           "MISER-THREAD" "MISER-GRAY" "MISER-MOP"))
             (check (miser-ext:package-locked-p name)))
           (check (not (miser-ext:package-locked-p "COMMON-LISP-USER")))
           (check (not (miser-ext:package-locked-p program)))
           (check (handler-case (progn (intern "LOCKED-OUT" "MISER-EXT") nil)
                    (miser-ext:package-locked-error () t))))
      (dolist (package unlocked)
        (miser-ext:unlock-package package))
      (delete-package program))))

(deftest constants-and-locked-values
  ;; Constants keep their values; a locked package's symbols that are not
  ;; special variables are not set, made unbound, or bound by PROGV.
  (dolist (thunk (list (lambda () (set 'nil 42))
                       (lambda () (setf (symbol-value 't) nil))
                       (lambda () (makunbound ':keyword))
                       (lambda () (makunbound 'pi))
                       (lambda () (progv (list 'pi) (list 3) pi))))
    (check (handler-case (progn (funcall thunk) nil)
             (error () t))))
  (check (eq (eval nil) nil))
  (check (boundp 't))
  (let* ((package (make-package "MISER-TEST-LOCKED" :use '()))
         (plain (intern "PLAIN" package))
         (special (intern "*SPECIAL*" package)))
    (unwind-protect
         (progn
           (proclaim `(special ,special))
           (set special 1)
           (miser-ext:lock-package package)
           (check (= (set special 2) 2))
           (check (= (progv (list special) (list 3) (symbol-value special)) 3))
           (dolist (thunk (list (lambda () (set plain 1))
                                (lambda () (makunbound special))
                                (lambda () (progv (list plain) (list 1)))))
             (check (handler-case (progn (funcall thunk) nil)
                      (miser-ext:package-locked-error () t)))))
      (miser-ext:unlock-package package)
      (delete-package package))))

(deftest name-conflicts
  (let* ((a (make-package "MISER-TEST-A" :use '()))
         (b (make-package "MISER-TEST-B" :use '()))
         (c (make-package "MISER-TEST-C" :use (list a)))
         (a-x (intern "X" a)))
    (export a-x a)
    (export (intern "X" b) b)
    (check (handler-case (progn (use-package b c) nil) (package-error () t)))
    (check (not (member b (package-use-list c))))
    (handler-bind ((package-error 'continue))
      (use-package b c))
    (check (member b (package-use-list c)))
    (check (eq (find-symbol "X" c) a-x))
    (check (member a-x (package-shadowing-symbols c)))
    (let ((y (intern "Y" c)))
      (check (handler-case (progn (import (intern "Y" a) c) nil) (package-error () t)))
      (check (eq (find-symbol "Y" c) y))
      (check (handler-case (progn (export (intern "Y" a) a) nil) (package-error () t)))
      (check (eq (nth-value 1 (find-symbol "Y" a)) ':internal)))
    (import a-x c)
    (with-package-iterator (next c :inherited)
      (loop
        (multiple-value-bind (more symbol) (next)
          (unless more
            (return))
          (check (not (eq symbol a-x))))))
    (dolist (package (list c b a))
      (delete-package package))))

(deftest package-definitions
  (let* ((package (make-package "MISER-TEST-SI" :use '()))
         (old (intern "Q" package)))
    (shadow "R" package)
    (let ((shadowed (find-symbol "R" package)))
      (shadowing-import (list (make-symbol "Q") (make-symbol "R")) package)
      (check (null (symbol-package old)))
      (check (not (member shadowed (package-shadowing-symbols package))))
      (check (= (length (package-shadowing-symbols package)) 2)))
    (delete-package package))
  (let ((package (miser-internal/kernel/packages::%defpackage
                  "MISER-TEST-ORDER" '(:export ("CAR") :use ("COMMON-LISP")))))
    (check (equal (multiple-value-list (find-symbol "CAR" package)) '(car :external)))
    (delete-package package))
  (check (handler-case (progn (make-package "MISER-TEST-NN" :nicknames '("CL")) nil)
           (package-error () t)))
  (let ((package (handler-bind ((package-error 'continue))
                   (make-package "MISER-TEST-NN" :nicknames '("CL" "MTNN")))))
    (check (equal (package-nicknames package) '("MTNN")))
    (delete-package package))
  (check (handler-case (progn (defpackage "MISER-TEST-DP" (:shadow "A") (:intern "A")) nil)
           (program-error () t)))
  (let* ((package (defpackage "MISER-TEST-DP" (:use) (:nicknames "MTDP1") (:nicknames "MTDP2")))
         (user (make-package "MISER-TEST-DP-USER" :use (list package))))
    (check (equal (package-nicknames package) '("MTDP1" "MTDP2")))
    (check (handler-case (progn (delete-package package) nil)
             (package-error () t)))
    (check (handler-bind ((package-error 'continue))
             (delete-package package)))
    (check (null (package-use-list user)))
    (delete-package user)))

(defun intern-unreferenced (&rest packages)
  (dolist (package packages)
    (intern "GONE" package))
  nil)

(deftest weak-package-tables
  (let ((package (make-package "MISER-TEST-WEAK" :use '()))
        (empty (make-package "MISER-TEST-EMPTY" :use '()))
        (facade (make-package "MISER-TEST-FACADE" :use '())))
    (intern-unreferenced package empty)
    (intern "KEPT" package)
    (import 'car facade)
    (let ((held (intern "HELD" package)))
      (export held package)
      (miser-internal/kernel/packages:weaken-package-tables
       (lambda (symbol) (string= (symbol-name symbol) "KEPT"))
       (lambda (other) (not (member other (list package empty facade)))))
      (miser-ext:gc)
      (miser-internal/kernel/packages:restore-package-tables)
      (check (equal (multiple-value-list (find-symbol "HELD" package)) (list held ':external)))
      (check (eq (nth-value 1 (find-symbol "KEPT" package)) ':internal))
      (check (null (nth-value 1 (find-symbol "GONE" package))))
      (check (null (find-package "MISER-TEST-EMPTY")))
      ;; A package left with no symbols of its own goes too.
      (check (null (find-package "MISER-TEST-FACADE")))
      (delete-package package)))
  ;; Stripping's options name symbols to keep, or T for all of a kind.
  (check (miser-internal/ext/stripping::%keep-symbol-p (make-symbol "ANY") t '() '()))
  (check (miser-internal/ext/stripping::%keep-symbol-p 'car '() t '()))
  (check (not (miser-internal/ext/stripping::%keep-symbol-p (make-symbol "NONE") '() t t)))
  (check (miser-internal/ext/stripping::%keep-symbol-p 'standard-object '() '() t))
  (check (miser-internal/ext/stripping::%keep-symbol-p 'car '() '(car) '()))
  ;; A setf function's name keeps its symbol, which holds the function.
  (check (miser-internal/ext/stripping::%keep-symbol-p 'car '() '((setf car)) '()))
  (check (not (miser-internal/ext/stripping::%keep-symbol-p 'car '() '((setf cdr)) '())))
  (let ((symbol (make-symbol "ONLY-SETF")))
    (setf (fdefinition (list 'setf symbol)) (lambda (value object) (list value object)))
    (check (miser-internal/ext/stripping::%keep-symbol-p symbol '() t '())))
  (check (null (miser-internal/ext/stripping::%check-options '(:keep-classes t :keep-all-methods t) '())))
  ;; :KEEP-EVAL keeps or removes the compiler, as :KEEP-COMPILER does.
  (flet ((keeps-compiler-p (level &rest options)
           (miser-internal/ext/stripping:plan-keeps-p
            (miser-internal/ext/stripping:plan-stripping level options '())
            ':compiler)))
    (check (not (keeps-compiler-p 0 ':keep-eval nil)))
    (check (not (keeps-compiler-p 1 ':keep-eval nil ':keep-compiler nil)))
    (check (keeps-compiler-p 3 ':keep-eval t))
    (check (keeps-compiler-p 0))
    (check (handler-case (progn (keeps-compiler-p 2 ':keep-eval t ':keep-compiler nil) nil)
             (error () t))))
  (check (handler-case (progn (miser-internal/ext/stripping:plan-stripping
                               3 '(:keep-functions car) '())
                              nil)
           (type-error () t)))
  ;; :DROP-PACKAGES names packages, or their prefixes ending in *, at level 3.
  (check (miser-internal/ext/stripping::%name-matches-p "ASDF/*" "ASDF/SYSTEM"))
  (check (not (miser-internal/ext/stripping::%name-matches-p "ASDF/*" "ASDF")))
  (check (miser-internal/ext/stripping::%name-matches-p '#:asdf "ASDF"))
  (check (not (miser-internal/ext/stripping::%name-matches-p "ASDF" "ASDF/SYSTEM")))
  (check (handler-case (progn (miser-internal/ext/stripping:plan-stripping
                               2 '(:drop-packages ("ASDF")) '())
                              nil)
           (error () t))))

(defun documented () "Return 1." 1)

(deftest docstrings
  (check (string= (documentation '*special* 'variable) "A special variable for the tests."))
  (check (null (documentation 'car 'type)))
  (setf (documentation 'documented 'function) "Changed.")
  (check (string= (documentation 'documented 'function) "Changed."))
  (setf (documentation 'documented 'function) nil)
  (let ((function (lambda () 2)))
    (setf (documentation function 'function) "A lambda.")
    (check (string= (documentation function 'function) "A lambda.")))
  (setf (documentation '(setf documented) 'function) "Setter.")
  (check (string= (documentation '(setf documented) 'function) "Setter.")))
(defparameter *public-packages*
  '("MISER-EXT" "MISER-SYS" "MISER-THREAD" "MISER-GRAY" "MISER-MOP" "MISER-EXE")
  "The public packages of Miser's extensions.")

(defun %documentation-types (symbol)
  "Return the documentation types of what SYMBOL names: FUNCTION for a function
or a macro, VARIABLE for a variable, a constant, or a symbol macro, and TYPE for
a class."
  (append (and (fboundp symbol) '(function))
          (and (or (boundp symbol) (nth-value 1 (macroexpand-1 symbol))) '(variable))
          (and (find-class symbol nil) '(type))))

(deftest public-packages-own-their-symbols
  (dolist (name *public-packages*)
    (let ((package (find-package name))
          (strays '()))
      (check (packagep package))
      (do-external-symbols (symbol package)
        (unless (or (eq (symbol-package symbol) package)
                    (member (package-name (symbol-package symbol)) '("COMMON-LISP" "MISER-SYS")
                            :test 'string=))
          (push symbol strays)))
      (check (null strays))
      (check (equal (package-nicknames package) '()))))
  (check (string= (let ((*package* (find-package "KEYWORD")))
                    (prin1-to-string 'miser-ext:make-weak-pointer))
                  "MISER-EXT:MAKE-WEAK-POINTER")))

(deftest public-symbols-are-documented
  (let ((missing '()))
    (dolist (name *public-packages*)
      (do-external-symbols (symbol name)
        (let ((types (%documentation-types symbol)))
          (when (null types)
            (push (list symbol ':undefined) missing))
          (dolist (type types)
            (unless (documentation symbol type)
              (push (list symbol type) missing))))))
    (check (null missing)))
  (dolist (name *public-packages*)
    (check (documentation (find-package name) t))))

(deftest manual-lists-the-extensions
  ;; docs/manual.md names every export of the packages it lists in full, as
  ;; `name`, so that it stays complete as they change. Tests run from the
  ;; root of the source tree.
  (let ((manual (with-open-file (stream "docs/manual.md")
                  (let ((text (make-string (file-length stream))))
                    (subseq text 0 (read-sequence text stream)))))
        (missing '()))
    (dolist (name '("MISER-EXT" "MISER-SYS" "MISER-THREAD" "MISER-EXE"))
      (do-external-symbols (symbol name)
        (unless (search (format nil "`~(~A~)`" (symbol-name symbol)) manual)
          (push symbol missing))))
    (check (null missing))))

(deftest describe-shows-the-public-interface
  (let ((text (with-output-to-string (stream) (describe 'miser-ext:gc stream))))
    (check (search "Lambda list: (&KEY FULL)" text))
    (check (search "Source file: src/kernel/hash-tables.lisp" text)))
  (check (not (search "Property list"
                      (with-output-to-string (stream) (describe 'car stream)))))
  (let ((text (with-output-to-string (stream) (describe (find-package "MISER-SYS") stream))))
    (check (search "GETENV" text))))