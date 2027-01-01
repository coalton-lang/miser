;;;; Run as: build/miser tests/cffi.lisp after sbcl --script tools/libraries.lisp,
;;;; or load this file with the CFFI port already loaded. Pass the path to
;;;; CFFI's libfsbv to check by-value arguments too (tests/bench/README.md).

(defpackage #:miser-internal/tests/cffi
  (:use #:cl))

(in-package #:miser-internal/tests/cffi)

(unless (find-package "ASDF")
  (load "build/libraries/miser-asdf/asdf.lisp"))

(unless (find-package "CFFI")
  (asdf:initialize-source-registry
   `(:source-registry
     ,@(loop for name in '("alexandria" "trivial-features" "babel" "miser-cffi")
             collect `(:directory ,(truename (format nil "build/libraries/~A/" name))))
     :ignore-inherited-configuration))
  (asdf:load-system "cffi"))

(let ((text (coerce (list #\a (code-char #x1F30E) #\z) 'string))
      (calls '()))
  (cffi:with-foreign-string ((ptr bytes) (progn (push 1 calls) text)
                             :end (progn (push 2 calls) 2) :encoding ':utf-8
                             :start (progn (push 3 calls) 1) :null-terminated-p nil)
    (assert (equal '(3 2 1) calls))
    (assert (= bytes 4))
    (assert (equal '(240 159 140 142)
                   (loop for i below bytes collect (cffi:mem-ref ptr ':uint8 i))))
    (assert (equal (list (subseq text 1 2) bytes)
                   (multiple-value-list
                    (cffi:foreign-string-to-lisp ptr :encoding ':utf-8 :count bytes))))))

(cffi:with-foreign-string ((ptr size) "ab" :encoding ':utf-16le)
  (assert (= size 6))
  (let ((tail (cffi:lisp-string-to-foreign "x" ptr (- size 2) :offset 2 :encoding ':utf-16le)))
    (assert (cffi:pointer-eq tail (cffi:inc-pointer ptr 2))))
  (assert (equal '("x" 2)
                 (multiple-value-list
                  (cffi:foreign-string-to-lisp ptr :offset 2 :encoding ':utf-16le)))))

(assert (equal '(nil)
               (multiple-value-list
                (cffi:foreign-string-to-lisp (cffi:null-pointer) :encoding ':utf-8))))

(defun encoded-size (encoding)
  (let ((cffi:*default-foreign-encoding* encoding))
    (cffi:with-foreign-string ((ptr n) "abc")
      (assert (string= "abc" (cffi:foreign-string-to-lisp ptr :encoding encoding)))
      n)))

(assert (= 4 (encoded-size ':utf-8)))
(assert (= 8 (encoded-size ':utf-16le)))

(multiple-value-bind (ptr free-p)
    (cffi:convert-to-foreign "abc" '(:string :encoding :ascii :free-to-foreign nil))
  (unwind-protect
       (progn
         (assert (not free-p))
         (assert (equal (list ptr nil)
                        (multiple-value-list
                         (cffi:convert-to-foreign ptr '(:string :encoding :ascii)))))
         (assert (equal (list "abc" ptr)
                        (cffi:convert-from-foreign ptr '(:string+ptr :encoding :ascii)))))
    (cffi:foreign-string-free ptr)))

#+miser-ffi-libraries
(let ((strlen (cffi:foreign-symbol-pointer "strlen")))
  (cffi:with-foreign-string (ptr "abc" :encoding ':ascii)
    (flet ((measure (s)
             (cffi:foreign-funcall-pointer strlen () (:string :encoding :ascii) s :size)))
      (assert (= 3 (measure "abc") (measure ptr)))
      ;; A borrowed pointer should need little more than the argument vector.
      (let ((before (miser-ext:get-bytes-consed)))
        (dotimes (i 1000)
          (assert (= 3 (measure ptr))))
        (assert (< (- (miser-ext:get-bytes-consed) before) 64000))))))

#+miser-ffi-full
(progn
  (cffi:defctype signed-word :long)
  (cffi:defcstruct item (value signed-word) (index :int))
  (cffi:defcstruct packet (item (:struct item)) (flags (:array :unsigned-long 2)))
  ;; Simulate both long widths without calling native code under the wrong ABI.
  (let* ((type (cffi::parse-type '(:struct packet)))
         (descriptor (cffi::%miser-fsbv-type type))
         (size (cffi:foreign-type-size type)))
    (dolist (width '(4 8))
      (let ((miser-internal/ext/ffi::*long-bytes* width))
        (assert (= size (miser-ffi:foreign-type-size descriptor))))))

  (cffi:defcallback add-words :unsigned-long ((x :long) (y :unsigned-long))
    (+ x y))
  (let ((max (1- (ash 1 (* 8 (cffi:foreign-type-size ':unsigned-long))))))
    (assert (= (- max 5)
               (cffi:foreign-funcall-pointer (cffi:callback add-words) ()
                 :long -5 :unsigned-long max :unsigned-long)))))

#+(and miser-ffi-libraries miser-ffi-full)
(progn
  (cffi:defcstruct (pair :class pair-type) (a :int) (b :int))
  (defmethod cffi:expand-from-foreign (pointer (type pair-type))
    `(values (cffi:foreign-slot-value ,pointer '(:struct pair) 'a)
             (cffi:foreign-slot-value ,pointer '(:struct pair) 'b)))
  (defmethod cffi:expand-into-foreign-memory (value (type pair-type) pointer)
    `(setf (cffi:foreign-slot-value ,pointer '(:struct pair) 'a) (car ,value)
           (cffi:foreign-slot-value ,pointer '(:struct pair) 'b) (cdr ,value)))
  (assert (equal '(3 2)
                 (multiple-value-list
                  (cffi:foreign-funcall "div" :int 17 :int 5 (:struct pair)))))
  (when (miser-sys:program-arguments)
    (let ((lib (cffi:load-foreign-library (first (miser-sys:program-arguments)))))
      (unwind-protect
           (let ((fn (cffi:foreign-symbol-pointer "doublepair" :library lib)))
             (flet ((twice (value)
                      (multiple-value-list
                       (cffi:foreign-funcall-pointer fn () (:struct pair) value (:struct pair)))))
               (assert (equal '(6 -10) (twice '(3 . -5))))
               (cffi:with-foreign-object (p '(:struct pair))
                 (setf (cffi:mem-ref p '(:struct pair)) '(4 . 7))
                 (assert (equal '(8 14) (twice p))))))
        (cffi:close-foreign-library lib)))))
