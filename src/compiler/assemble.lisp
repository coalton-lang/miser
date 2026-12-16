(defpackage #:miser-internal/compiler/assemble
  (:use #:cl)
  (:import-from #:miser-ext #:defglobal)
  (:local-nicknames (#:target #:miser-internal/compiler/target)
                    (#:regalloc #:miser-internal/compiler/regalloc))
  (:export
   #:template
   #:make-template
   #:template-p
   #:template-name
   #:template-frame-size
   #:template-constants
   #:template-bytecode
   #:template-debug-info
   #:assemble)
  (:documentation
   "The assembler.

ASSEMBLE simplifies control flow before allocating frame registers and
encodes bytecode as src/layout.lisp specifies. It uses wide instructions
when operands do not fit in a byte and 32-bit jumps when 16 bits do not
reach. ENTRY, which has no wide form, has first claim on the constant
pool, followed by special variables, global functions, and structures."))

(in-package #:miser-internal/compiler/assemble)

(defstruct (template (:constructor make-template (&optional name)))
  "A code template: the host's representation of a target template. DEBUG-INFO
is the octets of its debug info record, or NIL."
  name
  (frame-size 0)
  (constants #() :type simple-vector)
  (bytecode (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) (*)))
  (debug-info nil))

(defglobal *inverse-jumps*
  '((:jump-if-nil . :jump-if-not-nil) (:jump-if-not-nil . :jump-if-nil)
    (:jump-if-eq . :jump-if-not-eq) (:jump-if-not-eq . :jump-if-eq))
  "Conditional jumps and their inverses.")

(defun %expand-operand (operand)
  (cond ((regalloc:area-p operand)
         (list (regalloc:area-base operand) (length (regalloc:area-slots operand))))
        (t (list operand))))

(defun %operands (instruction)
  "Return the operands of INSTRUCTION with an area expanded to its base and size."
  (mapcan '%expand-operand (rest instruction)))

(defun %prepare (instruction order)
  "Return INSTRUCTION ready to be encoded: with an area operand expanded to
its base and size, constants renumbered by ORDER, and in its narrow form if
its operands fit, or else its wide form."
  (let ((op (first instruction))
        (operands (rest instruction))
        (prepared '())
        (narrow t))
    (dolist (operand operands)
      (when (regalloc:area-p operand)
        (setq operands (%operands instruction))
        (return)))
    (dolist (spec (nth-value 2 (target:opcode-encoding op)))
      (let* ((kind (first spec))
             (operand (pop operands))
             (value (cond ((or (eq kind ':const) (eq kind ':const16)) (aref order operand))
                          (t operand))))
        (unless (or (eq kind ':jump16) (eq kind ':jump32) (<= (third spec) value (fourth spec)))
          (setq narrow nil))
        (push value prepared)))
    (setq prepared (nreverse prepared))
    (cond (narrow (cons op prepared))
          ((target:wide-form op) (cons (target:wide-form op) prepared))
          (t (error "Operands out of range for ~S: ~S" op prepared)))))

(defun %jump-operand-index (op)
  (and (not (eq op ':label))
       (position-if (lambda (kind) (member kind '(:jump16 :jump32))) (target:opcode-operands op))))

(defun %jump-to (instruction op label)
  "Return INSTRUCTION with opcode OP and its last operand changed to LABEL."
  (cond ((and (eq op (first instruction)) (eql label (car (last instruction)))) instruction)
        ((cddr instruction) (list op (second instruction) label))
        (t (list op label))))

(defun %expand (instruction long label)
  "Return the instructions for INSTRUCTION, with a 32-bit jump if LONG. The
labels that a long instruction needs are numbered LABEL and LABEL + 1. An
instruction with only a 16-bit form, such as a conditional jump without an
inverse or CATCH, sends control to a 32-bit jump just after it, which the
code that continues after the instruction jumps over."
  (let* ((op (first instruction))
         (index (%jump-operand-index op)))
    (cond ((or (not long) (null index)) (list instruction))
          ((eq op ':jump) (list (cons ':jump-w (rest instruction))))
          ((eq op ':store-jump)
           (list (list ':sta (second instruction)) (list ':jump-w (third instruction))))
          ((assoc op *inverse-jumps*)
           (list (%jump-to instruction (cdr (assoc op *inverse-jumps*)) label)
                 (list ':jump-w (car (last instruction)))
                 (list ':label label)))
          (t (let ((operands (copy-list (rest instruction))))
               (setf (nth index operands) (1+ label))
               (list (cons op operands)
                     (list ':jump label)
                     (list ':label (1+ label))
                     (list ':jump-w (nth index (rest instruction)))
                     (list ':label label)))))))

(defun %size (instruction)
  (cond ((eq (first instruction) ':label) 0)
        (t (target:opcode-size (first instruction)))))

(defun %jump-offset (instruction offset labels)
  "Return the jump offset of INSTRUCTION, at OFFSET, or NIL if it has no jump."
  (let ((index (%jump-operand-index (first instruction))))
    (and index
         (- (svref labels (nth index (rest instruction)))
            (+ offset (%size instruction))))))

(defun %label-offsets (instructions)
  "Return a vector of the offsets of the labels of INSTRUCTIONS, which are
numbers, indexed by label, and the size of INSTRUCTIONS in bytes."
  (let ((highest -1))
    (dolist (instruction instructions)
      (when (and (eq (first instruction) ':label) (> (second instruction) highest))
        (setq highest (second instruction))))
    (let ((labels (make-array (1+ highest) :initial-element nil))
          (offset 0))
      (dolist (instruction instructions (values labels offset))
        (cond ((eq (first instruction) ':label) (setf (svref labels (second instruction)) offset))
              (t (incf offset (%size instruction))))))))

(defun %relax (instructions)
  "Return the expanded instructions, with 32-bit jumps where 16 bits do not
reach, their size in bytes, and their label offsets."
  (multiple-value-bind (labels size) (%label-offsets instructions)
    ;; In code this short, every jump reaches with 16 bits.
    (cond ((< size 32768) (values instructions size labels))
          (t (%relax-long instructions (length labels))))))

(defun %relax-long (instructions first-label)
  "Return what %RELAX does for INSTRUCTIONS too long for every jump to reach
with 16 bits, making the jumps that do not reach 32-bit ones until all reach.
The labels that a 32-bit jump needs are numbered from FIRST-LABEL, two for
each instruction."
  (let ((longs (make-array (length instructions) :initial-element nil)))
    (loop
      (let* ((groups (loop :for instruction :in instructions
                           :for index :from 0
                           :collect (%expand instruction (svref longs index)
                                             (+ first-label (* 2 index)))))
             (flat (reduce 'append groups :from-end t))
             (offset 0)
             (changed nil))
        (multiple-value-bind (labels size) (%label-offsets flat)
          (loop :for group :in groups
                :for index :from 0
                :do (dolist (instruction group)
                      (let ((jump (%jump-offset instruction offset labels)))
                        (when (and jump
                                   (not (svref longs index))
                                   (not (<= -32768 jump 32767))
                                   (member ':jump16 (target:opcode-operands (first instruction))))
                          (setf (svref longs index) t
                                changed t)))
                      (incf offset (%size instruction))))
          (unless changed
            (return (values flat size labels))))))))

(defun %encode (instructions labels size)
  "Return the SIZE bytes of bytecode for INSTRUCTIONS."
  (let ((bytes (make-array size :element-type '(unsigned-byte 8)))
        (offset 0))
    (dolist (instruction instructions bytes)
      (unless (eq (first instruction) ':label)
        (multiple-value-bind (number length specs) (target:opcode-encoding (first instruction))
          (let ((end (+ offset length))
                (index (+ offset 1))
                (operands (rest instruction)))
            (target:set-octet bytes offset number)
            (dolist (spec specs)
              (let* ((kind (first spec))
                     (operand (pop operands))
                     (value (cond ((or (eq kind ':jump16) (eq kind ':jump32))
                                   (- (svref labels operand) end))
                                  (t operand))))
                (unless (<= (third spec) value (fourth spec))
                  (error "Operand ~S does not fit ~S in ~S" value kind instruction))
                (dotimes (i (second spec))
                  (target:set-octet bytes index (logand (ash value (* -8 i)) 255))
                  (incf index))))
            (setq offset end)))))))

(defun %constant-rank (instruction)
  "Return the constant that INSTRUCTION names, if any, and its rank.
ENTRY has no wide form. Give the next indices to frequently used names."
  (case (first instruction)
    ((:entry :debug-entry) (values (second instruction) 0))
    ((:lda-special :sta-special :lda-global :sta-global :lda-function :bind :struct-ref :struct-typep)
     (values (second instruction) 1))
    ((:struct-set :struct-set-w) (values (third instruction) 1))
    ((:lda-const :call-global :tail-call-global :make-closure
      :lda-const-w :call-global-w :tail-call-global-w :make-closure-w
      :lda-special-w :sta-special-w :lda-global-w :sta-global-w
      :lda-function-w :bind-w :struct-ref-w :struct-typep-w)
     (values (second instruction) 2))
    (otherwise nil)))

(defun %constant-order (instructions count)
  "Return the new indices of the constants still used, in rank order, and
their number. Unused constants have no index."
  (let ((ranks (make-array count :initial-element 3))
        (order (make-array count :initial-element nil))
        (next 0))
    (dolist (instruction instructions)
      (multiple-value-bind (constant rank) (%constant-rank instruction)
        (when constant
          (setf (svref ranks constant) (min rank (svref ranks constant))))))
    (dotimes (rank 3)
      (dotimes (index count)
        (when (= (svref ranks index) rank)
          (setf (svref order index) next)
          (incf next))))
    (values order next)))

(defun %jump-p (op)
  "True if OP transfers control to its last operand without other effects."
  (case op
    ((:jump :jump-w :jump-if-nil :jump-if-not-nil :jump-if-eq :jump-if-not-eq :jump-if-unbound) t)
    (otherwise nil)))

(defun %terminator-p (op)
  "True if control never continues after an instruction with the opcode OP with
the next instruction."
  (case op
    ((:jump :jump-w :store-jump :return :return-mv :throw :exit-to) t)
    (otherwise nil)))

(defun %label-starts (instructions)
  "Index the tails of INSTRUCTIONS immediately after each label."
  (let ((highest -1))
    (dolist (instruction instructions)
      (when (eq (first instruction) ':label)
        (setq highest (max highest (second instruction)))))
    (let ((starts (make-array (1+ highest) :initial-element nil)))
      (loop :for tail :on instructions
            :for instruction := (first tail)
            :when (eq (first instruction) ':label)
              :do (setf (svref starts (second instruction)) (rest tail)))
      starts)))

(defun %final-label (op label starts)
  "Follow adjacent labels and unconditional jumps from LABEL. On the taken
edge of a test of acc for NIL, the same test must still succeed."
  ;; A longer chain must repeat a label.
  (dotimes (i (length starts) label)
    (let ((next (first (svref starts label))))
      (unless (or (member (first next) '(:label :jump))
                  (and (eq (first next) op) (member op '(:jump-if-nil :jump-if-not-nil))))
        (return label))
      (setf label (second next)))))

(defun %falls-to-p (instructions label)
  "True if LABEL is among the labels that start INSTRUCTIONS."
  (dolist (instruction instructions nil)
    (cond ((not (eq (first instruction) ':label)) (return nil))
          ((eql (second instruction) label) (return t)))))

(defun %thread-jump (tail starts)
  "Thread the jump at TAIL, inverting a conditional around a jump first.
Neither change moves a label, so STARTS stays valid."
  (let* ((instruction (first tail))
         (op (first instruction))
         (label (car (last instruction)))
         (inverse (and (eq (first (second tail)) ':jump) (cdr (assoc op *inverse-jumps*))))
         (after (and inverse (member ':label (cddr tail) :key 'first))))
    (when (and after (%falls-to-p after label))
      (setf op inverse
            label (second (second tail))
            (cdr tail) after))
    (setf label (%final-label op label starts)
          (first tail) (%jump-to instruction op label))
    label))

(defun %load-p (op)
  "True if instructions with the opcode OP only load acc."
  (case op
    ((:lda :lda-nil :lda-t :lda-fixnum :lda-const :lda-closed) t)
    (otherwise nil)))

(defun %next-instruction (instructions)
  "Return the first of INSTRUCTIONS that is not a label, or NIL."
  (dolist (instruction instructions nil)
    (unless (eq (first instruction) ':label)
      (return instruction))))

(defun %register-instruction-p (instruction op register)
  "True if INSTRUCTION is (OP REGISTER)."
  (and (eq (first instruction) op)
       (eql (second instruction) register)
       (null (cddr instruction))))

(defun %useless-p (instruction previous following)
  "True if INSTRUCTION, after the instruction PREVIOUS and before the instructions
FOLLOWING, does nothing: a store of acc in a register already holding it,
a load of the register it was just stored in, a load of acc that the
next instruction replaces."
  (let ((op (first instruction)))
    (cond ((eq op ':sta)
           (or (%register-instruction-p previous ':lda (second instruction))
               (%register-instruction-p previous ':sta (second instruction))))
          ((%load-p op)
           (or (and (eq op ':lda) (%register-instruction-p previous ':sta (second instruction)))
               (let ((next (first (%next-instruction following))))
                 (or (%load-p next)
                     (member next '(:call :call-global :tail-call :tail-call-global)))))))))

(defun %remove-useless (instructions uses)
  "Remove useless instructions, including branches to the next instruction.
A deleted branch can leave its target free to fuse with its predecessor."
  (let ((head (cons nil instructions)))
    (do ((removed t))
        ((not removed) (cdr head))
      (setq removed nil)
      (do ((previous head))
          ((null (cdr previous)))
        (let* ((instruction (second previous))
               (op (first instruction))
               (following (cddr previous))
               (target (and (%jump-p op) (car (last instruction)))))
          (cond ((and (eq op ':label) (zerop (svref uses (second instruction))))
                 (setf (cdr previous) following))
                ((or (and target (%falls-to-p following target))
                     (%useless-p instruction (first previous) following))
                 (when target
                   (decf (svref uses target)))
                 (setf (cdr previous) following
                       removed t))
                (t (setq previous (cdr previous)))))))))

(defun %prune-blocks (instructions uses)
  "Splice out dead blocks and unused labels from a fresh instruction list."
  (let ((head (cons nil instructions)))
    (do ((previous head))
        ((null (cdr previous)) (cdr head))
      (let* ((instruction (second previous))
             (dead (if (eq (first instruction) ':label)
                       (zerop (or (svref uses (second instruction)) 0))
                       (%terminator-p (first (first previous))))))
        (cond (dead (setf (cdr previous) (cddr previous)))
              (t (setq previous (cdr previous))))))))

(defun %control-flow (instructions)
  "Thread reachable jumps and count their targets before allocating registers.
NIL means a label has not been reached, zero means only by fall-through.
Schedule the code after each label just once, even on a backward edge."
  (let* ((starts (%label-starts instructions))
         (uses (make-array (length starts) :initial-element nil))
         (work (and (plusp (length starts)) (list instructions))))
    (do () ((null work))
      (do ((tail (pop work) (rest tail)))
          ((null tail))
        (let* ((instruction (first tail))
               (op (first instruction))
               (target (cond ((%jump-p op) (%thread-jump tail starts))
                             ((member op '(:catch :exit-point :protect :protect-w :store-jump))
                              (car (last instruction))))))
          (cond (target
                 (unless (svref uses target)
                   (push (svref starts target) work)
                   (setf (svref uses target) 0))
                 (incf (svref uses target)))
                ((eq op ':label)
                 (when (svref uses (second instruction))
                   (return))
                 (setf (svref uses (second instruction)) 0)))
          (when (%terminator-p op)
            (return)))))
    (values (%prune-blocks instructions uses) uses)))

(defun %acc-replaced-p (instruction)
  "True if INSTRUCTION sets acc without reading it, so that the value acc had
before it is dead."
  (and instruction
       (member (first instruction)
               '(:lda :lda-nil :lda-t :lda-fixnum :lda-const :lda-closed :lda-special
                 :lda-global :lda-function :call :call-global :tail-call :tail-call-global :apply
                 :tail-apply :lda-w :lda-const-w :lda-closed-w :lda-special-w
                 :lda-global-w :lda-function-w :call-w :call-global-w :tail-call-w :tail-call-global-w
                 :apply-w :tail-apply-w))))

(defun %fused-op (first second following)
  "The opcode for two adjacent narrow instructions, in operand order.
MOVE, unlike LDA followed by STA, leaves the old accumulator intact."
  (case first
    ((:lda)
     (case second
       ((:sta) (and (%acc-replaced-p (%next-instruction following)) ':move))
       ((:car) ':ld-car)
       ((:cdr) ':ld-cdr)
       ((:return) ':ld-return)
       ((:typep-class) ':ld-type)
       ((:less) ':ld-less)
       ((:less-eq) ':ld-less-eq)
       ((:add-fixnum) ':ld-addi)
       ((:add) ':ld-add)
       ((:aref1) ':ld-aref1)))
    ((:sta)
     (case second
       ((:lda) ':stld)
       ((:jump) ':store-jump)))))

(defun %compact (instruction)
  "Choose the transfer encoding after fusion, while labels are still symbolic."
  (let ((op (first instruction)))
    (cond ((and (eq op ':sta) (< (second instruction) 16))
           (list (target:opcode-name (+ target:+short-store-base+ (second instruction)))))
          ((and (or (eq op ':move) (eq op ':stld))
                (< (second instruction) 16) (< (third instruction) 16))
           (list (if (eq op ':move) ':move4 ':stld4)
                 (+ (second instruction) (ash (third instruction) 4))))
          (t instruction))))

(defun %fuse (instructions)
  "Fuse after operand widening and before jump relaxation. A label that
could let control enter a pair in the middle keeps the instructions apart."
  (do ((tail instructions (rest tail)))
      ((null tail) instructions)
    (let* ((first (first tail))
           (second (second tail))
           (op (%fused-op (first first) (first second) (cddr tail))))
      ;; A one-byte store followed by a fused load can beat STLD when
      ;; the loaded register does not fit in a packed pair.
      (when (and (eq op ':stld) (< (second first) 16) (>= (second second) 16)
                 (%fused-op ':lda (first (third tail)) (cdddr tail)))
        (setq op nil))
      (when op
        (setf first (list* op (second first) (rest second))
              (cdr tail) (cddr tail)))
      (setf (first tail) (%compact first)))))

(defun assemble (template instructions frame-size constants &key virtual-register-count)
  "Fill in TEMPLATE with the bytecode of INSTRUCTIONS and its constants.
With VIRTUAL-REGISTER-COUNT, take ownership of the instruction list spine.
FRAME-SIZE then counts just the parameters; allocate the rest of the frame
for the reachable instructions."
  (multiple-value-bind (code uses)
      (%control-flow (if virtual-register-count instructions (copy-list instructions)))
    (when virtual-register-count
      (multiple-value-setq (code frame-size)
        (regalloc:allocate-registers code virtual-register-count frame-size)))
    (setq code (%remove-useless code uses))
    (multiple-value-bind (order count) (%constant-order code (length constants))
      (let ((final (make-array count)))
        (loop :for tail :on code
              :unless (eq (first (first tail)) ':label)
                :do (setf (first tail) (%prepare (first tail) order)))
        (dotimes (index (length constants))
          (when (svref order index)
            (setf (aref final (svref order index)) (aref constants index))))
        (multiple-value-bind (expanded size labels) (%relax (%fuse code))
          (setf (template-frame-size template) frame-size
                (template-constants template) final
                (template-bytecode template) (%encode expanded labels size)))
        template))))
