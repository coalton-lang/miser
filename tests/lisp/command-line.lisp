(defpackage #:miser-internal/tests/lisp/command-line
  (:use #:cl #:miser-internal/tests/lisp/harness)
  (:import-from #:miser-internal/kernel/primitives #:%primitive)
  (:import-from #:miser-internal/pathnames/pathnames #:native-namestring)
  (:local-nicknames (#:exe #:miser-exe)
                    (#:sys #:miser-sys))
  (:documentation
   "Tests of the command line on a world saved with the default toplevel in
build/lisp-test-cli/. Each program runs through the system's shell, with
the environment variable MISER_PRELOAD set, possibly to nothing, so that the
environment the tests run in does not matter."))

(in-package #:miser-internal/tests/lisp/command-line)

(defparameter *directory* "build/lisp-test-cli/")

(defun %file (name)
  "Return the absolute pathname of the file NAME in the test directory."
  (merge-pathnames (merge-pathnames name *directory*)))

(defun %native (name)
  (native-namestring (%file name)))

(defun %write-file (name &rest lines)
  "Write LINES to the file NAME in the test directory, and return its native
namestring."
  (with-open-file (stream (ensure-directories-exist (%file name))
                          :direction ':output :if-exists ':supersede)
    (dolist (line lines)
      (write-line line stream)))
  (%native name))

(defun %compile (source output)
  "Compile the file SOURCE in the test directory to the tape OUTPUT there, and
return OUTPUT's native namestring."
  (let ((*compile-verbose* nil)
        (*compile-print* nil))
    (compile-file (%file source) :output-file (%file output)))
  (%native output))

(defun %quote (argument)
  "Return ARGUMENT, which holds no quotes, quoted for the system's shell."
  (cond ((member ':windows *features*) (format nil "\"~A\"" argument))
        (t (format nil "'~A'" argument))))

(defun %spawn (program &key (preload "") (input "") directory)
  "Run PROGRAM, a list of the program's name and its arguments, through the
system's shell, with MISER_PRELOAD set to the string PRELOAD, in the directory
DIRECTORY, a native namestring, or the current one, with the string INPUT as
its standard input. Return its exit status, and its output and error output,
without carriage returns."
  (let* ((command (format nil (cond ((member ':windows *features*)
                                     "set \"MISER_PRELOAD=~A\"&& ~{~A~^ ~}")
                                    (t "MISER_PRELOAD='~A' exec ~{~A~^ ~}"))
                          preload (mapcar '%quote program)))
         (process (sys:run-program command :directory directory :input ':stream
                                           :output ':stream :error ':output :wait nil))
         (in (sys:process-input process))
         (out (sys:process-output process)))
    (write-string input in)
    (close in)
    (let ((output (with-output-to-string (stream)
                    (loop
                      (multiple-value-bind (line missing-newline-p) (read-line out nil nil)
                        (unless line
                          (return))
                        (write-string (string-right-trim '(#\Return) line) stream)
                        (unless missing-newline-p
                          (terpri stream)))))))
      (close out)
      (values (sys:process-wait process) output))))

(defvar *world* nil
  "The native namestring of the world saved with the default toplevel.")

(defun %world ()
  (or *world*
      (setq *world* (native-namestring (exe:save-the-world (%file "default"))))))

(defun %miser (arguments &rest options)
  "Run the default world on a new VM with the strings ARGUMENTS, as %SPAWN does
with OPTIONS, and return its exit status and output."
  (apply '%spawn (list* (%primitive 'os-executable-path) (%world) arguments) options))

(defun %own-toplevel ()
  "The toplevel of a saved world: print the program's arguments, and exit with
status 7."
  (prin1 (sys:program-arguments))
  (sys:exit :code 7))

(deftest files-run-by-their-contents
  ;; A source file without a type, with a #! line; a tape and a world, both of
  ;; type lisp. Everything after FILE is the program's.
  (let ((script (%write-file "script" "#!/usr/bin/env miser"
                             "(princ :script)"
                             "(prin1 (miser-sys:program-arguments))"))
        (tape (progn (%write-file "tape-source.lisp" "(princ :tape)")
                     (%compile "tape-source.lisp" "compiled.lisp")))
        (world (native-namestring (exe:save-the-world (%file "world.lisp")
                                                      :toplevel '%own-toplevel))))
    (check (equal (multiple-value-list (%miser (list script "x" "-e" "--")))
                  '(0 "SCRIPT(\"x\" \"-e\" \"--\")")))
    (check (equal (multiple-value-list (%miser (list tape))) '(0 "TAPE")))
    (check (equal (multiple-value-list (%miser (list world "a" "b"))) '(7 "(\"a\" \"b\")")))))

(deftest exit-statuses
  (let ((failing (%write-file "failing.lisp" "(car 1)")))
    (check (eql (%miser (list "-e" "(miser-sys:exit :code 3)")) 3))
    (check (eql (%miser (list "-e" "(car 1)")) 1))
    (check (eql (%miser (list failing)) 1))
    (check (eql (%miser (list (%native "missing.lisp"))) 1))
    (check (eql (%miser (list "--bogus")) 1))
    (check (eql (%miser (list "-e")) 1))
    (check (eql (%miser (list "-e" "(princ 1)")) 0))))

(deftest options-run-in-order
  ;; -e and -l run in order, then FILE, then, with -i, the REPL, which reads
  ;; standard input and prints values without prompting.
  (let ((load (%write-file "two.lisp" "(princ 2)"))
        (file (%write-file "four.lisp" "(princ 4)")))
    (check (equal (multiple-value-list
                   (%miser (list "-e" "(princ 1)" "-l" load "--eval" "(princ 3)" file)))
                  '(0 "1234")))
    (check (equal (multiple-value-list
                   (%miser (list "-e" "(princ 1)" "--load" load "-i" "-e" "(princ 3)" file)
                           :input (format nil "(princ 5)~%")))
                  (list 0 (format nil "12345~%5~%"))))
    (check (equal (multiple-value-list (%miser '() :input (format nil "(+ 1 2)~%(values)~%")))
                  (list 0 (format nil "3~%"))))))

(deftest program-arguments
  ;; Without FILE, the program has no arguments; -- ends the options, for a
  ;; FILE whose name starts with -.
  (%write-file "-dash.lisp" "(prin1 (miser-sys:program-arguments))")
  (check (equal (nth-value 1 (%miser (list "-e" "(prin1 (miser-sys:program-arguments))")))
                "NIL"))
  (check (equal (nth-value 1 (%miser (list "--" "-dash.lisp" "-i")
                                     :directory (native-namestring (%file ""))))
                "(\"-i\")")))

(deftest repl-function-replaces-the-repl
  ;; An interactive session calls *REPL-FUNCTION* after the options, in place
  ;; of the REPL, which would evaluate the input; it ends when that returns.
  (check (equal (multiple-value-list
                 (%miser (list "-e" "(setq miser-ext:*repl-function* (lambda () (princ (read-line))))"
                               "-i" "-e" "(princ 1)")
                         :input (format nil "(princ 5)~%(princ 6)~%")))
                '(0 "1(princ 5)"))))

(deftest preloading-only-for-the-repl
  ;; MISER_PRELOAD is loaded first when the REPL is to run: without FILE, -e,
  ;; or -l, or with -i. A FILE, -e or -l without -i, and a world with its own
  ;; toplevel never load it. A missing file is only warned about.
  (let ((preload (%write-file "preload.lisp" "(princ :zebra)"))
        (load (%write-file "yak.lisp" "(princ :yak)"))
        (input (format nil "(princ :xerus)~%")))
    (flet ((output (arguments &rest options)
             (nth-value 1 (apply '%miser arguments :preload preload options)))
           (before (first second text)
             (let ((first (search first text))
                   (second (search second text)))
               (and first second (< first second)))))
      (check (before "ZEBRA" "XERUS" (output '() :input input)))
      (check (before "ZEBRA" "YAK" (output (list "-i" "-l" load) :input input)))
      (check (not (search "ZEBRA" (output (list "-l" load)))))
      (check (not (search "ZEBRA" (output (list "-e" "(princ 1)")))))
      (check (not (search "ZEBRA" (output (list load)))))
      (check (equal (nth-value 1 (%spawn (list (%primitive 'os-executable-path)
                                               (%native "world.lisp"))
                                         :preload preload))
                    "NIL")))
    (multiple-value-bind (status output)
        (%miser '() :preload (%native "missing.lisp") :input input)
      (check (eql status 0))
      (check (search "XERUS" output))))
  (delete-file (%world))
  (delete-file (%file "world.lisp")))
