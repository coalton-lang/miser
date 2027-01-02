;;;; Run as: build/miser tests/repl.lisp

;; The test package has a local nickname for the module's, which must exist.
(assert (not (find-package "MISER-REPL")))
(require "miser-repl")

(defpackage #:miser-internal/tests/repl
  (:use #:cl)
  (:local-nicknames (#:repl #:miser-repl)
                    (#:ext #:miser-ext))
  (:documentation
   "Exercise the optional REPL tape in a release build: what it takes for a
complete input, how it indents, the keys it decodes, what the keys do to an
input, how an input is laid out, the history file, and whole sessions with
commands and the debugger, read from a string. Editing on a real terminal is
not covered here."))

(in-package #:miser-internal/tests/repl)

(assert (null (require ':miser-repl)))
(assert (ext:package-locked-p "MISER-REPL"))
(assert (stringp (documentation (find-package "MISER-REPL") t)))
(do-external-symbols (symbol "MISER-REPL")
  (assert (eq (symbol-package symbol) (find-package "MISER-REPL")))
  (assert (stringp (documentation symbol 'function))))

;;;; Complete inputs

(dolist (text '("(a (b))" "a" "(print \"(\")" "(char= c #\\()" "#| ( |# 1" "|a (| b" "`(a ,@b)"
                "a ; (" "(a) ; \"" "#'car" "'(1 2)" "(a \"x\\\"y(\")" "#\\a" ")" "(a))"))
  (assert (repl::%complete-p text) () "~S should be complete." text))

(dolist (text '("" "  " "; (a)" "(a" "(a (b)" "\"abc" "(a \"b)" "#| (a)" "#| #| |# 1" "|a" "'" "`"
                "#'" "(a ; )" "\\" "#\\" "(#\\) " "(a . ,"))
  (assert (not (repl::%complete-p text)) () "~S should not be complete." text))

;;;; Indentation

(flet ((indent (text)
         (repl::%indentation text (length text))))
  (assert (= 0 (indent "(a b)")))
  ;; Two columns into a body, four for the forms before it.
  (assert (= 2 (indent "(defun f (x)")))
  (assert (= 4 (indent "(defun f")))
  (assert (= 2 (indent "(let ((a 1))")))
  (assert (= 5 (indent "(a (when b")))
  (assert (= 2 (indent "(with-something-undefined (x)")))
  ;; Under the first argument of a call, or one column in without one.
  (assert (= 6 (indent "(list 1")))
  (assert (= 1 (indent "(list")))
  (assert (= 4 (indent "(if a")))
  (assert (= 6 (indent "(let ((a 1)")))
  (assert (= 2 (indent "'(1 2")))
  ;; A parenthesis in a string, a comment, or a character is not one.
  (assert (= 6 (indent "(list \"(\" #\\( ; (")))
  ;; Columns count from the start of the line, in cells.
  (assert (= 8 (indent (format nil "(defun f (x)~%  (list 1"))))
  (assert (= 19 (indent (format nil "(list \"~C~C\" (cons 1" (code-char #x65E5) (code-char #x672C))))))

;;;; Lambda list hints

(defun hint-keys (&rest args &key ((:size n) 10 size-p) &allow-other-keys &aux tmp)
  (declare (ignore args n size-p tmp)))

(defmacro hint-pattern (&whole form &environment env
                        (x &optional ((y . tail) '(nil) supplied-p)) &body body)
  (declare (ignore form env x y tail supplied-p body)))

(flet ((hint (text)
         (repl::%hint text (repl::%classes text) (length text))))
  (assert (string= "hint-keys :: (&rest args &key size &allow-other-keys)" (hint "(hint-keys")))
  (assert (string= "Hint-Pattern :: ((x &optional (y . tail)) &body body)" (hint "(Hint-Pattern")))
  (assert (string= "cl:get-universal-time :: ()" (hint "(cl:get-universal-time"))))

;;;; Keys

(defun bytes (&rest parts)
  "Return the bytes of PARTS: a string stands for its UTF-8 bytes, a number
for itself."
  (coerce (loop for part in parts
                append (if (stringp part) (coerce (ext:string-to-octets part) 'list) (list part)))
          '(vector (unsigned-byte 8))))

(flet ((decode (bytes &optional flush)
         (multiple-value-bind (keys used) (repl::%decode-keys bytes 0 (length bytes) flush)
           (if (= used (length bytes)) keys (list keys used)))))
  (assert (equal '(#\a #\b) (decode (bytes "ab"))))
  (assert (equal (list (code-char #xE9) (code-char #x65E5) (code-char #x1F600))
                 (decode (bytes (coerce (list (code-char #xE9) (code-char #x65E5) (code-char #x1F600))
                                        'string)))))
  (assert (equal '(:up :down :right :left :home :end :c-right :c-left :delete :home :end)
                 (decode (bytes 27 "[A" 27 "[B" 27 "[C" 27 "[D" 27 "[H" 27 "[F" 27 "[1;5C" 27 "[1;3D"
                                27 "[3~" 27 "[1~" 27 "OF"))))
  ;; A carriage return and a line feed are both Enter.
  (assert (equal '(:enter :enter :backspace :backspace :tab :c-a :c-o)
                 (decode (bytes 13 10 127 8 9 1 15))))
  (assert (equal '(:m-b :m-f :m-enter :m-backspace) (decode (bytes 27 "b" 27 "F" 27 13 27 127))))
  ;; A character or a sequence whose end has not arrived waits for it.
  (assert (equal '((#\x) 1) (decode (bytes "x" #xC3))))
  (assert (equal '((#\x) 1) (decode (bytes "x" 27))))
  (assert (equal '((#\x) 1) (decode (bytes "x" 27 "[1;"))))
  ;; Unless no more is coming: then an escape alone is the Escape key.
  (assert (equal '(#\x :escape) (decode (bytes "x" 27) t)))
  (assert (equal (list (code-char #xFFFD)) (decode (bytes #xC3) t)))
  (assert (equal (list (code-char #xFFFD) #\a) (decode (bytes #xFF "a"))))
  ;; A sequence that means nothing here is no key.
  (assert (equal '(#\a #\b) (decode (bytes "a" 27 "[99;1R" "b"))))
  ;; A paste is one key, with its line ends made newlines; it waits for its end.
  (assert (equal (list (cons ':paste (format nil "(a~%b~%c)")) #\d)
                 (decode (bytes 27 "[200~" "(a" 13 10 "b" 13 "c)" 27 "[201~" "d"))))
  (assert (equal '(() 0) (decode (bytes 27 "[200~" "(a") t))))

;;;; Editing

(defun keys (editor &rest keys)
  "Give EDITOR each of KEYS, where a string stands for its characters, with no
input waiting behind them, and return what the last one asks for."
  (let ((result nil))
    (dolist (key keys result)
      (cond ((stringp key)
             (loop for character across key
                   do (setq result (repl::%edit-key editor character (constantly nil)))))
            (t (setq result (repl::%edit-key editor key (constantly nil))))))))

(defun editor (&rest history)
  (repl::%make-editor (coerce history 'vector)))

(defun text (editor)
  (repl::editor-text editor))

;; Enter runs a complete input, and starts an indented line in an incomplete one.
(let ((editor (editor)))
  (assert (null (keys editor "(defun f (x)" :enter)))
  (assert (string= (text editor) (format nil "(defun f (x)~%  ")))
  (assert (eq ':submit (keys editor "x)" :enter)))
  (assert (string= (text editor) (format nil "(defun f (x)~%  x)")))
  ;; In several lines, only with the cursor at the end.
  (assert (null (keys editor :up :enter)))
  (assert (eq ':submit (keys editor :m-> :enter))))

;; One line runs wherever the cursor is; a blank input and a command do too.
(let ((editor (editor)))
  (assert (eq ':submit (keys editor "(+ 1 2)" :left :left :enter)))
  (assert (string= "(+ 1 2)" (text editor))))
(assert (eq ':submit (keys (editor) :enter)))
(assert (eq ':submit (keys (editor) ",cd (" :enter)))

;; With more input waiting, as in a paste, Enter only starts a line.
(let ((editor (editor)))
  (keys editor "(a)")
  (assert (null (repl::%edit-key editor ':enter (constantly t))))
  (assert (string= (text editor) (format nil "(a)~%"))))

;; Alt-Enter and Ctrl-O start a line in a complete input too.
(let ((editor (editor)))
  (keys editor "(list 1" :m-enter "2)" :c-o)
  (assert (string= (text editor) (format nil "(list 1~%      2)~%"))))

;; Up and Down move through the lines of the input, then through history,
;; and come back to the draft.
(let* ((editor (editor "(old 1)" "(old 2)"))
       (draft (progn (keys editor "(new" :m-enter "1")
                     (text editor))))
  (assert (find #\Newline draft))
  (keys editor :up)
  (assert (string= draft (text editor)))
  (keys editor :up)
  (assert (string= "(old 2)" (text editor)))
  (keys editor :up :up :up)
  (assert (string= "(old 1)" (text editor)))
  (keys editor :down :down)
  (assert (string= draft (text editor)))
  (keys editor :down)
  (assert (string= draft (text editor))))

;; Killing, yanking, and moving by tokens.
(let ((editor (editor)))
  (keys editor "(alpha beta-gamma delta)" :c-a :c-k)
  (assert (string= "" (text editor)))
  (keys editor :c-y)
  (assert (string= "(alpha beta-gamma delta)" (text editor)))
  (keys editor :left :c-w)
  (assert (string= "(alpha beta-gamma )" (text editor)))
  (keys editor :m-b :m-b :m-d)
  (assert (string= "( beta-gamma )" (text editor)))
  (keys editor :c-e :c-y)
  (assert (string= "( beta-gamma )alpha" (text editor)))
  (keys editor :home :delete :end :backspace :c-left :c-u)
  (assert (string= "alph" (text editor))))

;; A character and what combines with it go together.
(let ((editor (editor)))
  (keys editor (coerce (list #\a #\e (code-char #x301)) 'string) :backspace)
  (assert (string= "a" (text editor))))

;; A paste keeps its lines; tabs become spaces, and other controls are dropped.
(let ((editor (editor)))
  (keys editor (cons ':paste (format nil "(a~Cb~%~Cc)" #\Tab (code-char 7))))
  (assert (string= (format nil "(a~A~%c)" "      b") (text editor))))

;; Ctrl-D ends the input only when it is empty; Ctrl-C discards it.
(assert (eq ':eof (keys (editor) :c-d)))
(let ((editor (editor)))
  (assert (null (keys editor "ab" :left :c-d)))
  (assert (string= "a" (text editor)))
  (assert (eq ':cancel (keys editor :c-c))))

;; Tab indents a blank line, and otherwise completes commands and symbols,
;; showing the candidates when there are several.
(let ((editor (editor)))
  (keys editor "(defun f (x)" :m-enter :c-u :tab)
  (assert (string= (text editor) (format nil "(defun f (x)~%  "))))
(let ((editor (editor)))
  (keys editor ",backt" :tab)
  (assert (string= ",backtrace" (text editor))))
(let ((editor (editor))
      (*package* (find-package "COMMON-LISP-USER")))
  (keys editor "(print-ob" :tab)
  (assert (string= "(print-object" (text editor)))
  (assert (null (repl::editor-message editor)))
  (keys editor :c-u "(miser-repl:in" :tab)
  (assert (string= "(miser-repl:install" (text editor)))
  (keys editor :c-u "(MISER-REPL::%COMPLETE" :tab)
  (assert (string= "(MISER-REPL::%COMPLETE" (text editor)))
  (assert (member "MISER-REPL::%COMPLETE-P" (repl::editor-message editor) :test 'string=))
  (keys editor :c-u "(cdd" :tab)
  (assert (string= "(cdd" (text editor)))
  (assert (member "cddr" (repl::editor-message editor) :test 'string=))
  ;; Completion interns nothing.
  (keys editor :c-u "(no-such-symbol-anywhere" :tab)
  (assert (null (find-symbol "NO-SUCH-SYMBOL-ANYWHERE"))))

;; Ctrl-R searches history, latest first; Enter keeps what it found, and
;; Ctrl-G goes back to the draft.
(let ((editor (editor "(first 1)" "(second 2)" "(first 3)")))
  (keys editor "draft" :c-r "first")
  (assert (string= "(first 3)" (text editor)))
  (keys editor :c-r)
  (assert (string= "(first 1)" (text editor)))
  (keys editor :c-g)
  (assert (string= "draft" (text editor)))
  (keys editor :c-r "sec" :enter)
  (assert (string= "(second 2)" (text editor)))
  (assert (eq ':submit (keys editor :enter))))

;;;; Layout

(defun layout (text point width height &key (prompt "> ") notes (top 0))
  (repl::%layout (list (cons ':prompt prompt)) text point (repl::%classes text) '() notes
                 width height top))

(multiple-value-bind (rows row column) (layout (format nil "(list 1~%2)") 9 20 10)
  (assert (equal '("> (list 1" "  2)") rows))
  (assert (equal '(1 3) (list row column))))

;; No row is wider than the screen, whatever the characters, and the rows
;; hold the whole input.
(let ((text (format nil "(list ~{~A~^ ~} ~C~C~C ~C)" (loop for i from 100 below 130 collect i)
                    (code-char #x65E5) (code-char #x672C) (code-char #x8A9E) (code-char 7))))
  (loop for width from 8 to 40
        do (multiple-value-bind (rows row column) (layout text (length text) width 100 :prompt "")
             (assert (every (lambda (row) (<= (miser-term:string-display-width row) width)) rows))
             (assert (string= (format nil "~{~A~}" (map 'list 'repl::%glyph text))
                              (format nil "~{~A~}" rows)))
             (assert (= row (1- (length rows))))
             (assert (<= column width)))))

;; An input taller than the screen shows the rows around the cursor.
(let ((text (format nil "~{~D~^~%~}" (loop for i below 30 collect i))))
  (dolist (line '(0 13 29))
    (let ((point (loop for i below line sum (1+ (length (format nil "~D" i))))))
      (multiple-value-bind (rows row column) (layout text point 20 5 :prompt "" :top 9)
        (assert (= 5 (length rows)))
        (assert (zerop column))
        (assert (string= (format nil "~D" line) (nth row rows))))))
  ;; Notes go below, in the same height.
  (multiple-value-bind (rows row) (layout text 0 20 5 :prompt "" :notes '("one" "two"))
    (assert (= 5 (length rows)))
    (assert (equal "one  two" (car (last rows))))
    (assert (zerop row))))

;;;; The history file

(let ((file (merge-pathnames "build/repl-test/history"))
      (repl::*history* nil)
      (repl::*history-file* nil)
      (multiple (format nil "(b~% \"c\\\\\")")))
  (when (probe-file file)
    (delete-file file))
  (repl::%load-history file)
  (assert (zerop (length repl::*history*)))
  ;; Not a blank input, and not the same input twice in a row.
  (dolist (input (list "(a)" "(a)" "  " multiple))
    (repl::%remember input))
  (assert (equalp (vector "(a)" multiple) repl::*history*))
  (repl::%load-history file)
  (assert (equalp (vector "(a)" multiple) repl::*history*))
  ;; A damaged file gives what could be read of it.
  (with-open-file (stream file :direction ':output :if-exists ':append)
    (format stream "\"(c)\"~%(not a string)~%\"unfinished"))
  (repl::%load-history file)
  (assert (equalp (vector "(a)" multiple "(c)") repl::*history*))
  ;; A file with more than twice the limit is cut to the limit.
  (with-open-file (stream file :direction ':output :if-exists ':supersede)
    (dotimes (i (+ 2 (* 2 repl::+history-limit+)))
      (format stream "\"~D\"~%" i)))
  (dotimes (pass 2)
    (repl::%load-history file)
    (assert (= repl::+history-limit+ (length repl::*history*)))
    (assert (string= (format nil "~D" (1+ (* 2 repl::+history-limit+)))
                     (aref repl::*history* (1- repl::+history-limit+)))))
  (with-open-file (stream file)
    (assert (= repl::+history-limit+ (loop while (read-line stream nil nil) count t))))
  (delete-file file))

;;;; Sessions

(defun session (&rest lines)
  "Run the loop on LINES as its standard input, and return what it wrote."
  (let ((*package* *package*)
        (hook ext:*invoke-debugger-hook*))
    (prog1 (with-output-to-string (*standard-output*)
             (with-input-from-string (*standard-input* (format nil "~{~A~%~}" lines))
               (assert (null (repl:repl)))))
      (assert (eq hook ext:*invoke-debugger-hook*)))))

(defun in-order-p (text &rest parts)
  "True if PARTS occur in TEXT in that order."
  (let ((start 0))
    (dolist (part parts t)
      (let ((found (search part text :start2 start)))
        (unless found
          (return nil))
        (setq start (+ found (length part)))))))

;; Values, an input of several lines, several forms in a line, and the
;; variables of the loop.
(assert (string= (format nil "3~%1~%2~%(1 2)~%2~%4~%")
                 (session "(+ 1 2)" "(values 1 2)" "(values)" "(list 1" "" "  2)" "(+ 1 1) (+ 2 2)")))
(assert (string= (format nil "3~%6~%6~%(CAR /)~%")
                 (session "(+ 1 2)" "(* * 2)" "(car /)" "+")))

;; What the reader rejects is reported, and the loop goes on.
(let ((output (session ")" "(list 1 #<)" "(+ 1 2)" "(unfinished")))
  (assert (in-order-p output "; " "; " (format nil "~%3~%") "; The input ends inside a form.")))

;; Commands.
(repl:define-command ("test-greet" :aliases ("tg")) (&optional (name "world"))
  "Greet NAME.
At length."
  (format t "Hello, ~A!~%" name))

(repl:define-command ("test-echo" :line t) (text)
  "Print TEXT."
  (format t "<~A>~%" text))

(assert (string= (format nil "Hello, world!~%Hello, you!~%; Usage: ,tg [NAME]~%")
                 (session ",tg" ",Test-Greet \"you\"" ",tg 1 2")))
(assert (string= (format nil "<a (b>~%; Usage: ,test-echo TEXT~%")
                 (session ",test-echo   a (b  " ",test-echo")))
(assert (in-order-p (session ",help" ",help tg")
                    ",test-greet [NAME]" "Greet NAME." "In the debugger:" ",abort"
                    ",test-greet [NAME]  (also ,tg)" "At length."))
(assert (in-order-p (session ",nosuch" ",abort" ",tg )")
                    "; There is no command ,nosuch." "; ,abort works only in the debugger." "; "))
(assert (in-order-p (session ",package cl-user" "(package-name *package*)" ",in :miser-repl" ",p"
                             ",package no-such-package")
                    "\"COMMON-LISP-USER\"" "MISER-REPL" "; There is no package no-such-package."))
(assert (eq *package* (find-package "MISER-INTERNAL/TESTS/REPL")))
(assert (in-order-p (session ",macroexpand (when a b)" ",describe car" ",source car"
                             ",time (+ 1 2)")
                    "(IF A" "Return the car of LIST." "lists.lisp" "3"))

;; The debugger: the condition, its restarts by number, and the levels.
(let ((output (session "(error \"boom\")" "(+ 1 1)" "9" ",restarts" "0" "(+ 2 2)")))
  (assert (in-order-p output "SIMPLE-ERROR [level 1]" "boom" "[ABORT] Return to the REPL."
                      (format nil "~%2~%") "; There is no such restart." "[ABORT]"
                      (format nil "~%4~%"))))
(let ((output (session "(error \"one\")" "(error \"two\")" ",abort" "(list :level 1)" ",abort"
                       "(error \"three\")" "(error \"four\")" ",top" ",abort")))
  (assert (in-order-p output "[level 1]" "one" "[level 2]" "two" "Return to debug level 1."
                      "(:LEVEL 1)" "[level 1]" "three" "[level 2]" "four"
                      "; ,abort works only in the debugger.")))

;; A break continues, and forms see and set the lexical variables of the
;; selected frame.
(let ((output (session "(defun test-break (x) (declare (optimize (debug 3))) (break \"stop\") (* x 2))"
                       "(test-break 21)" ",bt" ",frame 1" ",locals" "x" "(setq x 5)" ",frame 99"
                       ",down" ",down" ",c")))
  (assert (in-order-p output "stop" "[CONTINUE]" "(TEST-BREAK 21)" "(TEST-BREAK 21)"
                      "X = 21" (format nil "~%21~%5~%") "; There is no frame 99."
                      "; There is no frame -1." (format nil "~%10~%")))
  ;; The frames of the loop itself are not shown.
  (assert (not (search "MISER-REPL" output))))

;; The debugger writes to the loop's stream whatever the program bound.
(assert (in-order-p (session "(with-output-to-string (*standard-output*) (error \"hidden\"))" "0"
                             "(+ 1 2)")
                    "hidden" (format nil "~%3~%")))

;; STEP stops at each expression until it is told to go on.
(let ((output (session "(defun test-step (x) (declare (optimize (debug 3))) (1+ x))"
                       "(step (test-step 1))" ",step" ",next" ",out" ",c")))
  (assert (in-order-p output "Stopped" "Stopped" (format nil "~%2~%"))))

;;;; Installing

(let ((ext:*repl-function* nil))
  (assert (repl:install))
  (assert (eq 'repl:repl ext:*repl-function*)))

(format t "~&; The REPL tests passed.~%")
