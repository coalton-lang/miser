;;;; Run in the Node.js JFFI VM after (require "jffi"); see docs/jffi.md.
(in-package #:cl-user)

(eval-when (:compile-toplevel)
  (assert (not (find-package :jffi)))
  (assert (not (get-dispatch-macro-character #\# #\j)))
  (require "jffi")
  (assert (miser-ext:package-locked-p :jffi)))

(assert (miser-ext:package-locked-p :jffi))
(assert (not (require :jffi)))
(assert (not (require "jffi")))
(assert (not (member :jffi *features*)))
(assert (typep j:*console* 'j:console-stream))
(assert (eq (two-way-stream-output-stream *debug-io*) j:*console*))
(assert (not (find-package :dom)))

(assert (eq (find-package :j) (find-package :jffi)))
(assert (find-package :jffi/console))

(let ((obj (j:eval "({a:1,b:{c:2},arr:[10,20]})")))
  (assert (= (j:oget obj "a") 1))
  (assert (j:js-eq (j:oget obj) obj))
  (assert (= (j:oget obj "b" "c") 2))
  (assert (= (j:oget (j:oget obj "b") "c") 2))
  (assert (= (j:oget obj "arr" 1) 20))
  (setf (j:oget obj "b" "c") 9)
  (assert (= (j:oget obj "b" "c") 9))
  (setf (j:oget obj "arr" 0) 77)
  (assert (= (j:oget obj "arr" 0) 77)))

(let ((arr (j:eval "[1,2,3]"))
      (method "push")
      (value 4))
  ;; Dynamic method names preserve the receiver.
  (assert (= (j:call (j:oget arr method) value) 4))
  (assert (= (j:oget arr 3) 4)))

;; J:CALL is a function and falls back to FUNCALL for Lisp functions.
(assert (= 3 (j:call #'+ 1 2)))
(assert (= 6 (j:call #'(lambda (x) (* x 2)) 3)))
(let ((identity (j:eval "x=>x")))
  (assert (= 42 (apply #'j:call identity '(42))))
  (assert (= 42 (funcall #'j:call identity 42))))

(j:eval "globalThis.jffiTest = {inner:{n:10,add(x){this.n+=x;return this.n}}}")
(let ((delta 5))
  (assert (= (j:call (j:oget (j:oget #j:globalThis "jffiTest") "inner" "add") delta)
             15)))

(assert (= 17 (j:call #j:jffiTest:inner:add 2)))
(assert (= 17 #j:jffiTest:inner:n))
(let ((obj (j:eval "({get bad(){throw Error('getter')}})")) (calls 0))
  (assert (handler-case (j:call (j:oget obj "bad") (incf calls))
            (j:js-error () t)))
  (assert (= calls 1)))

;; Encoding must not start until all arguments have been evaluated once.
(let ((events ()))
  (assert (handler-case
              (jffi/core::%js jffi/core::+js-eq+
                              (progn (push :a events) (list 1))
                              (progn (push :b events) 2))
            (error () t)))
  (assert (equal events '(:b :a))))
(assert (handler-case (j:call #j:Math:abs 9007199254740992) (error () t)))
;; Keywords are camel-cased only when crossing into JS, including CALL's
;; literal, dynamic and APPLY paths. Strings and ordinary symbols are unchanged.
(assert (equal "hello" (j:call #j:String :hello)))
(assert (equal "allowProposedApi" (j:call #j:String :allow-proposed-api)))
(assert (equal "FOO-BAR" (j:call #j:String 'foo-bar)))
(assert (equal "foo-BAR" (j:call #j:String "foo-BAR")))
(assert (eq :foo-bar (j:call #'identity :foo-bar)))
(let ((fn #j:String) (arg :foo-bar))
  (assert (equal "fooBar" (j:call fn :foo-bar)))
  (assert (equal "fooBar" (j:call fn arg)))
  (assert (equal "fooBar" (apply #'j:call fn '(:foo-bar))))
  (assert (equal "fooBar" (j:call fn :-foo--bar-))))

;; Method names and arguments use the same conversion while preserving THIS.
(let ((o (j:eval "({innerNode:{textContent:'abc', readKey(k){return this[k]}}})"))
      (method :read-key) (key :text-content))
  (assert (equal "abc" (j:oget (j:oget o :inner-node) :text-content)))
  (assert (equal "abc" (j:call (j:oget o :inner-node :read-key) :text-content)))
  (setf (j:oget o :inner-node key) :new-value)
  (assert (equal "newValue" (j:call (j:oget o :inner-node method) key)))
  (assert (equal "newValue" (apply #'j:oget o '(:inner-node :text-content))))
  (assert (j:in :inner-node o)))

;; SETF returns the original Lisp value, not its wire encoding. The function
;; entry and generalized places must also work with dynamic keys.
(let ((obj (j:eval "({innerNode:[{n:1}]})")) (i -1))
  (assert (eq :new-value (setf (j:oget obj :inner-node 0 :text-content) :new-value)))
  (assert (equal "newValue" (j:oget obj "innerNode" 0 "textContent")))
  (assert (= 2 (incf (j:oget obj :inner-node (incf i) :n))))
  (assert (= i 0))
  (assert (= 2 (j:oget obj :inner-node 0 :n)))
  (assert (= 3 (apply #'(setf j:oget) 3 obj '(:inner-node 0 :n))))
  (assert (= 3 (j:oget obj :inner-node 0 :n)))
  (assert (eq obj (funcall #'(setf j:oget) obj obj :self)))
  (assert (j:js-eq obj (j:oget obj :self)))
  (assert (handler-case (progn (setf (j:oget obj) 1) nil) (error () t))))

;; A flat place evaluates its operands once, then traverses the path. An
;; explicit inner OGET instead runs before the outer key and new value.
(let ((obj (j:eval "({log:'', get child(){this.log+='g';return this},
                       set item(x){this.log+=x}})")))
  (flet ((mark (s) (setf (j:oget obj :log) (concatenate 'string (j:oget obj :log) s))))
    (setf (j:oget (progn (mark "o") obj) (progn (mark "p") :child) (progn (mark "k") :item))
          (progn (mark "v") "s"))
    (assert (equal "opkvgs" (j:oget obj :log)))
    (setf (j:oget obj :log) "")
    (setf (j:oget (j:oget obj :child) (progn (mark "k") :item)) (progn (mark "v") "s"))
    (assert (equal "gkvs" (j:oget obj :log)))))

;; A getter can reenter Lisp and collect before the final Reflect.set.
(let ((obj (j:eval "({get child(){this.gc();return this}, frozen:Object.freeze({}),
                       get bad(){throw Error('getter')}})")))
  (setf (j:oget obj :gc) (j:lambda () (miser-ext:gc :full t)))
  (setf (j:oget obj :child :child :child :child :child :child :text-content) "λ")
  (assert (equal "λ" (j:oget obj :text-content)))
  (dolist (key '(:bad :frozen :missing))
    (assert (handler-case (progn (setf (j:oget obj key :x) 42) nil)
              (j:js-error () t)))))

;; A method getter can change X, but the argument has already been read.
(let ((x 1) (obj (j:eval "({get f(){this.cb(); return x=>x}})")))
  (setf (j:oget obj "cb") (j:lambda () (setf x 2)))
  (assert (= 1 (j:call (j:oget obj "f") x)))
  (assert (= x 2)))

;; The inner getter runs before the outer key expression.
(let ((obj (j:eval "({i:0, get a(){this.i=1; return [10,20]}})")))
  (assert (= 20 (j:oget (j:oget obj "a") (j:oget obj "i")))))

;; A bare symbol in a path is a variable, not a literal key. Do not move
;; its read across a getter even when another literal segment follows.
(let ((key 0) (obj (j:eval "({get a(){this.cb();return [{x:10},{x:20}]}})")))
  (setf (j:oget obj "cb") (j:lambda () (setf key 1)))
  (assert (= 20 (j:oget (j:oget (j:oget obj "a") key) "x"))))

;; A normal call evaluates the callee and arguments once, left to right.
(let ((events ()))
  (dolist (fn (list #'- (j:eval "(a,b)=>a-b")))
    (setf events ())
    (assert (= 3 (j:call (progn (push :fn events) fn)
                         (progn (push :a events) 5)
                         (progn (push :b events) 2))))
    (assert (equal events '(:b :a :fn)))))

;; Resolve the receiver first, but look up the method after the arguments.
(j:eval "globalThis.jffiOrder = ''; globalThis.jffiOwner = {get receiver() { jffiOrder+='r'; return {x:42,get method(){ jffiOrder+='m';return function(){return this.x} }} }}")
(assert (= 42 (j:call #j:jffiOwner:receiver:method
                      (j:eval "jffiOrder+='a'"))))
(assert (equal #j:jffiOrder "ram"))

;; Static paths still read each getter once and preserve the last receiver.
(setf #j:jffiOrder "")
(assert (= 42 (j:call #j:jffiOwner:receiver:method)))
(assert (= 42 (j:call (j:oget #j:jffiOwner:receiver "method") 1 2 3)))
(assert (equal #j:jffiOrder "rmrm"))
(let ((rows (j:eval "[{x:40,add(n){return this.x+n}}]")))
  (assert (= 42 (j:call (j:oget rows 0 "add") 2))))

;; An argument can replace both the global and the original object's method.
;; Invoke the new method on the original receiver, not the new global.
(j:eval "globalThis.jffiTarget = {x:10, f(){return -1}}")
(let ((x 1) (y 2) (z 3))
  (assert (= 16 (j:call #j:jffiTarget:f x
                   (progn (j:eval "jffiTarget.f = function(a,b,c){return this.x+a+b+c};
                                   globalThis.jffiTarget = {f(){return -2}}")
                          y)
                   z))))
(let ((obj (j:eval "({x:10, add(a,b,c){return this.x+a+b+c}})")) (events ()))
  (assert (= 16 (j:call (j:oget obj (progn (push :key events) "add"))
                        (progn (push :x events) 1)
                        (progn (push :y events) 2)
                        (progn (push :z events) 3))))
  (assert (equal events '(:z :y :x :key))))

(assert (j:instanceof (j:new #j:Date 2026 0 1) #j:Date))

;; All three object constructors create fresh ordinary objects, even when empty.
(let ((a (j:make-object)) (b (j:plist-to-object nil)) (c (j:alist-to-object nil)))
  (assert (not (j:js-eq a b)))
  (assert (not (j:js-eq b c)))
  (dolist (o (list a b c))
    (assert (equal "{}" (j:call #j:JSON:stringify o)))
    (assert (j:js-eq #j:Object:prototype (j:call #j:Object:getPrototypeOf o)))))

;; Cross the eight-slot stack threshold and preserve the same conversions
;; and duplicate-key order for direct calls, APPLY and both list layouts.
(let* ((inner (j:make-object "x" 1))
       (plist (list "x" 0 :display-name "λ" 2 nil "ref" inner "x" 42 "null" j:+null+))
       (alist (loop :for (key value) :on plist :by #'cddr :collect (cons key value))))
  (dolist (o (list (j:make-object "x" 0 :display-name "λ" 2 nil "ref" inner "x" 42 "null" j:+null+)
                   (apply #'j:make-object plist)
                   (j:plist-to-object plist)
                   (j:alist-to-object alist)))
    (assert (= (j:oget o "x") 42))
    (assert (equal (j:oget o "displayName") "λ"))
    (assert (null (j:oget o 2)))
    (assert (j:js-eq (j:oget o "ref") inner))
    (assert (eq (j:oget o "null") j:+null+))
    (j:release o)))

;; Defining a computed property must not invoke the inherited __proto__ setter.
(let* ((value (j:make-object))
       (o (j:make-object "__proto__" value))
       (d (j:call #j:Object:getOwnPropertyDescriptor o "__proto__")))
  (assert (j:js-eq #j:Object:prototype (j:call #j:Object:getPrototypeOf o)))
  (assert (j:js-eq value (j:oget d "value")))
  (assert (and (j:oget d "writable") (j:oget d "enumerable") (j:oget d "configurable"))))

(let ((events nil))
  (assert (handler-case
              (progn
                (j:make-object (progn (push :key events) "a")
                               (progn (push :value events) (list 1))
                               "b" (progn (push :last events) 2))
                nil)
            (error () t)))
  (assert (equal events '(:last :value :key))))
(assert (handler-case (progn (j:make-object "a") nil) (j:js-error () t)))
(assert (handler-case (progn (j:plist-to-object '("a" 1 "b")) nil) (j:js-error () t)))
(assert (handler-case (progn (j:alist-to-object '(nil)) nil) (type-error () t)))

;; Ordinary results and callback arguments use the same string conversion.
(assert (equal "tickTock" (j:call (j:lambda () :tick-tock))))
(assert (equal "" (j:eval "''")))
(let ((text (j:eval "String.fromCharCode(0xd800,0,65)")))
  (assert (equal '(65533 0 65) (map 'list #'char-code text)))
  (assert (equal text (j:call (j:callback #'identity) text))))

;; Exercise both the stack and heap argument buffers, including fixnum zero.
(assert (zerop (j:eval "0")))
(assert (= 36 (j:call (j:callback #'+) 0 1 2 3 4 5 6 7 8)))
(assert (handler-case (j:call (j:lambda () (error "callback failed")))
          (j:js-error () t)))

(let ((add (j:callback #'+))
      (twice (j:lambda (n) (j:call #j:Math:floor (* 2 n)))))
  (assert (= (j:call add 3 4) 7))
  (assert (= (j:call twice 4) 8))
  (assert (= 10 (j:call (j:lambda () (j:call add 6 4)))))
  (let ((probe (j:lambda (object label number)
                  (if (and (= (j:oget object "x") 5)
                           (equal label "cat")
                           (= number 9))
                      1 0))))
    (assert (= (j:call probe (j:eval "({x:5})") "cat" 9) 1))
    (j:release probe))
  (j:release add)
  (j:release twice))

;; Callback arguments are rooted across nested calls and a collection.
(let* ((object (j:eval "({})"))
       (inner (j:lambda (a b c) (miser-ext:gc :full t) (if a b c)))
       (outer (j:lambda (a b c)
                (assert (j:js-eq j:+undefined+ (j:call inner nil a j:+undefined+)))
                (assert (equal "λ" b))
                (assert (eq j:+null+ c))
                a)))
  (assert (j:js-eq object (j:call outer object "λ" j:+null+)))
  (assert (handler-case (j:call inner 1) (j:js-error () t)))
  (j:release outer)
  (j:release inner))
(let ((cb (j:lambda (&optional a &rest more) (if a (length more) -1))))
  (assert (= -1 (j:call cb)))
  (assert (= 2 (j:call cb 1 2 3)))
  (assert (= 3 (j:call cb 1 2 3 4)))
  (j:release cb))

(let* ((arr (j:eval "[10,20,30]"))
       (mapped (j:call (j:oget arr "map")
                       (j:lambda (x i a)
                         (if (j:instanceof a #j:Array) (+ x i) -1)))))
  (assert (= (j:oget mapped 0) 10))
  (assert (= (j:oget mapped 1) 21))
  (assert (= (j:oget mapped 2) 32)))

(let ((obj (j:new #j:Object)))
  (j:release obj)
  (j:release obj)
  (assert (handler-case (progn (j:typeof obj) nil)
            (j:js-error () t))))

(dotimes (i 2000)
  (let ((obj (j:new #j:Object)))
    (setf (j:oget obj "i") i)
    (j:release obj)))
(miser-ext:gc :full t)

(eval-when (:compile-toplevel :load-toplevel :execute)
  (require "jffi-dom")
  (assert (miser-ext:package-locked-p :jffi/dom)))
(assert (eq (find-package :jffi/dom) (find-package :dom)))
(assert (fboundp 'dom:?))
(when (j:eval "typeof document !== 'undefined'")
  (let ((div (dom:create-div :text "host tape")))
    (assert (equal (j:oget div "textContent") "host tape"))
    (assert (dom:? "body"))))
(assert (not (null (find-symbol "QUERY-SELECT-ALL!" :jffi/dom))))

(format t "~&PASS jffi~%")
