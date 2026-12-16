(defpackage #:miser-bench/imago
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/imago)

(defparameter *astronaut* (imago:read-png "deps/scikit-image/skimage/data/astronaut.png"))
(defparameter *chelsea* (imago:read-png "deps/scikit-image/skimage/data/chelsea.png"))

(defun checksum (image)
  (loop with pixels = (imago:image-pixels image)
        with hash = 0
        for i below (array-total-size pixels)
        do (setf hash (logand #xffffffff (+ (* 31 hash) (row-major-aref pixels i))))
        finally (return hash)))

(defun check-thumbnail (image expected-sharp expected-edges)
  (let* ((height (round (* 128 (imago:image-height image)) (imago:image-width image)))
         (thumbnail (imago:resize image 128 height))
         (sharp (imago:sharpen thumbnail))
         (edges (imago:edge-detect (imago:convert-to-grayscale thumbnail))))
    (assert (= (checksum sharp) expected-sharp))
    (assert (= (checksum edges) expected-edges))))

(defun run ()
  (check-thumbnail *astronaut* 3754662991 841291316)
  (check-thumbnail *chelsea* 730274756 336465752))
