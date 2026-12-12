;;;; Load the de facto standard libraries that Lisp programs use, on Miser
;;;; (docs/design.md section 9).
;;;;
;;;; Run as: make test-libraries
;;;; which runs: sbcl --script tools/libraries.lisp
;;;;   to fetch the pinned libraries of *REPOSITORIES* into build/libraries/,
;;;;   fetch the pinned ASDF release and port a copy of it to Miser, and copy
;;;;   each library that has a port, tools/patches/NAME.patch, to
;;;;   build/libraries/miser-NAME/ at its pinned commit with the port applied;
;;;;   the checkouts stay as upstream has them, and each port records the
;;;;   patch it was made from; with the argument asdf, it only fetches, ports,
;;;;   and records ASDF,
;;;; and then:   build/miser tools/libraries.lisp [SYSTEM...]
;;;;   to load the systems of *SYSTEMS*, or the SYSTEMs given, through ASDF,
;;;;   which finds each library in its patched copy, or in its checkout if it
;;;;   needs no port, and report whether each loaded or its first error. It
;;;;   exits with status 1 if any failed, or if a port is missing or was made
;;;;   from another version of its patch. This is how Coalton is loaded. The
;;;;   libraries are fetched, never committed, and all have permissive licences.
(defpackage #:miser-internal/tools/libraries
  (:use #:cl)
  (:documentation "Fetch pinned libraries and load them on Miser through ASDF."))

(in-package #:miser-internal/tools/libraries)

(defparameter *repositories*
  '(("alexandria" "https://gitlab.common-lisp.net/alexandria/alexandria.git"
     "f283e25efbe9f4323419a138b22ad2fc027f6641" "public domain")
    ("split-sequence" "https://github.com/sharplispers/split-sequence.git"
     "89a10b4d697f03eb32ade3c373c4fd69800a841a" "MIT")
    ("trivial-features" "https://github.com/trivial-features/trivial-features.git"
     "828246a1c1efdcad94c1ba2f2a210bb9cb4cde3e" "MIT")
    ("trivial-gray-streams" "https://github.com/trivial-gray-streams/trivial-gray-streams.git"
     "257d73ec36958beb7d49eba5567d5409827197b7" "MIT")
    ("babel" "https://github.com/cl-babel/babel.git"
     "4eaf3f228be4f6860ccc0b0fbb4c1781a1ee6597" "MIT")
    ("cl-ppcre" "https://github.com/edicl/cl-ppcre.git"
     "a2ea581c23fdc184168423adbd4b4c1f48d42743" "BSD")
    ("closer-mop" "https://codeberg.org/pcostanza/closer-mop.git"
     "497c94b0a269a94cf1251f3cd3e9b3b51859e170" "MIT")
    ("acclimation" "https://github.com/robert-strandh/Acclimation.git"
     "9339b92e16e6a6784488f8bac82c189ae4bab4aa" "BSD")
    ("concrete-syntax-tree" "https://github.com/s-expressionists/Concrete-Syntax-Tree.git"
     "f79dab6b6d14000259449c169b501cc6398b3f54" "BSD")
    ("eclector" "https://github.com/s-expressionists/Eclector.git"
     "1088a7998f0d205da12ff48de7238b1008a31792" "BSD")
    ("trivial-indent" "https://codeberg.org/shinmera/trivial-indent.git"
     "b181b48c7e311f6c5e84421909d5abce2db5b618" "zlib")
    ("documentation-utils" "https://codeberg.org/shinmera/documentation-utils.git"
     "cd5b506c7aa555dea0cc0785f36256348c9e839d" "zlib")
    ("float-features" "https://codeberg.org/shinmera/float-features.git"
     "ee189527ac587756c231ed3ddb1cb0a7238dc2eb" "zlib")
    ("mgl-pax" "https://github.com/melisgl/mgl-pax.git"
     "e92fff5f9fdce2bcedc5303b27eddc6188616ac6" "MIT")
    ("named-readtables" "https://github.com/melisgl/named-readtables.git"
     "d1978a418fa851471b9948eb486404c849d40b5d" "BSD")
    ("trivial-garbage" "https://github.com/trivial-garbage/trivial-garbage.git"
     "f0663f7b0c900ed78ac19f6db306e7c6cac999fd" "public domain")
    ("computable-reals" "https://github.com/stylewarning/computable-reals.git"
     "607a5d5b95387c06f92a661aa5562a7be0f5cad8" "BSD")
    ("coalton" "https://github.com/coalton-lang/coalton.git"
     "50f2c592b4625e5d59f111ca6490eeed6b7d7517" "MIT"))
  "The libraries to fetch into build/libraries/, as (directory url commit
licence) lists.")

(defparameter *systems*
  '("alexandria" "split-sequence" "trivial-features" "trivial-gray-streams" "babel"
    "cl-ppcre" "closer-mop" "acclimation" "concrete-syntax-tree" "eclector"
    "eclector-concrete-syntax-tree" "trivial-indent" "documentation-utils" "float-features"
    "mgl-pax-bootstrap" "named-readtables" "trivial-garbage" "coalton-compiler")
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

(defun %patch (name)
  "Return the patch in tools/patches/ that ports the library NAME to Miser, or
NIL if it needs none."
  (probe-file (merge-pathnames (format nil "tools/patches/~A.patch" name) *root*)))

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
  (cons (cons (merge-pathnames "tools/asdf-3.3.7.patch" *root*)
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

(defun %fetch (&optional (repositories *repositories*))
  "Clone each library of REPOSITORIES into build/libraries/ unless it is
there, and check out its pinned commit."
  (ensure-directories-exist (%libraries))
  (dolist (repository repositories)
    (destructuring-bind (name url commit licence) repository
      (declare (ignore licence))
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
  (let* ((file "asdf-3.3.7.lisp")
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
      (unless (string= "0230a8326175d58b8732472cec1cdf76cd054c7c"
                       (string-right-trim '(#\Return #\Newline) hash))
        (error "~A does not match the pinned ASDF 3.3.7 release." source)))
    (unless cached (rename-file copy release))
    (require "asdf")
    (funcall (find-symbol "COPY-FILE" "UIOP") release copy)
    (unless (%git "-C" (namestring *root*) "apply" "--directory=build/libraries/miser-asdf"
                  (namestring (merge-pathnames "tools/asdf-3.3.7.patch" *root*)))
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
  "Bring the copy of each library that has a patch in tools/patches/ to its
pinned commit, as upstream has it, and apply the patch to it, unless that is
how the copy already is."
  (dolist (repository *repositories*)
    (destructuring-bind (name url commit licence) repository
      (declare (ignore url licence))
      (let ((patch (%patch name))
            (copy (namestring (%copy-directory name))))
        (when (and patch (not (%prepared-p copy commit patch)))
          (unless (and (or (probe-file copy)
                           (%git "clone" "--quiet" "--no-checkout"
                                 (namestring (%library-directory name)) copy))
                       (%git "-C" copy "fetch" "--quiet" "origin")
                       (%git "-C" copy "checkout" "--quiet" "--force" commit)
                       (%git "-C" copy "clean" "--quiet" "-fdx")
                       (%git "-C" copy "apply" (namestring patch)))
            (error "Cannot apply ~A to a copy of ~A." patch name)))))))

(defun %record-ports (ports)
  "Record next to each port of PORTS, which are as %PORTS returns them, the
patch that it was made from."
  (loop for (patch . record) in ports
        do (with-open-file (out record :direction ':output :if-exists ':supersede)
             (write-string (%file-text patch) out))))

(defun %prepare (names)
  "Fetch the libraries, port ASDF, prepare the patched copies, and record each
port's patch, or if NAMES is (\"asdf\"), only port ASDF and record its patch."
  (cond ((equal names '("asdf"))
         (%prepare-asdf)
         (%record-ports (list (first (%ports)))))
        (t (%fetch)
           (%prepare-asdf)
           (%prepare-copies)
           (%record-ports (%ports))))
  0)

(funcall (%system-symbol "EXIT")
         :code (cond ((find-package "MISER-SYS") (%load-systems (or (%arguments) *systems*)))
                     (t (%prepare (%arguments)))))