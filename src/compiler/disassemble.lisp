(defpackage #:miser-internal/compiler/disassemble
  (:use #:cl)
  (:local-nicknames (#:target #:miser-internal/compiler/target))
  (:export
   #:decode)
  (:documentation
   "The disassembler: bytecode back to instructions, for tests, debugging, and
the image validator."))

(in-package #:miser-internal/compiler/disassemble)

(defun %read-operand (bytecode offset kind)
  "Return the operand of KIND at OFFSET in BYTECODE."
  (let* ((size (target:operand-size kind))
         (value 0))
    (when (> (+ offset size) (length bytecode))
      (error "Truncated operand at ~D." offset))
    (dotimes (i size)
      (setf value (logior value (ash (aref bytecode (+ offset i)) (* 8 i)))))
    (cond ((and (target:operand-signed-p kind) (logbitp (1- (* 8 size)) value))
           (- value (ash 1 (* 8 size))))
          (t value))))

(defun decode (bytecode)
  "Return the instructions of BYTECODE, a vector of octets, as a list of
(offset opcode operand...), with jump operands as absolute offsets."
  (let ((offset 0)
        (instructions '()))
    (loop
      (unless (< offset (length bytecode))
        (return (nreverse instructions)))
      (let* ((start offset)
             (name (or (target:opcode-name (aref bytecode offset))
                       (error "Invalid opcode ~D at ~D." (aref bytecode offset) offset)))
             (kinds (target:opcode-operands name))
             (operands '()))
        (incf offset)
        (dolist (kind kinds)
          (push (%read-operand bytecode offset kind) operands)
          (incf offset (target:operand-size kind)))
        (push (list* start name (mapcar (lambda (kind operand)
                                          (cond ((member kind '(:jump16 :jump32))
                                                 (+ offset operand))
                                                (t operand)))
                                        kinds (nreverse operands)))
              instructions)))))
