(defpackage #:miser-internal/pathnames/wild
  (:use #:cl #:miser-internal/pathnames/pathnames)
  (:export
   #:component-match-p)
  (:documentation
   "Wild pathnames: WILD-PATHNAME-P, PATHNAME-MATCH-P, and TRANSLATE-PATHNAME.

Matching a wild component against a component captures what each of its
wildcards matched: the whole component for :WILD, the components between for
:WILD-INFERIORS, and the characters for * and ? in a pattern. TRANSLATE-
PATHNAME puts the captures in place of the wildcards of the target in order,
and takes a component that the target leaves missing or :WILD from the
source, as CLHS 19.2.2.3 suggests. Translating between a logical and a
physical pathname converts the case of what it copies, so that the upper
case of logical pathnames becomes the lower case customary on the operating
systems."))

(in-package #:miser-internal/pathnames/wild)

(defun wild-pathname-p (pathname &optional field-key)
  "True if PATHNAME, or its component FIELD-KEY if it is given, is wild."
  (let ((pathname (pathname pathname)))
    (flet ((wild-field-p (key)
             (case key
               ((:host) (wild-component-p (%pathname-host pathname)))
               ((:device) (wild-component-p (%pathname-device pathname)))
               ((:directory) (some 'wild-component-p (%pathname-directory pathname)))
               ((:name) (wild-component-p (%pathname-name pathname)))
               ((:type) (wild-component-p (%pathname-type pathname)))
               ((:version) (wild-component-p (%pathname-version pathname)))
               (otherwise (error 'type-error :datum key
                                             :expected-type '(member :host :device :directory
                                                              :name :type :version nil))))))
      (cond (field-key (and (wild-field-p field-key) t))
            (t (and (some #'wild-field-p '(:host :device :directory :name :type :version)) t))))))

;;;; Matching

(defun %match-pieces (pieces string start)
  "Match the pattern PIECES against STRING from START, and return the list of the
strings that its wildcards matched, or :FAIL."
  (let ((piece (first pieces)))
    (cond ((null pieces) (cond ((= start (length string)) '()) (t ':fail)))
          ((stringp piece)
           (let ((end (+ start (length piece))))
             (cond ((and (<= end (length string)) (string= piece string :start2 start :end2 end))
                    (%match-pieces (rest pieces) string end))
                   (t ':fail))))
          ((eq piece ':single-char-wild)
           (let ((rest (cond ((< start (length string)) (%match-pieces (rest pieces) string (1+ start)))
                             (t ':fail))))
             (cond ((eq rest ':fail) ':fail)
                   (t (cons (subseq string start (1+ start)) rest)))))
          (t (do ((end start (1+ end)))
                 ((> end (length string)) ':fail)
               (let ((rest (%match-pieces (rest pieces) string end)))
                 (unless (eq rest ':fail)
                   (return (cons (subseq string start end) rest)))))))))

(defun %match-component (wild component)
  "Match the component WILD against COMPONENT, and return the captures, or :FAIL.
A missing WILD matches anything."
  (cond ((or (null wild) (eq wild ':wild)) (list component))
        ((consp wild)
         (cond ((stringp component) (%match-pieces wild component 0))
               (t ':fail)))
        ((and (stringp wild) (stringp component) (string= wild component)) '())
        ((eql wild component) '())
        (t ':fail)))

(defun component-match-p (wild component)
  "True if the pathname component COMPONENT matches the component WILD."
  (not (eq (%match-component wild component) ':fail)))

(defun %match-directory (wild components)
  "Match the directory components WILD against COMPONENTS, and return the
captures, or :FAIL."
  (cond ((null wild) (cond ((null components) '()) (t ':fail)))
        ((eq (first wild) ':wild-inferiors)
         (do ((count 0 (1+ count)))
             ((> count (length components)) ':fail)
           (let ((rest (%match-directory (rest wild) (nthcdr count components))))
             (unless (eq rest ':fail)
               (return (cons (subseq components 0 count) rest))))))
        ((null components) ':fail)
        (t (let ((captures (%match-component (first wild) (first components))))
             (cond ((eq captures ':fail) ':fail)
                   (t (let ((rest (%match-directory (rest wild) (rest components))))
                        (cond ((eq rest ':fail) ':fail)
                              (t (append captures rest))))))))))

(defun %directory-captures (wild directory)
  "Return the captures of matching the directory WILD against DIRECTORY, or
:FAIL. A missing WILD matches any directory, whose components are captured."
  (cond ((null wild) (list (rest directory)))
        ((not (eq (first wild) (or (first directory) ':relative))) ':fail)
        (t (%match-directory (rest wild) (rest directory)))))

(defun %version-match-p (wild version)
  (or (member wild '(nil :wild)) (eql wild version)
      (and (eq wild ':newest) (null version))))

(defun pathname-match-p (pathname wildcard)
  "True if PATHNAME matches WILDCARD, whose missing components match anything."
  (let ((pathname (pathname pathname))
        (wildcard (pathname wildcard)))
    (flet ((match-p (wild component)
             (component-match-p wild component)))
      (and (or (member (%pathname-host wildcard) '(nil :wild))
               (equalp (%pathname-host wildcard) (%pathname-host pathname)))
           (match-p (%pathname-device wildcard) (%pathname-device pathname))
           (not (eq (%directory-captures (%pathname-directory wildcard)
                                         (%pathname-directory pathname))
                    ':fail))
           (match-p (%pathname-name wildcard) (%pathname-name pathname))
           (match-p (%pathname-type wildcard) (%pathname-type pathname))
           (%version-match-p (%pathname-version wildcard) (%pathname-version pathname))))))

;;;; Translating

(defun %fill-pieces (pieces captures)
  "Return the string of the pattern PIECES with its wildcards replaced by the
strings CAPTURES in order, and the captures left over."
  (values (with-output-to-string (out)
            (dolist (piece pieces)
              (cond ((stringp piece) (write-string piece out))
                    (t (let ((capture (pop captures)))
                         (cond ((stringp capture) (write-string capture out))
                               ((consp capture)
                                (dolist (part capture) (princ part out)))))))))
          captures))

(defun %flip (component flip)
  "Return COMPONENT, in the other case if FLIP."
  (cond (flip (flip-case component))
        (t component)))

(defun %translate-component (source from to flip)
  "Return the component of TO with its wildcards replaced by what FROM matched in
SOURCE, or SOURCE's component if TO is missing or :WILD. What is taken from
SOURCE is in the other case if FLIP."
  (let ((captures (%match-component from source)))
    (cond ((eq captures ':fail) (error "~S does not match ~S." source from))
          ((member to '(nil :wild)) (%flip source flip))
          ((consp to) (values (%fill-pieces to (%flip captures flip))))
          (t to))))

(defun %translate-directory (source from to flip)
  (let ((captures (%directory-captures from source))
        (result '()))
    (cond ((eq captures ':fail) (error "The directory ~S does not match ~S." source from))
          ((null to) (%flip source flip))
          (t (setq captures (%flip captures flip))
             (dolist (component (rest to) (cons (first to) (nreverse result)))
               (cond ((eq component ':wild-inferiors)
                      (let ((capture (pop captures)))
                        (dolist (piece (cond ((listp capture) capture) (t (list capture))))
                          (push piece result))))
                     ((eq component ':wild)
                      (let ((capture (pop captures)))
                        (cond ((consp capture) (dolist (piece capture) (push piece result)))
                              (capture (push capture result)))))
                     ((consp component)
                      (multiple-value-bind (string rest) (%fill-pieces component captures)
                        (push string result)
                        (setq captures rest)))
                     (t (push component result))))))))

(defun translate-pathname (source from-wildcard to-wildcard &key)
  "Return TO-WILDCARD with its wildcards and missing components replaced by the
parts of SOURCE that FROM-WILDCARD's wildcards and missing components matched."
  (let* ((source (pathname source))
         (from (pathname from-wildcard))
         (to (pathname to-wildcard))
         (flip (not (eq (stringp (%pathname-host source)) (stringp (%pathname-host to))))))
    (flet ((field (accessor)
             (%translate-component (funcall accessor source) (funcall accessor from)
                                   (funcall accessor to) flip)))
      (make-pathname-from-components
       (%pathname-host to)
       (let ((device (%pathname-device to)))
         (cond ((not (member device '(nil :wild))) device)
               ((eq (%pathname-device source) ':unspecific) nil)
               (t (%pathname-device source))))
       (%translate-directory (%pathname-directory source) (%pathname-directory from)
                             (%pathname-directory to) flip)
       (field '%pathname-name)
       (field '%pathname-type)
       (let ((version (%pathname-version to)))
         (cond ((member version '(nil :wild)) (%pathname-version source))
               (t version)))))))
