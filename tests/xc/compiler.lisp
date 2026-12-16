(defpackage #:miser-internal/tests/xc/compiler
  (:use #:cl #:miser-internal/tests/xc/run)
  (:local-nicknames (#:assemble #:miser-internal/compiler/assemble)
                    (#:disassemble #:miser-internal/compiler/disassemble)
                    (#:compile-file #:miser-internal/compiler/compile-file)
                    (#:tape #:miser-internal/compiler/tape)
                    (#:load #:miser-internal/compiler/load)
                    (#:ir #:miser-internal/compiler/ir)
                    (#:target #:miser-internal/compiler/target)
                    (#:build #:miser-internal/bootstrap/build)
                    (#:host #:miser-internal/bootstrap/host))
  (:documentation
   "Tests of the compiler that inspect the code it generates with the
disassembler, chiefly that calls are tail calls exactly in tail positions, of
its handling of declarations, and round trips through tape files."))

(in-package #:miser-internal/tests/xc/compiler)

(defun %compile (string)
  "Compile the lambda expression in STRING and return its template."
  (compile-file:compile-template (read-target string) 'test))

(defun %templates (template)
  "Return TEMPLATE and the templates among its constants, recursively."
  (let ((seen '()))
    (labels ((walk (template)
               (unless (member template seen)
                 (push template seen)
                 (loop :for constant :across (assemble:template-constants template)
                       :when (assemble:template-p constant)
                         :do (walk constant)))))
      (walk template))
    (nreverse seen)))

(defun %instructions (template)
  (disassemble:decode (assemble:template-bytecode template)))

(defun %opcodes (template)
  "Return the opcodes of TEMPLATE and of the templates in it."
  (loop :for template :in (%templates template)
        :append (mapcar 'second (%instructions template))))

(defun %calls (template name)
  "Return the opcodes of the global calls of the symbol named NAME in TEMPLATE
and the templates in it."
  (loop :for template :in (%templates template)
        :append (loop :for instruction :in (%instructions template)
                      :when (and (member (second instruction)
                                         '(:call-global :tail-call-global :call-global-w
                                           :tail-call-global-w))
                                 (string= (symbol-name (aref (assemble:template-constants template)
                                                             (third instruction)))
                                          name))
                        :collect (second instruction))))

(defun %tail (string &optional (name "F"))
  (let ((calls (%calls (%compile string) name)))
    (check (equal calls '(:tail-call-global)) "~A in ~A: ~S, not a tail call" name string calls)))

(defun %not-tail (string &optional (name "F"))
  (let ((calls (%calls (%compile string) name)))
    (check (and calls (every (lambda (op) (eq op ':call-global)) calls))
           "~A in ~A: ~S, not an ordinary call" name string calls)))

(deftest tail-positions
  (%tail "(lambda () (f))")
  (%tail "(lambda () (progn (g) (f)))")
  (%not-tail "(lambda () (progn (f) (g)))")
  (%tail "(lambda (x) (if x (f) (g)))")
  (%tail "(lambda (x) (if x (g) (f)))")
  (%tail "(lambda () (let ((y 1)) (f y)))")
  (%tail "(lambda () (let* ((y 1) (z y)) (f z)))")
  (%tail "(lambda () (flet ((h () (f))) (h)))")
  (%tail "(lambda () (labels ((h (n) (if n (h nil) (f)))) (h t)))")
  (%tail "(lambda () (macrolet ((m () '(f))) (m)))")
  (%tail "(lambda () (symbol-macrolet ((s (f))) s))")
  (%tail "(lambda () (locally (declare (optimize speed)) (f)))")
  (%tail "(lambda () (block b (f)))")
  (%tail "(lambda (x) (block b (when x (return-from b (f))) (g)))")
  (%tail "(lambda (x) (block b (when x (return-from b (g))) (f)))")
  (%tail "(lambda (x) (block b (catch 'k (when x (return-from b 1))) (f)))")
  (%tail "(lambda (x) (block b (unwind-protect (when x (return-from b 1)) (g)) (f)))")
  (%tail "(lambda (x) (cond (x (f)) (t (g))))")
  (%tail "(lambda (x) (cond (x (g)) (t (f))))")
  (%tail "(lambda (x) (case x ((1) (f)) (otherwise (g))))")
  (%tail "(lambda (x) (and x (f)))")
  (%tail "(lambda (x) (or x (f)))")
  (%tail "(lambda (x) (when x (f)))")
  (%tail "(lambda (x) (unless x (f)))")
  (%tail "(lambda () (the t (f)))")
  (%tail "(lambda () (multiple-value-bind (a b) (g) (f a b)))")
  (%not-tail "(lambda () (multiple-value-bind (a b) (f) (g a b)))")
  (%tail "(lambda (x) (block nil (dolist (y x) (g y)) (f)))")
  (%not-tail "(lambda (x) (dolist (y x) (f y)))"))

(deftest non-tail-positions
  (%not-tail "(lambda () (let ((*s* 1)) (declare (special *s*)) (f)))")
  (%not-tail "(lambda (*s*) (declare (special *s*)) (f))")
  (%not-tail "(lambda (&optional (*s* 1)) (declare (special *s*)) (f))")
  (%not-tail "(lambda () (catch 'tag (f)))")
  (%not-tail "(lambda () (unwind-protect (f) (g)))")
  (%not-tail "(lambda () (unwind-protect (g) (f)))")
  (%not-tail "(lambda () (block b (g (lambda () (return-from b 1))) (f)))")
  (%not-tail "(lambda () (tagbody (g (lambda () (go a))) a (f)))")
  (%not-tail "(lambda () (block b (tagbody (g (lambda () (go a))) a (return-from b (f)))))")
  (%not-tail "(lambda () (values (f)))")
  (%not-tail "(lambda (x) (setq x (f)))")
  (%not-tail "(lambda () (multiple-value-prog1 (f) (g)))")
  (%not-tail "(lambda () (multiple-value-prog1 (g) (f)))")
  (%not-tail "(lambda () (g (f)))")
  (%tail "(lambda () (g (f)))" "G")
  (%not-tail "(lambda () (tagbody (f)))")
  (%not-tail "(lambda () (block b (let ((*s* 1)) (declare (special *s*)) (return-from b (f)))))")
  (%not-tail "(lambda (s v) (progv s v (f)))")
  (%not-tail "(lambda (s v) (block b (progv s v (return-from b (f)))))")
  (%tail "(lambda (s v x) (block b (progv s v (when x (return-from b 1))) (f)))"))

(deftest tail-calls-of-functions-and-values
  (flet ((has (string op)
           (check (member op (%opcodes (%compile string))) "~A has no ~(~A~)" string op))
         (lacks (string op)
           (check (not (member op (%opcodes (%compile string)))) "~A has ~(~A~)" string op)))
    (has "(lambda (h) (funcall h 1))" ':tail-call)
    (has "(lambda (h l) (apply h l))" ':tail-apply)
    (has "(lambda (h) (multiple-value-call h (g)))" ':tail-mv-call)
    (has "(lambda () (multiple-value-bind (a b) (g) (f a b)))" ':mv-bind)
    (lacks "(lambda () (multiple-value-call (lambda (&optional a) (f a)) (g)))" ':mv-bind)
    (lacks "(lambda (h) (catch 'x (funcall h)))" ':tail-call)
    (has "(lambda (h) (catch 'x (funcall h)))" ':call)
    (has "(lambda (h l) (let ((*s* 1)) (declare (special *s*)) (apply h l)))" ':apply)
    (lacks "(lambda (h l) (let ((*s* 1)) (declare (special *s*)) (apply h l)))" ':tail-apply)))

(deftest generated-code
  (dolist (op '(:logand :logior :logxor))
    (let ((ops (%opcodes (%compile (format nil "(lambda (x y z) (~A x y z))" op)))))
      (check (= 2 (count op ops)) "Three-argument ~A should use two operations: ~S" op ops)))
  (let ((template (%compile "(lambda (n) (if (<= n 1) 1 (* n (fact (- n 1)))))")))
    (check (equal (mapcar 'second (%instructions template))
                  '(:entry-exact :lda-fixnum :less-eq :jump-if-nil :lda-fixnum :return
                    :ld-addi :sta :call-global :mul :return))
           "factorial: ~S" (%instructions template)))
  (let* ((template (%compile "(lambda (a &optional (b 1) (c (g))) (list a b c))"))
         (descriptor (aref (assemble:template-constants template)
                           (third (first (%instructions template))))))
    (check (eq (second (first (%instructions template))) ':entry) "optional entry")
    (check (and (equalp (subseq descriptor 0 6) #(1 2 nil nil nil 1))
                (target:unbound-marker-p (aref descriptor 6)))
           "descriptor ~S" descriptor))
  (check (not (member ':make-closure (%opcodes (%compile "(lambda () (flet ((h () 1)) (h)))"))))
         "a local function without free variables needs no closure")
  (check (member ':make-closure (%opcodes (%compile "(lambda (x) (lambda () x))")))
         "a closure")
  (check (member ':make-cell (%opcodes (%compile "(lambda (x) (lambda () (setq x 1)))")))
         "an assigned, captured variable needs a cell")
  (let ((template (%compile "(lambda (i n)
                              (tagbody top (when (< i n) (setq i (1+ i)) (go top)))
                              i)")))
    (check (= 2 (assemble:template-frame-size template))
           "comparing two live registers needs a temporary: ~S" (%instructions template)))
  (check (not (member ':sta (%opcodes (%compile "(lambda (x) (let ((y (g))) (+ x y)))"))))
         "a temporary immediately reloaded for its only use was stored")
  (check (member ':sta (%opcodes (%compile "(lambda (x) (let ((y (g))) (+ x y) y))")))
         "a binding still needed after the addition lost its store")

  (check (not (member ':exit-point (%opcodes (%compile "(lambda (x) (block b (when x (return-from b 1)) 2))"))))
         "a block reached only locally needs no exit point")
  (check (member ':exit-point (%opcodes (%compile "(lambda () (block b (g (lambda () (return-from b 1)))))")))
         "a block reached from a closure needs an exit point")
  (check (not (member ':exit-point (%opcodes (%compile "(lambda () (block b (catch 'x (return-from b 1))))"))))
         "a block reached only locally through a catch needs no exit point")
  (check (not (member ':jump (%opcodes (%compile "(lambda (x) (when x (f)) (g))"))))
         "a jump to the next instruction")
  (let ((ops (%opcodes (%compile "(lambda (x) (case x ((:a) 1) ((7) 2) ((#\\a) 3)))"))))
    (check (= 3 (count ':jump-if-not-eq ops)) "CASE should branch on the keys directly: ~S" ops))
  (check (member ':eql (%opcodes (%compile "(lambda (x) (if (eql x 1/2) 1 2))")))
         "Equal ratios need not be EQ")
  (check (not (intersection '(:add-fixnum :ld-addi) (%opcodes (%compile "(lambda (x) (- x 0))"))))
         "(- x 0) is compiled as an addition, which loses the sign of -0.0")
  (check (equal (%opcodes (%compile "(lambda (a b) (/= a b))"))
                '(:entry-exact :lda :num-eq :not :return))
         "/= of two numbers is not open-coded")
  (check (equal (%opcodes (%compile "(lambda (a b c) (<= a b c))"))
                '(:entry-exact :ld-less-eq :jump-if-nil :ld-less-eq :jump
                  :ld-less-eq :lda-nil :return))
         "<= of three numbers is not open-coded, or a failed pair skips checking A")
  (check (equal (%opcodes (%compile "(lambda (x) (plusp x))"))
                '(:entry-exact :lda-fixnum :greater :return))
         "PLUSP is not open-coded")
  (check (let ((opcodes (%opcodes (%compile "(lambda (f x)
                                               (block nil
                                                 (unwind-protect (when x (return 1))
                                                   (funcall f))))"))))
           (= (count ':unprotect opcodes) (count ':cleanup-end opcodes) 2))
         "A cleanup run by a local exit does not end with CLEANUP-END")
  (let ((ops (%opcodes (%compile "(lambda (x i v)
                                    (miser-internal/kernel/primitives:%object-set-x x 255 v)
                                    (miser-internal/kernel/primitives:%object-ref-x x i)
                                    (miser-internal/kernel/primitives:%object-ref-x x 256)
                                    (miser-internal/kernel/primitives:%object-ref-x x 1))"))))
    (check (and (member ':object-set ops) (member ':object-ref ops)
                (= 2 (count ':object-ref-x ops)))
           "Only literal word indexes that fit in a byte are immediate: ~S" ops))
  (let ((accessor (read-target "point-x"))
        (predicate (read-target "point-p"))
        (structure (read-target "point")))
    (unwind-protect
         (progn
           (setf (get accessor 'miser-internal/kernel/defstruct:structure-function) (list structure 1 t)
                 (get predicate 'miser-internal/kernel/defstruct:structure-function) (list structure))
           (check (equal (%opcodes (%compile "(lambda (p v)
                                                (list (point-x p) (setf (point-x p) v)
                                                      (point-p p)))"))
                         '(:entry-exact :lda :struct-ref :stld :struct-set :stld
                           :struct-typep :sta :lda-nil :cons :cons :cons :return))
                  "Structure accessors, writers, and predicates are not open-coded")
           (check (not (member ':struct-ref
                               (%opcodes (%compile "(lambda (p)
                                                      (declare (notinline point-x))
                                                      (point-x p))"))))
                  "A NOTINLINE structure accessor is open-coded"))
      (remprop accessor 'miser-internal/kernel/defstruct:structure-function)
      (remprop predicate 'miser-internal/kernel/defstruct:structure-function)))
  (check (equal (%opcodes (%compile "(lambda (a b) (char< a b))"))
                '(:entry-exact :lda :char-code :stld :char-code :greater :return))
         "CHAR< of two characters is not open-coded")
  (let ((opcodes (%opcodes (%compile "(lambda (v i x) (setf (aref v i) (aref v x)))"))))
    (check (and (subsetp '(:ld-aref1 :set-aref1) opcodes) (not (member ':call-global opcodes)))
           "AREF of a vector and its SETF are not open-coded: ~S" opcodes))
  (check (member ':car (%opcodes (%compile "(lambda (a b p) (car (if p a b)))")))
         "a load was fused through a branch target")
  (check (member ':call-global (%opcodes (%compile "(lambda (a i j) (setf (aref a i j) (aref a j i)))")))
         "AREF with two subscripts is open-coded"))

(defun %code-p (string name)
  "True if the local function NAME of the lambda expression in STRING is compiled
as code in its parent: it has no template, and nothing calls a function value
or makes a closure."
  (let ((template (%compile string)))
    (and (notany (lambda (template)
                   (let ((name* (assemble:template-name template)))
                     (and name* (symbolp name*) (string= (symbol-name name*) name))))
                 (%templates template))
         (notany (lambda (op) (member op '(:call :tail-call :make-closure)))
                 (%opcodes template)))))

(deftest local-functions-as-code
  (check (%code-p "(lambda (n) (labels ((lp (i a) (if (zerop i) a (lp (1- i) (+ a i))))) (lp n 0)))"
                  "LP")
         "a loop")
  (check (%code-p "(lambda (n)
                     (labels ((ev (n) (if (zerop n) t (od (1- n))))
                              (od (n) (if (zerop n) nil (ev (1- n)))))
                       (ev n)))"
                  "EV")
         "mutually recursive functions")
  (check (%code-p "(lambda (n) (1+ (labels ((lp (i) (if (zerop i) 0 (lp (1- i))))) (lp n))))" "LP")
         "one call that is not a tail call")
  (check (%code-p "(lambda (x) (block b (flet ((f () (return-from b x))) (f))))" "F")
         "an exit to a block of the parent")
  (check (not (%code-p "(lambda (n) (labels ((f (n) (if (zerop n) 1 (* n (f (1- n)))))) (f n)))" "F"))
         "a recursive call that is not a tail call")
  (check (not (%code-p "(lambda (x) (flet ((f (y) (g y))) (g (f x) (f x))))" "F"))
         "two calls that are not tail calls")
  (check (not (%code-p "(lambda (x) (flet ((f (y) y)) (g #'f x)))" "F"))
         "a function used as a value")
  (check (member ':make-cell (%opcodes (%compile "(lambda (n)
                                                   (labels ((lp (i fs)
                                                              (if (zerop i)
                                                                  fs
                                                                  (lp (1- i) (cons (lambda () (setq i 0)) fs)))))
                                                     (lp n nil)))")))
         "a cell for a parameter that a closure assigns"))

(defun %source (control &rest arguments)
  (apply 'format nil control arguments))

(deftest wide-forms
  (let ((template (%compile (%source "(lambda () ~{(g 'c~D)~^ ~})"
                                     (loop :for i :below 300 :collect i)))))
    (check (> (length (assemble:template-constants template)) 256) "300 constants")
    (check (member ':lda-const-w (%opcodes template)) "no wide constant load"))
  (let ((template (%compile (%source "(lambda () (let (~{(a~D ~:*~D)~^ ~}) ~{(g a~D)~^ ~}))"
                                     (loop :for i :below 300 :collect i)
                                     (loop :for i :below 300 :collect i)))))
    (check (> (assemble:template-frame-size template) 256) "300 live variables")
    (check (member ':sta-w (%opcodes template)) "no wide STA"))
  (let ((template (%compile (%source "(lambda (x)
                                       (tagbody top
                                         (when x ~{(g ~D)~^ ~} (setq x (h)) (go top))))"
                                     (loop :for i :below 6000 :collect i)))))
    (check (> (length (assemble:template-bytecode template)) 32768) "a long function")
    (let ((ops (%opcodes template)))
      (check (member ':jump-w ops) "no 32-bit jump")
      (check (search '(:sta :jump-w) ops) "a distant STORE-JUMP was not split")))
  (check (member ':make-closure-w
                 (%opcodes (%compile (%source "(lambda () (let (~{(a~D ~:*~D)~^ ~}) (lambda () (list ~{a~D~^ ~}))))"
                                              (loop :for i :below 300 :collect i)
                                              (loop :for i :below 300 :collect i)))))
         "no wide closure")
  (let ((opcodes (%opcodes (%compile (%source "(lambda (p)
                                                 (declare (special ~{s~D~^ ~}))
                                                 (let (~{(s~D 1)~^ ~})
                                                   (declare (special ~:*~{s~D~^ ~}))
                                                   (setq ~{s~D 2~^ ~})
                                                   (g #'g ~{s~D~^ ~}
                                                      (miser-internal/kernel/primitives:%struct-ref p 'point 0)
                                                      (miser-internal/kernel/primitives:%struct-set p 'point 0 1)
                                                      (miser-internal/kernel/primitives:%struct-typep p 'point))))"
                                              (loop :for i :below 300 :collect i)
                                              (loop :for i :below 300 :collect i)
                                              (loop :for i :below 300 :collect i)
                                              (loop :for i :below 300 :collect i))))))
    (check (subsetp '(:bind-w :sta-special-w :lda-special-w :lda-function-w :struct-ref-w
                      :struct-set-w :struct-typep-w)
                    opcodes)
           "no wide forms of instructions on 300 constants: ~S" (remove-duplicates opcodes))))

(defun %target-symbol (name)
  (intern name '#:miser-xc-user))

(defun %called (template)
  "Return the names of the global functions that TEMPLATE and the templates in
it call."
  (loop :for template :in (%templates template)
        :append (loop :for instruction :in (%instructions template)
                      :when (member (second instruction) '(:call-global :tail-call-global))
                        :collect (aref (assemble:template-constants template)
                                       (third instruction)))))

(defun %style-warnings (string)
  "Return the style warnings that compiling STRING signals."
  (let ((warnings '()))
    (handler-bind ((style-warning (lambda (condition)
                                    (push condition warnings)
                                    (muffle-warning condition))))
      (%compile string))
    warnings))

(deftest declarations
  (flet ((count-op (op string) (count op (%opcodes (%compile string)))))
    (check (= 1 (count-op ':check-class "(lambda (x) (declare (fixnum x)) (g (the fixnum x)))"))
           "a verified type is checked only where it is verified")
    (check (= 2 (count-op ':check-class "(lambda (x) (let ((y 1)) (declare (fixnum y)) (setq y x)))"))
           "a binding and an assignment are checked")
    (check (zerop (count-op ':check-class "(lambda (x) (declare (optimize (safety 0)) (fixnum x)) x)"))
           "safety 0 trusts declarations")
    (dolist (source '("(lambda (x) (declare (notinline car)) (car x))"
                      "(lambda (x) (declare (notinline car)) (funcall 'car x))"))
      (check (not (intersection '(:car :ld-car) (%opcodes (%compile source))))
             "NOTINLINE failed to prevent open-coding in ~A" source)))
  (check (member 'typep (%called (%compile "(lambda (x) (g (the (array t (*)) x)))")))
         "a type without an open-coded test is checked with TYPEP")
  (check (not (member 'typep (%called (%compile "(lambda (x) (g (the (integer 0 9) x)))"))))
         "an integer range is checked without calling TYPEP")
  (check (not (member 'typep (%called (%compile "(lambda () (list (the * (f)) (the (values * fixnum) (g))))"))))
         "the type * is checked")
  (%tail "(lambda (x) (the fixnum (f x)))")
  (check (= 1 (length (%style-warnings "(lambda (x) 1)"))) "an unused variable")
  (check (= 1 (length (%style-warnings "(lambda (x) (declare (ignore x)) x)")))
         "an ignored variable that is used")
  (check (null (%style-warnings "(lambda (x y) (declare (ignorable x) (ignore y)) 1)"))
         "ignorable and ignored variables")
  (check (null (%style-warnings "(lambda (x) (declare (fixnum x) (ignore x)) 1)"))
         "the check of a declared type uses an ignored variable")
  (check (= 1 (length (%style-warnings "(lambda (x) (declare (fixnum x)) 1)")))
         "the check of a declared type uses a variable")
  (check (= 1 (count ':lda-special
                     (%opcodes (%compile "(lambda (z) (let* ((x 1) (z z)) (declare (special z)) (list x z)))"))))
         "a special declaration of a LET* variable applies to an earlier initform")
  (check (null (%style-warnings "(lambda () (let* ((x 1) (x (+ x 1))) (declare (ignore x)) nil))"))
         "an IGNORE declaration applies to every binding of a LET* variable"))

(deftest compiler-macros
  (let ((template (%compile "(lambda (n) (ldb (byte 8 16) n))")))
    (check (and (member ':ash (%opcodes template)) (member ':logand (%opcodes template))
                (null (%calls template "BYTE")) (null (%calls template "LDB")))
           "a fixed byte field should not need a byte specifier"))
  (%tail "(lambda (n) (declare (notinline byte)) (ldb (byte 8 16) n))" "LDB")
  (let ((name (%target-symbol "CM-TEST"))
        (calls 0))
    (miser-internal/kernel/primitives:%define-compiler-macro
     name (lambda (form environment)
            (declare (ignore environment))
            (incf calls)
            (cons 'list (cond ((eq (first form) 'funcall) (cddr form))
                              (t (rest form))))))
    (unwind-protect
         (progn
           (check (not (member name (%called (%compile "(lambda () (cm-test 1 2))"))))
                  "a call is not expanded")
           (check (= calls 1) "the compiler macro ran ~D times" calls)
           (check (not (member name (%called (%compile "(lambda () (funcall #'cm-test 1))"))))
                  "a FUNCALL form is not expanded")
           (check (member ':tail-call
                          (%opcodes (%compile "(lambda () (declare (notinline cm-test)) (cm-test))")))
                  "NOTINLINE does not prevent expansion"))
      (miser-internal/kernel/primitives:%define-compiler-macro name nil)))
  ;; The compiler macro of (setf name) is found by a name read separately.
  (let ((name (list 'setf (%target-symbol "CM-TEST"))))
    (miser-internal/kernel/primitives:%define-compiler-macro
     name (lambda (form environment)
            (declare (ignore environment))
            (cons 'list (cddr form))))
    (unwind-protect
         (check (not (member ':call-global
                             (%opcodes (%compile "(lambda (x) (funcall #'(setf cm-test) 1 x))"))))
                "a call of (setf cm-test) is not expanded")
      (miser-internal/kernel/primitives:%define-compiler-macro name nil))))

(deftest setf-function-names
  (let ((template (%compile "(lambda (x) (funcall #'(setf foo) 1 x) #'(setf foo))")))
    (check (equal (mapcar 'ir:function-cell-name
                          (remove-if-not 'ir:function-cell-p
                                         (coerce (assemble:template-constants template) 'list)))
                  (list (list 'setf (%target-symbol "FOO"))))
           "(setf foo) is not one function cell constant")
    (check (subsetp '(:call-global :lda-function) (%opcodes template))
           "(setf foo) is not called and loaded as a global function")))

;;;; Tapes

(defun %tape-path (name)
  (let ((path (merge-pathnames (format nil "build/xc-test/~A" name) host:*root*)))
    (ensure-directories-exist path)
    path))

(defun %read-operations (path)
  "Read the tape at PATH and return its operations. An object that an operation
creates stands for itself as (:create template)."
  (let ((operations '()))
    (load:read-tape path (lambda (operation)
                           (push operation operations)
                           operation)
                    'tape:compiler-object)
    (nreverse operations)))

(defun %round-trip (operations)
  "Write OPERATIONS to a tape and return what reading it gives."
  (tape:write-tape (%tape-path "round-trip.tape") operations)
  (%read-operations (%tape-path "round-trip.tape")))

(defun %same-p (a b seen)
  "True if A, as written to a tape, and B, as read back, are alike."
  (cond ((member a seen) t)
        ((assemble:template-p a)
         (and (assemble:template-p b)
              (equalp (assemble:template-bytecode a) (assemble:template-bytecode b))
              (= (assemble:template-frame-size a) (assemble:template-frame-size b))
              (every (lambda (x y) (%same-p x y (cons a seen)))
                     (assemble:template-constants a) (assemble:template-constants b))))
        ((target:unbound-marker-p a) (target:unbound-marker-p b))
        ((typep a '(or number character)) (and (eq (class-of a) (class-of b)) (eql a b)))
        (t (equalp a b))))

(deftest tape-constants
  (let ((atoms (list 0 -1 (expt 2 61) (- (expt 2 100)) -7/2 1.5 -0.0 1.5d300 #c(1 2) #\a
                     (code-char #x3BB) "" "ascii" (string (code-char #x3BB)) nil t ':key 'car
                     (intern "DEFMACRO" '#:miser-xc) #*1011 #2A((1 2) (3 4))
                     (make-array 2 :element-type 'double-float :initial-element 0.5d0)
                     (make-array 3 :fill-pointer 2 :initial-contents '(a b c))
                     (make-pathname :name "name" :type "type")))
        (shared (list "s" 1))
        (circular (list 'a 'b))
        (vector (vector 1 nil))
        (array (make-array '(1 2)))
        (gensym (make-symbol "G")))
    (setf (cdr (last circular)) circular
          (svref vector 1) vector
          (aref array 0 1) array)
    (destructuring-bind (atoms* shared-1 shared-2 circular* vector* array* g1 g2 g3)
        (cddr (first (%round-trip (list (list ':call 'list atoms shared shared circular vector
                                              array gensym (make-symbol "G") gensym)))))
      (loop :for a :in atoms
            :for b :in atoms*
            :do (check (%same-p a b '()) "~S came back as ~S" a b))
      (check (and (eq shared-1 shared-2) (equal shared-1 '("s" 1))) "shared list")
      (check (eq circular* (cddr circular*)) "circular list")
      (check (eq vector* (svref vector* 1)) "circular vector")
      (check (eq array* (aref array* 0 1)) "circular array")
      (check (and (null (symbol-package g1)) (string= (symbol-name g1) "G")) "uninterned symbol")
      (check (and (eq g1 g3) (not (eq g1 g2))) "the identity of uninterned symbols"))))

(defun %tape-octets (name operations)
  "Write OPERATIONS to the tape NAME and return its octets."
  (let ((path (%tape-path name)))
    (tape:write-tape path operations)
    (with-open-file (stream path :element-type '(unsigned-byte 8))
      (let ((octets (make-array (file-length stream) :element-type '(unsigned-byte 8))))
        (read-sequence octets stream)
        octets))))

(deftest tape-hash-tables
  ;; The tape of a hash table depends neither on the size nor on the order of
  ;; entries that the host gives it.
  (flet ((table (size keys)
           (let ((table (make-hash-table :size size)))
             (dolist (key keys table)
               (setf (gethash key table) (list key))))))
    (let* ((keys (append (loop :for i :below 40 :collect (- 20 i))
                         (list 1/2 2.5 -0.0 0.0 2.5d0 #\a "b" 'c (make-symbol "D") ':e)))
           (one (%tape-octets "table-1.tape" (list (list ':call 'list (table 10 keys)))))
           (two (%tape-octets "table-2.tape" (list (list ':call 'list (table 1000 (reverse keys))))))
           (copy (third (first (%round-trip (list (list ':call 'list (table 10 keys))))))))
      (check (equalp one two) "the tape of a hash table depends on the host's table")
      (check (= (hash-table-count copy) (length keys)) "~D entries came back"
             (hash-table-count copy))
      (check (every (lambda (key) (equal (gethash key copy) (list key)))
                    (remove-if (lambda (key)
                                 (or (stringp key) (and (symbolp key) (null (symbol-package key)))))
                               keys))
             "the entries changed")))
  (check (handler-case (progn (%tape-octets "table-3.tape"
                                            (let ((table (make-hash-table :test 'equal)))
                                              (setf (gethash (list 1) table) 1
                                                    (gethash (list 2) table) 2)
                                              (list (list ':call 'list table))))
                              nil)
           (error () t))
         "a hash table whose keys have no order that does not depend on the host"))
(deftest tape-templates
  (let* ((template (%compile "(lambda (x &optional (y 2))
                                (labels ((f (n) (if n (f nil) (list x y)))
                                         (g (n) (g n)))
                                  (list (f t) #'g)))"))
         (copy (second (first (%round-trip (list (list ':thunk template))))))
         (g (find-if (lambda (constant)
                       (and (assemble:template-p constant)
                            (find constant (assemble:template-constants constant))))
                     (%templates copy))))
    (check (%same-p template copy '()) "the template changed")
    (check g "the cycle of a recursive local function was lost")))

(defun %compile-source (name source)
  "Compile SOURCE, a string of target code, as the file NAME.lisp, and return the
operations of its tape."
  (let ((path (%tape-path (format nil "~A.lisp" name)))
        (tape (%tape-path (format nil "~A.tape" name))))
    (with-open-file (stream path :direction ':output :if-exists ':supersede)
      (write-string source stream))
    (let ((*package* (find-package '#:miser-xc-user)))
      (miser-xc:compile-file path :output-file tape))
    (%read-operations tape)))

(deftest bootstrap-io-syntax
  (let* ((file (%tape-path "syntax.lisp"))
         (root (make-pathname :name nil :type nil :defaults file)))
    (with-open-file (stream file :direction ':output :if-exists ':supersede)
      (write-line "(record-setting #.(format nil \"~A ~A\" 'answer 42))" stream))
    (let ((*read-base* 16) (*print-base* 8) (*print-radix* t) (*print-case* ':downcase))
      (let ((tape (first (build:cross-compile-files (list file) :root root :output root))))
        (check (equal (first (%read-operations tape))
                      (list ':call (%target-symbol "RECORD-SETTING") "ANSWER 42"))
               "host reader or printer settings leaked into read-time evaluation")))))

(deftest local-macros
  (check (equal (mapcar 'second (%instructions (%compile "(lambda ()
                                                            (macrolet ((twice (x) `(* 2 ,x)))
                                                              (macrolet ((m (y) (twice y)))
                                                                (m 21))))")))
                '(:entry-exact :lda-fixnum :return))
         "a local macro's expander does not see the local macros around it")
  (check (handler-case
             (progn (%compile "(lambda () (macrolet ((m (&environment env x) (declare (ignore env)) x)) (m 1)))")
                    t)
           (warning (condition) (typep condition 'style-warning)))
         "a declaration of an &environment variable")
  (%compile-source "compile-time" "(macrolet ((m () 42))
  (eval-when (:compile-toplevel) (defparameter *compile-time-value* (m))))")
  (check (eql (symbol-value (%target-symbol "*COMPILE-TIME-VALUE*")) 42)
         "compile-time evaluation does not see the local macros around it"))

(deftest symbol-macros
  (let ((forms '()))
    (let ((miser-xc:*macroexpand-hook* (lambda (expander form environment)
                                         (push form forms)
                                         (funcall expander form environment))))
      (%compile "(lambda () (symbol-macrolet ((x (f))) x))"))
    (check (member (%target-symbol "X") forms) "*MACROEXPAND-HOOK* does not expand symbol macros"))
  (let ((name (%target-symbol "GSM-TEST"))
        (cell (%target-symbol "*GSM-CELL*")))
    (setf (gethash name miser-internal/bootstrap/xc-environment::*symbol-macros*) (list 'car cell))
    (unwind-protect
         (check (not (find cell (assemble:template-constants
                                 (%compile "(lambda ()
                                              (let ((gsm-test 1))
                                                (declare (special gsm-test))
                                                (psetf gsm-test 2)))"))))
                "a special binding does not shadow a global symbol macro")
      (remhash name miser-internal/bootstrap/xc-environment::*symbol-macros*)))
  (dolist (string '("(lambda () (symbol-macrolet ((*print-base* 1)) *print-base*))"
                    "(lambda () (symbol-macrolet ((x 1)) (declare (special x)) x))"))
    (check (handler-case (progn (%compile string) nil)
             (program-error () t))
           "~A signals no program error" string)))

(deftest tape-load-time-value
  (let* ((operations (%compile-source "ltv" "(defun f () (load-time-value (cons 1 2)))"))
         (thunk (second (first operations)))
         (cell (find-if 'ir:cell-p (assemble:template-constants thunk)))
         (definition (second operations)))
    (check (and (eq (first (first operations)) ':thunk) cell) "the value is not computed first")
    (check (find cell (assemble:template-constants (fourth definition)))
           "the function does not read the value's cell")))

(deftest inline-local-load-time-value
  (let* ((operations (%compile-source "inline-ltv" "
(defun caller ()
  (flet ((f () (load-time-value (cons 1 2))))
    (declare (inline f))
    (list (f) (funcall #'f))))"))
         (thunk (second (first operations)))
         (cell (find-if 'ir:cell-p (assemble:template-constants thunk)))
         (caller (fourth (car (last operations)))))
    (check (= 1 (count ':thunk operations :key 'first))
           "inlining emitted more than one thunk for a load-time value")
    (check (and cell (find cell (assemble:template-constants caller))
                (= 2 (count ':cell-ref (%instructions caller) :key 'second)))
           "the two inline calls did not read the thunk's cell in the caller")))

(deftest tape-cold-strings
  (let* ((operations (%compile-source "cold" "(defvar *cold-doc* 1 \"Cold doc.\")"))
         (call (find 'miser-internal/kernel/primitives:%set-documentation operations :key 'second)))
    (check (and call
                (ir:cold-string-p (fifth call))
                (equal (ir:cold-string-text (fifth call)) "Cold doc."))
           "the docstring is not a cold string in ~S" call)))

(deftest inline-functions
  (let* ((operations (%compile-source "inline" "(declaim (inline inline-square))
(defun inline-square (x) \"Square X.\" (declare (fixnum x)) (* x x))
(defun inline-user (y) (inline-square y))
(inline-square 7)"))
         (user (fourth (find (%target-symbol "INLINE-USER") operations :key 'third))))
    (miser-internal/kernel/primitives:%set-global-inline (%target-symbol "INLINE-SQUARE") nil)
    (check (and (member ':mul (%opcodes user))
                (not (member (%target-symbol "INLINE-SQUARE") (%called user))))
           "the call was not inlined")
    (check (not (member 'declare (%called user)))
           "the declarations of the inlined function were compiled as calls")
    (let ((call (car (last operations))))
      (check (and (eq ':thunk (first call)) (member ':mul (%opcodes (second call))))
             "a top-level call with constant arguments bypassed inlining"))
    (check (find 'miser-internal/kernel/primitives:%set-inline-expansion operations :key 'second)
           "the inline expansion is not recorded when the tape is loaded"))
  (check (null (%calls (%compile "(lambda (y) ((lambda (x) \"Doc.\" (declare (fixnum x)) x) y))")
                       "DECLARE"))
         "the declarations of a documented lambda expression were compiled as calls"))

(deftest general-inline-calls
  (let ((name (%target-symbol "INLINE-ARGS")))
    (unwind-protect
         (progn
           (%compile-source "inline-args" "(declaim (inline inline-args))
(defun inline-args (x &optional (y x yp) &rest tail &key ((:scale s) y sp) &aux (z (* x s)))
  (list z yp sp tail))")
           (let ((caller (%compile "
(lambda (x)
  (list (inline-args x)
        (funcall #'inline-args x 2 :scale x :scale 3)
        (funcall 'inline-args x 2 :other x :allow-other-keys t)))")))
             (check (and (null (%calls caller "INLINE-ARGS")) (= 3 (count ':mul (%opcodes caller))))
                    "a call with statically known arguments was not expanded"))
           (%tail "(lambda (k) (inline-args 1 2 k 3))" "INLINE-ARGS")
           (%tail "(lambda () (inline-args 1 2 :unknown 3))" "INLINE-ARGS")
           (%tail "(lambda () (inline-args 1 2 :scale))" "INLINE-ARGS")
           (%tail "(lambda () (inline-args))" "INLINE-ARGS")
           (check (member ':tail-call
                          (%opcodes (%compile "(lambda (x) (declare (notinline inline-args))
                                                 (funcall #'inline-args x))")))
                  "NOTINLINE did not suppress a FUNCALL expansion")
           (let ((caller (%compile "(lambda (x)
                                      (declare (notinline inline-args))
                                      (flet ((inline-args (y) (1+ y)))
                                        (declare (inline inline-args))
                                        (funcall 'inline-args (inline-args x))))")))
             (check (member ':tail-call (%opcodes caller))
                    "the local INLINE hid NOTINLINE on the quoted global function")))
      (miser-internal/kernel/primitives:%set-global-inline name nil)
      (miser-internal/kernel/primitives:%set-inline-expansion name nil)))
  (check (%code-p "(lambda (x)
                     (flet ((f (&key y &allow-other-keys) (+ x y)))
                       (declare (inline f))
                       (list (f :y 1) (funcall #'f :y 2 :other x))))" "F")
         "an inlined FLET still needs a closure")
  (check (%code-p "(lambda (x)
                     (labels ((f (y) (g y)) (g (y &optional (z x)) (+ y z)))
                       (declare (inline f g))
                       (list (f 1) (f 2))))" "G")
         "LABELS did not inline a sibling function")
  (let ((caller (%compile "(lambda (x)
                             (list ((lambda (&rest r) r) x x)
                                   (funcall (lambda (&optional y) y) x)))")))
    (check (not (member ':entry (%opcodes caller)))
           "immediate lambda calls still have a general entry"))
  (let ((caller (%compile "(lambda ()
                             ((lambda (&rest r) (declare (ignore r)) 7) (f) (g)))")))
    (check (and (not (member ':cons (%opcodes caller)))
                (equal (%called caller) (list (%target-symbol "F") (%target-symbol "G"))))
           "an unused rest list was built or its arguments were dropped")))

(deftest recursive-inlining
  (let ((self (%target-symbol "INLINE-SELF"))
        (a (%target-symbol "INLINE-A"))
        (b (%target-symbol "INLINE-B"))
        (c (%target-symbol "INLINE-C"))
        (outer (%target-symbol "INLINE-OUTER"))
        (cycles '()))
    (unwind-protect
         (handler-bind ((ir:recursive-inlining-warning
                          (lambda (warning)
                            (push (ir:recursive-inlining-warning-names warning) cycles)
                            (muffle-warning warning))))
           (%compile-source "inline-cycles" "
(declaim (inline inline-self inline-a inline-b inline-c inline-outer))
(defun inline-self (x &optional y) (inline-self (step-self x) y))
(defun inline-a (x) (if x (funcall #'inline-b (step-a x)) (inline-c x)))
(defun inline-b (x) (inline-a (step-b x)))
(defun inline-c (x) (inline-b (step-c x)))
(defun inline-outer (x) (inline-self (prepare x)))")
           (setf cycles '())
           (let ((caller (%compile "
(lambda (x) (list (inline-outer x) (inline-a x) (inline-b x) (inline-c x)))")))
             (check (equal (%called caller) (list (%target-symbol "PREPARE") self a b c))
                    "a cycle was partially expanded or its nonrecursive caller was lost: ~S"
                    (%called caller))
             (check (and (= 2 (length cycles)) (member (list self) cycles :test 'equal)
                         (some (lambda (names) (subsetp (list a b c) names)) cycles))
                    "unexpected inline cycles: ~S" cycles)))
      (dolist (name (list self a b c outer))
        (miser-internal/kernel/primitives:%set-global-inline name nil)
        (miser-internal/kernel/primitives:%set-inline-expansion name nil)))))

(deftest debug-info
  (let ((template (fourth (first (%compile-source "debug" "
(miser-internal/kernel/primitives:%defun 'documented
  (miser-internal/kernel/primitives:named-lambda documented (a &optional (b 2)) \"Add.\" (+ a b)))")))))
    (destructuring-bind (name file position lambda-list documentation)
        (load:decode-debug-info (assemble:template-debug-info template))
      (check (eq name (%target-symbol "DOCUMENTED")) "name ~S" name)
      (check (search "debug.lisp" file) "file ~S" file)
      (check (eql position 1) "position ~S" position)
      (check (equal lambda-list (list (%target-symbol "A") '&optional (list (%target-symbol "B") 2)))
             "lambda list ~S" lambda-list)
      (check (equal documentation "Add.") "documentation ~S" documentation)))
  (check (null (assemble:template-debug-info
                (%compile "(lambda () (declare (optimize (debug 0))) 1)")))
         "debug 0 keeps debug info"))

(defstruct (point (:constructor make-point (x)))
  "An object that MAKE-LOAD-FORM writes to tapes."
  x)

(defmethod make-load-form ((point point) &optional environment)
  (declare (ignore environment))
  (values '(allocate-point) `(initialize-point ',point ,(point-x point))))

(deftest tape-load-forms
  (let* ((point (make-point 3))
         (operations (let ((tape:*load-form-compiler*
                             (lambda (form) (compile-file:compile-template `(lambda () ,form)))))
                       (%round-trip (list (list ':thunk (compile-file:compile-template
                                                         `(lambda () ',point))))))))
    (check (equal (mapcar 'first operations) '(:create :init :thunk)) "operations ~S" operations)
    (when (= (length operations) 3)
      (check (find (first operations) (assemble:template-constants (second (second operations))))
             "the initialization does not refer to the object")
      (check (find (first operations) (assemble:template-constants (second (third operations))))
             "the thunk does not refer to the object"))))

(deftest compile-mode
  (let* ((literal (list 1 2))
         (template (compile-file:compile-template `(lambda () ',literal))))
    (check (find literal (assemble:template-constants template)) "a literal was copied"))
  (let ((template (compile-file:compile-template '(lambda () (load-time-value (list 1 2))))))
    (check (find '(1 2) (assemble:template-constants template) :test 'equal)
           "a load-time value was not computed at compile time")))
