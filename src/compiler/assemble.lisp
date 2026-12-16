(defpackage #:miser-internal/compiler/assemble
  (:use #:cl)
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

ASSEMBLE encodes instructions with frame registers into bytecode as
src/layout.lisp specifies, choosing the wide form of an instruction whose
register or constant operand does not fit in a byte, a 32-bit jump where a
16-bit offset does not reach, and placing first the constants that ENTRY,
which has no wide form, and the instructions on special variables, global
functions, and structures name."))

(in-package #:miser-internal/compiler/assemble)

(defstruct (template (:constructor make-template (&optional name)))
  "A code template: the host's representation of a target template. DEBUG-INFO
is the octets of its debug info record, or NIL."
  name
  (frame-size 0)
  (constants #() :type simple-vector)
  (bytecode (make-array 0 :element-type '(unsigned-byte 8)) :type (simple-array (unsigned-byte 8) (*)))
  (debug-info nil))

(defparameter *inverse-jumps*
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
           (list (append (list (cdr (assoc op *inverse-jumps*))) (butlast (rest instruction))
                         (list label))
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
  "Return the constant that INSTRUCTION names, if it is one that %CONSTANT-ORDER
places early, and its rank: 0 for ENTRY's, which has no wide form, and 1 for
the others that instructions name often, whose narrow forms are shorter."
  (case (first instruction)
    ((:entry :debug-entry) (values (second instruction) 0))
    ((:lda-special :sta-special :lda-function :bind :struct-ref :struct-typep)
     (values (second instruction) 1))
    ((:struct-set) (values (third instruction) 1))
    (otherwise nil)))

(defun %constant-order (instructions count)
  "Return a vector mapping old constant indices to new ones, so that ENTRY's
constant comes first, then the others that %CONSTANT-RANK ranks, then the rest."
  (let ((ranks (make-array count :initial-element 2))
        (order (make-array count))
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
    order))

(defun %jump-p (op)
  "True if instructions with the opcode OP have a last operand that is a label
they may jump to."
  (case op
    ((:jump :jump-if-nil :jump-if-not-nil :jump-if-eq :jump-if-not-eq :jump-if-unbound) t)
    (otherwise nil)))

(defun %terminator-p (op)
  "True if control never continues after an instruction with the opcode OP with
the next instruction."
  (case op
    ((:jump :return :return-mv :throw :exit-to) t)
    (otherwise nil)))

(defun %label-targets (instructions)
  "Return a vector, indexed by label number, of the instruction after each label
of INSTRUCTIONS, whose labels are numbers."
  (let ((highest 0))
    (dolist (instruction instructions)
      (when (eq (first instruction) ':label)
        (setq highest (max highest (second instruction)))))
    (let ((targets (make-array (1+ highest) :initial-element nil))
          (pending '()))
      (dolist (instruction instructions targets)
        (cond ((eq (first instruction) ':label) (push (second instruction) pending))
              (t (dolist (label pending)
                   (setf (svref targets label) instruction))
                 (setf pending '())))))))

(defun %final-label (label targets)
  "Return the label that a jump to LABEL reaches by following unconditional jumps."
  (let ((seen '()))
    (loop
      (let ((next (svref targets label)))
        (when (or (not (eq (first next) ':jump)) (member label seen))
          (return label))
        (push label seen)
        (setf label (second next))))))

(defun %falls-to-p (instructions label)
  "True if LABEL is among the labels that start INSTRUCTIONS."
  (dolist (instruction instructions nil)
    (cond ((not (eq (first instruction) ':label)) (return nil))
          ((eql (second instruction) label) (return t)))))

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
next instruction replaces, or a jump to the label that follows it."
  (let ((op (first instruction)))
    (case op
      ((:sta) (or (%register-instruction-p previous ':lda (second instruction))
                  (%register-instruction-p previous ':sta (second instruction))))
      ((:jump) (%falls-to-p following (second instruction)))
      (otherwise
       (and (%load-p op)
            (or (and (eq op ':lda) (%register-instruction-p previous ':sta (second instruction)))
                (%load-p (first (%next-instruction following)))))))))

(defun %remove-useless (instructions)
  "Return INSTRUCTIONS without the useless ones, which removing others can make."
  (let ((result '())
        (removed nil))
    (do ((tail instructions (rest tail)))
        ((null tail))
      (cond ((%useless-p (first tail) (first result) (rest tail)) (setq removed t))
            (t (push (first tail) result))))
    (setf result (nreverse result))
    (cond (removed (%remove-useless result))
          (t result))))

(defun %peephole (instructions)
  "Return INSTRUCTIONS with jumps to unconditional jumps sent to their final
targets, and without unreachable code and useless instructions."
  (let ((targets (%label-targets instructions))
        (reachable '())
        (dead nil))
    (dolist (instruction instructions)
      (cond ((eq (first instruction) ':label)
             (setf dead nil)
             (push instruction reachable))
            ((not dead)
             (push (cond ((%jump-p (first instruction))
                          (append (butlast instruction)
                                  (list (%final-label (car (last instruction)) targets))))
                         (t instruction))
                   reachable)
             (when (%terminator-p (first instruction))
               (setf dead t)))))
    (%remove-useless (nreverse reachable))))

(defun %acc-replaced-p (instruction)
  "True if INSTRUCTION sets acc without reading it, so that the value acc had
before it is dead."
  (and instruction
       (member (first instruction)
               '(:lda :lda-nil :lda-t :lda-fixnum :lda-const :lda-closed :lda-special
                 :lda-function :call :call-global :tail-call :tail-call-global :apply
                 :tail-apply :lda-w :lda-const-w :lda-closed-w :lda-special-w
                 :lda-function-w :call-w :call-global-w :tail-call-w :tail-call-global-w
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

(defun %fuse (instructions)
  "Fuse after operand widening and before jump relaxation. A label that
could let control enter a pair in the middle keeps the instructions apart."
  (let ((result '()))
    (do ((tail instructions (rest tail)))
        ((null tail) (nreverse result))
      (let* ((first (first tail))
             (second (second tail))
             (op (%fused-op (first first) (first second) (cddr tail))))
        (cond (op
               (push (list* op (second first) (rest second)) result)
               (setq tail (rest tail)))
              (t (push first result)))))))

(defun assemble (template instructions frame-size constants)
  "Fill in TEMPLATE with the bytecode of INSTRUCTIONS, a list with frame
registers, its FRAME-SIZE, and its CONSTANTS, a vector. Return TEMPLATE."
  (let* ((instructions (%peephole instructions))
         (order (%constant-order instructions (length constants)))
         (prepared (mapcar (lambda (instruction)
                             (cond ((eq (first instruction) ':label) instruction)
                                   (t (%prepare instruction order))))
                           instructions))
         (final (make-array (length constants))))
    (dotimes (index (length constants))
      (setf (aref final (aref order index)) (aref constants index)))
    (multiple-value-bind (expanded size labels) (%relax (%fuse prepared))
      (setf (template-frame-size template) frame-size
            (template-constants template) final
            (template-bytecode template) (%encode expanded labels size)))
    template))
