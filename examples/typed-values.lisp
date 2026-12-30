;;;; Run with build/miser examples/typed-values.lisp.

(defpackage #:miser-internal/examples/typed-values
  (:use #:cl)
  (:local-nicknames (#:v #:miser-ext)))
(in-package #:miser-internal/examples/typed-values)

(v:defvalue reading
  (channel (unsigned-byte 16)) (sample (signed-byte 32))
  (limit (signed-byte 32)) (delta (signed-byte 32))
  (x double-float) (gain double-float) (scaled double-float)
  (phase (complex single-float)))

(defun readings (n layout)
  (let ((a (v:make-value-array 'reading n :layout layout)))
    (dotimes (i n a)
      (setf (aref a i) (make-reading (mod i 4) (mod i 8) 4 0 0.0d0 0.5d0 0.0d0 #c(1.0 -1.0))))))

(defun summarize (layout)
  (let ((a (readings 8 layout)))
    (v:value-map! a '(delta) '- '(sample) '(limit))
    (v:value-convert! a '(x) '(delta))
    (v:value-map! a '(scaled) '* '(x) '(gain))
    (let ((high (v:value-filter a (v:value-compare a '> '(sample) '(limit)))))
      (format t "~A: ~D over limit, scaled excess ~S, phase sum ~S~%"
              layout (length high) (v:value-sum high '(scaled)) (v:value-sum high '(phase))))))

(defun measure (a dst op left right passes)
  (v:value-map! a dst op left right)
  (let ((start (get-internal-real-time)))
    (dotimes (i passes) (v:value-map! a dst op left right))
    (let ((ticks (- (get-internal-real-time) start)))
      (format t "~A ~,3F ns/record, checksum ~S~%" (first dst)
              (/ (* ticks 1.0d9) internal-time-units-per-second (length a) passes)
              (v:value-sum a dst)))))

(dolist (layout '(:aos :soa)) (summarize layout))
(let ((a (readings 32768 ':soa)))
  (v:value-convert! a '(x) '(sample))
  (measure a '(delta) '- '(sample) '(limit) 32)
  (measure a '(scaled) '* '(x) '(gain) 32))
