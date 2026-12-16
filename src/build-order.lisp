(defpackage #:miser-internal/build-order
  (:use #:cl)
  (:export
   #:*version*
   #:*stages*
   #:stage-files
   #:build-files)
  (:documentation
   "The version and the build stages of Miser.

*VERSION* is the version that the build gives Miser, which the target files
read: the environment variable MISER_VERSION, or else dev.

A stage is a file or a directory of files under src/. Stages are built in
the order listed. Within a directory stage, files are ordered by the
dependencies their defpackage forms declare, with ties broken by path.
Each stage says whether its files are loaded into the host Lisp as part of
the cross-compiler (:host) and whether they are cross-compiled into the
cold world (:target). The host build and the self build use this order."))

(in-package #:miser-internal/build-order)

(defun %environment-variable (name)
  "Return the value of the environment variable NAME, or NIL if it is not set."
  #+sbcl (sb-ext:posix-getenv name)
  #+ccl (ccl:getenv name)
  #+miser (miser-sys:getenv name)
  #-(or sbcl ccl miser) (error "Cannot read the environment variable ~A in this Lisp." name))

(defun %version-char-p (char)
  "True if CHAR may be in a version: an ASCII letter or digit, ., +, or -."
  (or (char<= #\a char #\z) (char<= #\A char #\Z) (char<= #\0 char #\9) (find char ".+-")))

(defparameter *version*
  (let ((version (%environment-variable "MISER_VERSION")))
    (cond ((or (null version) (string= version "")) "dev")
          ((notevery '%version-char-p version)
           (error "MISER_VERSION is ~S, but a version has only ASCII letters, digits, ~
                   ., +, and -."
                  version))
          (t version)))
  "The version of Miser that the build makes, which its VM and its Lisp report
alike: the environment variable MISER_VERSION, such as 0.1.0 for a release,
or else dev, a development build.")

(defparameter *stages*
  '(("layout.lisp" :host t :target nil)
    ("kernel/primitives.lisp" :host t :target t)
    ("kernel/common-lisp.lisp" :host nil :target t)
    ("ext/miser-ext.lisp" :host t :target t)
    ("ext/miser-debug.lisp" :host t :target t)
    ("ext/miser-sys.lisp" :host t :target t)
    ("ext/miser-mop.lisp" :host t :target t)
    ("ext/miser-exe.lisp" :host t :target t)
    ("kernel/early-macros.lisp" :host t :target t)
    ("kernel/widetags.lisp" :host t :target t)
    ("kernel/environment.lisp" :host nil :target t)
    ("kernel/macros.lisp" :host t :target t)
    ("kernel/setf.lisp" :host t :target t)
    ("kernel/defstruct.lisp" :host t :target t)
    ("loop/" :host t :target t)
    ("kernel/character-names.lisp" :host t :target t)
    ("kernel/lists.lisp" :host nil :target t)
    ("kernel/strings.lisp" :host nil :target t)
    ("kernel/characters.lisp" :host nil :target t)
    ("kernel/symbols.lisp" :host nil :target t)
    ("conditions/" :host nil :target t)
    ("kernel/objects.lisp" :host nil :target t)
    ("kernel/traps.lisp" :host nil :target t)
    ("kernel/locks.lisp" :host nil :target t)
    ("kernel/hash-tables.lisp" :host nil :target t)
    ("kernel/packages.lisp" :host nil :target t)
    ("streams/" :host nil :target t)
    ("pathnames/" :host nil :target t)
    ("kernel/system.lisp" :host nil :target t)
    ("format/digits.lisp" :host t :target t)
    ("kernel/printer.lisp" :host nil :target t)
    ("numbers/" :host nil :target t)
    ("arrays/" :host nil :target t)
    ("sequences/" :host nil :target t)
    ("types/deftype.lisp" :host t :target nil)
    ("types/" :host nil :target t)
    ("kernel/repl.lisp" :host nil :target t)
    ("pprint/columns.lisp" :host t :target t)
    ("pprint/pprint.lisp" :host t :target t)
    ("format/format.lisp" :host t :target t)
    ("pprint/integration.lisp" :host nil :target t)
    ("clos/syntax.lisp" :host t :target nil)
    ("clos/" :host nil :target t)
    ("reader/" :host t :target t)
    ("compiler/" :host t :target t)
    ("kernel/stepping.lisp" :host nil :target t)
    ("kernel/tools.lisp" :host nil :target t)
    ("ext/float.lisp" :host nil :target t)
    ("ext/executables.lisp" :host nil :target t)
    ("ext/stripping.lisp" :host nil :target t)
    ("ext/worlds.lisp" :host nil :target t)
    ("ext/processes.lisp" :host nil :target t))
  "The build stages, in order, as (path :host host-p :target target-p).

The public packages of src/ext/ in the base world, MISER-EXT, MISER-DEBUG,
MISER-SYS, MISER-MOP, and MISER-EXE, come first, so that they own the symbols they
export; the files that define those symbols import them. MISER-GRAY and
MISER-THREAD are compiled into on-demand modules (modules/miser-gray.tape and
modules/miser-thread.tape). The host loads the base public packages too, since
files that it loads, such as the reader, import from them. The
reader and the compiler are both loaded into the host, where they make
up the cross-compiler, and cross-compiled, so that Miser can read, evaluate,
and compile code; so are the character names that the reader shares with
NAME-CHAR and CHAR-NAME. layout.lisp stays in the host: the compiler copies the
tables it needs from it when it is read. Of the type system, the host needs
only deftype.lisp, for DEFTYPE and the compiler macro of TYPEP. The
target-only pprint integration connects kernel streams and object printing.")

(defun %read-defpackage (path)
  "Return the first form of the file at PATH, which must be a defpackage."
  (with-open-file (stream path :external-format ':utf-8)
    (let* ((*package* (make-package (symbol-name (gensym "BUILD-ORDER")) :use '()))
           (form (unwind-protect
                      (let ((*read-eval* nil))
                        (read stream))
                   (delete-package *package*))))
      (unless (and (consp form) (string= (symbol-name (first form)) "DEFPACKAGE"))
        (error "~A does not start with a defpackage form." path))
      form)))

(defun %option-packages (option)
  "Return the names of the packages that a defpackage OPTION depends on."
  (case (first option)
    ((:use) (mapcar 'string (rest option)))
    ((:import-from :shadowing-import-from) (list (string (second option))))
    ((:local-nicknames) (mapcar '%nickname-target (rest option)))
    (otherwise '())))

(defun %nickname-target (entry)
  (string (second entry)))

(defun %file-package (path)
  "Return (name . dependencies) for the file at PATH."
  (let ((form (%read-defpackage path)))
    (cons (string (second form))
          (remove-duplicates (mapcan '%option-packages (cddr form)) :test 'string=))))

(defun %directory-files (directory)
  (sort (directory (merge-pathnames (make-pathname :name ':wild :type "lisp") directory))
        'string< :key 'namestring))

(defun %ready-p (entry names done)
  "True if every dependency of ENTRY in NAMES is in DONE."
  (every (lambda (dependency)
           (or (not (member dependency names :test 'string=))
               (string= dependency (second entry))
               (member dependency done :test 'string=)))
         (third entry)))
(defun %order-files (files)
  "Order FILES so that each comes after the files whose packages it uses."
  (let* ((entries (mapcar '%file-entry files))
         (names (mapcar 'second entries))
         (done '())
         (result '()))
    (loop :while entries
          :do (let ((ready (find-if (lambda (entry) (%ready-p entry names done)) entries)))
                (unless ready
                  (error "Package dependency cycle among ~{~A~^, ~}." (mapcar 'first entries)))
                (push ready result)
                (push (second ready) done)
                (setf entries (remove ready entries))))
    (mapcar 'first (nreverse result))))

(defun %file-entry (path)
  (let ((package (%file-package path)))
    (list path (car package) (cdr package))))


(defun stage-files (stage root)
  "Return the source files of STAGE, an element of *stages*, in build order.
ROOT is the repository directory."
  (let ((path (merge-pathnames (first stage) (merge-pathnames "src/" root))))
    (cond
      ((pathname-name path) (list path))
      (t (%order-files (%directory-files path))))))

(defun build-files (root &key host target)
  "Return the source files of every stage, in order, that is loaded into the
host (HOST true) or cross-compiled (TARGET true). ROOT is the repository
directory."
  (let ((files '()))
    (dolist (stage *stages*)
      (when (or (and host (getf (rest stage) ':host))
                (and target (getf (rest stage) ':target)))
        (dolist (file (stage-files stage root))
          (push file files))))
    (nreverse files)))
