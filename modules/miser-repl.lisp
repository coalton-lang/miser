(eval-when (:compile-toplevel :load-toplevel :execute)
  (require "miser-term"))

(defpackage #:miser-repl
  (:use #:cl)
  (:import-from #:miser-internal/kernel/primitives #:*source-file* #:*source-position*)
  (:import-from #:miser-internal/reader/reader #:*source-positions* #:*source-stream*)
  (:import-from #:miser-internal/kernel/repl #:collect-idle-garbage)
  (:import-from #:miser-internal/kernel/hash-tables #:run-pending-finalizers)
  (:import-from #:miser-internal/conditions/debugger #:call-with-debug-level)
  (:local-nicknames (#:term #:miser-term)
                    (#:dbg #:miser-debug)
                    (#:ext #:miser-ext)
                    (#:sys #:miser-sys))
  (:export #:repl #:install #:define-command)
  (:documentation
   "A read-eval-print loop with line editing, history, comma commands, and its
own debugger.

  (require \"miser-repl\")
  (miser-repl:repl)

INSTALL makes REPL the loop of interactive sessions. To have it in every
session, name a file that does both in the environment variable
MISER_PRELOAD:

  (require \"miser-repl\")
  (miser-repl:install)

Editing

On a terminal, Enter runs the input once its forms are complete; otherwise
it starts a new line, indented as Lisp. In an input of several lines it
does so too unless the cursor is at the end.
Alt-Enter or Ctrl-O always starts a new line. The arrows, Home, End,
Ctrl-A, Ctrl-E, Ctrl-B, Ctrl-F, Alt-B, and Alt-F move; Ctrl-K, Ctrl-U,
Ctrl-W, and Alt-D kill, and Ctrl-Y yanks. Tab completes a symbol or a
command, or indents the line. Ctrl-C discards the input, Ctrl-L clears the
screen, and Ctrl-D on empty input leaves the loop, or the innermost
debugger. A paste is inserted as text and is not run until Enter.

Up and Down move through the lines of the input and then through earlier
inputs, as do Alt-P and Alt-N; Ctrl-R searches them. Inputs are kept in the
file that the environment variable MISER_REPL_HISTORY names, or by default
in miser/repl-history under %LOCALAPPDATA% on Windows and under
$XDG_STATE_HOME or ~/.local/state elsewhere. Setting the variable to
nothing keeps no file.

The terminal is in raw mode only while the loop reads input or writes in
color. Forms run with the terminal as it was, so Ctrl-C interrupts them and
they can read from it. The prompt is colored unless the environment
variable NO_COLOR is set. When standard input or output is not a terminal,
or TERM is dumb, the loop reads lines without editing, colors, or a history
file.

Commands

A line that starts with a comma is a command: ,help lists them, and
DEFINE-COMMAND defines more. A comma cannot start a form, so no form is
mistaken for one.

Debugger

An error in a form enters this debugger, one level deeper. It shows the
condition, its restarts, and the innermost frames. A number invokes that
restart; ,abort returns to the level before, ,top to the loop. ,frame, ,up,
and ,down select a frame for ,locals, ,source, ,return, and ,restart-frame,
and forms are evaluated with the lexical variables of the selected frame,
when it was compiled with DEBUG 3. During STEP, ,step, ,next, and ,out
continue."))

(in-package #:miser-repl)

;; Allow explicit reloads of miser-repl.tape; re-locked at the end.
(ext:unlock-package "MISER-REPL")

;;;; Lisp source text
;;;
;;; A scan of the input's characters that never calls the reader, so that
;;; asking whether the input is complete interns nothing and runs no #. form.
;;; It follows standard syntax; a readtable that changes the delimiters can
;;; disagree with it, and then READ reports the mistake once the input runs.

(defun %whitespace-p (character)
  (find character '(#\Space #\Tab #\Newline #\Return #\Page)))

(defun %delimiter-p (character)
  "True if CHARACTER ends a token."
  (or (%whitespace-p character) (find character "()\"';`,")))

(defun %scan (text &optional classes)
  "Scan TEXT as Lisp source. Return the depth of parentheses at its end, the
construct it ends inside of or NIL (:STRING, :SYMBOL for |...|, :COMMENT for
#|...|#, :ESCAPE after a backslash, :PREFIX after a quote that has no form
yet), and whether it holds anything but blanks and comments. If CLASSES is a
vector as long as TEXT, set the class of each character in it: 1 in a string,
2 in a comment, 3 for a parenthesis that delimits a list, 0 otherwise."
  (let ((n (length text))
        (i 0)
        (depth 0)
        (inside nil)
        (prefix nil)
        (token nil))
    (labels ((mark (start end class)
               (when classes
                 (fill classes class :start start :end (min end n))))
             (after-delimited (start close class)
               ;; The index after the string or |symbol| that opens at START.
               (do ((j (1+ start) (1+ j)))
                   ((>= j n) (mark start n class) nil)
                 (let ((character (char text j)))
                   (cond ((char= character #\\) (incf j))
                         ((char= character close)
                          (mark start (1+ j) class)
                          (return (1+ j)))))))
             (after-comment (start)
               ;; The index after the #|...|# that opens at START; they nest.
               (let ((level 1)
                     (j (+ start 2)))
                 (loop
                   (cond ((>= (1+ j) n) (mark start n 2) (return nil))
                         ((and (char= (char text j) #\|) (char= (char text (1+ j)) #\#))
                          (incf j 2)
                          (when (zerop (decf level))
                            (mark start j 2)
                            (return j)))
                         ((and (char= (char text j) #\#) (char= (char text (1+ j)) #\|))
                          (incf level)
                          (incf j 2))
                         (t (incf j))))))
             (datum (&optional quote)
               ;; Something to read: a form, or a QUOTE that still wants one.
               (setq token t
                     prefix quote)))
      (loop
        (when (>= i n)
          (return))
        (let ((character (char text i))
              (next (and (< (1+ i) n) (char text (1+ i)))))
          (cond ((%whitespace-p character) (incf i))
                ((char= character #\;)
                 (let ((end (or (position #\Newline text :start i) n)))
                   (mark i end 2)
                   (setq i end)))
                ((char= character #\")
                 (datum)
                 (setq i (or (after-delimited i #\" 1)
                             (progn (setq inside ':string) n))))
                ((char= character #\|)
                 (datum)
                 (setq i (or (after-delimited i #\| 0)
                             (progn (setq inside ':symbol) n))))
                ((char= character #\\)
                 (datum)
                 (unless next
                   (setq inside ':escape))
                 (incf i 2))
                ((and (char= character #\#) (eql next #\|))
                 (setq i (or (after-comment i)
                             (progn (setq inside ':comment) n))))
                ((and (char= character #\#) (eql next #\\))
                 ;; #\x and the rest of a character's name; x may be a delimiter.
                 (datum)
                 (cond ((>= (+ i 2) n) (setq inside ':escape
                                             i n))
                       (t (setq i (or (position-if '%delimiter-p text :start (min n (+ i 3))) n)))))
                ((and (char= character #\#) (eql next #\'))
                 (datum t)
                 (incf i 2))
                ((char= character #\()
                 (mark i (1+ i) 3)
                 (datum)
                 (incf depth)
                 (incf i))
                ((char= character #\))
                 (mark i (1+ i) 3)
                 (setq token t)
                 (decf depth)
                 (incf i))
                ((find character "'`,")
                 (datum t)
                 (incf i)
                 (when (and (char= character #\,) (< i n) (find (char text i) "@."))
                   (incf i)))
                (t (datum)
                   (incf i))))))
    (values depth (or inside (and prefix ':prefix)) token)))

(defun %complete-p (text)
  "True if TEXT holds something to read and ends outside any form, string, or
comment. A parenthesis too many is complete: the reader will reject it."
  (multiple-value-bind (depth inside token) (%scan text)
    (and token (<= depth 0) (null inside))))

(defun %classes (text)
  "Return the vector of the classes that %SCAN gives the characters of TEXT."
  (let ((classes (make-array (length text) :element-type '(unsigned-byte 8) :initial-element 0)))
    (%scan text classes)
    classes))

(defun %matching-paren (text classes index)
  "Return the index of the parenthesis that matches the one at INDEX, or NIL."
  (let ((step (if (char= (char text index) #\() 1 -1))
        (depth 0))
    (do ((i index (+ i step)))
        ((or (< i 0) (>= i (length text))) nil)
      (when (= (aref classes i) 3)
        (cond ((char= (char text i) (char text index)) (incf depth))
              (t (decf depth)))
        (when (zerop depth)
          (return i))))))

(defun %enclosing-paren (text classes end)
  "Return the index of the innermost parenthesis that is open at END, or NIL."
  (let ((depth 0))
    (do ((i (1- end) (1- i)))
        ((< i 0) nil)
      (when (= (aref classes i) 3)
        (cond ((char= (char text i) #\)) (incf depth))
              ((zerop depth) (return i))
              (t (decf depth)))))))

(defun %operator (text open end)
  "Return the token that follows the parenthesis at OPEN at once, before END,
and the index after it, or NIL if none does."
  (let* ((start (1+ open))
         (stop (or (position-if '%delimiter-p text :start start :end end) end)))
    (and (< start stop)
         (char/= (char text start) #\#)
         (values (subseq text start stop) stop))))

(defun %fold (name)
  "Return NAME in the case that the reader gives the name of a symbol."
  (case (readtable-case *readtable*)
    (:upcase (string-upcase name))
    (:downcase (string-downcase name))
    (otherwise name)))

(defun %parse-token (token)
  "Return the package in which the symbol token TOKEN names a symbol, the
symbol's name, and whether TOKEN can name only an external symbol; or NIL if
it names no package or has escapes."
  (unless (or (find #\| token) (find #\\ token))
    (let* ((colon (position #\: token))
           (double (and colon (< (1+ colon) (length token)) (char= (char token (1+ colon)) #\:)))
           (package (cond ((null colon) *package*)
                          ((= colon 0) (find-package "KEYWORD"))
                          (t (find-package (%fold (subseq token 0 colon)))))))
      (and package
           (values package
                   (%fold (subseq token (cond (double (+ colon 2)) (colon (1+ colon)) (t 0))))
                   (and colon (> colon 0) (not double)))))))

(defun %token-symbol (token)
  "Return the symbol that TOKEN names, without interning it, or NIL if there
is none."
  (multiple-value-bind (package name external) (%parse-token token)
    (multiple-value-bind (symbol status) (and package (find-symbol name package))
      (and (or (not external) (eq status ':external)) symbol))))

(defun %body-position (operator)
  "Return the number of forms before the body in a form whose operator is the
token OPERATOR, or NIL if it has no body: the parameters before &BODY of a
macro or a special operator, or none for another operator whose name starts
with def or with-, which may be a macro that is yet to be defined."
  (let ((symbol (%token-symbol operator)))
    (cond ((and symbol (or (special-operator-p symbol) (macro-function symbol)))
           (let ((count 0))
             (do ((tail (ext:function-lambda-list symbol) (cdr tail)))
                 ((atom tail) nil)
               (case (car tail)
                 (&body (return count))
                 ((&whole &environment) (setq tail (cdr tail)))
                 (&optional)
                 ((&rest &key &aux) (return nil))
                 (otherwise (incf count))))))
          ((or (eql 0 (search "def" operator :test 'char-equal))
               (eql 0 (search "with-" operator :test 'char-equal)))
           0))))

(defun %arguments (text classes start end)
  "Return the number of forms that start between START and END at the depth of
START, and the index of the first of them, or NIL."
  (let ((depth 0)
        (within nil)
        (count 0)
        (first nil))
    (do ((i start (1+ i)))
        ((>= i end) (values count first))
      (let ((character (char text i))
            (class (aref classes i)))
        (cond ((or (= class 2) (and (/= class 1) (%whitespace-p character)))
               (when (zerop depth)
                 (setq within nil)))
              (t (when (and (zerop depth) (not within))
                   (incf count)
                   (setq within t)
                   (unless first
                     (setq first i)))
                 (when (= class 3)
                   (incf depth (if (char= character #\() 1 -1)))))))))

(defun %line-start (text point)
  "Return the index of the start of the line of TEXT that holds POINT."
  (let ((newline (position #\Newline text :end point :from-end t)))
    (if newline (1+ newline) 0)))

(defun %line-end (text point)
  "Return the index of the end of the line of TEXT that holds POINT."
  (or (position #\Newline text :start point) (length text)))

(defun %column (text index)
  "Return the number of cells between the start of INDEX's line and INDEX."
  (term:string-display-width text :start (%line-start text index) :end index))

(defun %indentation (text end)
  "Return the number of columns to indent a line that follows the first END
characters of TEXT: under the first argument of a call, or two columns into
a form whose operator has a &BODY, with four for the forms before the body."
  (let* ((classes (%classes text))
         (open (%enclosing-paren text classes end))
         (column (and open (%column text open))))
    (multiple-value-bind (operator after) (and open (%operator text open end))
      (cond ((null open) 0)
            ((or (null operator) (and (> open 0) (find (char text (1- open)) "'#")))
             (+ column 1))
            (t (multiple-value-bind (count first) (%arguments text classes after end)
                 (let ((body (%body-position operator)))
                   (cond (body (+ column (if (< count body) 4 2)))
                         ((and first (not (find #\Newline text :start after :end first)))
                          (%column text first))
                         (t (+ column 1))))))))))

;;;; Keys
;;;
;;; MISER-TERM gives the same bytes on every system in raw mode: UTF-8 text,
;;; control characters, and the escape sequences of an xterm. A key is a
;;; character to insert, a keyword, or (:PASTE . string).

(defparameter *control-keys*
  #(nil :c-a :c-b :c-c :c-d :c-e :c-f :c-g :backspace :tab :enter :c-k :c-l :enter :c-n :c-o
    :c-p nil :c-r nil nil :c-u nil :c-w nil :c-y nil nil nil nil nil nil)
  "The keys of the control characters, by code. A line feed is Enter too: it
is what the terminal makes of an Enter typed while a form runs, before raw
mode.")

(defparameter *meta-keys*
  '((#\b . :m-b) (#\f . :m-f) (#\d . :m-d) (#\p . :m-p) (#\n . :m-n) (#\< . :m-<) (#\> . :m->))
  "The keys of the characters that follow an escape: those typed with Alt.")

(defparameter *paste-end* #(27 91 50 48 49 126)
  "The bytes that end a bracketed paste: ESC [ 2 0 1 ~.")

(defun %decode-character (bytes start end flush)
  "Return the character that the UTF-8 bytes at START encode and the index
after it. If more bytes of it are still to come, return NIL, unless FLUSH."
  (let* ((replacement (code-char #xFFFD))
         (lead (aref bytes start))
         (more (cond ((< lead #x80) 0)
                     ((< lead #xC0) nil)
                     ((< lead #xE0) 1)
                     ((< lead #xF0) 2)
                     ((< lead #xF8) 3))))
    (cond ((null more) (values replacement (1+ start)))
          ((> (+ start more 1) end)
           (and flush (values replacement end)))
          (t (let ((code (if (zerop more) lead (logand lead (ash #x7F (- (1+ more)))))))
               (do ((i (1+ start) (1+ i)))
                   ((> i (+ start more)))
                 (let ((byte (aref bytes i)))
                   (unless (= (logand byte #xC0) #x80)
                     (return-from %decode-character (values replacement i)))
                   (setq code (logior (ash code 6) (logand byte #x3F)))))
               (values (or (and (< code char-code-limit) (code-char code)) replacement)
                       (+ start more 1)))))))

(defun %decode-text (bytes start end)
  "Return the string that the UTF-8 bytes from START to END encode, with each
line ending, a return, a line feed, or both, a newline."
  (with-output-to-string (out)
    (let ((after-return nil))
      (do ((i start))
          ((>= i end))
        (multiple-value-bind (character next) (%decode-character bytes i end t)
          (cond ((char= character #\Return) (write-char #\Newline out))
                ((and after-return (char= character #\Newline)))
                (t (write-char character out)))
          (setq after-return (char= character #\Return)
                i next))))))

(defun %csi-key (final parameters)
  "Return the key of the control sequence that ends with the character FINAL
and has the numbers PARAMETERS, or NIL."
  (let ((modified (member (second parameters) '(3 5 7))))
    (case final
      (#\A ':up)
      (#\B ':down)
      (#\C (if modified ':c-right ':right))
      (#\D (if modified ':c-left ':left))
      (#\H ':home)
      (#\F ':end)
      (#\~ (case (first parameters)
             ((1 7) ':home)
             ((4 8) ':end)
             (3 ':delete)
             (5 ':page-up)
             (6 ':page-down))))))

(defun %decode-escape (bytes start end flush)
  "Return the key of the escape sequence at START and the index after it; the
key is NIL for a sequence that means nothing here. If the rest of the
sequence is still to come, return NIL and NIL, unless FLUSH."
  (let ((next (and (< (1+ start) end) (aref bytes (1+ start)))))
    (cond ((null next) (and flush (values ':escape end)))
          ((= next 91)
           ;; ESC [, parameters and intermediates, and a final byte.
           (let ((final (position-if-not (lambda (byte) (<= #x20 byte #x3F))
                                         bytes :start (+ start 2) :end end)))
             (cond ((null final) (and flush (values nil end)))
                   (t (let ((parameters '())
                            (number nil))
                        (do ((i (+ start 2) (1+ i)))
                            ((> i final))
                          (let ((digit (digit-char-p (code-char (aref bytes i)))))
                            (cond (digit (setq number (+ (* 10 (or number 0)) digit)))
                                  (t (push number parameters)
                                     (setq number nil)))))
                        (setq parameters (nreverse parameters))
                        (cond ((and (= (aref bytes final) 126) (eql (first parameters) 200))
                               (let ((stop (search *paste-end* bytes :start2 (1+ final) :end2 end)))
                                 (and stop
                                      (values (cons ':paste (%decode-text bytes (1+ final) stop))
                                              (+ stop (length *paste-end*))))))
                              (t (values (%csi-key (code-char (aref bytes final)) parameters)
                                         (1+ final)))))))))
          ((= next 79)
           ;; ESC O and a letter: the arrows of a keypad in application mode.
           (cond ((< (+ start 2) end)
                  (values (%csi-key (code-char (aref bytes (+ start 2))) '()) (+ start 3)))
                 (t (and flush (values nil end)))))
          ((= next 27) (values ':escape (1+ start)))
          ((or (= next 13) (= next 10)) (values ':m-enter (+ start 2)))
          ((or (= next 127) (= next 8)) (values ':m-backspace (+ start 2)))
          ((< next 32) (values nil (+ start 2)))
          (t (multiple-value-bind (character after) (%decode-character bytes (1+ start) end flush)
               (and after
                    (values (cdr (assoc character *meta-keys* :test 'char-equal)) after)))))))

(defun %decode-keys (bytes start end flush)
  "Return the list of the keys that the bytes from START to END encode and the
index after the last byte used. Bytes that start a key whose end has not
arrived are left for later, unless FLUSH, which says that no more are coming
for now: then an escape alone is the Escape key."
  (let ((keys '())
        (i start))
    (loop
      (when (>= i end)
        (return))
      (let ((byte (aref bytes i)))
        (multiple-value-bind (key next)
            (cond ((= byte 27) (%decode-escape bytes i end flush))
                  ((< byte 32) (values (svref *control-keys* byte) (1+ i)))
                  ((= byte 127) (values ':backspace (1+ i)))
                  (t (%decode-character bytes i end flush)))
          (unless next
            (return))
          (when key
            (push key keys))
          (setq i next))))
    (values (nreverse keys) i)))

;;;; Editing
;;;
;;; An editor is the text of an input and what the keys do to it. It reads
;;; and writes nothing, so that it can be tested without a terminal.

(defstruct (editor (:constructor %make-editor (history)) (:copier nil) (:predicate nil))
  "The state of the input that is being edited: the TEXT, a string, with the
cursor at the index POINT; the text that was KILLed last; the HISTORY, a
vector of earlier inputs, oldest first, with the INDEX of the one being shown,
or NIL for the DRAFT, the input as it was before history replaced it; the
string being SEARCHed for in history, or NIL; the MESSAGE, strings to show
below the input until the next key; and TOP, the first row on the screen."
  (text "")
  (point 0)
  (kill "")
  (history #() :read-only t)
  (index nil)
  (draft "")
  (search nil)
  (message '())
  (top 0))

(defun %wide-p (character)
  "True if CHARACTER takes cells of its own: it is not one that combines with
the character before it."
  (or (< (char-code character) #xA0) (plusp (term:char-display-width character))))

(defun %replace (editor start end string)
  "Put STRING in place of the text from START to END, with the cursor after it."
  (let ((text (editor-text editor)))
    (setf (editor-text editor) (concatenate 'string (subseq text 0 start) string (subseq text end))
          (editor-point editor) (+ start (length string)))))

(defun %insert (editor string)
  "Insert STRING at the cursor, with spaces to the next multiple of eight
columns in place of each tab, and without other control characters."
  (let ((column (%column (editor-text editor) (editor-point editor))))
    (%replace editor (editor-point editor) (editor-point editor)
              (with-output-to-string (out)
                (loop for character across string
                      do (cond ((char= character #\Newline)
                                (write-char character out)
                                (setq column 0))
                               ((char= character #\Tab)
                                (dotimes (i (- 8 (mod column 8)))
                                  (write-char #\Space out))
                                (setq column 0))
                               ((or (< (char-code character) 32) (= (char-code character) 127)))
                               (t (write-char character out)
                                  (incf column (term:char-display-width character)))))))))

(defun %kill (editor start end)
  "Remove the text from START to END and keep it for a yank."
  (when (< start end)
    (setf (editor-kill editor) (subseq (editor-text editor) start end))
    (%replace editor start end "")))

(defun %forward (text point)
  "Return the index of the character after the one at POINT and those that
combine with it."
  (let ((next (min (length text) (1+ point))))
    (loop while (and (< next (length text)) (not (%wide-p (char text next))))
          do (incf next))
    next))

(defun %backward (text point)
  (let ((previous (max 0 (1- point))))
    (loop while (and (> previous 0) (not (%wide-p (char text previous))))
          do (decf previous))
    previous))

(defun %word-end (text point)
  "Return the index of the end of the token at or after POINT."
  (let ((start (or (position-if-not '%delimiter-p text :start point) (length text))))
    (or (position-if '%delimiter-p text :start start) (length text))))

(defun %token-start (text end)
  "Return the index after the last delimiter of TEXT before END."
  (let ((delimiter (position-if '%delimiter-p text :end end :from-end t)))
    (if delimiter (1+ delimiter) 0)))

(defun %word-start (text point)
  "Return the index of the start of the token at or before POINT."
  (let ((end (position-if-not '%delimiter-p text :end point :from-end t)))
    (if end (%token-start text end) 0)))

(defun %move-line (editor delta)
  "Move the cursor to the same column of the line before, if DELTA is -1, or
after, if it is 1. Return NIL if there is no such line."
  (let* ((text (editor-text editor))
         (point (editor-point editor))
         (start (%line-start text point))
         (end (%line-end text point))
         (column (%column text point)))
    (unless (if (minusp delta) (zerop start) (= end (length text)))
      (let* ((from (if (minusp delta) (%line-start text (1- start)) (1+ end)))
             (to (%line-end text from))
             (i from))
        (loop while (and (< i to) (< (term:string-display-width text :start from :end i) column))
              do (setq i (%forward text i)))
        (setf (editor-point editor) (min i to))
        t))))

(defun %recall (editor delta)
  "Show the earlier input DELTA places from the one shown; the draft comes
after the latest."
  (let* ((history (editor-history editor))
         (count (length history))
         (next (+ (or (editor-index editor) count) delta)))
    (when (<= 0 next count)
      (unless (editor-index editor)
        (setf (editor-draft editor) (editor-text editor)))
      (setf (editor-index editor) (and (< next count) next)
            (editor-text editor) (if (< next count) (aref history next) (editor-draft editor))
            (editor-point editor) (length (editor-text editor))))))

(defun %submit-p (text point)
  "True if Enter with the cursor at POINT runs TEXT instead of starting a line:
if TEXT is blank, is a command, or is complete, and either is one line or
has nothing but blanks after the cursor."
  (let ((first (position-if-not '%whitespace-p text)))
    (or (null first)
        (and (char= (char text first) #\,) (not (find #\Newline text :start first)))
        (and (%complete-p text)
             (or (not (find #\Newline text))
                 (not (find-if-not '%whitespace-p text :start point)))))))

(defun %newline (editor)
  "Start a new line at the cursor, indented for where it is."
  (let ((text (editor-text editor))
        (point (editor-point editor)))
    (%replace editor point point
              (concatenate 'string (string #\Newline)
                           (make-string (%indentation text point) :initial-element #\Space)))))

(defun %indent-line (editor)
  "Indent the line of the cursor for where it is, and put the cursor after
the indentation."
  (let* ((text (editor-text editor))
         (start (%line-start text (editor-point editor)))
         (end (or (position #\Space text :start start :test 'char/=) (length text))))
    (%replace editor start end (make-string (%indentation text start) :initial-element #\Space))))

;;; Completion

(defvar *commands* (make-hash-table :test 'equal)
  "The commands, by their names and aliases.")

(defun %plain-name-p (name)
  "True if the reader gives the symbol name NAME for the same characters."
  (and (plusp (length name))
       (notany (lambda (character)
                 (or (%delimiter-p character) (find character ":|\\#") (lower-case-p character)))
               name)))

(defun %symbol-completions (token)
  "Return the tokens that start with TOKEN and name a symbol that is defined
as something, or the prefix of a package."
  (let* ((colon (position #\: token))
         (qualifier (and colon (subseq token 0 (1+ (position #\: token :from-end t)))))
         (lower (notany 'upper-case-p token))
         (found '()))
    (multiple-value-bind (package prefix external) (%parse-token token)
      (flet ((consider (symbol)
               (let ((name (symbol-name symbol)))
                 (when (and (eql 0 (search prefix name))
                            (%plain-name-p name)
                            (or colon
                                (fboundp symbol)
                                (boundp symbol)
                                (find-class symbol nil)
                                (eq (symbol-package symbol) *package*)))
                   (pushnew (concatenate 'string (or qualifier "")
                                         (if lower (string-downcase name) name))
                            found :test 'string=)))))
        (when package
          (cond (external (do-external-symbols (symbol package) (consider symbol)))
                (t (do-symbols (symbol package) (consider symbol)))))
        (unless colon
          (dolist (package (list-all-packages))
            (dolist (name (cons (package-name package) (package-nicknames package)))
              (when (and (eql 0 (search prefix name)) (%plain-name-p name))
                (pushnew (concatenate 'string (if lower (string-downcase name) name) ":")
                         found :test 'string=)))))))
    (sort found 'string<)))

(defun %complete (editor)
  "Complete the token before the cursor: a command after the comma that starts
the input, else a symbol. Put the longest prefix that the candidates share in
its place, and show them if there are several."
  (let* ((text (editor-text editor))
         (point (editor-point editor))
         (start (%token-start text point))
         (token (subseq text start point))
         (first (position-if-not '%whitespace-p text))
         (candidates (cond ((and first (char= (char text first) #\,) (= start (1+ first)))
                            (sort (loop for name being the hash-keys of *commands*
                                        when (eql 0 (search token name :test 'char-equal))
                                          collect name)
                                  'string<))
                           ((string= token "") '())
                           (t (%symbol-completions token)))))
    (when candidates
      (let ((shared (reduce (lambda (a b) (subseq a 0 (or (mismatch a b) (length a))))
                            candidates)))
        (when (> (length shared) (length token))
          (%replace editor start point shared))
        (when (cdr candidates)
          (setf (editor-message editor) candidates))))))

;;; History search

(defun %search (editor before)
  "Show the latest earlier input before the index BEFORE that holds the string
being searched for, and say so below the input."
  (let* ((history (editor-history editor))
         (query (editor-search editor))
         (match (and (plusp (length query))
                     (position-if (lambda (entry) (search query entry :test 'char-equal))
                                  history :end (min before (length history)) :from-end t))))
    (when match
      (setf (editor-index editor) match
            (editor-text editor) (aref history match)
            (editor-point editor) (length (aref history match))))
    (setf (editor-message editor)
          (list (format nil "search history~:[ (no match)~;~]: ~A"
                        (or match (zerop (length query))) query)))))

(defun %end-search (editor keep)
  "Leave the search, with the input that it found if KEEP, else with the draft."
  (unless keep
    (setf (editor-index editor) nil
          (editor-text editor) (editor-draft editor)
          (editor-point editor) (length (editor-draft editor))))
  (setf (editor-search editor) nil
        (editor-message editor) '()))

(defun %plain-key (editor key more-input-p)
  (let ((text (editor-text editor))
        (point (editor-point editor)))
    (flet ((move (index)
             (setf (editor-point editor) index))
           (ask (request)
             (return-from %plain-key request)))
      (cond
        ((characterp key) (%insert editor (string key)))
        ((consp key) (%insert editor (cdr key)))
        (t (case key
             (:enter (cond ((funcall more-input-p) (%insert editor (string #\Newline)))
                           ((%submit-p text point) (ask ':submit))
                           (t (%newline editor))))
             ((:m-enter :c-o) (%newline editor))
             (:backspace (%replace editor (%backward text point) point ""))
             ((:delete :c-d)
              (when (and (eq key ':c-d) (string= text ""))
                (ask ':eof))
              (%replace editor point (%forward text point) ""))
             ((:left :c-b) (move (%backward text point)))
             ((:right :c-f) (move (%forward text point)))
             ((:up :c-p) (or (%move-line editor -1) (%recall editor -1)))
             ((:down :c-n) (or (%move-line editor 1) (%recall editor 1)))
             ((:m-p :page-up) (%recall editor -1))
             ((:m-n :page-down) (%recall editor 1))
             ((:home :c-a) (move (%line-start text point)))
             ((:end :c-e) (move (%line-end text point)))
             (:m-< (move 0))
             (:m-> (move (length text)))
             ((:c-left :m-b) (move (%word-start text point)))
             ((:c-right :m-f) (move (%word-end text point)))
             ((:m-backspace :c-w) (%kill editor (%word-start text point) point))
             (:m-d (%kill editor point (%word-end text point)))
             (:c-k (let ((end (%line-end text point)))
                     (%kill editor point (if (= end point) (min (length text) (1+ end)) end))))
             (:c-u (%kill editor (%line-start text point) point))
             (:c-y (%insert editor (editor-kill editor)))
             (:tab (cond ((find-if-not '%whitespace-p text
                                       :start (%line-start text point) :end point)
                          (%complete editor))
                         (t (%indent-line editor))))
             (:c-r (setf (editor-draft editor) text
                         (editor-search editor) "")
                   (%search editor (length (editor-history editor))))
             (:c-c (ask ':cancel))
             (:c-l (ask ':clear)))))
      nil)))

(defun %search-key (editor key more-input-p)
  (flet ((query (string)
           (setf (editor-search editor) string)
           (%search editor (length (editor-history editor)))
           nil))
    (cond ((characterp key)
           (query (concatenate 'string (editor-search editor) (string key))))
          (t (case key
               (:c-r (%search editor (or (editor-index editor) 0)) nil)
               (:backspace
                (let ((string (editor-search editor)))
                  (query (subseq string 0 (max 0 (1- (length string)))))))
               ((:c-g :c-c :escape) (%end-search editor nil) nil)
               (:enter (%end-search editor t) nil)
               (otherwise (%end-search editor t)
                          (%plain-key editor key more-input-p)))))))

(defun %edit-key (editor key more-input-p)
  "Do what KEY does to EDITOR. Return NIL, or what the key asks of the caller:
:SUBMIT to run the input, :EOF to end the input, :CANCEL to discard it, or
:CLEAR to clear the screen. MORE-INPUT-P is called for Enter and says whether
more keys are waiting behind it, as in a paste; then Enter starts a line."
  (cond ((editor-search editor) (%search-key editor key more-input-p))
        (t (setf (editor-message editor) '())
           (%plain-key editor key more-input-p))))

;;;; Display
;;;
;;; The rows are laid out here, not wrapped by the terminal, which behaves
;;; differently from one system to another at its right edge; the last column
;;; is never written. The cursor moves only relative to where it is, so the
;;; terminal is never asked for its position.

(defvar *color* nil
  "True if what the loop writes on the terminal is colored.")

(defparameter *styles*
  '((:prompt . "1;36") (:level . "1;31") (:string . "32") (:comment . "2") (:match . "1;35")
    (:note . "2") (:error . "1;31") (:heading . "1"))
  "The parameters of the escape sequence that selects each style. They name
the basic colors, whose shades the terminal chooses.")

(defun %escape (control &optional parameter)
  "Return the control sequence that ends with the string CONTROL, with
PARAMETER, a number or a string, before it if given."
  (format nil "~C[~@[~A~]~A" (code-char 27) parameter control))

(defun %select (style)
  "Return the escape sequence that selects STYLE for what follows it."
  (%escape "m" (cdr (assoc style *styles*))))

(defun %style (style string)
  "Return STRING with the escape sequences that show it in STYLE, if the loop
colors what it writes."
  (cond (*color* (concatenate 'string (%select style) string (%escape "0m")))
        (t string)))

(defun %cells (character)
  "Return the number of cells that CHARACTER takes as %GLYPH shows it."
  (let ((code (char-code character)))
    (cond ((or (< code 32) (<= 127 code 159)) 2)
          (t (term:char-display-width character)))))

(defun %glyph (character)
  "Return the string that shows CHARACTER: ^X for a control character."
  (let ((code (char-code character)))
    (cond ((< code 32) (coerce (list #\^ (code-char (+ code 64))) 'string))
          ((<= 127 code 159) "^?")
          (t (string character)))))

(defun %clip (string width)
  "Return the start of STRING that fits in WIDTH cells."
  (let ((cells 0))
    (dotimes (i (length string) string)
      (incf cells (%cells (char string i)))
      (when (> cells width)
        (return (subseq string 0 i))))))

(defun %note-rows (notes width limit)
  "Return at most LIMIT rows of WIDTH cells that hold the strings NOTES, two
spaces apart."
  (let ((rows '())
        (row nil))
    (dolist (note notes)
      (let ((note (%clip note width)))
        (cond ((null row) (setq row note))
              ((<= (+ (term:string-display-width row) 2 (term:string-display-width note)) width)
               (setq row (concatenate 'string row "  " note)))
              (t (push row rows)
                 (setq row note)))))
    (when row
      (push row rows))
    (setq rows (nreverse rows))
    (when (> (length rows) limit)
      (setq rows (append (subseq rows 0 (max 0 (1- limit))) (and (plusp limit) (list "...")))))
    (mapcar (lambda (row) (%style ':note row)) rows)))

(defun %layout (prompt text point classes matches notes width height top)
  "Lay out an input for a screen WIDTH cells wide with HEIGHT rows to use.
PROMPT is a list of pairs of a style and a string, TEXT the input with the
cursor at POINT, CLASSES what %CLASSES gives TEXT, MATCHES the indices of
parentheses to mark, NOTES strings to show below, and TOP the row that was
first on the screen. Return the rows to show, the row and column of the
cursor among them, and the row that is first now."
  (let* ((rows '())
         (row (make-string-output-stream))
         (count 0)
         (column 0)
         (style nil)
         (cursor-row 0)
         (cursor-column 0)
         (indent (reduce '+ prompt :key (lambda (part) (term:string-display-width (cdr part)))))
         (margin (make-string (if (< indent (- width 8)) indent 0) :initial-element #\Space)))
    (labels ((select (new)
               (unless (eq new style)
                 (when *color*
                   (when style
                     (write-string (%escape "0m") row))
                   (when new
                     (write-string (%select new) row)))
                 (setq style new)))
             (end-row ()
               (select nil)
               (push (get-output-stream-string row) rows)
               (incf count)
               (setq column 0))
             (put (string cells new)
               (when (> (+ column cells) width)
                 (end-row))
               (select new)
               (write-string string row)
               (incf column cells)))
      (dolist (part prompt)
        (put (cdr part) (term:string-display-width (cdr part)) (car part)))
      (dotimes (i (length text))
        (let* ((character (char text i))
               (cells (%cells character))
               (class (aref classes i)))
          (when (= i point)
            (when (and (char/= character #\Newline) (> (+ column cells) width))
              (end-row))
            (setq cursor-row count
                  cursor-column column))
          (cond ((char= character #\Newline)
                 (end-row)
                 (put margin (length margin) nil))
                (t (put (%glyph character) cells
                        (cond ((member i matches) ':match)
                              ((= class 1) ':string)
                              ((= class 2) ':comment)))))))
      (when (= point (length text))
        (setq cursor-row count
              cursor-column column))
      (end-row))
    (let* ((rows (nreverse rows))
           (notes (%note-rows notes width (min 5 (1- height))))
           (room (max 1 (- height (length notes))))
           (top (cond ((<= count room) 0)
                      (t (min (max (min top cursor-row) (- cursor-row room -1))
                              (- count room))))))
      (values (append (subseq rows top (min count (+ top room))) notes)
              (- cursor-row top)
              cursor-column
              top))))

(defun %drawing (rows cursor-row cursor-column drawn)
  "Return the string that draws ROWS over what was drawn before, when the
cursor was left DRAWN rows below the first row, and leaves it at CURSOR-ROW
and CURSOR-COLUMN."
  (with-output-to-string (out)
    (write-string (%escape "?25l") out)
    (when (plusp drawn)
      (write-string (%escape "A" drawn) out))
    (write-char #\Return out)
    (write-string (%escape "J") out)
    (loop for (row . more) on rows
          do (write-string row out)
             (when more
               (write-char #\Return out)
               (write-char #\Newline out)))
    (let ((up (- (length rows) 1 cursor-row)))
      (when (plusp up)
        (write-string (%escape "A" up) out)))
    (write-char #\Return out)
    (when (plusp cursor-column)
      (write-string (%escape "C" cursor-column) out))
    (write-string (%escape "?25h") out)))

;;;; History

(defvar *history* (make-array 0 :adjustable t :fill-pointer 0)
  "The earlier inputs of this session and those read from the history file,
oldest first.")

(defconstant +history-limit+ 1000
  "The number of earlier inputs that a session reads from the history file.")

(defvar *history-file* nil
  "The pathname of the file that this session adds its inputs to, or NIL.")

(defun %history-pathname ()
  "Return the pathname of the history file, or NIL if there is to be none."
  (flet ((directory-of (name)
           (and name (plusp (length name))
                (sys:parse-native-namestring name nil *default-pathname-defaults*
                                             :as-directory t))))
    (let ((name (sys:getenv "MISER_REPL_HISTORY")))
      (cond (name (and (plusp (length name)) (merge-pathnames (sys:parse-native-namestring name))))
            (t (let ((state (cond ((member ':windows *features*)
                                   (directory-of (sys:getenv "LOCALAPPDATA")))
                                  ((directory-of (sys:getenv "XDG_STATE_HOME")))
                                  ((user-homedir-pathname)
                                   (merge-pathnames (make-pathname :directory '(:relative ".local" "state"))
                                                    (user-homedir-pathname))))))
                 (and state
                      (merge-pathnames (make-pathname :directory '(:relative "miser")
                                                      :name "repl-history")
                                       state))))))))

(defun %write-history (entries stream)
  (with-standard-io-syntax
    (loop for entry across entries
          do (prin1 entry stream)
             (terpri stream))))

(defun %load-history (file)
  "Make FILE, a pathname or NIL, the history file, and read it into *HISTORY*:
one string per input, as PRIN1 writes it. Keep the latest +HISTORY-LIMIT+,
and rewrite a file that holds more than twice as many with just those. A
file that cannot be read gives what was read of it."
  (let ((entries (make-array 0 :adjustable t :fill-pointer 0)))
    (when (and file (probe-file file))
      (ignore-errors
       (with-open-file (stream file)
         (with-standard-io-syntax
           (let ((*read-eval* nil))
             (loop
               (let ((entry (read stream nil stream)))
                 (when (eq entry stream)
                   (return))
                 (when (stringp entry)
                   (vector-push-extend entry entries)))))))))
    (let ((excess (- (length entries) +history-limit+)))
      (when (plusp excess)
        (setq entries (make-array +history-limit+ :adjustable t :fill-pointer +history-limit+
                                                  :initial-contents (subseq entries excess)))
        (when (> excess +history-limit+)
          (ignore-errors
           (with-open-file (stream file :direction ':output :if-exists ':supersede)
             (%write-history entries stream))))))
    (setq *history* entries
          *history-file* file)))

(defun %remember (input)
  "Add INPUT to the history, and to its file, unless it is blank or the same
as the input before it. If the file cannot be written, say so and stop
writing to it."
  (unless (or (every '%whitespace-p input)
              (and (plusp (length *history*))
                   (string= input (aref *history* (1- (length *history*))))))
    (vector-push-extend input *history*)
    (when *history-file*
      (handler-case
          (with-open-file (stream (ensure-directories-exist *history-file*)
                                  :direction ':output :if-exists ':append
                                  :if-does-not-exist ':create)
            (%write-history (vector input) stream))
        (error (condition)
          (format t "~&; History is not being saved to ~A: ~A~%"
                  (sys:native-namestring *history-file*) condition)
          (setq *history-file* nil))))))

;;;; The terminal

(defvar *pending-bytes* (make-array 64 :element-type '(unsigned-byte 8) :adjustable t :fill-pointer 0)
  "The bytes read from the terminal that are not yet keys.")

(defvar *pending-keys* '()
  "The keys read from the terminal that no input has used yet: what was typed
or pasted after the end of the last one.")

(defun %write (string)
  (write-string string *standard-output*)
  (finish-output *standard-output*))

(defun %decode-pending (flush)
  "Move the keys that *PENDING-BYTES* encode to the end of *PENDING-KEYS*."
  (let ((bytes *pending-bytes*))
    (multiple-value-bind (keys used) (%decode-keys bytes 0 (fill-pointer bytes) flush)
      (replace bytes bytes :start2 used)
      (decf (fill-pointer bytes) used)
      (setq *pending-keys* (nconc *pending-keys* keys)))))

(defun %receive (buffer timeout)
  "Wait for bytes from the terminal for TIMEOUT seconds, or without limit if
it is NIL, and decode them. Return what MISER-TERM:READ-BYTES says happened."
  (multiple-value-bind (count event) (term:read-bytes buffer :timeout timeout)
    (case event
      (:data (dotimes (i count)
               (vector-push-extend (aref buffer i) *pending-bytes*))
             (%decode-pending nil))
      (:timeout (%decode-pending t)))
    event))

(defun %next-key (buffer)
  "Return the next key from the terminal, :RESIZE if its size changed, or :EOF
at the end of its input. An escape that nothing follows within a twentieth
of a second is the Escape key."
  (loop
    (when *pending-keys*
      (return (pop *pending-keys*)))
    (let ((event (%receive buffer (and (plusp (fill-pointer *pending-bytes*)) 0.05))))
      (when (member event '(:resize :eof))
        (return event)))))

(defun %more-input-p (buffer)
  "True if the terminal already has input behind the key just read."
  (or *pending-keys*
      (progn (%receive buffer 0)
             (or *pending-keys* (plusp (fill-pointer *pending-bytes*))))))

(defun %hint-lambda-list (lambda-list)
  "Show just the parameters a caller supplies. A pair in place of an
&OPTIONAL variable is a pattern, but in &KEY it names the keyword."
  (let ((section nil)
        (items '()))
    (do ((tail lambda-list (cdr tail)))
        ((atom tail)
         (when tail
           ;; The only thing before the dot may have been an &WHOLE binding.
           (push (if items "." "&rest") items)
           (push (string-downcase tail) items)))
      (let ((item (car tail)))
        (case item
          ((&whole &environment) (setq tail (cdr tail)))
          (&aux (return))
          (otherwise
           (cond ((member item lambda-list-keywords) (setq section item))
                 ((and (consp item) (member section '(&optional &key)))
                  (setq item (car item))))
           (push (cond ((and (eq section '&key) (consp item)) (string-downcase (car item)))
                       ((listp item) (%hint-lambda-list item))
                       (t (string-downcase item)))
                 items)))))
    (format nil "(~{~A~^ ~})" (nreverse items))))

(defun %hint (text classes point)
  "Return a string that shows the lambda list of the operator of the form
around POINT, or NIL if there is none or it is not known."
  (let* ((open (%enclosing-paren text classes point))
         (token (and open (%operator text open point)))
         (symbol (and token (%token-symbol token))))
    (multiple-value-bind (lambda-list known)
        (and symbol (fboundp symbol) (ext:function-lambda-list symbol))
      (when known
        (concatenate 'string token " :: " (%hint-lambda-list lambda-list))))))

(defun %redraw (editor prompt drawn decorate)
  "Draw EDITOR's input after PROMPT over what was drawn before and return the
row that the cursor is left in. If DECORATE, mark the parenthesis that
matches the one at the cursor, show the editor's message, or else the lambda
list of the operator at the cursor, below the input, and keep to the height
of the screen. Otherwise draw the whole input, which scrolls the screen if
it is taller: that is how a finished input is left."
  (multiple-value-bind (screen-rows screen-columns) (term:terminal-size)
    (let* ((text (editor-text editor))
           (point (editor-point editor))
           (classes (%classes text))
           (paren (and decorate
                       (cond ((and (> point 0) (= (aref classes (1- point)) 3)
                                   (char= (char text (1- point)) #\)))
                              (1- point))
                             ((and (< point (length text)) (= (aref classes point) 3)
                                   (char= (char text point) #\())
                              point))))
           (match (and paren (%matching-paren text classes paren)))
           (notes (and decorate
                       (or (editor-message editor)
                           (let ((hint (%hint text classes point)))
                             (and hint (list hint)))))))
      (multiple-value-bind (rows row column top)
          (%layout prompt text point classes (and match (list paren match)) notes
                   (max 8 (1- (or screen-columns 80)))
                   (if decorate (max 2 (1- (or screen-rows 24))) most-positive-fixnum)
                   (editor-top editor))
        (setf (editor-top editor) top)
        (%write (%drawing rows row column drawn))
        row))))

(defun %edit (prompt)
  "Read an input from the terminal after PROMPT, a list of pairs of a style and
a string. Return it as a string; :EOF if Ctrl-D ended the input; or :CANCEL
if Ctrl-C discarded it. The terminal is in raw mode meanwhile."
  (let ((editor (%make-editor *history*))
        (buffer (make-array 4096 :element-type '(unsigned-byte 8)))
        (drawn 0)
        (result nil))
    (term:with-raw-mode ()
      (unwind-protect
           (progn
             ;; Bracketed paste: the terminal marks where a paste starts and ends.
             (%write (%escape "?2004h"))
             (loop
               (setq drawn (%redraw editor prompt drawn t))
               (let ((key (%next-key buffer)))
                 (cond ((eq key ':eof) (setq result ':eof))
                       ((eq key ':resize))
                       (t (case (%edit-key editor key (lambda () (%more-input-p buffer)))
                            (:submit (setq result (editor-text editor)))
                            (:eof (setq result ':eof))
                            (:cancel (setq result ':cancel))
                            (:clear (%write (concatenate 'string (%escape "H") (%escape "2J")))
                                    (setq drawn 0))))))
               (when result
                 (return)))
             ;; Leave the input as it is to stay on the screen.
             (setf (editor-point editor) (length (editor-text editor)))
             (%redraw editor prompt drawn nil))
        (%write (format nil "~A~C~C" (%escape "?2004l") #\Return #\Newline))))
    result))

(defun %say (string)
  "Write STRING, which %STYLE may have colored, on the terminal. The escape
sequences of colors are sure to work only in raw mode, where each line must
end with a return as well."
  (cond (*color*
         (term:with-raw-mode ()
           (%write (with-output-to-string (out)
                     (loop for character across string
                           do (when (char= character #\Newline)
                                (write-char #\Return out))
                              (write-char character out))))))
        (t (%write string))))

;;;; Reading an input

(defvar *raw* nil
  "True if the loop edits its input on the terminal in raw mode.")

(defvar *condition* nil
  "The condition that the innermost debugger of the loop is for, or NIL.")

(defvar *restarts* '()
  "The restarts that the innermost debugger offers.")

(defvar *level* 0
  "The number of the innermost debugger's level.")

(defvar *frame-number* 0
  "The number of the frame that the innermost debugger has selected.")

(defun %prompt ()
  "Return the prompt, a list of pairs of a style and a string: the shortest
name of *PACKAGE*, and the debugger's level if there is one."
  (let ((name (package-name *package*)))
    (dolist (nickname (package-nicknames *package*))
      (when (< (length nickname) (length name))
        (setq name nickname)))
    `((:prompt . ,name)
      ,@(and *condition* `((:level . ,(format nil " [~D]" *level*))))
      (:prompt . "> "))))

(defun %read-lines (prompt)
  "Read lines from standard input until they hold a complete input, and return
it, or :EOF at the end of the input. Show PROMPT first if standard input is
interactive."
  (when (interactive-stream-p *standard-input*)
    (%write (format nil "~{~A~}" (mapcar 'cdr prompt))))
  (let ((text nil))
    (loop
      (let ((line (read-line *standard-input* nil nil)))
        (when (null line)
          (return (or text ':eof)))
        (setq line (string-right-trim '(#\Return) line)
              text (if text (concatenate 'string text (string #\Newline) line) line))
        (when (%submit-p text (length text))
          (return text))))))

(defun %read-input ()
  "Return the next input, a string, or :EOF at the end of the input. Collect
garbage first if the loop is about to wait."
  (let ((prompt (%prompt)))
    (cond (*raw*
           (unless *pending-keys*
             (collect-idle-garbage))
           (loop
             (let ((input (%edit prompt)))
               (unless (eq input ':cancel)
                 (when (stringp input)
                   (%remember input))
                 (return input)))))
          (t (unless (listen *standard-input*)
               (collect-idle-garbage))
             (%read-lines prompt)))))

;;;; Commands

(defstruct (command (:constructor %make-command
                        (name aliases function line minimum maximum usage documentation debugger))
                    (:copier nil) (:predicate nil))
  "A comma command: its NAME and ALIASES, strings; the FUNCTION it calls, with
the rest of the LINE as one string if that is true, and otherwise with the
forms there; the MINIMUM and MAXIMUM number of arguments it takes, the latter
NIL for any number; its USAGE, a string that shows its arguments; its
DOCUMENTATION; and whether it works only in the DEBUGGER."
  (name nil :read-only t)
  (aliases nil :read-only t)
  (function nil :read-only t)
  (line nil :read-only t)
  (minimum nil :read-only t)
  (maximum nil :read-only t)
  (usage nil :read-only t)
  (documentation nil :read-only t)
  (debugger nil :read-only t))

(defun %define-command (name aliases function lambda-list line documentation debugger)
  "Define the command NAME, which calls FUNCTION, under its name and ALIASES."
  (let ((required 0)
        (optional 0)
        (rest nil)
        (usage '())
        (state '&required))
    (dolist (parameter lambda-list)
      (cond ((member parameter '(&optional &rest &body)) (setq state parameter))
            ((member parameter lambda-list-keywords) (return))
            (t (let ((name (string (if (consp parameter) (car parameter) parameter))))
                 (case state
                   (&required (incf required) (push name usage))
                   (&optional (incf optional) (push (format nil "[~A]" name) usage))
                   (otherwise (setq rest t) (push (format nil "~A..." name) usage)))))))
    (let ((command (%make-command name aliases function line required
                                  (and (not rest) (+ required optional))
                                  (format nil "~{~A~^ ~}" (nreverse usage))
                                  documentation debugger)))
      (dolist (alias (cons name aliases) name)
        (setf (gethash alias *commands*) command)))))

(defmacro define-command (name-and-options lambda-list &body body)
  "Define a command of the read-eval-print loop: a line that starts with a
comma and the command's name calls a function with LAMBDA-LIST and BODY.

NAME-AND-OPTIONS is the name, a string designator that is used in lowercase,
or a list of it and options. :ALIASES is a list of other names. The forms on
the rest of the line are read and passed to the function unevaluated, unless
:LINE is true: then the rest of the line is its one argument, a string, or
there is no argument if the line has nothing more. With :DEBUGGER true the
command works only in the debugger. A string that starts BODY documents the
command for ,help; its first line should say what it does.

  (miser-repl:define-command (\"hello\" :aliases (\"hi\")) (&optional (name \"world\"))
    \"Greet NAME.\"
    (format t \"Hello, ~A!~%\" name))"
  (destructuring-bind (name &key aliases line debugger)
      (if (listp name-and-options) name-and-options (list name-and-options))
    `(%define-command ,(string-downcase name) ',(mapcar 'string-downcase aliases)
                      (lambda ,lambda-list ,@body) ',lambda-list ,line
                      ,(and (stringp (car body)) (cdr body) (car body)) ,debugger)))

(defun %read-form (text position)
  "Read a form from TEXT at POSITION and return it and the index after it, or
TEXT itself at the end of TEXT. If the reader rejects what is there, report
that and return TEXT and NIL."
  (handler-case (read-from-string text nil text :start position)
    (end-of-file ()
      (format t "~&; The input ends inside a form.~%")
      (values text nil))
    (reader-error (condition)
      (format t "~&; ~A~%" condition)
      (values text nil))))

(defun %read-forms (text)
  "Return the list of the forms in TEXT and true, or NIL as the second value if
the reader rejected one."
  (let ((forms '())
        (position 0))
    (loop
      (multiple-value-bind (form next) (%read-form text position)
        (when (eq form text)
          (return (values (nreverse forms) (and next t))))
        (push form forms)
        (setq position next)))))

(defun %run-command (line)
  "Run the command that LINE, a line of input without its comma, names."
  (let* ((end (or (position-if '%whitespace-p line) (length line)))
         (name (string-downcase (subseq line 0 end)))
         (rest (string-trim '(#\Space #\Tab #\Return) (subseq line end)))
         (command (gethash name *commands*)))
    (cond ((null command)
           (format t "~&; There is no command ,~A. Type ,help for the commands.~%" name))
          ((and (command-debugger command) (null *condition*))
           (format t "~&; ,~A works only in the debugger.~%" name))
          (t (multiple-value-bind (arguments readable)
                 (cond ((command-line command) (values (and (string/= rest "") (list rest)) t))
                       (t (%read-forms rest)))
               (let ((count (length arguments)))
                 (cond ((not readable))
                       ((or (< count (command-minimum command))
                            (and (command-maximum command) (> count (command-maximum command))))
                        (format t "~&; Usage: ,~A ~A~%" name (command-usage command)))
                       (t (apply (command-function command) arguments)))))))))

;;;; Evaluation

(defun %selected-frame ()
  "Return the frame that the debugger has selected, or NIL."
  (and *condition* (first (dbg:compute-backtrace *frame-number* (1+ *frame-number*)))))

(defun %evaluate (form)
  "Evaluate FORM, in the frame that the debugger has selected if that has
lexical variables, print its values, and update the variables of the loop."
  (setq - form)
  (let* ((frame (%selected-frame))
         (values (multiple-value-list
                  (cond ((and frame (dbg:frame-locals frame)) (dbg:eval-in-frame form frame))
                        (t (eval form))))))
    (setq +++ ++ ++ + + form
          /// // // / / values
          *** ** ** * * (car values))
    (dolist (value values)
      (fresh-line)
      (prin1 value))
    (fresh-line)))

(defun %invoke (restart)
  (cond (restart (invoke-restart-interactively restart))
        (t (format t "~&; There is no such restart.~%"))))

(defun %run (text)
  "Run the forms and commands of the input TEXT in order. In the debugger, a
number alone invokes the restart of that number. A form that cannot be read
is reported, and what follows it is not run."
  (let ((position 0)
        (end (length text)))
    (when *condition*
      (multiple-value-bind (number stop) (parse-integer text :junk-allowed t)
        (when (and number (>= number 0) (not (find-if-not '%whitespace-p text :start stop)))
          (return-from %run (%invoke (nth number *restarts*))))))
    (loop
      (setq position (or (position-if-not '%whitespace-p text :start position) end))
      (when (>= position end)
        (return))
      (cond ((char= (char text position) #\,)
             (let ((stop (%line-end text position)))
               (%run-command (subseq text (1+ position) stop))
               (setq position stop)))
            (t (multiple-value-bind (form next) (%read-form text position)
                 (when (eq form text)
                   (return))
                 (%evaluate form)
                 (setq position next)))))))

;;;; The debugger

(defun %show-frames (start end)
  "Print the frames from START to END, innermost first, down to the one that
evaluated the input: the frames below it are the loop's own."
  (loop for frame in (dbg:compute-backtrace start end)
        for index from start
        until (eq (dbg:frame-name frame) '%evaluate)
        do (format t "~&~4D: " index)
           (dbg:print-frame frame *standard-output*)
           (terpri)))

(defun %line-number (file position)
  "Return the number of the line of FILE that holds the byte at POSITION."
  (with-open-file (stream file :element-type '(unsigned-byte 8))
    (let ((line 1))
      (dotimes (i position line)
        (let ((byte (read-byte stream nil nil)))
          (cond ((null byte) (return line))
                ((= byte 10) (incf line))))))))

(defun %show-source (file position)
  "Print the name of the source FILE and the lines around POSITION in it, or
just the two if the file cannot be read."
  (let ((path (and file (ignore-errors (probe-file (merge-pathnames
                                                    (ext:resolve-source-pathname file)))))))
    (cond ((null file) (format t "~&; No source location is known.~%"))
          ((null path) (format t "~&~A at ~D~%" file position))
          (t (let ((line (%line-number path position)))
               (format t "~&~A:~D~%" (sys:native-namestring path) line)
               (with-open-file (stream path)
                 (loop for number from 1 to (+ line 3)
                       for text = (read-line stream nil nil)
                       while text
                       when (>= number (- line 2))
                         do (format t "~:[ ~;>~]~5D  ~A~%" (= number line) number text))))))))

(defun %show-restarts ()
  (loop for restart in *restarts*
        for index from 0
        do (format t "~&~3D: [~A] ~A~%" index (restart-name restart)
                   (handler-case (princ-to-string restart)
                     (error () "?")))))

(defun %show-condition ()
  "Report the debugger's condition: for a stop of STEP or a breakpoint, where
it stopped; otherwise the restarts and the innermost frames too."
  (let* ((condition *condition*)
         (*print-pretty* nil)
         (report (handler-case (princ-to-string condition)
                   (error () (format nil "#<error printing a ~S>" (type-of condition))))))
    ;; After a blank line, since the terminal may have echoed a Ctrl-C.
    (fresh-line)
    (terpri)
    (cond ((typep condition 'dbg:debug-stop)
           (%say (format nil "~A~%" (%style ':heading report)))
           (%show-frames 0 1)
           (let ((frame (%selected-frame)))
             (multiple-value-bind (file position) (and frame (dbg:frame-source-location frame))
               (when file
                 (%show-source file position))))
           (format t "~&; ,step ,next ,out or ,continue goes on.~%"))
          (t (%say (format nil "~A~%  ~A~%"
                           (%style ':error (format nil "~S [level ~D]" (type-of condition) *level*))
                           report))
             (format t "~%Restarts:~%")
             (%show-restarts)
             (format t "~%Backtrace:~%")
             (%show-frames 0 5)
             (format t "~&; A number invokes that restart; ,abort goes back, ,help says more.~%")))))

(defun %step ()
  "Read an input and run it, in this debugger if it signals an error. Return
:EOF at the end of the input."
  (run-pending-finalizers)
  (fresh-line)
  (let ((input (%read-input)))
    (cond ((eq input ':eof) ':eof)
          (t (let ((ext:*invoke-debugger-hook* '%debug))
               (%run input))
             nil))))

(defvar *output* nil
  "The stream that the loop writes to: the standard output of its caller.")

(defvar *input* nil
  "The stream that the loop reads from when it does not edit its input.")

(defun %debug (condition hook)
  "Debug CONDITION, as the value of MISER-EXT:*INVOKE-DEBUGGER-HOOK*: report it,
and read and run inputs at a new debug level until one of them transfers
control. The inputs read from and write to the streams of the loop, whatever
the program that signaled CONDITION had bound. The end of the input returns
to the level before on a terminal, and otherwise exits with status 1."
  (declare (ignore hook))
  (let ((*standard-output* *output*)
        (*standard-input* *input*))
    (call-with-debug-level
     (lambda (level)
       (let ((*condition* condition)
             (*restarts* (compute-restarts condition))
             (*level* level)
             (*frame-number* 0))
         (%show-condition)
         (loop
           (with-simple-restart (abort "Return to debug level ~D." level)
             (when (eq (%step) ':eof)
               (unless *raw*
                 (format t "~&; End of input in the debugger.~%")
                 (sys:exit :code 1))
               (%invoke (find 'abort *restarts* :key 'restart-name))))))))))

;;;; The loop

(defun %editing-p ()
  "True if the loop can edit its input: standard input and output are a
terminal, and it is not one that the environment calls dumb."
  (and (term:terminal-p *standard-input*)
       (term:terminal-p *standard-output*)
       (not (equal (sys:getenv "TERM") "dumb"))))

(defun repl ()
  "Read forms and commands from standard input, evaluate them, and print their
values on standard output, until the end of the input, and return NIL. On a
terminal, edit the input, keep a history, and color the prompt; see the
documentation of the package MISER-REPL. An error enters this loop's
debugger, which leaves an ABORT restart to return here."
  (let* ((*raw* (%editing-p))
         (*color* (and *raw* (member (sys:getenv "NO_COLOR") '(nil "") :test 'equal) t))
         (*output* *standard-output*)
         (*input* *standard-input*)
         (*history* *history*)
         (*history-file* nil)
         (*condition* nil)
         (*restarts* '())
         ;; The inputs are not from the file that is loading, if one called this.
         (*source-file* nil)
         (*source-position* nil)
         (*source-positions* nil)
         (*source-stream* nil))
    (%load-history (and *raw* (%history-pathname)))
    (loop
      (with-simple-restart (abort "Return to the REPL.")
        (when (eq (catch '%top (%step)) ':eof)
          (return))))
    (fresh-line)
    nil))

(defun install ()
  "Make REPL the read-eval-print loop of interactive sessions, by setting
MISER-EXT:*REPL-FUNCTION*, and return T. A world saved afterwards keeps it."
  (setq ext:*repl-function* 'repl)
  t)

;;;; The commands

(defun %word (line)
  "Return the name that LINE gives: a string as the reader reads it, or the
line without a colon or #: before it."
  (cond ((char= (char line 0) #\") (read-from-string line))
        (t (string-left-trim "#:" line))))

(define-command ("help" :aliases ("h" "?") :line t) (&optional name)
  "Show the commands, or what the command NAME does."
  (let ((command (and name (gethash (string-downcase (string-left-trim "," name)) *commands*))))
    (cond (command
           (format t "~&,~A ~A~@[  (also ~{,~A~^ ~})~]~%~@[~A~%~]"
                   (command-name command) (command-usage command) (command-aliases command)
                   (command-documentation command)))
          (name (format t "~&; There is no command ~A.~%" name))
          (t (let ((commands (sort (remove-duplicates
                                    (loop for command being the hash-values of *commands*
                                          collect command))
                                   'string< :key 'command-name)))
               (dolist (debugger '(nil t))
                 (format t "~&~:[Commands:~;In the debugger:~]~%" debugger)
                 (dolist (command commands)
                   (when (eq debugger (command-debugger command))
                     (let ((text (or (command-documentation command) "")))
                       (format t "  ,~22A ~A~%"
                               (format nil "~A ~A" (command-name command) (command-usage command))
                               (subseq text 0 (position #\Newline text)))))))
               (format t "~&A form is evaluated. In the debugger, a number invokes that restart.~%"))))))

(define-command ("quit" :aliases ("q" "exit")) (&optional (code 0))
  "Exit Miser with the status CODE, or 0."
  (sys:exit :code code))

(define-command ("package" :aliases ("in" "p") :line t) (&optional name)
  "Make the package NAME the current package, or show the current one."
  (let ((package (and name (find-package (%fold (%word name))))))
    (cond (package (setq *package* package))
          (name (format t "~&; There is no package ~A.~%" name))
          (t (format t "~&~A~%" (package-name *package*))))))

(define-command ("cd" :line t) (&optional directory)
  "Make DIRECTORY the current directory, or the home directory."
  (let ((target (cond ((null directory) (user-homedir-pathname))
                      ((char= (char directory 0) #\~)
                       (merge-pathnames (sys:parse-native-namestring
                                         (string-left-trim "/\\" (subseq directory 1)) nil
                                         *default-pathname-defaults* :as-directory t)
                                        (user-homedir-pathname)))
                      (t (sys:parse-native-namestring directory nil *default-pathname-defaults*
                                                      :as-directory t)))))
    (setf (sys:current-directory) target)
    (setq *default-pathname-defaults* (sys:current-directory))
    (format t "~&~A~%" (sys:native-namestring *default-pathname-defaults*))))

(define-command "pwd" ()
  "Show the current directory."
  (format t "~&~A~%" (sys:native-namestring (sys:current-directory))))

(define-command ("load" :line t) (file)
  "Load FILE, a source file or a tape."
  (load (sys:parse-native-namestring file)))

(define-command ("require" :line t) (module)
  "Load the module MODULE unless it is loaded."
  (require (%word module)))

(define-command ("describe" :aliases ("d")) (form)
  "Describe FORM if it is a symbol, or else its value."
  (describe (if (symbolp form) form (eval form))))

(define-command ("apropos" :line t) (string)
  "Show the symbols whose names contain STRING."
  (apropos (%word string)))

(define-command ("macroexpand" :aliases ("mx")) (form)
  "Show what FORM expands to: one step of macro expansion."
  (write (macroexpand-1 form) :pretty t)
  (terpri))

(define-command "time" (form)
  "Evaluate FORM and show how long it took."
  (%evaluate `(time ,form)))

(define-command "source" (&optional (name nil name-p))
  "Show where NAME is defined, or in the debugger, where the selected frame is."
  (multiple-value-bind (file position)
      (cond (name-p (ignore-errors (ext:definition-source name)))
            ((%selected-frame) (dbg:frame-source-location (%selected-frame))))
    (cond ((or name-p *condition*) (%show-source file position))
          (t (format t "~&; Usage: ,source NAME~%")))))

(define-command "history" (&optional (count 20))
  "Show the last COUNT inputs, or 20."
  (let ((start (max 0 (- (length *history*) count))))
    (loop for index from start below (length *history*)
          do (format t "~&~4D  ~A~%" (1+ index)
                     (substitute #\Space #\Newline (aref *history* index))))))

(define-command ("backtrace" :aliases ("bt") :debugger t) (&optional (count 20))
  "Show the innermost COUNT frames of the stack, or 20."
  (%show-frames 0 count))

(defun %select-frame (number)
  (cond ((and (integerp number) (>= number 0) (dbg:compute-backtrace number (1+ number)))
         (setq *frame-number* number)
         (%show-frames number (1+ number)))
        (t (format t "~&; There is no frame ~A.~%" number))))

(define-command ("frame" :aliases ("f") :debugger t) (&optional (number *frame-number*))
  "Select frame NUMBER, or show the selected one."
  (%select-frame number))

(define-command ("up" :aliases ("u") :debugger t) ()
  "Select the caller of the selected frame."
  (%select-frame (1+ *frame-number*)))

(define-command ("down" :debugger t) ()
  "Select the frame that the selected frame called."
  (%select-frame (1- *frame-number*)))

(define-command ("locals" :aliases ("l") :debugger t) ()
  "Show the lexical variables of the selected frame, compiled with DEBUG 3."
  (let ((locals (dbg:frame-locals (%selected-frame)))
        (*print-circle* t)
        (*print-length* (or *print-length* 8))
        (*print-level* (or *print-level* 4)))
    (unless locals
      (format t "~&; No lexical variables are available.~%"))
    (dolist (local locals)
      (format t "~&~S = ~S~%" (getf local ':name) (getf local ':value)))))

(define-command ("return" :debugger t) (form)
  "Return the values of FORM from the selected frame."
  (dbg:return-from-frame (%selected-frame) form))

(define-command ("restart-frame" :debugger t) ()
  "Call the function of the selected frame again with its arguments."
  (dbg:restart-frame (%selected-frame)))

(define-command ("break-on-return" :debugger t) ()
  "Stop just before the selected frame returns."
  (dbg:break-on-return (%selected-frame)))

(define-command ("restarts" :aliases ("r") :debugger t) ()
  "Show the restarts."
  (%show-restarts))

(define-command ("error" :aliases ("e") :debugger t) ()
  "Show the condition again."
  (%show-condition))

(defun %invoke-named (name)
  (%invoke (find name *restarts* :key 'restart-name)))

(define-command ("abort" :aliases ("a") :debugger t) ()
  "Return to the level before this one."
  (%invoke-named 'abort))

(define-command ("continue" :aliases ("c") :debugger t) ()
  "Invoke the CONTINUE restart."
  (%invoke-named 'continue))

(define-command ("top" :debugger t) ()
  "Leave every debugger and return to the loop."
  (throw '%top nil))

(define-command ("step" :aliases ("s") :debugger t) ()
  "During STEP, stop at the next expression, inside a call if there is one."
  (%invoke-named 'dbg:step-into))

(define-command ("next" :aliases ("n") :debugger t) ()
  "During STEP, stop at the next expression of this function."
  (%invoke-named 'dbg:step-next))

(define-command ("out" :aliases ("o") :debugger t) ()
  "During STEP, stop when this function has returned."
  (%invoke-named 'dbg:step-out))

(ext:lock-package "MISER-REPL")
(provide "miser-repl")
(provide "MISER-REPL")
