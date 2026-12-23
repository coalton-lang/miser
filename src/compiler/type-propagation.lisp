(defpackage #:miser-internal/compiler/type-propagation
  (:use #:cl #:miser-internal/compiler/type-facts)
  (:import-from #:miser-ext #:defglobal)
  (:local-nicknames (#:insn #:miser-internal/compiler/instructions)
                    (#:target #:miser-internal/compiler/target))
  (:export #:specialize)
  (:documentation
   "Forward propagation on virtual registers, before frame allocation.
Follow every control-flow edge and select instructions only after
the facts at each label have stopped changing."))

(in-package #:miser-internal/compiler/type-propagation)

;;;; Label entries and convergence

(defstruct (entry (:constructor make-entry (acc facts)) (:copier nil) (:predicate nil))
  "The accumulator and sparse register facts on entry to a label."
  acc facts)

(defstruct (flow (:constructor make-flow (entries visited vreg-count))
                 (:copier nil) (:predicate nil))
  "One entry per label, NIL until reached. A back edge that changes an
already visited entry requires another pass over the instructions."
  (entries nil :read-only t)
  (visited nil :read-only t)
  (vreg-count 0 :read-only t)
  scratch changed)

(defun %merge-facts (flow old incoming)
  "Merge in linear time, returning OLD itself when unchanged. Use one
scratch vector for all labels, clearing only the registers touched."
  (when (or (null old) (null incoming)) (return-from %merge-facts nil))
  (when (eq old incoming) (return-from %merge-facts old))
  (let ((scratch (or (flow-scratch flow)
                     (setf (flow-scratch flow)
                           (make-array (flow-vreg-count flow) :initial-element nil))))
        (changed nil))
    (dolist (pair incoming)
      (setf (svref scratch (car pair)) (cdr pair)))
    (dolist (pair old)
      (let* ((r (car pair)) (a (cdr pair)) (b (svref scratch r)))
        (unless (eq a b)
          (let ((common (common-kind a b)))
            (setf (svref scratch r) common)
            (unless (eq common a) (setq changed t))))))
    (let ((result (if changed
                      (loop :for pair :in old
                            :for common := (svref scratch (car pair))
                            :when common
                              :collect (if (eq common (cdr pair)) pair (cons (car pair) common)))
                      old)))
      (dolist (pair incoming result)
        (setf (svref scratch (car pair)) nil)))))

(defun %join (flow label acc facts)
  "Keep the facts shared by all incoming edges to LABEL."
  (let* ((entries (flow-entries flow))
         (entry (svref entries label)))
    (cond ((null entry)
           (setf (svref entries label) (make-entry acc facts)))
          (t (setq acc (common-kind (entry-acc entry) acc))
             (setq facts (%merge-facts flow (entry-facts entry) facts))
             (when (and (eq acc (entry-acc entry)) (eq facts (entry-facts entry)))
               (return-from %join))
             (setf (entry-acc entry) acc (entry-facts entry) facts)))
    (when (svref (flow-visited flow) label)
      (setf (flow-changed flow) t))))

;;;; Transfers

(defun %value-kinds (instruction constants acc facts)
  "Return the ordinary result kind and, separately, the vector or common
numeric operand kind. A fixnum product can be a bignum. Conversely a
byte load yields a fixnum without needing a different instruction."
  (let ((op (first instruction)) (arg (second instruction)))
    (case op
      ((:lda-const) (constant-kind (aref constants arg)))
      ((:lda-t) ':symbol)
      ((:vector-length :byte-ref :byte-length :char-code :header-info :type-code)
       ':fixnum)
      ((:values) (register-fact (first (insn:area-slots arg)) facts))
      ((:allocate-vector) (vector-kind arg))
      ((:schar :code-char) ':character)
      ((:vector-call)
       (ecase (aref constants arg)
         ((length) (and (direct-vector-p acc) ':fixnum))
         ((char)
          (let ((vector (first (insn:area-slots (third instruction)))))
            (and (eq (register-fact vector facts) ':simple-string) ':character)))))
      ((:aref1)
       (let ((vector (register-fact arg facts)))
         (values (element-kind vector) vector)))
      ((:add :sub :mul :logand :logior :logxor)
       (let ((kind acc))
         (when (and kind (eq kind (register-fact arg facts)))
           (values (case op
                     ((:add :sub :mul) (when (member kind '(:single-float :double-float)) kind))
                     (otherwise (when (member kind '(:fixnum :s64 :u64)) kind)))
                   kind)))))))

(defglobal *typed-ops*
  '((:fixnum (:add . :add-fx) (:sub . :sub-fx) (:mul . :mul-fx))
    (:single-float (:add . :add-f32) (:sub . :sub-f32) (:mul . :mul-f32))
    (:double-float (:add . :add-f64) (:sub . :sub-f64) (:mul . :mul-f64))
    (:word (:add . :add-word) (:sub . :sub-word) (:mul . :mul-word)
           (:logand . :logand-word) (:logior . :logior-word) (:logxor . :logxor-word))
    (:simple-string (:aref1 . :schar))
    (:simple-vector (:aref1 . :svref))
    (:single-float-vector (:aref1 . :aref1-f32))
    (:double-float-vector (:aref1 . :aref1-f64)))
  "Opcodes selected by operand kind. WORD takes an additional class
operand that distinguishes signed and unsigned inputs.")

(defun %record-site (sites tail result operand acc facts)
  "Record (tail . replacement) without editing the instruction stream.
Only virtual operations need an entry when the replacement is NIL:
they must expand to their generic implementations."
  (let* ((instruction (first tail)) (op (first instruction)) (arg (second instruction)))
    (case op
      ((:vector-call)
       (acons tail (case result
                     ((:character) (list ':schar (first (insn:area-slots (third instruction)))))
                     ((:fixnum) (list ':vector-length)))
              sites))
      ((:compare-characters)
       (acons tail (when (and (eq (fourth instruction) ':num-eq) (eq acc ':character)
                              (eq (register-fact arg facts) ':character))
                     (list ':eq arg))
              sites))
      ((:eql)
       (if (or (identity-kind-p acc) (identity-kind-p (register-fact arg facts)))
           (acons tail (list ':eq arg) sites)
           sites))
      (otherwise
       (let* ((word (member operand '(:s64 :u64)))
              (ops (cdr (assoc (if word ':word operand) *typed-ops*)))
              (new (cdr (assoc op ops))))
         (if new
             (acons tail (if word (list new arg (target:type-class operand)) (list new arg)) sites)
             sites))))))

(defun %store (instruction acc facts)
  (let ((arg (second instruction)))
    (ecase (first instruction)
      ((:sta) (setq facts (assign arg acc facts)))
      ((:move) (setq facts (assign (third instruction) (register-fact arg facts) facts)))
      ((:mv-bind)
       (setq acc nil)
       (dolist (r (insn:area-slots arg))
         (setq facts (assign r nil facts)))))
    (values acc facts)))

(defun %note (instruction acc facts)
  "Record the fact established by a successful type check."
  (let ((kind (third instruction)) (target (fourth instruction)))
    (when kind
      (cond ((eq target ':acc) (setq acc kind))
            (target (setq facts (assign target kind facts)))))
    (values acc facts)))

(defun %test (tail constants producer acc)
  "Return a branch and the (register . kind) its success establishes."
  (let ((r (insn:loaded-register producer)))
    (case (caar tail)
      ((:typep-class)
       (when (and r (member (caadr tail) '(:jump-if-nil :jump-if-not-nil)))
         (let* ((class (target:type-class-name (second (first tail))))
                (kind (refinement acc class)))
           (when kind
             (values (second tail) (cons r kind))))))
      ((:type-code)
       (let* ((store (second tail)) (load (third tail)) (test (fourth tail))
              (tag (case (first load)
                     ((:lda-fixnum) (second load))
                     ((:lda-const) (aref constants (second load))))))
         (when (and (integerp tag) (eq (first store) ':sta) (not (eql (second store) r))
                    (eql (second store) (second test))
                    (member (first test) '(:eq :num-eq :jump-if-eq :jump-if-not-eq)))
           (let* ((kind (and r (vector-kind tag)))
                  (branch (cond ((member (first test) '(:jump-if-eq :jump-if-not-eq)) test)
                                ((member (first (fifth tail)) '(:jump-if-nil :jump-if-not-nil))
                                 (fifth tail)))))
             (values branch (and kind (cons r kind))))))))))

(defun %branch (flow instruction transfer refinement acc facts)
  "Visit the taken edges and return the state of the fall-through edge."
  (let ((target (insn:branch-targets instruction transfer)))
    (cond ((insn:terminator-p transfer)
           (when target (%join flow target acc facts))
           (return-from %branch (values nil nil nil)))
          ((eq transfer ':landing)
           ;; A nonlocal exit can replace every value at the landing.
           (%join flow target nil nil)
           (let ((index (insn:defining-index (first instruction))))
             (when index (setq facts (assign (nth index (rest instruction)) nil facts)))))
          ((eq transfer ':switch)
           (dolist (label target) (%join flow label acc facts)))
          (refinement
           (let ((success (assign (car refinement) (cdr refinement) facts)))
             (cond ((member (first instruction) '(:jump-if-nil :jump-if-not-eq))
                    (%join flow target acc facts)
                    (setq facts success))
                   (t (%join flow target acc success)))))
          (t (%join flow target acc facts))))
  (values t acc facts))

(defun %enter (flow label reachable acc facts)
  (when reachable (%join flow label acc facts))
  (let ((entry (svref (flow-entries flow) label)))
    (setf (svref (flow-visited flow) label) t)
    (when entry
      (values t (entry-acc entry) (entry-facts entry)))))

(defun %scan (instructions constants &optional flow)
  "Walk the instructions once. Straight-line code needs no label state."
  (let ((reachable t) (acc nil) (facts nil)
        (branch nil) (refinement nil) (sites '()))
    (do ((tail instructions (rest tail))
         (producer nil (first tail)))
        ((null tail) sites)
      (let* ((instruction (first tail)) (op (first instruction)) (arg (second instruction))
             (transfer (and flow (insn:control-transfer op))))
        (cond ((eq op ':label)
               (multiple-value-setq (reachable acc facts)
                 (%enter flow arg reachable acc facts)))
              ((not reachable))
              (transfer
               (multiple-value-setq (reachable acc facts)
                 (%branch flow instruction transfer (and (eq instruction branch) refinement) acc facts)))
              ((eq op ':lda) (setq acc (register-fact arg facts)))
              ((eq op ':lda-nil) (setq acc ':null))
              ((eq op ':lda-fixnum) (setq acc ':fixnum))
              ((or (eq op ':area-start) (eq op ':check-class)))
              ((or (eq op ':sta) (eq op ':move) (eq op ':mv-bind))
               (multiple-value-setq (acc facts) (%store instruction acc facts)))
              ((insn:type-note-p op)
               (multiple-value-setq (acc facts) (%note instruction acc facts)))
              (t
               (when (or (eq op ':typep-class) (eq op ':type-code))
                 (multiple-value-setq (branch refinement) (%test tail constants producer acc)))
               (multiple-value-bind (result operand) (%value-kinds instruction constants acc facts)
                 (when (or operand (eq op ':vector-call)
                           (eq op ':compare-characters) (eq op ':eql))
                   (setq sites (%record-site sites tail result operand acc facts)))
                 (setq acc result))))))))

(defun %infer (instructions constants label-count vreg-count)
  "Keep only the conclusions of a scan with stable label entries. In
particular the first trip around a loop cannot justify a rewrite."
  (when (zerop label-count)
    (return-from %infer (%scan instructions constants)))
  (let ((flow (make-flow (make-array label-count :initial-element nil)
                         (make-array label-count :initial-element nil) vreg-count)))
    (loop
      (let ((sites (%scan instructions constants flow)))
        (unless (flow-changed flow) (return sites))
        (fill (flow-visited flow) nil)
        (setf (flow-changed flow) nil)))))

;;;; Lowering

(defun %lower-vector-call (tail replacement)
  "Replace a call by a single-value operation if possible. Otherwise
complete its original argument area, preserving tail calls."
  (destructuring-bind (op index area start context) (first tail)
    (declare (ignore op))
    (let* ((slots (insn:area-slots area))
           (last (car (last slots))))
      (cond ((null replacement)
             (setf (first tail) (list ':sta last))
             (push (list (if (eq context ':tail) ':tail-call-global ':call-global) index area)
                   (rest tail)))
            (t
             ;; The first argument of CHAR is now an ordinary virtual
             ;; register, still saved before the index was evaluated.
             (setf (second start) nil
                   (first tail) replacement)
             (case context
               ((:tail) (setf (first (find ':return-mv (rest tail) :key 'first)) ':return))
               ((:mv)
                (let ((result (insn:make-area (list last) 0)))
                  (setf (rest tail) (list* (list ':area-start result) (list ':sta last)
                                           (list ':values result) (rest tail)))))))))))

(defun %lower-character-comparison (tail)
  "Check both arguments in the usual order before comparing their codes."
  (destructuring-bind (op left code comparison) (first tail)
    (declare (ignore op))
    (setf (first tail) (list ':char-code)
          (rest tail) (list* (list ':sta code) (list ':lda left)
                             (list ':char-code) (list comparison code) (rest tail)))))

(defun %word-op-p (op)
  (rassoc op (cdr (assoc ':word *typed-ops*))))

(defun %right-op (op)
  (case op
    ((:add-f32) ':add-right-f32)
    ((:sub-f32) ':sub-right-f32)
    ((:mul-f32) ':mul-right-f32)
    ((:add-f64) ':add-right-f64)
    ((:sub-f64) ':sub-right-f64)
    ((:mul-f64) ':mul-right-f64)))

(defun %combine-operands (instructions vreg-count words floats)
  "Expose single-use intermediates before allocation. Count occurrences
only on the first match. Pairing word loads preserves the counts, and
eliminating a float temporary changes only its own count."
  (let ((counts nil))
    (flet ((single-use-p (store use)
             (when (eql (second store) (second use))
               (unless counts
                 (setq counts (insn:register-occurrences instructions vreg-count)))
               (= 2 (svref counts (second store))))))
      (declare (inline single-use-p))
      ;; The engines may omit the store only when consuming the entire pair.
      (when words
        (loop :for tail :on instructions
              :for (left store index right use) := tail
              :when (and (eq (first left) ':aref1) (eq (first store) ':sta)
                         (eq (first index) ':lda) (eq (first right) ':aref1)
                         (%word-op-p (first use)) (single-use-p store use))
                :do (setf (second tail) (list ':stld-arg (second store) (second index))
                          (cddr tail) (cdddr tail))))
      ;; Keep the left operand in acc. For a literal right operand, use
      ;; the temporary to hold the literal before the left expression.
      (when floats
        (loop :for tail :on instructions
              :for (start producer store load use) := tail
              :for right := (and (eq (first store) ':sta) (%right-op (first use)))
              :when (and right (member (first load) '(:lda :lda-const)) (single-use-p store use))
                :do (cond ((eq (first load) ':lda)
                           (setf (first use) right
                                 (second use) (second load)
                                 (cddr tail) (cddddr tail)))
                          ((and (member (first start) '(:lda :lda-const))
                                (%right-op (first producer)))
                           (setf (first tail) load
                                 (second tail) store
                                 (third tail) start
                                 (fourth tail) producer
                                 (first use) right))))))))

(defun %obsolete-p (instruction)
  "Remove type notes and the area markers of calls replaced by direct operations."
  (or (insn:type-note-p (first instruction))
      (and (eq (first instruction) ':area-start) (null (second instruction)))))

(defun %lower (instructions sites vreg-count)
  (let ((floats nil) (words nil))
    (dolist (site sites)
      (let ((tail (car site)) (replacement (cdr site)))
        (case (caar tail)
          ((:vector-call) (%lower-vector-call tail replacement))
          ((:compare-characters)
           (if replacement (setf (first tail) replacement) (%lower-character-comparison tail)))
          (otherwise
           (setf (first tail) replacement)
           (cond ((%right-op (first replacement)) (setq floats t))
                 ((%word-op-p (first replacement)) (setq words t)))))))
    (setq instructions (delete-if #'%obsolete-p instructions))
    (when (or words floats)
      (%combine-operands instructions vreg-count words floats))
    instructions))

(defun specialize (instructions constants label-count vreg-count)
  "Select operations in the virtual INSTRUCTIONS and remove compiler notes
before allocation."
  (%lower instructions (%infer instructions constants label-count vreg-count) vreg-count))
