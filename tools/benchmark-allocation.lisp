(defpackage #:miser-internal/tools/benchmark-allocation
  (:use #:cl)
  (:import-from #:miser-internal/kernel/primitives #:%primitive)
  (:documentation
   "Measure allocation and elapsed time. Run from the repository root
after make release:

  build/miser tools/benchmark-allocation.lisp blocks source format tree expand
  build/miser tools/benchmark-allocation.lisp self build/bench.mir

Omit the names to run all small workloads. Each runs once before timing.
SELF runs tools/self-host.lisp once and writes the named world.

The CSV reports elapsed and GC time in microseconds, bytes allocated,
collection count, live bytes before and after the workload, final committed
heap size, and the result. Both live samples follow two full collections.
These are VM heap counters, not process RSS. Compare runs in fresh
processes with the same input files."))

(in-package #:miser-internal/tools/benchmark-allocation)

(defun %profile-start ()
  (%primitive 'heap-statistics))

(defun %profile-end ()
  (%primitive 'heap-statistics))

(defun %collect ()
  (miser-ext:gc :full t)
  (miser-ext:gc :full t)
  (%primitive 'heap-statistics))

(defun %measure (name function)
  (let ((expected (unless (eq name 'self) (funcall function))))
    (%collect)
    (let* ((before (%profile-start))
           (start (get-internal-real-time))
           (answer (funcall function))
           (elapsed (- (get-internal-real-time) start))
           (after (%profile-end))
           (final (%collect)))
      (unless (or (eq name 'self) (equal answer expected))
        (error "~S: got ~S, expected ~S." name answer expected))
      (format t "~&RESULT,~A,~D,~D,~D,~D,~D,~D,~D,~S~%"
              name elapsed (- (svref after 1) (svref before 1))
              (- (svref after 3) (svref before 3)) (- (svref after 4) (svref before 4))
              (svref before 2) (svref final 2) (svref final 5) answer)
      (finish-output))))

(defparameter *line* "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ!")
(defparameter *block*
  (with-output-to-string (out)
    (dotimes (i 64)
      (write-string *line* out)
      (write-char #\Newline out))))

(defun %prepare-text ()
  (with-open-file (out "build/allocation.txt" :direction ':output :if-exists ':supersede
                                            :external-format ':utf-8)
    (dotimes (i 256)
      (write-string *block* out))))

(defun %blocks ()
  (let ((buffer (make-string 4096)))
    (with-open-file (stream "build/allocation.txt" :external-format ':utf-8)
      (dotimes (i 256)
        (unless (and (= (read-sequence buffer stream) 4096) (string= buffer *block*))
          (error "Bad block ~D." i)))
      (unless (zerop (read-sequence buffer stream))
        (error "Expected end of file."))
      (* 256 (length buffer)))))

(defun %elements ()
  (let ((buffer (make-array 1024 :element-type '(unsigned-byte 8) :fill-pointer 512))
        (sum 0))
    (dotimes (pass 512 sum)
      (dotimes (i (length buffer))
        (setf (elt buffer i) (logand i 255))
        (incf sum (elt buffer i))))))

(defun %octets ()
  (let ((sum 0))
    (dotimes (i 65536 sum)
      (dotimes (j 8)
        (incf sum (ldb (byte 8 (* 8 j)) (- i 32768)))))))

(defun %binary ()
  (with-open-file (out "build/allocation.bin" :direction ':output :if-exists ':supersede
                                              :element-type '(unsigned-byte 8))
    (dotimes (i 262144)
      (write-byte (logand i 255) out)))
  (let ((buffer (make-array 4096 :element-type '(unsigned-byte 8))))
    (with-open-file (in "build/allocation.bin" :element-type '(unsigned-byte 8))
      (dotimes (pass 64)
        (unless (= 4096 (read-sequence buffer in)) (error "Short read."))
        (dotimes (i 4096)
          (unless (= (aref buffer i) (logand i 255)) (error "Bad octet."))))
      (when (read-byte in nil) (error "Long read.")))
    262144))

(defun %append ()
  (let ((outer '(a b c)) (sum 0))
    (dotimes (i 250000 sum)
      (let* ((local (if (zerop (logand i 3)) '(d e) nil))
             (env (append local outer)))
        (unless (eq (if local (cddr env) env) outer)
          (error "APPEND copied the tail."))
        (incf sum (length env))))))

(defun %append-long ()
  (let ((prefix (make-list 256)) (total 0))
    (dotimes (i 4000 total)
      (incf total (length (append prefix '(end)))))))

(defun %append-apply ()
  (let ((args (make-list 100 :initial-element '(x))) (total 0))
    (dotimes (i 5000 total)
      (incf total (length (apply #'append args))))))

(defun %lines ()
  (with-open-file (stream "build/allocation.txt" :external-format ':utf-8)
    (dotimes (i 16384)
      (unless (string= *line* (read-line stream))
        (error "Bad line ~D." i)))
    (when (read-line stream nil)
      (error "Expected end of file."))
    16384))

(defun %read-source ()
  (let ((*package* (find-package '#:cl-user))
        (*read-eval* nil)
        (sum 0))
    (dotimes (i 10 sum)
      (with-open-file (stream "src/kernel/lists.lisp")
        (loop for form = (read stream nil stream)
              until (eq form stream)
              do (incf sum (length form)))))))

(defun %format ()
  (let ((total 0))
    (dotimes (i 10000 total)
      (incf total (length (format nil "~A:~D ~S" "input" i '(a b c)))))))

(defun %concat ()
  (let ((total 0))
    (dotimes (i 20000 total)
      (let ((s (concatenate 'string "<<" *line* ">>")))
        (unless (string= s *line* :start1 2 :end1 65)
          (error "Bad concatenation."))
        (incf total (length s))))))

(defun %wide ()
  (let* ((s (make-string 128 :initial-element (code-char #x3bb)))
         (inputs (make-list 32 :initial-element s))
         (total 0))
    (dotimes (i 300 total)
      (let ((result (apply #'concatenate 'string inputs)))
        (unless (and (= (length result) 4096) (char= (schar result 4095) (char s 0)))
          (error "Bad UTF-8 concatenation."))
        (incf total (length result))))))

(defun %tree ()
  (let ((tree '((a b) (c d e) (f g h i) (j k))) (sum 0))
    (dotimes (i 50000 sum)
      (let ((result (mapcar (lambda (branch) (subst 'z 'e branch)) tree)))
        (when (find 'z (second result)) (incf sum))))))

(defun %expand ()
  (let ((clauses '(for x in xs when (oddp x) collect (* x 2)))
        (count 0))
    (dotimes (i 10000 count)
      (when (eq 'block (car (miser-internal/loop/loop:expand-loop clauses)))
        (incf count)))))

(defun %index ()
  (let ((table (make-hash-table :test 'equal))
        (keys (make-array 1000))
        (sum 0))
    (dotimes (i 1000)
      (setf (aref keys i) (write-to-string i)
            (gethash (aref keys i) table) i))
    (dotimes (pass 100 sum)
      (dotimes (i 1000)
        (incf sum (gethash (aref keys i) table))))))

(defun %self ()
  (load "tools/self-host.lisp"))

(let ((arguments (miser-sys:program-arguments))
      (workloads '((blocks %blocks) (elements %elements) (octets %octets) (binary %binary)
                   (append %append) (long %append-long) (spread %append-apply)
                   (lines %lines) (source %read-source)
                   (format %format) (concat %concat) (wide %wide) (tree %tree) (index %index)
                   (expand %expand))))
  (format t "~&record,name,us,bytes,gcs,gc_us,live_before,live_after,heap_after,result~%")
  (cond ((and (= 2 (length arguments)) (string-equal "self" (first arguments)))
         (%measure 'self '%self))
        (t (dolist (arg (or arguments (mapcar #'car workloads)))
             (let ((entry (or (assoc arg workloads :test #'string-equal)
                              (error "Unknown workload ~A." arg))))
               (when (member (car entry) '(blocks lines))
                 (%prepare-text))
               (%measure (car entry) (second entry)))))))

;; Let an external process sample the working set before the VM exits.
(when (miser-sys:getenv "MISER_BENCH_WAIT")
  (read-line))
