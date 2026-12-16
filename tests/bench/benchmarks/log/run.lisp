(defpackage #:miser-bench/log
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/log)

(defun run ()
  (let ((scanner (cl-ppcre:create-scanner
                  "^([^ ]+) [^ ]+ [^ ]+ \\[[^\\]]+\\] \".*?\" ([0-9]{3}) (?:[0-9]+|-) "))
        (clients (make-hash-table :test 'equal))
        (statuses (make-hash-table :test 'equal)))
    (with-open-file (in "deps/access-log/Common Data Formats/apache_logs/apache_logs"
                        :external-format #+clisp charset:iso-8859-1 #-clisp ':latin-1)
      (loop for line = (read-line in nil) while line
            do (multiple-value-bind (match fields) (cl-ppcre:scan-to-strings scanner line)
                 (unless match
                   (error "Malformed access log entry."))
                 (incf (gethash (aref fields 0) clients 0))
                 (incf (gethash (aref fields 1) statuses 0)))))
    (unless (and (= 1753 (hash-table-count clients))
                 (equal '(9126 45 164 445 2 213 2 3)
                        (loop for status in '("200" "206" "301" "304" "403" "404" "416" "500")
                              collect (gethash status statuses))))
      (error "Unexpected access log totals."))))
