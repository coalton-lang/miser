(defpackage #:miser-internal/tests/xc/genesis
  (:use #:cl #:miser-internal/tests/xc/run)
  (:local-nicknames (#:build #:miser-internal/bootstrap/build)
                    (#:order #:miser-internal/build-order)
                    (#:genesis #:miser-internal/bootstrap/genesis)
                    (#:image #:miser-internal/tests/xc/image)
                    (#:host #:miser-internal/bootstrap/host)
                    (#:target #:miser-internal/compiler/target)
                    (#:compile-file #:miser-internal/compiler/compile-file)
                    (#:tape #:miser-internal/compiler/tape))
  (:documentation "Tests of genesis and the cold world."))

(in-package #:miser-internal/tests/xc/genesis)

(require :asdf)

(deftest subset-selection
  (flet ((rejects (enable disable)
           (handler-case (progn (order:subset-omissions ':complete :enable enable :disable disable) nil)
             (simple-error () t))))
    (check (rejects '(:gray-streams) '()) "Gray streams are a module, not a world feature")
    (check (rejects '() '(:threads)) "Threads are a module, not a world feature")
    (check (rejects '(:loop) '(:loop)) "Conflicting requests were accepted")
    (check (rejects '() '(:anything)) "Unknown feature was accepted"))
  (let ((micro (order:subset-omissions ':microcl))
        (same (order:subset-omissions ':complete
                                     :disable '(:processes :clos :extended-format :loop
                                                :transcendentals :pretty-printer :development-tools))))
    (check (equal micro same) "Equivalent subsets did not canonicalize")
    (let ((order:*omitted-features* micro))
      (check (not (member ':ansi-cl (order:target-features))) "Subset claims ANSI CL")
      (let ((abi (order:tape-abi-fingerprint 1)))
        (check (/= 1 abi) "Subset shares the full tape ABI")
        (let ((order:*omitted-features*
                (order:subset-omissions ':microcl :enable '(:extended-format))))
          (check (/= abi (order:tape-abi-fingerprint 1)) "FORMAT variants share a tape ABI"))))))

(defun %lisp-command (script read-base)
  "Return the command that loads the file SCRIPT in a new process of this host
Lisp, SBCL or CCL, with its initial *READ-BASE* set to READ-BASE."
  (let ((sbcl (find-package '#:sb-ext))
        (settings (format nil "(setf *read-base* ~D)" read-base)))
    (cond (sbcl (list (namestring (symbol-value (find-symbol "*RUNTIME-PATHNAME*" sbcl)))
                      "--eval" settings "--script" script))
          (t (list (first (symbol-value (find-symbol "*COMMAND-LINE-ARGUMENT-LIST*" '#:ccl)))
                   "--no-init" "--batch" "--eval" settings "--load" script "--eval" "(quit)")))))

(defun %fresh-build (read-base)
  "Build the cold world in a new process of this host Lisp, as a build normally
runs, check it, and return its octets. A build in this process would see what
earlier builds and tests left in the cross-compiler's environment."
  (let ((path (merge-pathnames "build/cold.mir" host:*root*)))
    (funcall (find-symbol "RUN-PROGRAM" '#:uiop)
             (%lisp-command (namestring (merge-pathnames "tools/build-world.lisp" host:*root*))
                            read-base)
             :output nil :error-output nil)
    (image:validate-world (image:read-world path))
    (with-open-file (stream path :element-type '(unsigned-byte 8))
      (let ((octets (make-array (file-length stream) :element-type '(unsigned-byte 8))))
        (read-sequence octets stream)
        octets))))

(deftest cold-world-is-valid-and-deterministic
  (check (equalp (%fresh-build 10) (%fresh-build 16)) "cold worlds differ across initial read bases"))

(deftest setf-function-cells
  (let ((path (merge-pathnames "build/xc-test/cells.tape" host:*root*))
        (name (list 'setf (intern "CELL-TEST" '#:miser-xc-user))))
    (ensure-directories-exist path)
    (tape:write-tape path (list (list ':call 'miser-internal/kernel/primitives:%defun name
                                      (compile-file:compile-template '(lambda (value) value)))))
    (let* ((image (genesis:genesis (list path)))
           (cell (find (target:widetag ':function-cell) (genesis::image-objects image)
                       :key 'genesis::gobject-widetag))
           (function (and cell (svref (genesis::gobject-words cell) 1))))
      (check (and (genesis::gobject-p function)
                  (= (genesis::gobject-widetag function) (target:widetag ':template)))
             "the function cell of (setf cell-test) does not hold its function"))))

(deftest saved-structure-constants
  (let ((structure (tape:compiler-object ':structure 'node 2)))
    (tape:compiler-object ':patch structure 0 nil)
    (tape:compiler-object ':patch structure 1 (vector structure))
    (tape:compiler-object ':patch structure 0 structure)
    (let* ((image (genesis:genesis nil (list (list ':call 'identity structure))))
           (instance (find-if (lambda (object)
                                (and (= (genesis::gobject-widetag object)
                                        (target:widetag ':structure-instance))
                                     (= (genesis::gobject-info object) 2)))
                              (genesis::image-objects image)))
           (slots (and instance (genesis::gobject-words instance))))
      (check (and slots (eq instance (svref slots 1))
                  (eq instance (svref (genesis::gobject-words (svref slots 2)) 0)))
             "genesis lost the fixups to the structure or its vector"))))

(deftest flonums
  (flet ((word (double) (genesis:flonum-word double)))
    (check (= (word 0d0) (genesis:layout-constant ':flonum-positive-zero)) "+0")
    (check (= (word -0d0) (genesis:layout-constant ':flonum-negative-zero)) "-0")
    (dolist (boxed (list (scale-float 1d0 -255) (- (scale-float 1d0 -255)) 1d300
                         least-positive-double-float))
      (check (null (word boxed)) "~S is not boxed" boxed))
    (dolist (double (list 1d0 -1d0 pi 1d-70 1d70 (scale-float 1d0 -254) (scale-float 1d0 255)))
      (let* ((word (word double))
             (bits (logior (ash word -3) (ash (ldb (byte 3 0) word) 61))))
        (check (and (= (logand word 3) 2)
                    (= (dpb (cond ((logbitp 63 word) 1) (t 2)) (byte 2 61) bits)
                       (tape:double-float-bits double)))
               "~S does not round-trip as a flonum" double)))))
