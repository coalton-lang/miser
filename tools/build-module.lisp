(defpackage #:miser-internal/tools/build-module
  (:use #:cl)
  (:documentation
   "Compile one or more Lisp source files in order and concatenate their tapes
into a single loadable module tape (e.g. build/modules/miser-gray.tape).

Run as: build/miser-vm build/miser.mir tools/build-module.lisp OUTPUT FILE..."))

(in-package #:miser-internal/tools/build-module)

(destructuring-bind (output &rest inputs) (miser-sys:program-arguments)
  (when (null inputs)
    (error "Usage: build-module.lisp OUTPUT FILE..."))
  (let* ((out (merge-pathnames (miser-sys:parse-native-namestring output)))
         (dir (make-pathname :name nil :type nil :defaults out))
         (stem (pathname-name out))
         (tapes '())
         (index 0))
    (ensure-directories-exist out)
    (unwind-protect
         (progn
           (let ((*compile-verbose* nil)
                 (*compile-print* nil))
             (dolist (input inputs)
               (let ((tape (merge-pathnames (format nil "~A-part-~D.tape" stem index) dir)))
                 (setq index (+ index 1))
                 (compile-file (merge-pathnames (miser-sys:parse-native-namestring input))
                               :output-file tape)
                 (push tape tapes)
                 (when (< index (length inputs))
                   (load tape)))))
           (setq tapes (nreverse tapes))
           (miser-ext:concatenate-tapes out tapes :if-exists ':supersede))
      (dolist (tape tapes)
        (when (probe-file tape)
          (delete-file tape))))
    (format t "~&; wrote ~A~%" output)))
