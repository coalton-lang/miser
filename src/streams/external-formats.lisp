(defpackage #:miser-internal/streams/external-formats
  (:use #:cl #:miser-internal/kernel/primitives)
  (:import-from #:miser-ext
                #:stream-encoding-error #:stream-encoding-error-code
                #:stream-decoding-error #:stream-decoding-error-octets)
  (:export
   #:parse-external-format
   #:external-format-designator
   #:code-size
   #:encode-code
   #:decode-code
   #:stream-encoding-error
   #:stream-encoding-error-code
   #:stream-decoding-error
   #:stream-decoding-error-octets)
  (:documentation
   "External formats: how file streams encode characters as bytes.

An external format designator is a name or a list of a name and options. The
names are :UTF-8, the default, which :DEFAULT also names;
:LATIN-1; :ASCII; :UTF-16LE and :UTF-16BE; and :UTF-32LE and :UTF-32BE; with
the aliases of %CODEC. The option :NEWLINE :CRLF writes #\\Newline as CR LF and
reads CR LF as #\\Newline, where the default, :LF, leaves them alone. The
option :REPLACEMENT, a character or string, takes the place of characters that
cannot be encoded and of bytes that cannot be decoded, instead of a
STREAM-ENCODING-ERROR or STREAM-DECODING-ERROR. As in strings, the Unicode
encodings carry surrogate code points like any others, so that every character
can be written in them and read back.

A codec is the keyword that names an encoding. Encoding and decoding work on
the bytes of a u8-vector."))

(in-package #:miser-internal/streams/external-formats)

(define-condition stream-encoding-error (stream-error)
  ((code :initarg :code :reader stream-encoding-error-code))
  (:report (lambda (condition stream)
             (format stream "~S cannot encode the character with code ~D in ~S."
                     (stream-error-stream condition) (stream-encoding-error-code condition)
                     (stream-external-format (stream-error-stream condition)))))
  (:documentation "Signaled when a stream's external format cannot encode a character
whose code STREAM-ENCODING-ERROR-CODE returns, and has no :REPLACEMENT."))

(define-condition stream-decoding-error (stream-error)
  ((octets :initarg :octets :reader stream-decoding-error-octets))
  (:report (lambda (condition stream)
             (format stream "~S cannot decode the bytes ~S in ~S."
                     (stream-error-stream condition) (stream-decoding-error-octets condition)
                     (stream-external-format (stream-error-stream condition)))))
  (:documentation "Signaled when a stream's external format cannot decode the bytes, a
vector, that STREAM-DECODING-ERROR-OCTETS returns, and has no :REPLACEMENT."))

(%set-documentation 'stream-encoding-error-code 'function
                    (%cold-string "Return the code of the character that could not be encoded, for
OBJECT, a STREAM-ENCODING-ERROR."))
(%set-documentation 'stream-decoding-error-octets 'function
                    (%cold-string "Return a vector of the bytes that could not be decoded, for OBJECT, a
STREAM-DECODING-ERROR."))

;;;; Designators

(defun %codec (name)
  "Return the codec that the external format name NAME names, or NIL."
  (case name
    ((:utf-8 :utf8 :default) ':utf-8)
    ((:latin-1 :latin1 :iso-8859-1 :iso8859-1) ':latin-1)
    ((:ascii :us-ascii) ':ascii)
    ((:utf-16le :utf16le) ':utf-16le)
    ((:utf-16be :utf16be) ':utf-16be)
    ((:utf-32le :utf32le) ':utf-32le)
    ((:utf-32be :utf32be) ':utf-32be)
    (otherwise nil)))

(defun %options-p (options)
  "True if OPTIONS is a property list of external format options."
  (loop
    (cond ((null options) (return t))
          ((not (and (consp options) (consp (cdr options))
                     (member (car options) '(:newline :replacement))))
           (return nil)))
    (setq options (cddr options))))

(defun parse-external-format (designator)
  "Return the codec, the line ending, :LF or :CRLF, and the replacement, NIL or
a character or string, of the external format DESIGNATOR."
  (let ((name (cond ((consp designator) (car designator)) (t designator)))
        (options (cond ((consp designator) (cdr designator)) (t '()))))
    (unless (and (%codec name) (%options-p options)
                 (member (getf options ':newline ':lf) '(:lf :crlf))
                 (typep (getf options ':replacement) '(or null character string)))
      (error "~S is not an external format." designator))
    (values (%codec name) (getf options ':newline ':lf) (getf options ':replacement))))

(defun external-format-designator (codec newline replacement)
  "Return the external format designator for CODEC, NEWLINE, and REPLACEMENT that
STREAM-EXTERNAL-FORMAT returns."
  (cond ((and (eq newline ':lf) (null replacement)) codec)
        (t (append (list codec)
                   (cond ((eq newline ':crlf) (list ':newline ':crlf)))
                   (cond (replacement (list ':replacement replacement)))))))

;;;; Encoding

(defun code-size (codec code)
  "Return the number of bytes of the encoding of the character code CODE in
CODEC, or NIL if CODEC cannot encode it."
  (case codec
    ((:utf-8) (cond ((< code #x80) 1) ((< code #x800) 2) ((< code #x10000) 3) (t 4)))
    ((:latin-1) (cond ((< code #x100) 1) (t nil)))
    ((:ascii) (cond ((< code #x80) 1) (t nil)))
    ((:utf-16le :utf-16be) (cond ((< code #x10000) 2) (t 4)))
    (otherwise 4)))

(defun %little-endian-p (codec)
  (or (eq codec ':utf-16le) (eq codec ':utf-32le)))

(defun %put-unit (codec unit buffer index size)
  "Store UNIT as SIZE bytes in the byte order of CODEC at INDEX of BUFFER, and
return the index after them."
  (let ((little (%little-endian-p codec)))
    (dotimes (i size (+ index size))
      (%byte-set buffer (+ index (cond (little i) (t (- size 1 i))))
                 (ldb (byte 8 (* 8 i)) unit)))))

(defun encode-code (codec code buffer index)
  "Store the encoding in CODEC of the character code CODE at INDEX of the
u8-vector BUFFER, which has room for four bytes, and return the index after
it; or return NIL if CODEC cannot encode CODE."
  (let ((size (code-size codec code)))
    (case codec
      ((:utf-8)
       ;; A surrogate code is encoded like any other, as in WTF-8: Miser's
       ;; strings may hold lone surrogates (docs/design.md section 4.3), and
       ;; they round-trip through files.
       (cond ((= size 1) (%byte-set buffer index code))
             (t (%byte-set buffer index (logior (case size ((2) #xC0) ((3) #xE0) (otherwise #xF0))
                                                (ash code (* -6 (- size 1)))))
                (do ((i 1 (+ i 1)))
                    ((= i size))
                  (%byte-set buffer (+ index i)
                             (logior #x80 (logand (ash code (* -6 (- size 1 i))) #x3F))))))
       (+ index size))
      ((:latin-1 :ascii)
       (cond (size (%byte-set buffer index code)
                   (+ index 1))
             (t nil)))
      ((:utf-16le :utf-16be)
       (cond ((= size 2) (%put-unit codec code buffer index 2))
             (t (let ((offset (- code #x10000)))
                  (%put-unit codec (+ #xDC00 (logand offset #x3FF)) buffer
                             (%put-unit codec (+ #xD800 (ash offset -10)) buffer index 2)
                             2)))))
      (otherwise (%put-unit codec code buffer index 4)))))

;;;; Decoding

(defun %get-unit (codec buffer index size)
  "Return the SIZE bytes at INDEX of BUFFER as an integer in the byte order of
CODEC."
  (let ((little (%little-endian-p codec))
        (unit 0))
    (dotimes (i size unit)
      (setq unit (logior unit (ash (%byte-ref buffer (+ index (cond (little i) (t (- size 1 i)))))
                                   (* 8 i)))))))

(defun %short (available needed eof)
  "Decode when only AVAILABLE of the NEEDED bytes of an encoding are buffered."
  (cond (eof (values -1 available))
        (t (values nil needed))))

(defun %decode-utf-8 (buffer start end eof)
  (let ((lead (%byte-ref buffer start)))
    (cond ((< lead #x80) (values lead 1))
          ((or (< lead #xC2) (> lead #xF4)) (values -1 1))
          (t (let* ((size (cond ((< lead #xE0) 2) ((< lead #xF0) 3) (t 4)))
                    ;; The range of the second byte excludes overlong encodings
                    ;; and those beyond U+10FFFF. It deliberately admits the
                    ;; surrogates after #xED, which WTF-8 encodes like other
                    ;; codes, so that lone surrogates round-trip (section 4.3).
                    (low (case lead ((#xE0) #xA0) ((#xF0) #x90) (otherwise #x80)))
                    (high (case lead ((#xF4) #x8F) (otherwise #xBF)))
                    (code (logand lead (ash #x7F (- size)))))
               (do ((i 1 (+ i 1)))
                   ((= i size) (values code size))
                 (when (>= (+ start i) end)
                   (return (%short i size eof)))
                 (let ((byte (%byte-ref buffer (+ start i))))
                   (unless (<= low byte high)
                     ;; The maximal valid prefix is one malformed encoding.
                     (return (values -1 i)))
                   (setq code (logior (ash code 6) (logand byte #x3F))
                         low #x80
                         high #xBF))))))))

(defun %decode-utf-16 (codec buffer start end eof)
  (let ((available (- end start)))
    (cond ((< available 2) (%short available 2 eof))
          (t (let ((unit (%get-unit codec buffer start 2)))
               (cond ((not (<= #xD800 unit #xDBFF)) (values unit 2))
                     ((< available 4)
                      (cond (eof (values unit 2))
                            (t (values nil 4))))
                     (t (let ((low (%get-unit codec buffer (+ start 2) 2)))
                          (cond ((<= #xDC00 low #xDFFF)
                                 (values (+ #x10000 (ash (- unit #xD800) 10) (- low #xDC00)) 4))
                                (t (values unit 2)))))))))))

(defun decode-code (codec buffer start end eof)
  "Decode the encoding in CODEC that starts at START of the u8-vector BUFFER,
which holds bytes before END, at least one. EOF is true if no bytes follow
END. Return the character code and the number of bytes of its encoding; or -1
and the number of bytes of a malformed encoding; or NIL and the number of bytes
needed to decide, if more may follow."
  (case codec
    ((:utf-8) (%decode-utf-8 buffer start end eof))
    ((:latin-1) (values (%byte-ref buffer start) 1))
    ((:ascii) (let ((byte (%byte-ref buffer start)))
                (values (cond ((< byte #x80) byte) (t -1)) 1)))
    ((:utf-16le :utf-16be) (%decode-utf-16 codec buffer start end eof))
    (otherwise
     (cond ((< (- end start) 4) (%short (- end start) 4 eof))
           (t (let ((code (%get-unit codec buffer start 4)))
                (values (cond ((< code char-code-limit) code) (t -1)) 4)))))))
