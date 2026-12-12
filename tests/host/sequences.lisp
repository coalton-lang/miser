(defpackage #:miser-internal/tests/host/sequences
  (:use #:cl #:miser-internal/tests/host/run)
  (:documentation
   "Tests of src/sequences/ in the host: each function is compared with the host's
on random sequences of every kind and random arguments."))

(in-package #:miser-internal/tests/host/sequences)

(defparameter *random* (sb-ext:seed-random-state 1066)
  "The random state, seeded so that failures repeat.")

(defun %pick (list)
  (cl:elt list (random (cl:length list) *random*)))

;;;; Random sequences: each kind with elements of one domain

(defparameter *domains*
  `((:number (0 1 2 3 4 5) oddp 1+ <)
    (:character (#\a #\b #\c #\é #\✓) ,(lambda (c) (char< c #\c)) char-upcase char<)
    (:bit (0 1) oddp 1+ <))
  "Each domain as (name elements predicate key order).")

(defparameter *kinds*
  '((:list :number) (:list :character) (:simple-vector :number) (:string :character)
    (:bit-vector :bit) (:u8-vector :number) (:fill-pointer :number) (:displaced :character))
  "Each kind of sequence and the domain of its elements.")

(defun %make (kind elements)
  "Return a new sequence of KIND, made with the library, with ELEMENTS."
  (let ((count (cl:length elements)))
    (ecase kind
      ((:list) (copy-list elements))
      ((:simple-vector) (make-array count :initial-contents elements))
      ((:string) (make-array count :element-type 'character :initial-contents elements))
      ((:bit-vector) (make-array count :element-type 'bit :initial-contents elements))
      ((:u8-vector) (make-array count :element-type '(unsigned-byte 8) :initial-contents elements))
      ((:fill-pointer)
       (let ((vector (make-array (+ count 2) :fill-pointer count :adjustable t)))
         (replace vector elements)))
      ((:displaced)
       (let ((base (make-array (+ count 2) :element-type 'character :initial-element #\z)))
         (replace (make-array count :element-type 'character :displaced-to base
                                    :displaced-index-offset 1)
                  elements))))))

(defun %host (object)
  "Return a copy of OBJECT as a host object: its conses and vectors are copied, and
those made by the library as headers become host vectors."
  (cond ((miser-internal/tests/host/emulation:header-p object)
         (let* ((dimension (array-dimension object 0))
                (vector (cl:make-array dimension :element-type (array-element-type object)
                                                 :fill-pointer (and (array-has-fill-pointer-p object)
                                                                    (fill-pointer object)))))
           (dotimes (i dimension vector)
             (setf (cl:aref vector i) (aref object i)))))
        ((consp object) (cons (%host (car object)) (%host (cdr object))))
        ((cl:vectorp object) (cl:copy-seq object))
        (t object)))

(defun %same-p (a b)
  "True if A and B, host objects, have the same elements and types."
  (cond ((and (consp a) (consp b)) (and (%same-p (car a) (car b)) (%same-p (cdr a) (cdr b))))
        ((and (cl:vectorp a) (cl:vectorp b))
         (and (equal (cl:array-element-type a) (cl:array-element-type b))
              (= (cl:length a) (cl:length b))
              (cl:every '%same-p a b)))
        (t (eql a b))))

(defun %random-elements (domain)
  (let ((elements '()))
    (dotimes (i (random 9 *random*) elements)
      (push (%pick (second (assoc domain *domains*))) elements))))

(defun %bounds (length)
  "Return a random START and END for a sequence of LENGTH, rarely invalid."
  (let* ((start (random (+ length 2) *random*))
         (end (%pick (list nil nil start (+ start (random (max 1 (- length start -1)) *random*))))))
    (cond ((zerop (random 8 *random*)) (list :start start :end end))
          (t (list :start (min start length) :end (and end (min end length)))))))

;;;; Comparing calls

(defun %call (function arguments)
  "Return the value of FUNCTION on ARGUMENTS, or :ERROR if it signals an error."
  (handler-case (apply function arguments)
    (error () ':error)))

(defun %compare (name make-arguments &key (trials 300) in-place)
  "Check that the library's function NAME agrees with the host's on TRIALS calls
whose arguments MAKE-ARGUMENTS, a function of a kind and a domain, returns. If
IN-PLACE, compare the first arguments after the calls, and check that the
library's function returns its first argument."
  (let ((host (find-symbol (symbol-name name) '#:common-lisp)))
    (dotimes (trial trials)
      (destructuring-bind (kind domain) (%pick *kinds*)
        (let* ((arguments (funcall make-arguments kind domain))
               (host-arguments (%host arguments))
               (shown (%host arguments))
               (ours (%call name arguments))
               (theirs (%call host host-arguments)))
          (when (and in-place (not (eq ours ':error)))
            (check (eq ours (first arguments)) "~S did not return its first argument." name)
            (setf ours (first arguments)
                  theirs (first host-arguments)))
          (unless (check (%same-p (%host ours) theirs)
                         "(~(~A~)~{ ~S~}) is ~S, not ~S." name shown (%host ours) theirs)
            (return)))))))

(defun %sequence (kind domain)
  (%make kind (%random-elements domain)))

(defun %other-sequence (domain)
  "Return a random sequence of any kind with elements of DOMAIN."
  (%sequence (first (%pick (cl:remove domain *kinds* :key 'second :test-not 'eq))) domain))

(defun %domain (domain)
  (assoc domain *domains*))

(defun %item (domain)
  (%pick (second (%domain domain))))

(defun %key-arguments (domain)
  (%pick (list '() '() (list :key 'identity) (list :key (fourth (%domain domain))))))

(defun %test-arguments ()
  (%pick (list '() '() (list :test 'eql) (list :test 'equal) (list :test-not 'eql))))

(defun %maybe (&rest arguments)
  (cond ((zerop (random 2 *random*)) '())
        (t arguments)))

;;;; The tests

(deftest basic-functions
  (%compare 'length (lambda (kind domain) (list (%sequence kind domain))))
  (%compare 'reverse (lambda (kind domain) (list (%sequence kind domain))))
  (%compare 'nreverse (lambda (kind domain) (list (%sequence kind domain))))
  (%compare 'copy-seq (lambda (kind domain) (list (%sequence kind domain))))
  (%compare 'elt (lambda (kind domain)
                   (let ((sequence (%sequence kind domain)))
                     (list sequence (random (+ 2 (length sequence)) *random*)))))
  (%compare 'subseq (lambda (kind domain)
                      (let ((sequence (%sequence kind domain)))
                        (list* sequence (let ((bounds (%bounds (length sequence))))
                                          (remove nil (list (getf bounds :start)
                                                            (getf bounds :end))))))))
  (%compare 'fill (lambda (kind domain)
                    (let ((sequence (%sequence kind domain)))
                      (list* sequence (%item domain) (%bounds (length sequence)))))
            :in-place t)
  (%compare 'replace (lambda (kind domain)
                       (let ((one (%sequence kind domain))
                             (two (%other-sequence domain)))
                         (append (list one two)
                                 (%maybe :start1 (random (1+ (length one)) *random*))
                                 (%maybe :start2 (random (1+ (length two)) *random*)))))
            :in-place t))

(deftest finding
  (dolist (name '(find position count))
    (%compare name (lambda (kind domain)
                     (let ((sequence (%sequence kind domain)))
                       (append (list (%item domain) sequence) (%bounds (length sequence))
                               (%maybe :from-end t) (%key-arguments domain) (%test-arguments))))))
  (dolist (name '(find-if position-if count-if find-if-not position-if-not count-if-not))
    (%compare name (lambda (kind domain)
                     (let ((sequence (%sequence kind domain)))
                       (append (list (third (%domain domain)) sequence)
                               (%bounds (length sequence)) (%maybe :from-end t)
                               (and (not (eq domain ':character)) (%key-arguments domain)))))))
  (dolist (name '(search mismatch))
    (%compare name (lambda (kind domain)
                     (let ((one (%sequence kind domain))
                           (two (%other-sequence domain)))
                       (append (list (subseq one 0 (min 2 (length one))) two)
                               (%maybe :from-end t) (%test-arguments)
                               (%maybe :start2 (random (1+ (length two)) *random*))))))))

(deftest removing-and-substituting
  (dolist (name '(remove delete substitute nsubstitute))
    (%compare name (lambda (kind domain)
                     (let ((sequence (%sequence kind domain)))
                       (append (cond ((member name '(substitute nsubstitute))
                                      (list (%item domain) (%item domain) sequence))
                                     (t (list (%item domain) sequence)))
                               (%bounds (length sequence)) (%maybe :from-end t)
                               (%maybe :count (- (random 5 *random*) 1))
                               (%key-arguments domain) (%test-arguments))))))
  (dolist (name '(remove-if delete-if-not substitute-if nsubstitute-if-not))
    (%compare name (lambda (kind domain)
                     (let ((sequence (%sequence kind domain)))
                       (append (cond ((cl:search "SUBSTITUTE" (symbol-name name))
                                      (list (%item domain) (third (%domain domain)) sequence))
                                     (t (list (third (%domain domain)) sequence)))
                               (%bounds (length sequence)) (%maybe :from-end t)
                               (%maybe :count (random 4 *random*)))))))
  (dolist (name '(remove-duplicates delete-duplicates))
    (%compare name (lambda (kind domain)
                     (let ((sequence (%make kind (append (%random-elements domain)
                                                         (%random-elements domain)
                                                         (%random-elements domain)))))
                       (append (list sequence) (%bounds (length sequence))
                               (%maybe :from-end t) (%key-arguments domain)
                               (%test-arguments)))))))

(deftest mapping-and-reducing
  (%compare 'map (lambda (kind domain)
                   (list (%pick '(list vector simple-vector (vector t) nil))
                         'cons (%sequence kind domain) (%other-sequence domain))))
  (%compare 'map (lambda (kind domain)
                   (declare (ignore kind))
                   (list (cond ((eq domain ':character) 'string) (t '(vector (unsigned-byte 8))))
                         (fourth (%domain domain)) (%sequence ':list domain))))
  (%compare 'map-into (lambda (kind domain)
                        (list (%sequence kind domain) 'identity (%sequence ':list domain))))
  (dolist (name '(some every notany notevery))
    (%compare name (lambda (kind domain)
                     (list (third (%domain domain)) (%sequence kind domain)))))
  (%compare 'reduce (lambda (kind domain)
                      (let ((sequence (%sequence kind domain)))
                        (append (list 'list sequence) (%bounds (length sequence))
                                (%maybe :from-end t) (%maybe :initial-value 'init)
                                (%key-arguments domain))))))

(deftest making-and-concatenating
  (%compare 'concatenate (lambda (kind domain)
                           (list (cond ((eq domain ':character) (%pick '(string list vector)))
                                       (t (%pick '(list vector (vector (unsigned-byte 8))))))
                                 (%sequence kind domain) (%sequence ':list domain))))
  (%compare 'make-sequence (lambda (kind domain)
                             (declare (ignore kind domain))
                             (let ((type (%pick '(list vector string (vector bit) simple-vector
                                                  (simple-array (unsigned-byte 8) (*))
                                                  (vector t 3)))))
                               (list type (random 4 *random*) :initial-element
                                     (cond ((member type '(string)) #\é) (t 1))))))
  (check (equal (concatenate 'list "ab" '(1) #(2)) '(#\a #\b 1 2)) "CONCATENATE to a list.")
  (signals error (concatenate '(vector t 2) '(1 2 3)))
  (signals error (make-sequence 'cons 0)))

(deftest sorting-and-merging
  (dolist (name '(sort stable-sort))
    (%compare name (lambda (kind domain)
                     (let ((sequence (%make kind (append (%random-elements domain)
                                                         (%random-elements domain)))))
                       (append (list sequence (fifth (%domain domain)))
                               (and (not (eq domain ':character))
                                    (%maybe :key (fourth (%domain domain)))))))))
  (%compare 'merge (lambda (kind domain)
                     (let ((order (fifth (%domain domain))))
                       (list (%pick '(list vector))
                             (sort (%sequence kind domain) order)
                             (sort (%sequence ':list domain) order)
                             order))))
  (let* ((pairs (let ((pairs '()))
                  (dotimes (i 200 pairs)
                    (push (cons (random 10 *random*) i) pairs))))
         (vector (make-array 200 :initial-contents pairs)))
    (check (equal (stable-sort (copy-list pairs) '< :key 'car)
                  (cl:stable-sort (copy-list pairs) '< :key 'car))
           "STABLE-SORT of a list is not stable.")
    (check (equalp (stable-sort vector '< :key 'car)
                   (cl:stable-sort (cl:coerce pairs 'cl:vector) '< :key 'car))
           "STABLE-SORT of a vector is not stable.")))
