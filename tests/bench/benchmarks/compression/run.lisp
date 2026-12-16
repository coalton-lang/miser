(defpackage #:miser-bench/compression
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/compression)

(defun read-octets (path)
  (with-open-file (in path :element-type '(unsigned-byte 8))
    (let ((bytes (make-array (file-length in) :element-type '(unsigned-byte 8))))
      (unless (= (length bytes) (read-sequence bytes in))
        (error "Short read of ~A." path))
      bytes)))

(defun run ()
  (dolist (name '("alice29.txt" "asyoulik.txt" "cp.html" "fields.c" "grammar.lsp"
                  "kennedy.xls" "lcet10.txt" "plrabn12.txt" "ptt5" "sum" "xargs.1"))
    (let* ((path (merge-pathnames name #p"deps/canterbury/canterbury/"))
           (bytes (read-octets path))
           (gzip (salza2:compress-data bytes 'salza2:gzip-compressor))
           (decoded (chipz:decompress nil 'chipz:gzip gzip)))
      (unless (and (plusp (length bytes)) (equalp bytes decoded))
        (error "Failed to round-trip ~A." name)))))
