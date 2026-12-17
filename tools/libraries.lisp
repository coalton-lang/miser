(defpackage #:miser-internal/tools/libraries
  (:use #:cl)
  (:documentation
   "Load Common Lisp libraries on Miser. Run make test-libraries, or:

  sbcl --script tools/libraries.lisp
  build/miser tools/libraries.lisp [SYSTEM...]

SBCL fetches pinned sources into build/libraries/ and applies the ports in
tests/bench/deps/ to separate copies. Pass asdf to prepare only ASDF or
slime to prepare just the Emacs client and its Swank server.
Miser checks the ports against their patches and loads the named systems,
or all of *SYSTEMS*, through ASDF. A stale port or failed load exits with
status 1."))

(in-package #:miser-internal/tools/libraries)

(defparameter *repositories*
  '(("alexandria" "public domain")
    ("split-sequence" "MIT")
    ("trivial-features" "MIT")
    ("trivial-gray-streams" "MIT")
    ("babel" "MIT")
    ("cffi" "MIT")
    ("cl-ppcre" "BSD")
    ("closer-mop" "MIT")
    ("acclimation" "BSD")
    ("concrete-syntax-tree" "BSD")
    ("eclector" "BSD")
    ("trivial-indent" "zlib")
    ("documentation-utils" "zlib")
    ("float-features" "zlib")
    ("global-vars" "MIT")
    ("mgl-pax" "MIT")
    ("named-readtables" "BSD")
    ("trivial-backtrace" "MIT")
    ("trivial-garbage" "public domain")
    ("bordeaux-threads" "MIT")
    ("flexi-streams" "BSD")
    ("chipz" "BSD")
    ("chunga" "BSD")
    ("cl-base64" "BSD")
    ("cl-utilities" "public domain")
    ("idna" "MIT")
    ("local-time" "MIT")
    ("proc-parse" "MIT")
    ("quri" "BSD-3-Clause")
    ("xsubseq" "BSD-2-Clause")
    ("smart-buffer" "BSD-3-Clause")
    ("fast-http" "MIT")
    ("cl-cookie" "BSD-2-Clause")
    ("trivial-mimes" "zlib")
    ("winhttp" "MIT")
    ("cl-plus-ssl" "MIT")
    ("ironclad" "BSD-3-Clause")
    ("static-vectors" "MIT")
    ("fast-io" "MIT")
    ("dexador" "MIT")
    ("introspect-environment" "WTFPL")
    ("iterate" "MIT")
    ("lisp-namespace" "LLGPL")
    ("parse-declarations" "MIT")
    ("parse-number" "BSD")
    ("string-case" "BSD")
    ("trivial-cltl2" "LLGPL")
    ("trivial-file-size" "MIT")
    ("trivial-macroexpand-all" "MIT")
    ("type-i" "LLGPL")
    ("trivia" "LLGPL")
    ("serapeum" "MIT")
    ("with-user-abort" "BSD-3-Clause")
    ("usocket" "MIT")
    ("slime" "GPL-2.0-or-later (Emacs client), public domain (Swank)")
    ("computable-reals" "BSD")
    ("coalton" "MIT"))
  "The libraries to fetch into build/libraries/, as (directory licence) lists.
The source URLs and commits are shared with the benchmark suite.")

(defparameter *systems*
  '("alexandria" "split-sequence" "trivial-features" "trivial-gray-streams" "babel" "cffi"
    "cl-ppcre" "closer-mop" "acclimation" "concrete-syntax-tree" "eclector"
    "eclector-concrete-syntax-tree" "trivial-indent" "documentation-utils" "float-features"
    "global-vars" "mgl-pax-bootstrap" "named-readtables" "trivial-backtrace"
    "trivial-garbage" "bordeaux-threads" "flexi-streams" "ironclad" "static-vectors"
    "fast-io" "serapeum" "with-user-abort" "usocket"
    #+(and miser unix miser-ffi-full) "cl+ssl"
    #+(or windows (and miser unix miser-ffi-full)) "dexador"
    "swank" "coalton-compiler")
  "The systems to load by default, in order: the de facto standard libraries
first, then what Coalton's compiler needs.")

(defparameter *root*
  (cond (*load-truename*
         (make-pathname :directory (butlast (pathname-directory *load-truename*))
                        :name nil :type nil :version nil :defaults *load-truename*))
        (t *default-pathname-defaults*))
  "The root of the Miser source tree: the parent of this file's directory, or
the current directory if that is not known.")

(defun %libraries ()
  "Return the directory that the libraries are fetched into."
  (merge-pathnames "build/libraries/" *root*))

(defun %library-directory (name)
  (merge-pathnames (concatenate 'string name "/") (%libraries)))

(defun %ported-asdf ()
  (merge-pathnames "miser-asdf/asdf.lisp" (%libraries)))

(defun %system-symbol (name)
  "Return the symbol NAME of MISER-SYS, or of SB-EXT in SBCL."
  (find-symbol name (or (find-package "MISER-SYS") (find-package "SB-EXT"))))

(defun %arguments ()
  "Return the command-line arguments that follow the name of this file."
  (let ((package (find-package "MISER-SYS")))
    (cond (package (funcall (find-symbol "PROGRAM-ARGUMENTS" package)))
          (t (let* ((arguments (symbol-value (%system-symbol "*POSIX-ARGV*")))
                    (tail (member-if (lambda (argument) (search "libraries.lisp" argument))
                                     arguments)))
               (cond (tail (cdr tail))
                     (t (cdr arguments))))))))

;;;; Loading

(defvar *loaded* '()
  "The names of the systems that loaded, latest first.")

(defvar *failed* '()
  "The names of the systems that failed to load, or that need one that did.")

(defun %fail (name reason)
  "Record and report that the system NAME failed for REASON, and return NIL."
  (push name *failed*)
  (format t "~&~A: FAILED, ~A~%" name reason)
  nil)

(defun %message (condition)
  "Return the report of CONDITION on one line."
  (let ((text (handler-case (princ-to-string condition)
                (error () "(the condition cannot be printed)"))))
    (substitute #\Space #\Newline (subseq text 0 (min (length text) 500)))))

(defun %call-asdf (name &rest arguments)
  "Call the function NAME of ASDF, which is loaded after this file is read."
  (apply (find-symbol name "ASDF") arguments))

(defun %patch-pathname (name)
  "Return the pathname of the Miser port shared with the benchmark suite."
  (merge-pathnames (format nil "tests/bench/deps/~A/miser.patch" name) *root*))

(defun %patch (name)
  "Return the patch that ports NAME to Miser, or NIL if it needs none."
  (probe-file (%patch-pathname name)))

(defun %copy-directory (name)
  "Return the directory of the patched copy of the library NAME."
  (merge-pathnames (format nil "miser-~A/" name) (%libraries)))

(defun %source-directory (name)
  "Return the directory that ASDF finds the library NAME in: its patched copy if
it has a patch, or else its checkout, which stays as upstream has it."
  (cond ((%patch name) (%copy-directory name))
        (t (%library-directory name))))

(defun %ports ()
  "Return the ports that the SBCL step makes, as (PATCH . RECORD): each patch,
of ASDF or of a library, and the copy of it that the port records."
  (cons (cons (%patch-pathname "asdf")
              (merge-pathnames "miser-asdf/port.patch" (%libraries)))
        (loop for (name) in *repositories*
              for patch = (%patch name)
              when patch
                collect (cons patch (merge-pathnames "port.patch" (%copy-directory name))))))

(defun %file-text (file)
  "Return the text of FILE, or NIL if it does not exist."
  (with-open-file (in file :if-does-not-exist nil)
    (when in
      (let ((text (make-string (file-length in))))
        (subseq text 0 (read-sequence text in))))))

(defun %stale-ports ()
  "Return the patches whose ports are missing or were made from another version
of the patch."
  (loop for (patch . record) in (%ports)
        unless (equal (%file-text patch) (%file-text record))
          collect patch))

(defun %initialize-asdf (names)
  "Load the pinned ASDF, make it find the libraries NAMES, and keep their tapes in
a build cache."
  (load (%ported-asdf) :print nil)
  (%call-asdf "INITIALIZE-SOURCE-REGISTRY"
              `(:source-registry
                ,@(mapcar (lambda (name) (list ':directory (%source-directory name))) names)
                :ignore-inherited-configuration))
  (%call-asdf "INITIALIZE-OUTPUT-TRANSLATIONS"
              `(:output-translations
                (,(namestring (%libraries))
                 (,(namestring (merge-pathnames "tape/" (%libraries))) :implementation))
                :ignore-inherited-configuration)))

(defun %asdf-load (name)
  "Load the system NAME with ASDF, report, and return true if it loaded. If it
failed, show the file being compiled or loaded and the stack when the error
that stopped it was signaled."
  (let ((start (get-internal-real-time))
        (last nil))
    (handler-case
        (handler-bind ((serious-condition
                         (lambda (condition)
                           (setq last (list condition (or *compile-file-truename* *load-truename*)
                                            (with-output-to-string (out)
                                              (funcall (find-symbol "BACKTRACE" "MISER-EXT")
                                                       :count 30 :stream out)))))))
          (%call-asdf "LOAD-SYSTEM" name :verbose nil))
      (serious-condition (condition)
        (destructuring-bind (&optional signaled file backtrace) last
          (when (eq signaled condition)
            (write-string backtrace))
          (return-from %asdf-load
            (%fail name (format nil "~@[in ~A, ~]~S: ~A"
                                (and (eq signaled condition) file
                                     (enough-namestring file (%libraries)))
                                (type-of condition) (%message condition)))))))
    (push name *loaded*)
    (format t "~&~A: loaded in ~,1F s~%" name
            (/ (- (get-internal-real-time) start) internal-time-units-per-second))
    t))

(defun %load-systems (names)
  "Load the systems NAMES with ASDF, which finds every library, report, and
return the exit status."
  (let ((stale (%stale-ports)))
    (when stale
      (format *error-output* "~&The ports made from ~{~A~^, ~} are missing or out of date; ~
                              run sbcl --script tools/libraries.lisp first.~%"
              (mapcar (lambda (patch) (enough-namestring patch *root*)) stale))
      (return-from %load-systems 1)))
  (%initialize-asdf (mapcar 'first *repositories*))
  (dolist (name names)
    (%asdf-load name))
  (format t "~&~D systems loaded, ~D failed.~%" (length *loaded*) (length *failed*))
  (cond (*failed* 1)
        (t 0)))

;;;; Fetching, in SBCL

(defun %run (program arguments &optional output (error *error-output*))
  (let ((process (funcall (find-symbol "RUN-PROGRAM" "SB-EXT") program arguments
                          :search t :output output :error error)))
    (eql 0 (funcall (find-symbol "PROCESS-EXIT-CODE" "SB-EXT") process))))

(defun %git (&rest arguments)
  (%run "git" arguments))

(defun %pin (name &optional (file "source.txt"))
  "Read the source and Git object ID on the first line of a dependency pin."
  (let ((path (merge-pathnames (format nil "tests/bench/deps/~A/~A" name file) *root*)))
    (with-open-file (stream path)
      (let* ((line (read-line stream))
             (space (position #\Space line))
             (hash (and space (subseq line (1+ space)))))
        (unless (and space (plusp space) (= 40 (length hash))
                     (every (lambda (c) (digit-char-p c 16)) hash))
          (error "Invalid dependency pin in ~A." path))
        (list (subseq line 0 space) hash)))))

(defun %fetch (&optional (repositories *repositories*))
  "Clone each library of REPOSITORIES into build/libraries/ unless it is
there, and check out its pinned commit."
  (ensure-directories-exist (%libraries))
  (loop for (name) in repositories do
    (destructuring-bind (url commit) (%pin name)
      (let ((directory (namestring (%library-directory name))))
        (unless (probe-file directory)
          (format t "~&; Fetching ~A~%" name)
          (%git "clone" "--quiet" url directory))
        (unless (or (%git "-C" directory "checkout" "--quiet" commit)
                    (and (%git "-C" directory "fetch" "--quiet" "origin")
                         (%git "-C" directory "checkout" "--quiet" commit)))
          (error "Cannot check out ~A of ~A." commit name))))))

(defun %prepare-asdf ()
  "Fetch the Expat-licensed ASDF 3.3.7 release and port a verified copy."
  (let* ((pin (%pin "asdf" "release.txt"))
         (file (first pin))
         (release (merge-pathnames file (%libraries)))
         (url (concatenate 'string "https://asdf.common-lisp.dev/archives/" file))
         (cached (probe-file release))
         (copy (ensure-directories-exist (%ported-asdf))))
    (unless cached
      (format t "~&; Fetching ~A~%" url)
      (unless (%run "curl" (list "--fail" "--location" "--silent" "--show-error"
                                "--output" (namestring copy) url))
        (error "Cannot fetch ~A." url)))
    (let* ((source (or cached copy))
           (hash (with-output-to-string (stream)
                   (unless (%run "git" (list "hash-object" "--no-filters" (namestring source)) stream)
                     (error "Cannot hash ~A." source)))))
      (unless (string= (second pin)
                       (string-right-trim '(#\Return #\Newline) hash))
        (error "~A does not match the pinned ASDF 3.3.7 release." source)))
    (unless cached (rename-file copy release))
    (require "asdf")
    (funcall (find-symbol "COPY-FILE" "UIOP") release copy)
    (unless (%git "-C" (namestring *root*) "apply" "--directory=build/libraries/miser-asdf"
                  (namestring (%patch-pathname "asdf")))
      (error "Cannot apply the Miser port to ~A." copy))))

(defun %prepared-p (copy commit patch)
  "True if the library copy COPY is at COMMIT with PATCH applied. Preparing it
again would only make ASDF recompile it and everything that depends on it.
Edits made to the copy since, as when authoring its patch, are kept; remove
the copy to discard them."
  (and (probe-file copy)
       (string= commit (string-right-trim '(#\Return #\Newline)
                                          (with-output-to-string (out)
                                            (%run "git" (list "-C" copy "rev-parse" "HEAD") out nil))))
       (%run "git" (list "-C" copy "apply" "--reverse" "--check" (namestring patch)) nil nil)))

(defun %prepare-copies ()
  "Bring the copy of each library that has a Miser patch to its
pinned commit, as upstream has it, and apply the patch to it, unless that is
how the copy already is."
  (loop for (name) in *repositories*
        for patch = (%patch name)
        when patch do
          (let ((commit (second (%pin name)))
                (copy (namestring (%copy-directory name))))
            (unless (%prepared-p copy commit patch)
              (unless (and (or (probe-file copy)
                               (%git "clone" "--quiet" "--no-checkout"
                                     (namestring (%library-directory name)) copy))
                           (%git "-C" copy "fetch" "--quiet" "origin")
                           (%git "-C" copy "checkout" "--quiet" "--force" commit)
                           (%git "-C" copy "clean" "--quiet" "-fdx")
                           (%git "-C" copy "apply" (namestring patch)))
                (error "Cannot apply ~A to a copy of ~A." patch name))))))

(defun %record-ports (ports)
  "Record next to each port of PORTS, which are as %PORTS returns them, the
patch that it was made from."
  (loop for (patch . record) in ports
        do (with-open-file (out record :direction ':output :if-exists ':supersede)
             (write-string (%file-text patch) out))))

(defun %prepare (names)
  "Prepare and record the library ports, or just ASDF or SLIME if requested."
  (cond ((equal names '("asdf"))
         (%prepare-asdf)
         (%record-ports (list (first (%ports)))))
        ((equal names '("slime"))
         (let ((*repositories* (list (assoc "slime" *repositories* :test 'equal))))
           (%fetch)
           (%prepare-copies)
           (%record-ports (rest (%ports)))))
        (t (%fetch)
           (%prepare-asdf)
           (%prepare-copies)
           (%record-ports (%ports))))
  0)

(funcall (%system-symbol "EXIT")
         :code (cond ((find-package "MISER-SYS") (%load-systems (or (%arguments) *systems*)))
                     (t (%prepare (%arguments)))))