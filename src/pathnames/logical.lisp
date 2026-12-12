(defpackage #:miser-internal/pathnames/logical
  (:use #:cl #:miser-internal/pathnames/pathnames)
  (:import-from #:miser-ext #:simple-file-error)
  (:documentation
   "Logical pathnames (CLHS 19.3): the logical hosts and their translations.

An entry of *LOGICAL-HOSTS* is (name translations parsed), where TRANSLATIONS
is the list that defined the host and PARSED has a logical pathname and a
pathname for each of its translations. LOAD-LOGICAL-PATHNAME-TRANSLATIONS
reads the translations of a host from SYS:SITE;HOST.TRANSLATIONS, if the
logical host SYS is defined."))

(in-package #:miser-internal/pathnames/logical)

(defun %entry (host)
  "Return the entry of the logical host HOST, or signal an error."
  (or (logical-host-entry host)
      (error 'type-error :datum host :expected-type '(satisfies logical-host-entry))))

(defun logical-pathname-translations (host)
  "Return the translations of the logical host HOST."
  (second (%entry host)))

(defun (setf logical-pathname-translations) (translations host)
  "Define HOST as a logical host whose translations are TRANSLATIONS: lists of a
logical pathname designator on HOST and a pathname designator, in the order in
which to try them."
  (let ((entry (or (logical-host-entry host)
                   (let ((entry (list (string-upcase (string host)) '() '())))
                     (push entry *logical-hosts*)
                     entry))))
    (setf (third entry)
          (mapcar (lambda (translation)
                    (list (values (parse-namestring (first translation) (first entry)))
                          (pathname (second translation))))
                  translations)
          (second entry) translations)))

(defun logical-pathname (pathspec)
  "Return the logical pathname that PATHSPEC, a logical pathname, a logical
namestring with its host, or a stream, designates."
  (let ((pathname (pathname pathspec)))
    (unless (stringp (%pathname-host pathname))
      (error 'type-error :datum pathspec :expected-type 'logical-pathname))
    pathname))

(defun translate-logical-pathname (pathname &key)
  "Return the physical pathname that PATHNAME translates to through the first
matching translation of its logical host and those of the hosts that that
leads to; or PATHNAME itself if it is physical."
  (let ((pathname (pathname pathname)))
    (cond ((not (stringp (%pathname-host pathname))) pathname)
          (t (dolist (translation (third (%entry (%pathname-host pathname)))
                                  (error 'simple-file-error :pathname pathname
                                         :format-control "No translation of ~S matches it."
                                         :format-arguments (list pathname)))
               (when (pathname-match-p pathname (first translation))
                 (return (translate-logical-pathname
                          (translate-pathname pathname (first translation)
                                              (second translation))))))))))

(defun load-logical-pathname-translations (host)
  "Define the logical host HOST from the file SYS:SITE;HOST.TRANSLATIONS, which
holds a list of its translations, and return true; or return NIL if HOST is
already defined."
  (cond ((logical-host-entry host) nil)
        (t (let ((file (and (logical-host-entry "SYS")
                            (probe-file (format nil "SYS:SITE;~A.TRANSLATIONS" host)))))
             (unless file
               (error 'simple-file-error :pathname host
                      :format-control "There are no translations for the logical host ~S."
                      :format-arguments (list host)))
             (let ((stream (open file)))
               (unwind-protect (setf (logical-pathname-translations host) (read stream))
                 (close stream)))
             t))))
