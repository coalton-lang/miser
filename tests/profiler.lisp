;;;; Run as: build/miser tests/profiler.lisp

(defpackage #:miser-internal/tests/profiler
  (:use #:cl)
  (:documentation "Exercise the optional profiler tape in a release build."))

(in-package #:miser-internal/tests/profiler)

(assert (not (find-package "MISER-PROF")))
(assert (not (find-package "MISER-THREAD")))
(require "miser-prof")
(assert (null (require ':miser-prof)))
(assert (miser-ext:package-locked-p "MISER-PROF"))
(assert (miser-ext:package-locked-p "MISER-THREAD"))

;; A coarse Windows condition timeout can round every short randomized
;; delay to the same 15.6 ms tick. Check for sub-tick gaps, allowing for
;; individual late wakes and for the sampler to start after the sleeper.
#+windows
(let ((profile (miser-prof:profile (:interval 0.002 :max-samples 32) (sleep 0.5)))
      (previous nil)
      (short-gap nil))
  (miser-prof:map-samples
   (lambda (sample)
     (let ((time (miser-prof:sample-time sample)))
       (when (and previous (< 0 (- time previous) 0.012))
         (setq short-gap t))
       (setq previous time)))
   profile)
  (assert short-gap))

(defun recording-fails-p (operation recording)
  (handler-case (progn (funcall operation recording) nil)
    (miser-prof:recording-error (condition)
      (eq recording (miser-prof:recording-error-recording condition)))))

(let ((r (miser-prof:make-recording)))
  (assert (recording-fails-p 'miser-prof:stop r))
  (assert (equal '(1 2) (multiple-value-list
                         (miser-prof:with-recording (r)
                           (assert (recording-fails-p 'miser-prof:start r))
                           (assert (recording-fails-p 'miser-prof:result r))
                           (values 1 2)))))
  (assert (eq (miser-prof:result r) (miser-prof:stop r)))
  (assert (recording-fails-p 'miser-prof:start r)))

(let ((r (miser-prof:make-recording :max-depth 1 :max-samples 2)))
  (assert (eq 'done (catch 'end
                      (miser-prof:with-recording (r)
                        (sleep 0.2)
                        (throw 'end 'done)))))
  (let ((p (miser-prof:result r)))
    (assert (miser-prof:profile-full-p p))
    (assert (= 2 (miser-prof:profile-sample-count p) (miser-prof:profile-truncated p)))
    (assert (= 2 (miser-prof:map-samples
                  (lambda (sample)
                    (assert (miser-prof:sample-truncated-p sample))
                    (assert (= 1 (length (miser-prof:sample-frames sample)))))
                  p :state ':system)))))

(let ((outer (miser-prof:make-recording)))
  (let ((inner (miser-prof:with-recording (outer)
                 (miser-prof:profile () (sleep 0.1)))))
    (assert (not (eq inner (miser-prof:result outer))))
    (assert (plusp (miser-prof:profile-sample-count inner)))
    (assert (plusp (miser-prof:profile-sample-count (miser-prof:result outer))))))
