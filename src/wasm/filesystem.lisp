;;; Only the browser world has these hosts and the flat module directory.
(setf (logical-pathname-translations "MISER") '(("**;*.*.*" "/miser/**/*.*"))
      (logical-pathname-translations "OPFS") '(("**;*.*.*" "/opfs/**/*.*")))
(push #p"/miser/" miser-ext:*module-directories*)

;; Load the bridge in the browser, never while saving this world on the host.
(push (lambda () (require "jffi")) miser-sys:*init-hooks*)
