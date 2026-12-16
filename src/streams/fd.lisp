(defpackage #:miser-internal/streams/fd
  (:use #:cl #:miser-internal/kernel/primitives #:miser-internal/streams/base #:miser-internal/streams/external-formats)
  (:import-from #:miser-internal/kernel/strings #:decode-char)
  (:export
   #:file-stream-p
   #:element-format
   #:make-fd-stream
   #:file-stream-fd
   #:fd-pathname
   #:fd-input-p
   #:fd-output-p
   #:fd-binary-p
   #:fd-element-type
   #:fd-external-format
   #:fd-interactive-p
   #:fd-read-char
   #:fd-buffered-line
   #:fd-unread-char
   #:fd-read-byte
   #:fd-read-bytes
   #:fd-listen
   #:fd-clear-input
   #:fd-write-char
   #:fd-write-string
   #:fd-write-byte
   #:fd-write-bytes
   #:fd-finish-output
   #:fd-after-output
   #:fd-clear-output
   #:fd-transfers-integers-p
   #:fd-file-length
   #:fd-file-position
   #:fd-string-length
   #:fd-close
   #:*stdin*
   #:*stdout*
   #:*stderr*
   #:flush-standard-streams
   #:reset-standard-streams)
  (:documentation
   "File streams over the descriptors of the system interface, and the
standard streams.

A file stream has one buffer, which holds either input read ahead or output
not yet written. Its elements are characters, which it encodes in its
external format (external-formats.lisp); or integers of whole bytes, stored
little-endian; or both, if it was made with the element type :DEFAULT. Its
positions count bytes. The standard streams are UTF-8, and read malformed
input as U+FFFD; on Windows, standard input reads CR LF as a newline. Output
to standard output is written at the end of each line
and before input is read from standard input, output to standard error after
each operation, and other output when the buffer is full, by FINISH-OUTPUT,
and by CLOSE."))

(in-package #:miser-internal/streams/fd)

;;; A file stream's KIND is :CHARACTER, :BINARY, or :BIVALENT, BYTES is the
;;; number of bytes of a binary element, and SIGNED says whether it is signed.
;;; CODEC, NEWLINE, and REPLACEMENT are the parts of its external format. Its
;;; MODE is :READ when the buffer holds the unread input from START to FILL,
;;; :WRITE when it holds the unwritten output below FILL, or NIL. PENDING
;;; holds the characters of a replacement string still to be read. LAST is the
;;; number of bytes of the character read last, which UNREAD-CHAR puts back,
;;; or -1 if it was pending. SAVED holds the unread input and the pending
;;; characters, as a cons, while output to a descriptor that cannot move
;;; back, such as a socket, uses the buffer. FD is NIL once the stream is
;;; closed.
(defstruct (file-stream (:include stream)
                        (:constructor %make-file-stream
                            (fd direction kind bytes signed element-type pathname buffering
                             buffer cleanup codec newline replacement))
                        (:copier nil) (:conc-name %file-) (:print-object %print-file-stream))
  fd direction kind bytes signed element-type pathname buffering buffer cleanup
  codec newline replacement (start 0) (fill 0) (mode nil) (pending '()) (last 0) (saved nil))

(defun %print-file-stream (stream output)
  (when *print-readably*
    (error 'print-not-readable :object stream))
  (cond ((%file-pathname stream)
         (format output "#<~S ~S>" (type-of stream) (namestring (%file-pathname stream))))
        (t (format output "#<~S ~X>" (type-of stream) (%primitive 'address stream)))))

(defun %check-open (stream)
  (unless (%file-fd stream)
    (signal-stream-error stream "~S is closed." stream)))

(defun %os-error (stream code)
  (signal-stream-error stream "~S: ~A" stream (%primitive 'os-error-message code)))

(defun %integer-bytes (element-type signed)
  "Return the least number of bytes of the integers, signed if SIGNED, that
include the integer type ELEMENT-TYPE, or NIL if it is unbounded."
  (flet ((fits (bytes)
           (subtypep element-type (list (cond (signed 'signed-byte) (t 'unsigned-byte))
                                        (* 8 bytes)))))
    (let ((high 1))
      (loop
        (when (fits high)
          (return))
        (when (> high (ash 1 20))
          (return-from %integer-bytes nil))
        (setq high (* high 2)))
      ;; HIGH bytes are enough, and LOW bytes are not, unless LOW is 0.
      (let ((low (floor high 2)))
        (loop
          (when (<= (- high low) 1)
            (return high))
          (let ((middle (floor (+ low high) 2)))
            (cond ((fits middle) (setq high middle))
                  (t (setq low middle)))))))))

(defun element-format (element-type)
  "Return the kind of the elements of a file stream of ELEMENT-TYPE, and for
integers, the number of bytes of each and whether it is signed; or signal an
error if file streams do not support ELEMENT-TYPE. The symbols UNSIGNED-BYTE
and SIGNED-BYTE mean bytes."
  (cond ((eq element-type ':default) (values ':bivalent 1 nil))
        ((eq element-type 'unsigned-byte) (values ':binary 1 nil))
        ((eq element-type 'signed-byte) (values ':binary 1 t))
        ((or (eq element-type 'character) (subtypep element-type 'character))
         (values ':character nil nil))
        ((subtypep element-type 'integer)
         (let* ((signed (not (subtypep element-type 'unsigned-byte)))
                (bytes (%integer-bytes element-type signed)))
           (unless bytes
             (error "File streams of ~S are not supported." element-type))
           (values ':binary bytes signed)))
        (t (error "File streams of ~S are not supported." element-type))))

(defun make-fd-stream (fd &key (direction ':input) (element-type 'character) pathname
                            (buffering ':full) (external-format ':default) cleanup)
  "Return a file stream over the descriptor FD, which reads if DIRECTION is
:INPUT or :IO and writes if it is :OUTPUT or :IO. ELEMENT-TYPE is CHARACTER,
:DEFAULT for characters and bytes both, or a type of integers. PATHNAME is
what PATHNAME returns for the stream. BUFFERING is :FULL; :LINE, to write
output at the end of each line; or :NONE, to write it after each operation.
EXTERNAL-FORMAT designates how characters are encoded. CLOSE calls CLEANUP,
if it is given, with the stream and true if it is aborted."
  (multiple-value-bind (kind bytes signed) (element-format element-type)
    (multiple-value-bind (codec newline replacement) (parse-external-format external-format)
      (%make-file-stream fd direction kind bytes signed
                         (cond ((eq kind ':binary)
                                (list (cond (signed 'signed-byte) (t 'unsigned-byte)) (* 8 bytes)))
                               ((eq kind ':character) 'character)
                               (t element-type))
                         pathname buffering
                         (%allocate-vector ':u8-vector (cond ((eq buffering ':full) 4096) (t 1024)))
                         cleanup codec newline
                         (cond ((stringp replacement) (coerce replacement 'simple-string))
                               (t replacement))))))

(defun file-stream-fd (stream)
  "Return the descriptor of the file STREAM, or NIL if it is closed."
  (%file-fd stream))

(defun fd-pathname (stream)
  "Return the pathname of the file STREAM, or NIL if it has none."
  (%file-pathname stream))

(defun fd-input-p (stream)
  "True if the file STREAM reads."
  (and (member (%file-direction stream) '(:input :io)) t))

(defun fd-output-p (stream)
  "True if the file STREAM writes."
  (and (member (%file-direction stream) '(:output :io)) t))

(defun fd-binary-p (stream)
  "True if the file STREAM transfers integers."
  (and (%file-bytes stream) t))

(defun fd-element-type (stream)
  "Return the element type of the file STREAM."
  (%file-element-type stream))

(defun fd-external-format (stream)
  "Return the external format of the file STREAM."
  (external-format-designator (%file-codec stream) (%file-newline stream)
                              (%file-replacement stream)))

(defun fd-interactive-p (stream)
  "True if the file STREAM reads from or writes to a terminal."
  (and (%file-fd stream)
       (%primitive 'os-terminal-p (%file-fd stream))))

;;;; Buffering

(defun %write-all (stream object start end)
  "Write bytes START to END of OBJECT, a string or u8-vector, to the descriptor
of STREAM."
  (loop
    (when (>= start end)
      (return))
    (let ((count (%write-bytes (%file-fd stream) object start end)))
      (cond ((< count 0) (%os-error stream count))
            ((= count 0) (return)))
      (setq start (+ start count)))))

(defun %flush (stream)
  "Write the buffered output of the file STREAM."
  (when (eq (%file-mode stream) ':write)
    (let ((fill (%file-fill stream)))
      (setf (%file-fill stream) 0)
      (%write-all stream (%file-buffer stream) 0 fill)))
  nil)

(defun %begin-output (stream)
  "Make the buffer of the file STREAM ready for output."
  (unless (eq (%file-mode stream) ':write)
    (%check-open stream)
    (let ((start (%file-start stream))
          (fill (%file-fill stream)))
      (when (and (eq (%file-mode stream) ':read) (or (> fill start) (%file-pending stream)))
        ;; Output goes where the reader would have read next. A descriptor
        ;; that cannot move there reads and writes separately, and keeps
        ;; its unread input for the next read.
        (when (< (%primitive 'os-seek (%file-fd stream) (- start fill) 1) 0)
          (let ((unread (%allocate-vector ':u8-vector (- fill start))))
            (%primitive 'replace-vector unread 0 (%file-buffer stream) start fill)
            (setf (%file-saved stream) (cons unread (%file-pending stream)))))))
    (setf (%file-mode stream) ':write
          (%file-start stream) 0
          (%file-fill stream) 0
          (%file-pending stream) '()
          (%file-last stream) 0)))

(defun %begin-input (stream)
  "Make the buffer of the file STREAM ready for input."
  (unless (eq (%file-mode stream) ':read)
    (%check-open stream)
    (%flush stream)
    (setf (%file-mode stream) ':read
          (%file-start stream) 0
          (%file-fill stream) 0
          (%file-last stream) 0)
    (let ((saved (%file-saved stream)))
      (when saved
        (%primitive 'replace-vector (%file-buffer stream) 0 (car saved) 0
                    (%header-info (car saved)))
        (setf (%file-saved stream) nil
              (%file-fill stream) (%header-info (car saved))
              (%file-pending stream) (cdr saved))))))

(defun %end-buffering (stream)
  "Write the buffered output of the file STREAM, or forget its buffered input."
  (%check-open stream)
  (%flush stream)
  (setf (%file-mode stream) nil
        (%file-start stream) 0
        (%file-fill stream) 0
        (%file-pending stream) '()
        (%file-last stream) 0
        (%file-saved stream) nil))

(defun %fill-buffer (stream needed)
  "Read into the buffer of the file STREAM until it holds NEEDED unread bytes,
and return true; or return false if the file ends first."
  (let ((buffer (%file-buffer stream)))
    (when (eql (%file-fd stream) 0)
      (flush-standard-streams))
    (loop
      (let ((start (%file-start stream))
            (fill (%file-fill stream)))
        (when (>= (- fill start) needed)
          (return t))
        (when (> start 0)
          (%primitive 'replace-vector buffer 0 buffer start fill)
          (setq fill (- fill start))
          (setf (%file-start stream) 0
                (%file-fill stream) fill))
        (let ((count (%read-bytes (%file-fd stream) buffer fill (%header-info buffer))))
          ;; A read that an interrupt cut short returns NIL, and is retried
          ;; after the interrupt is handled.
          (cond ((null count))
                ((< count 0) (%os-error stream count))
                ((= count 0) (return nil))
                (t (setf (%file-fill stream) (+ fill count))
                   (when (and (eql (%file-fd stream) 0)
                              (= (%byte-ref buffer (+ fill count -1)) 10)
                              (fd-interactive-p stream))
                     (%note-echoed-line)))))))))

;;;; Input

(defun %file-read-byte (stream)
  "Return the next byte of the file STREAM, or NIL at end of file."
  (%begin-input stream)
  (setf (%file-last stream) 0)
  (when (or (< (%file-start stream) (%file-fill stream)) (%fill-buffer stream 1))
    (prog1 (%byte-ref (%file-buffer stream) (%file-start stream))
      (setf (%file-start stream) (+ (%file-start stream) 1)))))

(defun %decode-next (stream offset)
  "Decode the encoding that starts OFFSET bytes into the unread input of the
file STREAM, reading more input as needed. Return the character code and the
number of bytes as DECODE-CODE does, or NIL if no bytes are left."
  (let ((needed (+ offset 1))
        (eof nil))
    (loop
      (unless (%fill-buffer stream needed)
        (setq eof t))
      (let ((start (+ (%file-start stream) offset))
            (fill (%file-fill stream)))
        (when (>= start fill)
          (return nil))
        (multiple-value-bind (code size)
            (decode-code (%file-codec stream) (%file-buffer stream) start fill eof)
          (when code
            (return (values code size)))
          (setq needed (+ offset size)))))))

(defun %malformed (stream size)
  "Return the replacement for the SIZE malformed bytes just read from the file
STREAM, or signal a STREAM-DECODING-ERROR."
  (let ((replacement (%file-replacement stream))
        (start (%file-start stream)))
    (cond ((characterp replacement) replacement)
          ((null replacement)
           (error 'stream-decoding-error
                  :stream stream :octets (subseq (%file-buffer stream) (- start size) start)))
          ((= (length replacement) 0) (fd-read-char stream))
          (t (setf (%file-pending stream) (cdr (coerce replacement 'list)))
             (char replacement 0)))))

(defun fd-buffered-line (stream)
  "Read a complete ASCII line already in STREAM's input buffer, or return NIL
without consuming input if the character decoder is needed."
  (unless (and (eq (%file-mode stream) ':read)
               (null (%file-pending stream))
               (member (%file-codec stream) '(:utf-8 :ascii :latin-1)))
    (return-from fd-buffered-line nil))
  (let ((buffer (%file-buffer stream))
        (start (%file-start stream))
        (end (%file-fill stream)))
    (do ((i start (1+ i)))
        ((= i end) nil)
      (let ((byte (%byte-ref buffer i)))
        (cond ((= byte 10)
               (setf (%file-start stream) (1+ i)
                     (%file-last stream) 1)
               (return (%primitive 'string-from-bytes buffer start i)))
              ((or (>= byte #x80) (= byte 13)) (return nil)))))))

(defun fd-read-char (stream)
  "Return the next character of the file STREAM, or NIL at end of file."
  (%begin-input stream)
  (let ((pending (%file-pending stream))
        (start (%file-start stream))
        (buffer (%file-buffer stream)))
    (cond (pending
           (setf (%file-pending stream) (cdr pending)
                 (%file-last stream) -1)
           (car pending))
          ((and (< start (%file-fill stream))
                (eq (%file-codec stream) ':utf-8)
                (< (%byte-ref buffer start) #x80)
                (not (= (%byte-ref buffer start) 13)))
           ;; Most characters are ASCII, which UTF-8 encodes as themselves.
           (setf (%file-start stream) (+ start 1)
                 (%file-last stream) 1)
           (code-char (%byte-ref buffer start)))
          (t (multiple-value-bind (code size) (%decode-next stream 0)
               (cond ((null code)
                      (setf (%file-last stream) 0)
                      nil)
                     (t (when (and (eql code 13) (eq (%file-newline stream) ':crlf))
                          (multiple-value-bind (next next-size) (%decode-next stream size)
                            (when (eql next 10)
                              (setq code 10
                                    size (+ size next-size)))))
                        (setf (%file-start stream) (+ (%file-start stream) size)
                              (%file-last stream) size)
                        (cond ((>= code 0) (code-char code))
                              (t (%malformed stream size))))))))))

(defun fd-unread-char (stream character)
  "Put CHARACTER, the character read last from the file STREAM, back."
  (cond ((eql (%file-last stream) -1) (push character (%file-pending stream)))
        (t (setf (%file-start stream) (- (%file-start stream) (%file-last stream))
                 (%file-pending stream) '())))
  (setf (%file-last stream) 0))

(defun %file-read-element (stream)
  "Return the next integer of the binary or bivalent file STREAM, or NIL at end
of file."
  (let ((bytes (%file-bytes stream))
        (value 0))
    (dotimes (i bytes)
      (let ((byte (%file-read-byte stream)))
        (unless byte
          (return-from %file-read-element nil))
        (setq value (logior value (ash byte (* 8 i))))))
    (cond ((and (%file-signed stream) (logbitp (- (* 8 bytes) 1) value))
           (- value (ash 1 (* 8 bytes))))
          (t value))))

(defun fd-read-byte (stream)
  "Return the next integer of the binary or bivalent file STREAM, or NIL at end
of file."
  (cond ((and (eql (%file-bytes stream) 1) (not (%file-signed stream))) (%file-read-byte stream))
        (t (%file-read-element stream))))

(defun fd-read-bytes (stream vector start end)
  "Read bytes of the file STREAM into elements START to END of the u8-vector
VECTOR, and return the index after the last one read; or return NIL if the
elements of STREAM are not bytes."
  (cond ((not (and (eql (%file-bytes stream) 1) (not (%file-signed stream)))) nil)
        (t (%begin-input stream)
           (setf (%file-last stream) 0)
           (let ((buffer (%file-buffer stream))
                 (index start))
             (loop
               (let ((buffered (min (- end index) (- (%file-fill stream) (%file-start stream)))))
                 (when (> buffered 0)
                   (%primitive 'replace-vector vector index buffer (%file-start stream)
                               (+ (%file-start stream) buffered))
                   (setf (%file-start stream) (+ (%file-start stream) buffered))
                   (setq index (+ index buffered))))
               (when (>= index end)
                 (return index))
               (cond ((>= (- end index) (%header-info buffer))
                      (let ((count (%read-bytes (%file-fd stream) vector index end)))
                        (cond ((null count))
                              ((< count 0) (%os-error stream count))
                              ((= count 0) (return index))
                              (t (setq index (+ index count))))))
                     ((not (%fill-buffer stream 1)) (return index))))))))

(defun %input-waiting-p (stream)
  "True if the system says that the descriptor of the file STREAM can be read
without waiting. On Windows, only a socket's can."
  (let ((ready (%primitive 'os-poll (vector (%file-fd stream)) 0)))
    (and (simple-vector-p ready) (svref ready 0))))

(defun fd-listen (stream)
  "True if a character is available on the file STREAM without waiting."
  (%begin-input stream)
  (or (and (%file-pending stream) t)
      (< (%file-start stream) (%file-fill stream))
      ;; Reading a file does not wait; reading a terminal, pipe, or socket can.
      (and (or (%file-pathname stream) (%input-waiting-p stream))
           (%fill-buffer stream 1))))

(defun fd-clear-input (stream)
  "Discard the buffered input of the file STREAM."
  (setf (%file-saved stream) nil)
  (when (eq (%file-mode stream) ':read)
    (setf (%file-start stream) (%file-fill stream)
          (%file-pending stream) '()
          (%file-last stream) 0)))

;;;; Output

(defun %file-write-byte (stream byte)
  (%begin-output stream)
  (when (= (%file-fill stream) (%header-info (%file-buffer stream)))
    (%flush stream))
  (%byte-set (%file-buffer stream) (%file-fill stream) byte)
  (setf (%file-fill stream) (+ (%file-fill stream) 1)))

(defun %encode (stream code replace)
  "Write the encoding of the character code CODE to the file STREAM; if it
cannot be encoded, write the stream's replacement if REPLACE is true and it
has one, or else signal a STREAM-ENCODING-ERROR."
  (%begin-output stream)
  (when (> (+ (%file-fill stream) 4) (%header-info (%file-buffer stream)))
    (%flush stream))
  (let ((next (encode-code (%file-codec stream) code (%file-buffer stream) (%file-fill stream)))
        (replacement (and replace (%file-replacement stream))))
    (cond (next (setf (%file-fill stream) next))
          ((null replacement) (error 'stream-encoding-error :stream stream :code code))
          ((characterp replacement) (%encode stream (char-code replacement) nil))
          (t (dotimes (i (length replacement))
               (%encode stream (char-code (char replacement i)) nil))))))

(defun fd-write-char (stream character)
  "Write CHARACTER to the file STREAM."
  (let ((code (char-code character)))
    (cond ((and (= code 10) (eq (%file-newline stream) ':crlf))
           (%encode stream 13 nil)
           (%encode stream 10 nil))
          (t (%encode stream code t)))
    (cond ((= code 10)
           (setf (%file-column stream) 0)
           (when (eq (%file-buffering stream) ':line)
             (%flush stream)))
          (t (setf (%file-column stream) (+ (%file-column stream) 1))))))

(defun %file-write-bytes (stream object start end)
  "Write bytes START to END of OBJECT, a string or u8-vector, to the file STREAM."
  (%begin-output stream)
  (let ((buffer (%file-buffer stream)))
    (when (> (- end start) (- (%header-info buffer) (%file-fill stream)))
      (%flush stream))
    (cond ((>= (- end start) (%header-info buffer)) (%write-all stream object start end))
          (t (%primitive 'replace-bytes buffer (%file-fill stream) object start end)
             (setf (%file-fill stream) (+ (%file-fill stream) (- end start)))))))

(defun %bytes-p (stream string)
  "True if the bytes of STRING are its encoding on the file STREAM."
  (and (eq (%file-newline stream) ':lf)
       (or (eq (%file-codec stream) ':utf-8)
           (and (member (%file-codec stream) '(:latin-1 :ascii))
                (= (%byte-length string) (%header-info string))))))

(defun %advance-column (stream string start end)
  "Update the column of the file STREAM for writing bytes START to END of
STRING, and return true if they include a newline."
  (let ((newline (do ((i (- end 1) (- i 1)))
                     ((< i start) nil)
                   (when (= (%byte-ref string i) 10)
                     (return i)))))
    (setf (%file-column stream)
          (cond (newline (character-count string (+ newline 1) end))
                (t (+ (%file-column stream) (character-count string start end)))))
    (and newline t)))

(defun fd-write-string (stream string start end)
  "Write the characters of the simple STRING whose UTF-8 encodings are bytes
START to END to the file STREAM."
  (cond ((%bytes-p stream string)
         (%file-write-bytes stream string start end)
         (when (and (%advance-column stream string start end)
                    (eq (%file-buffering stream) ':line))
           (%flush stream)))
        (t (do ((offset start))
               ((>= offset end))
             (multiple-value-bind (character next) (decode-char string offset)
               (fd-write-char stream character)
               (setq offset next))))))

(defun %encoded-size (stream string replace)
  "Return the number of bytes of the encoding of the simple STRING on the file
STREAM, with the stream's replacement for what cannot be encoded if REPLACE is
true; or NIL if a character cannot be encoded."
  (let ((codec (%file-codec stream))
        (replacement (and replace (%file-replacement stream)))
        (total 0))
    (do ((offset 0))
        ((>= offset (%byte-length string)) total)
      (multiple-value-bind (character next) (decode-char string offset)
        (let* ((code (char-code character))
               (size (cond ((and (= code 10) (eq (%file-newline stream) ':crlf))
                            (* 2 (code-size codec 10)))
                           ((code-size codec code))
                           ((characterp replacement) (code-size codec (char-code replacement)))
                           (replacement (%encoded-size stream replacement nil))
                           (t nil))))
          (unless size
            (return nil))
          (setq total (+ total size)
                offset next))))))

(defun fd-string-length (stream string)
  "Return the number of bytes that writing the characters of the simple STRING
to the file STREAM takes, or NIL if they cannot be encoded."
  (cond ((%bytes-p stream string) (%byte-length string))
        (t (%encoded-size stream string t))))

(defun fd-write-byte (stream integer)
  "Write INTEGER to the binary or bivalent file STREAM."
  (dotimes (i (%file-bytes stream))
    (%file-write-byte stream (ldb (byte 8 (* 8 i)) integer))))

(defun fd-write-bytes (stream vector start end)
  "Write elements START to END of the u8-vector VECTOR to the file STREAM, and
return true; or return NIL if the elements of STREAM are not bytes."
  (cond ((not (eql (%file-bytes stream) 1)) nil)
        (t (%file-write-bytes stream vector start end)
           (fd-after-output stream)
           t)))

(defun fd-finish-output (stream)
  "Write the buffered output of the file STREAM, if it is open."
  (when (%file-fd stream)
    (%flush stream)))

(defun fd-after-output (stream)
  "Write the buffered output of the file STREAM if it is unbuffered."
  (when (eq (%file-buffering stream) ':none)
    (%flush stream)))

(defun fd-clear-output (stream)
  "Discard the buffered output of the file STREAM."
  (when (eq (%file-mode stream) ':write)
    (setf (%file-fill stream) 0)))

;;;; Files

(defun fd-transfers-integers-p (stream sequence)
  "True if READ-SEQUENCE or WRITE-SEQUENCE of SEQUENCE on the file STREAM
transfers integers rather than characters."
  (case (%file-kind stream)
    ((:binary) t)
    ((:bivalent) (not (stringp sequence)))
    (otherwise nil)))

(defun fd-file-length (stream)
  "Return the length of the file of STREAM in elements, or NIL if it has none."
  (%check-open stream)
  (%flush stream)
  (let ((size (%primitive 'os-file-size (%file-fd stream))))
    (cond ((< size 0) nil)
          ((eq (%file-kind stream) ':binary) (values (floor size (%file-bytes stream))))
          (t size))))

(defun %element-bytes (stream)
  "Return the number of bytes of a file position of the file STREAM."
  (cond ((eq (%file-kind stream) ':binary) (%file-bytes stream))
        (t 1)))

(defun fd-file-position (stream position-p position)
  "Return the position of the file STREAM in elements, or NIL if it has none;
or with POSITION-P, move to POSITION, a nonnegative integer, :START, or :END,
and return true if that could be done."
  (cond (position-p
         (let ((offset (cond ((eq position ':start) 0)
                             ((eq position ':end) nil)
                             ((and (integerp position) (>= position 0))
                              (* position (%element-bytes stream)))
                             (t (error 'type-error :datum position
                                                   :expected-type '(or (integer 0)
                                                                    (member :start :end)))))))
           (%end-buffering stream)
           (>= (cond (offset (%primitive 'os-seek (%file-fd stream) offset 0))
                     (t (%primitive 'os-seek (%file-fd stream) 0 2)))
               0)))
        (t (%check-open stream)
           (let ((offset (%primitive 'os-seek (%file-fd stream) 0 1)))
             (cond ((< offset 0) nil)
                   (t (values (floor (+ offset
                                        (case (%file-mode stream)
                                          ((:read) (- (%file-start stream) (%file-fill stream)))
                                          ((:write) (%file-fill stream))
                                          (otherwise 0)))
                                     (%element-bytes stream)))))))))

(defun fd-close (stream abort)
  "Close the file STREAM, discarding its buffered output if ABORT is true."
  (let ((fd (%file-fd stream)))
    (cond (abort (setf (%file-mode stream) nil))
          (t (%flush stream)))
    (setf (%file-fd stream) nil
          (%file-mode stream) nil)
    (when (and fd (> fd 2))
      (%primitive 'os-close fd))
    (let ((cleanup (%file-cleanup stream)))
      (when cleanup
        (funcall cleanup stream abort)))))

;;;; The standard streams

(defun %standard-stream (fd direction buffering)
  (%make-file-stream fd direction ':bivalent 1 nil 'character nil buffering
                     (%allocate-vector ':u8-vector 1024) nil ':utf-8 ':lf (code-char #xFFFD)))

(defvar *stdin* (%standard-stream 0 ':input ':full)
  "The file stream of standard input.")

(defvar *stdout* (%standard-stream 1 ':output ':line)
  "The file stream of standard output.")

(defvar *stderr* (%standard-stream 2 ':output ':none)
  "The file stream of standard error.")

(defun flush-standard-streams ()
  "Write the buffered output of standard output and standard error."
  (%flush *stdout*)
  (%flush *stderr*))

(defun %note-echoed-line ()
  "Note that the terminal echoed a line that standard input read, so that
standard output and standard error, where they write to a terminal, are at the
start of a line."
  (dolist (stream (list *stdout* *stderr*))
    (when (fd-interactive-p stream)
      (setf (%file-column stream) 0))))

(defun reset-standard-streams ()
  "Forget the state of the standard file streams, as when the process starts."
  (dolist (entry (list (cons *stdin* 0) (cons *stdout* 1) (cons *stderr* 2)))
    (let ((stream (car entry)))
      (setf (%file-fd stream) (cdr entry)
            (%file-mode stream) nil
            (%file-start stream) 0
            (%file-fill stream) 0
            (%file-last stream) 0
            (%stream-column stream) 0
            (%stream-open-p stream) t)))
  ;; Windows ends the lines typed at a console, and those of most text piped
  ;; in, with CR LF.
  (setf (%file-newline *stdin*)
        (cond ((string= (svref (%primitive 'os-machine-info) 0) "windows") ':crlf)
              (t ':lf))))
