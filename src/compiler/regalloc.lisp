(defpackage #:miser-internal/compiler/regalloc
  (:use #:cl)
  (:local-nicknames (#:target #:miser-internal/compiler/target))
  (:export
   #:area
   #:make-area
   #:area-p
   #:area-slots
   #:area-gap
   #:area-base
   #:allocate-registers)
  (:documentation
   "Register allocation.

Code generation emits instructions, lists (opcode operand...), whose register
operands are virtual registers, numbered from 0, of which the first are the
parameters. A run of consecutive registers that an instruction needs, such as
a call's arguments, is an AREA in place of the instruction's (register count)
operands, and a pseudo-instruction (:area-start area) marks where the code
that fills it begins. (:label n) marks a jump target.

ALLOCATE-REGISTERS computes the live range of every virtual register and
assigns frame registers by a linear scan over the code. In a function with
many virtual registers, only those that may be live on entry to a label
or the function need bits in the liveness masks. An area is placed
above every register in use where it starts, leaving GAP registers free below
it, three for a call's frame header, so that no register live across a call
is at or above its first argument less three."))

(in-package #:miser-internal/compiler/regalloc)

(defstruct (area (:constructor make-area (slots gap)))
  "A run of consecutive registers: the virtual registers SLOTS, placed at BASE,
with GAP free registers below it."
  slots gap (base nil))

(defun %defining-index (op)
  "Return the position among the operands of an instruction with the opcode OP
of the register operand that it writes, or NIL."
  (case op
    ((:sta :exit-point :protect) 0)
    ((:move) 1)
    (otherwise nil)))

(defun %roles (instruction)
  "Return lists of the virtual registers that INSTRUCTION uses and of those it
defines."
  (let ((op (first instruction))
        (uses '())
        (defs '()))
    (unless (or (eq op ':label) (eq op ':area-start))
      (let ((kinds (target:opcode-operands op))
            (defining (%defining-index op))
            (index 0))
        (dolist (operand (rest instruction))
          (cond ((area-p operand)
                 (cond ((eq op ':mv-bind) (setq defs (append (area-slots operand) defs)))
                       (t (setq uses (append (area-slots operand) uses))))
                 (setq kinds (cddr kinds)))
                ((let ((kind (pop kinds)))
                   (or (eq kind ':reg) (eq kind ':reg16)))
                 (cond ((eql index defining) (push operand defs))
                       (t (push operand uses)))))
          (incf index))))
    (values uses defs)))

(defun %mask (registers numbers)
  "Return the mask of the bits of REGISTERS: by the NUMBERS of the registers, a
vector in which a register without a bit has NIL, or by the registers
themselves if NUMBERS is NIL."
  (let ((mask 0))
    (dolist (register registers mask)
      (let ((number (cond (numbers (svref numbers register))
                          (t register))))
        (when number
          (setf mask (logior mask (ash 1 number))))))))

(defun %label-positions (code)
  "Return a vector of the positions in CODE of its labels, by label number."
  (let ((highest 0))
    (dotimes (position (length code))
      (let ((instruction (svref code position)))
        (when (and (eq (first instruction) ':label) (> (second instruction) highest))
          (setq highest (second instruction)))))
    (let ((positions (make-array (1+ highest) :initial-element nil)))
      (dotimes (position (length code) positions)
        (let ((instruction (svref code position)))
          (when (eq (first instruction) ':label)
            (setf (svref positions (second instruction)) position)))))))

(defun %successors (instruction position labels count)
  "Return the positions that control can reach after INSTRUCTION."
  (let ((next (and (< (1+ position) count) (list (1+ position))))
        (op (first instruction)))
    (case op
      ((:jump) (list (svref labels (second instruction))))
      ((:jump-if-nil :jump-if-not-nil) (cons (svref labels (second instruction)) next))
      ((:jump-if-eq :jump-if-not-eq :jump-if-unbound :catch :protect :exit-point)
       (cons (svref labels (third instruction)) next))
      ((:return :return-mv :throw :exit-to) '())
      (otherwise next))))

(defun %number-globals (code uses defs starts ends)
  "Number the registers that need liveness analysis, returning the maps from
register to bit and back, or two NILs for the identity maps. Fill in STARTS
and ENDS directly for the rest.

If a register is written before any use and no label intervenes between its
first and last occurrences, no jump can enter that interval. Its live range
therefore spans just those occurrences. This keeps a long run of independent
temporaries from making every mask a bignum."
  (let ((count (length starts)))
    ;; No need to compact masks that already fit in a fixnum.
    (when (<= count (integer-length most-positive-fixnum))
      (return-from %number-globals (values nil nil)))
    (let ((numbers (make-array count :initial-element nil))
          (globals '())
          (next 0)
          (boundary 0))
      (dotimes (i (length code))
        (when (eq (first (svref code i)) ':label)
          (setq boundary i))
        (dolist (r (svref uses i))
          (when (or (null (svref starts r)) (< (svref starts r) boundary))
            (setf (svref numbers r) t))
          (setf (svref ends r) i))
        (dolist (r (svref defs i))
          (unless (svref starts r)
            (setf (svref starts r) i))
          (when (< (svref starts r) boundary)
            (setf (svref numbers r) t))
          (setf (svref ends r) i)))
      (dotimes (r count)
        (when (svref numbers r)
          (setf (svref numbers r) next
                (svref starts r) nil
                (svref ends r) nil)
          (push r globals)
          (incf next)))
      (values numbers (coerce (nreverse globals) 'simple-vector)))))

(defun %liveness (code starts ends)
  "Return vectors of the masks of virtual registers live into each instruction
of CODE and of those each instruction defines, and the registers by bit.
Fill in STARTS and ENDS for the registers omitted from the masks."
  (let* ((count (length code))
         (labels (%label-positions code))
         (uses (make-array count))
         (defs (make-array count))
         (successors (make-array count))
         (live-in (make-array count :initial-element 0))
         (backward-p nil)
         (globals nil))
    (dotimes (position count)
      (let ((instruction (svref code position)))
        (multiple-value-bind (used defined) (%roles instruction)
          (let ((next (%successors instruction position labels count)))
            (dolist (successor next)
              (when (<= successor position)
                (setq backward-p t)))
            (setf (svref uses position) used
                  (svref defs position) defined
                  (svref successors position) next)))))
    (multiple-value-bind (numbers registers) (%number-globals code uses defs starts ends)
      (setq globals registers)
      (dotimes (i count)
        (setf (svref uses i) (%mask (svref uses i) numbers)
              (svref defs i) (%mask (svref defs i) numbers))))
    ;; A pass from the end settles code without backward jumps at once, since
    ;; every successor of an instruction comes after it. Loops take passes
    ;; until nothing changes.
    (do ((changed t))
        ((not changed))
      (setf changed nil)
      (do ((position (1- count) (1- position)))
          ((minusp position))
        (let ((out 0))
          (dolist (next (svref successors position))
            (setf out (logior out (svref live-in next))))
          (let ((in (logior (svref uses position) (logandc2 out (svref defs position)))))
            (unless (= in (svref live-in position))
              (setf (svref live-in position) in
                    changed backward-p))))))
    (values live-in defs globals)))

(defun %set-bits (table mask value registers)
  "Store VALUE in TABLE, a simple vector, at the register of each set bit of
MASK: the element of REGISTERS at the bit's number, or if REGISTERS is NIL,
the number itself."
  (do ((rest mask))
      ((zerop rest))
    (let ((bit (1- (integer-length rest))))
      (setf (svref table (cond (registers (svref registers bit))
                               (t bit)))
            value)
      (setq rest (logxor rest (ash 1 bit))))))

(defun %intervals (code vreg-count parameter-count)
  "Return vectors of the first and last positions at which each virtual register
is live or written. %LIVENESS fills in local intervals directly. Visit each
remaining bit only where it is first seen, scanning forward for its start
and backward for its end."
  (let ((starts (make-array vreg-count :initial-element nil))
        (ends (make-array vreg-count :initial-element nil))
        (count (length code))
        (seen 0))
    (multiple-value-bind (live-in defs globals) (%liveness code starts ends)
      (do ((position (1- count) (1- position)))
          ((minusp position))
        (let ((new (logandc2 (logior (svref live-in position) (svref defs position)) seen)))
          (unless (zerop new)
            (%set-bits ends new position globals)
            (setq seen (logior seen new)))))
      (setq seen 0)
      (dotimes (position count)
        (let ((new (logandc2 (logior (svref live-in position) (svref defs position)) seen)))
          (unless (zerop new)
            (%set-bits starts new position globals)
            (setq seen (logior seen new))))))
    (dotimes (vreg parameter-count)
      (setf (svref starts vreg) 0
            (svref ends vreg) (or (svref ends vreg) 0)))
    (values starts ends)))

(defun %drop-ended (ranges position)
  "Return RANGES, conses whose car is where a range ends, destructively, without
those that end before POSITION."
  (let ((head (cons nil ranges)))
    (do ((previous head))
        ((null (cdr previous)) (cdr head))
      (cond ((< (car (cadr previous)) position) (setf (cdr previous) (cddr previous)))
            (t (setq previous (cdr previous)))))))

(defun %free-p (occupancy register start end)
  "True if REGISTER is free from START to END. Ranges that end before START are
dropped, since later ranges start later."
  (let ((ranges (%drop-ended (svref occupancy register) start)))
    (setf (svref occupancy register) ranges)
    (dolist (range ranges t)
      (when (<= (cdr range) end)
        (return nil)))))

(defun %occupy (occupancy register start end)
  (push (cons end start) (svref occupancy register)))

(defun %register-limit (code vreg-count)
  "Return a number of frame registers that the assignments for CODE stay below:
one for each virtual register, and the gaps below its areas."
  (let ((limit (1+ vreg-count)))
    (dotimes (position (length code) limit)
      (let ((instruction (svref code position)))
        (when (eq (first instruction) ':area-start)
          (incf limit (area-gap (second instruction))))))))

(defun %area-base (area position active)
  "Return the base of AREA, which starts at POSITION: above every register of the
ACTIVE ranges, (end . register), that reach it, plus its gap."
  (let ((highest -1))
    (dolist (range active)
      (when (and (>= (car range) position) (> (cdr range) highest))
        (setq highest (cdr range))))
    (+ highest 1 (area-gap area))))

(defun %assign (code vreg-count parameter-count starts ends &optional fixed)
  "Assign a frame register to every virtual register with a live range, and to
each virtual register of FIXED, a list of (vreg register), its register.
Return the vector of assignments."
  (let ((registers (make-array vreg-count :initial-element nil))
        (occupancy (make-array (%register-limit code vreg-count) :initial-element nil))
        (by-start (make-array (length code) :initial-element '()))
        (active '()))
    (dotimes (vreg parameter-count)
      (setf (svref registers vreg) vreg)
      (%occupy occupancy vreg 0 (svref ends vreg))
      (push (cons (svref ends vreg) vreg) active))
    (dolist (entry fixed)
      (destructuring-bind (vreg register) entry
        (setf (svref registers vreg) register)
        (%occupy occupancy register (svref starts vreg) (svref ends vreg))
        (push (cons (svref ends vreg) register) active)))
    (do ((vreg (1- vreg-count) (1- vreg)))
        ((< vreg parameter-count))
      (when (and (svref starts vreg) (not (svref registers vreg)))
        (push vreg (svref by-start (svref starts vreg)))))
    (dotimes (position (length code))
      (let ((instruction (svref code position)))
        (when (eq (first instruction) ':area-start)
          (setq active (%drop-ended active position))
          (let* ((area (second instruction))
                 (register (%area-base area position active)))
            (setf (area-base area) register)
            (dolist (slot (area-slots area))
              (setf (svref registers slot) register)
              (when (svref starts slot)
                (%occupy occupancy register (svref starts slot) (svref ends slot)))
              (incf register)))))
      (dolist (vreg (svref by-start position))
        (unless (svref registers vreg)
          (setf (svref registers vreg)
                (do ((register 0 (1+ register)))
                    ((%free-p occupancy register position (svref ends vreg)) register)))
          (%occupy occupancy (svref registers vreg) position (svref ends vreg)))
        (push (cons (svref ends vreg) (svref registers vreg)) active)))
    registers))

(defun %instruction-area (instruction)
  "Return the area among the operands of INSTRUCTION, or NIL."
  (dolist (operand (rest instruction) nil)
    (when (area-p operand)
      (return operand))))

(defun %map-registers (instruction function)
  "Return INSTRUCTION with each register operand outside its areas replaced by
the result of calling FUNCTION on it."
  (let ((op (first instruction)))
    (cond ((or (eq op ':label) (eq op ':area-start)) instruction)
          (t (let ((kinds (target:opcode-operands op))
                   (operands '()))
               (dolist (operand (rest instruction) (cons op (nreverse operands)))
                 (push (cond ((area-p operand) (setq kinds (cddr kinds)) operand)
                             ((let ((kind (pop kinds)))
                                (or (eq kind ':reg) (eq kind ':reg16)))
                              (funcall function operand))
                             (t operand))
                       operands)))))))

(defun %rewrite (instruction registers)
  "Return INSTRUCTION with its register operands replaced by frame registers."
  (%map-registers instruction (lambda (vreg) (svref registers vreg))))

;;;; Distant registers

(defparameter *narrow-limit* (ash 1 (* 8 (target:operand-size ':reg)))
  "The number of frame registers that a narrow register operand can name.")

(defun %routed-p (instruction)
  "True if INSTRUCTION, with frame registers, has a register operand beyond the
narrow registers and no wide form, so that a scratch register must carry the
operand. Every instruction with an area has a wide form."
  (let ((op (first instruction)))
    (and (not (eq op ':label))
         (not (target:wide-form op))
         (let ((kinds (target:opcode-operands op)))
           (dolist (operand (rest instruction) nil)
             (cond ((area-p operand) (setq kinds (cddr kinds)))
                   ((and (eq (pop kinds) ':reg) (>= operand *narrow-limit*)) (return t))))))))

(defun %route (instruction scratch)
  "Return instructions that do what INSTRUCTION, with frame registers, does, with
each of its register operands beyond the narrow registers carried by one of
the SCRATCH registers: moved there before INSTRUCTION if it reads it, and
from there after INSTRUCTION if it writes it."
  (let* ((op (first instruction))
         (kinds (target:opcode-operands op))
         (defining (%defining-index op))
         (before '())
         (after '())
         (operands '())
         (index 0))
    (dolist (operand (rest instruction))
      (cond ((area-p operand)
             (setq kinds (cddr kinds))
             (push operand operands))
            ((and (eq (pop kinds) ':reg) (>= operand *narrow-limit*))
             (let ((register (pop scratch)))
               (cond ((eql index defining) (push (list ':move register operand) after))
                     (t (push (list ':move operand register) before)))
               (push register operands)))
            (t (push operand operands)))
      (setq index (+ index 1)))
    (append (nreverse before) (list (cons op (nreverse operands))) (nreverse after))))

(defun %frame-size (registers parameter-count)
  "Return the number of frame registers that the assignments REGISTERS use, at
least PARAMETER-COUNT."
  (let ((size parameter-count))
    (dotimes (vreg (length registers) size)
      (let ((register (svref registers vreg)))
        (when (and register (>= register size))
          (setq size (1+ register)))))))

(defun %scratch-needed-p (code registers)
  "True if, with the assignments REGISTERS, an instruction of CODE needs a scratch
register to carry an operand."
  (dotimes (position (length code) nil)
    (let ((instruction (svref code position)))
      (when (and (not (eq (first instruction) ':area-start))
                 (%routed-p (%rewrite instruction registers)))
        (return t)))))

(defun %assign-with-scratch (code vreg-count parameter-count starts ends fixed-start)
  "Assign frame registers to CODE again with two more virtual registers, for
scratch registers. They get the narrow registers just above the parameters
and span all of CODE, or if FIXED-START, the two highest narrow registers from
the position FIXED-START on. Return the assignments and a list of the scratch
registers, or NIL if a scratch register is not narrow."
  (let ((wide-starts (make-array (+ vreg-count 2) :initial-element (or fixed-start 0)))
        (wide-ends (make-array (+ vreg-count 2) :initial-element (1- (length code)))))
    (replace wide-starts starts)
    (replace wide-ends ends)
    (let* ((registers (%assign code (+ vreg-count 2) parameter-count wide-starts wide-ends
                               (and fixed-start
                                    (list (list vreg-count (- *narrow-limit* 2))
                                          (list (1+ vreg-count) (1- *narrow-limit*))))))
           (scratch (list (svref registers vreg-count) (svref registers (1+ vreg-count)))))
      (and (< (max (first scratch) (second scratch)) *narrow-limit*)
           (values registers scratch)))))

(defun %relocate-parameters (instructions vreg-count parameter-count)
  "Return INSTRUCTIONS with the parameters in the two highest narrow registers
moved, just after the first instruction, which sets up the frame, to new
virtual registers numbered from VREG-COUNT, which stand for them after that,
so that those registers can be scratch registers. Also return the number of
virtual registers and the position of the first instruction after the moves."
  (let ((renames '())
        (moves '())
        (next vreg-count))
    (dolist (parameter (list (- *narrow-limit* 2) (1- *narrow-limit*)))
      (when (< parameter parameter-count)
        (push (cons parameter next) renames)
        (push (list ':move parameter next) moves)
        (setq next (+ next 1))))
    (values (cons (first instructions)
                  (append (nreverse moves)
                          (mapcar (lambda (instruction)
                                    (%map-registers instruction
                                                    (lambda (vreg)
                                                      (or (cdr (assoc vreg renames)) vreg))))
                                  (rest instructions))))
            next
            (1+ (length renames)))))

(defun %code-vector (instructions)
  (let ((code (make-array (length instructions)))
        (position 0))
    (dolist (instruction instructions code)
      (setf (svref code position) instruction)
      (setq position (+ position 1)))))

(defun %remove-round-trips (instructions starts ends)
  "Splice out STA R, LDA R when they span R's entire live interval. Use
virtual registers: a later instruction can reuse the same frame register."
  (let ((head (cons nil instructions))
        (position 0))
    (do ((previous head))
        ((null (cdr previous)) (cdr head))
      (let* ((store (second previous))
             (load (third previous))
             (r (second store)))
        (cond ((and (eq (first store) ':sta) (eq (first load) ':lda)
                    (= r (second load))
                    (eql (svref starts r) position)
                    (eql (svref ends r) (1+ position)))
               (setf (cdr previous) (cdddr previous))
               (incf position 2))
              (t (setq previous (cdr previous))
                 (incf position)))))))

(defun %assign-registers (instructions vreg-count parameter-count &optional relocated)
  "Assign frame registers to INSTRUCTIONS with %ASSIGN, and if an operand then
needs a scratch register, assign them again with scratch registers. If the
parameters leave no narrow register for them, as in a function with hundreds
of parameters, the two highest narrow registers become scratch registers once
%RELOCATE-PARAMETERS moves the parameters in them; RELOCATED is the position
after the moves once it has. Return the instructions, the assignments, and a
list of the scratch registers, if any."
  (let ((code (%code-vector instructions)))
    (multiple-value-bind (starts ends) (%intervals code vreg-count parameter-count)
      (let ((registers (%assign code vreg-count parameter-count starts ends)))
        (cond ((not (and (> (%frame-size registers parameter-count) *narrow-limit*)
                         (%scratch-needed-p code registers)))
               (values (%remove-round-trips instructions starts ends) registers '()))
              (t (multiple-value-bind (registers scratch)
                     (%assign-with-scratch code vreg-count parameter-count starts ends relocated)
                   (cond (scratch (values (%remove-round-trips instructions starts ends)
                                          registers scratch))
                         (t (multiple-value-bind (relocated count after)
                                (%relocate-parameters instructions vreg-count parameter-count)
                              (%assign-registers relocated count parameter-count after)))))))))))

(defun allocate-registers (instructions vreg-count parameter-count)
  "Assign frame registers to the virtual registers of INSTRUCTIONS, a list, whose
first PARAMETER-COUNT virtual registers are the parameters. Return the
instructions with frame registers and without :area-start, and the frame size."
  (multiple-value-bind (instructions registers scratch)
      (%assign-registers instructions vreg-count parameter-count)
    (let ((frame-size (%frame-size registers parameter-count))
          (result '()))
      (dolist (instruction instructions)
        (let ((area (%instruction-area instruction)))
          (when area
            (let ((top (+ (area-base area) (length (area-slots area)))))
              (when (> top frame-size)
                (setq frame-size top)))))
        (unless (eq (first instruction) ':area-start)
          (let ((rewritten (%rewrite instruction registers)))
            (cond ((and scratch (%routed-p rewritten))
                   (dolist (each (%route rewritten scratch))
                     (push each result)))
                  (t (push rewritten result))))))
      (values (nreverse result) frame-size))))