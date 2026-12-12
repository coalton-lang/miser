(defpackage #:miser-internal/streams/composite
  (:use #:cl #:miser-internal/streams/base)
  (:export
   #:synonym-stream-p
   #:two-way-stream-p
   #:echo-stream-p
   #:echo-stream-unread
   #:broadcast-stream-p
   #:concatenated-stream-p)
  (:documentation
   "Streams made of other streams: synonym, two-way, echo, broadcast, and
concatenated streams. The standard functions in streams.lisp pass their
operations on to the component streams.

An echo stream's UNREAD is true when the character that UNREAD-CHAR put back
has already been echoed, so that reading it again does not echo it again."))

(in-package #:miser-internal/streams/composite)

(defstruct (synonym-stream (:include stream) (:constructor %make-synonym-stream (symbol))
                           (:copier nil))
  symbol)

(defstruct (two-way-stream (:include stream)
                           (:constructor %make-two-way-stream (input-stream output-stream))
                           (:copier nil))
  input-stream output-stream)

(defstruct (echo-stream (:include stream)
                        (:constructor %make-echo-stream (input-stream output-stream))
                        (:copier nil))
  input-stream output-stream (unread nil))

(defstruct (broadcast-stream (:include stream) (:constructor %make-broadcast-stream (streams))
                             (:copier nil))
  streams)

(defstruct (concatenated-stream (:include stream)
                                (:constructor %make-concatenated-stream (streams))
                                (:copier nil))
  streams)

(defun %check (object predicate)
  "Return OBJECT, after checking that it satisfies the function named PREDICATE."
  (unless (funcall predicate object)
    (error 'type-error :datum object :expected-type `(satisfies ,predicate)))
  object)

(defun make-synonym-stream (symbol)
  "Return a stream that passes its operations on to the value of SYMBOL."
  (%make-synonym-stream (%check symbol 'symbolp)))

(defun make-two-way-stream (input-stream output-stream)
  "Return a stream that reads from INPUT-STREAM and writes to OUTPUT-STREAM."
  (%make-two-way-stream (%check input-stream 'input-stream-p)
                        (%check output-stream 'output-stream-p)))

(defun make-echo-stream (input-stream output-stream)
  "Return a stream that reads from INPUT-STREAM, writing what it reads to
OUTPUT-STREAM, and writes to OUTPUT-STREAM."
  (%make-echo-stream (%check input-stream 'input-stream-p)
                     (%check output-stream 'output-stream-p)))

(defun make-broadcast-stream (&rest streams)
  "Return an output stream that writes to each of STREAMS."
  (dolist (stream streams)
    (%check stream 'output-stream-p))
  (%make-broadcast-stream streams))

(defun make-concatenated-stream (&rest streams)
  "Return an input stream that reads from each of STREAMS in turn."
  (dolist (stream streams)
    (%check stream 'input-stream-p))
  (%make-concatenated-stream streams))
