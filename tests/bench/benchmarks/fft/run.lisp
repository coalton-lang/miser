(defpackage #:miser-bench/fft
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/fft)

(defparameter *samples*
  (with-open-file (in
                   "deps/pocketsphinx/test/data/librivox/sense_and_sensibility_01_austen_64kb-0880.wav"
                   :element-type '(unsigned-byte 8))
    ;; This WAV has a 44-byte header and signed little-endian 16-bit mono PCM.
    (file-position in 44)
    (let ((samples (make-array (/ (- (file-length in) 44) 2)
                               :element-type 'bordeaux-fft:complex-sample)))
      (dotimes (i (length samples) samples)
        (let* ((word (+ (read-byte in) (ash (read-byte in) 8)))
               (signed (if (logbitp 15 word) (- word #x10000) word)))
          (setf (aref samples i) (complex (/ signed 32768d0) 0d0)))))))

(defun spectrogram (samples)
  (let* ((size 512)
         (hop (/ size 2))
         (frames (1+ (floor (- (length samples) size) hop)))
         (bins (1+ (/ size 2)))
         (power (make-array (list frames bins) :element-type 'double-float)))
    (dotimes (frame frames power)
      (let* ((center (+ (* frame hop) (/ size 2)))
             (spectrum (bordeaux-fft:windowed-fft samples center size 'bordeaux-fft:hann)))
        (dotimes (bin bins)
          (setf (aref power frame bin) (expt (abs (aref spectrum bin)) 2)))))))

(defun run ()
  (let* ((power (spectrogram *samples*))
         (total (loop for i below (array-total-size power) sum (row-major-aref power i))))
    (assert (equal (array-dimensions power) '(185 257)))
    (assert (< (abs (- total 18398.11814717338d0)) 1d-6))
    (assert (< (abs (- (aref power 150 5) 39.19938354717512d0)) 1d-8))))
