(defpackage #:miser-bench/maxima
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/maxima)

(defun check-residuals (actual expected)
  (unless (and (maxima::$listp actual) (equal (rest actual) expected))
    (error "Expected Schwarzschild residuals ~S, got ~S." expected actual)))

(defun run ()
  (let ((*package* (find-package "MAXIMA"))
        (*read-default-float-format* 'double-float)
        (*standard-output* (make-broadcast-stream))
        (maxima::*merror-signals-$error-p* t)
        (maxima::$showtime nil)
        ;; Avoid probing the user's directory or testing its filesystem cache.
        (maxima::$file_search_cache nil)
        (maxima::$file_search_maxima
          (maxima::make-mlist-l '("deps/maxima/share/tensor/*.mac"
                                  "deps/maxima/share/diffequations/*.mac")))
        (residuals nil))
    ;; Maintain Maxima's previous result (%) without interactive demo pauses.
    ;; The second kill(all) follows the field-equation check; the plot follows cgeodesic.
    (with-open-file (in "deps/maxima/share/tensor/schwarz.dem")
      (loop for input = (maxima::mread in)
            for expression = (third input)
            for operator = (and (consp expression) (caar expression))
            unless input do (error "Incomplete Schwarzschild demo.")
            when (eq operator 'maxima::$kill) do (setf residuals maxima::$%)
            do (setf maxima::$% (maxima::toplevel-macsyma-eval expression))
            until (eq operator 'maxima::$cgeodesic)))
    (unless (eq maxima::$% 'maxima::$done)
      (error "Maxima failed to compute the geodesics."))
    (check-residuals residuals '(0 0 0))
    (with-input-from-string (in "[scurvature(), ratsimp(kinvariant - 48*m^2/r^6)];")
      (check-residuals (maxima::meval* (third (maxima::mread in))) '(0 0)))))
