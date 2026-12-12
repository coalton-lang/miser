(defpackage #:miser-gray
  (:use)
  (:export
   #:fundamental-stream
   #:fundamental-input-stream
   #:fundamental-output-stream
   #:fundamental-character-stream
   #:fundamental-binary-stream
   #:fundamental-character-input-stream
   #:fundamental-character-output-stream
   #:fundamental-binary-input-stream
   #:fundamental-binary-output-stream
   #:stream-read-char
   #:stream-unread-char
   #:stream-read-char-no-hang
   #:stream-peek-char
   #:stream-listen
   #:stream-read-line
   #:stream-clear-input
   #:stream-write-char
   #:stream-line-column
   #:stream-start-line-p
   #:stream-write-string
   #:stream-terpri
   #:stream-fresh-line
   #:stream-finish-output
   #:stream-force-output
   #:stream-clear-output
   #:stream-advance-to-column
   #:stream-read-byte
   #:stream-write-byte
   #:stream-read-sequence
   #:stream-write-sequence
   #:stream-line-length
   #:stream-file-position)
  (:documentation
   "Gray streams: the classes of the streams that programs define
with CLOS, and the generic functions that the standard stream functions call
on them. CLOSE, OPEN-STREAM-P, INPUT-STREAM-P, OUTPUT-STREAM-P,
INTERACTIVE-STREAM-P, and STREAM-ELEMENT-TYPE are generic functions too."))
