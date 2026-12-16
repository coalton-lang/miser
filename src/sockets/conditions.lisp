(defpackage #:miser-internal/sockets/conditions
  (:use #:cl #:miser-internal/kernel/primitives)
  (:import-from #:miser-ext #:unlock-package)
  (:import-from #:miser-socket
                #:socket-error #:socket-error-socket
                #:socket-error-kind #:socket-error-code
                #:socket-stream-error #:socket-timeout-error
                #:connection-refused-error #:connection-reset-error
                #:address-in-use-error #:invalid-address-error
                #:name-resolution-error #:name-resolution-error-host
                #:host-not-found-error #:temporary-name-error)
  (:export
   #:signal-os-socket-error
   #:signal-socket-stream-error
   #:signal-name-resolution-error)
  (:documentation
   "Socket and name-resolution conditions for MISER-SOCKET, translating OS
error codes via OS-SOCKET-ERROR-KIND without inspecting message text.

Every failure inherits from SOCKET-ERROR and carries a canonical keyword in
SOCKET-ERROR-KIND. Stream I/O errors inherit from both SOCKET-STREAM-ERROR
(which includes CL:STREAM-ERROR) and any matching specific subclass so
handlers can catch either STREAM-ERROR or the specific MISER-SOCKET error."))

(in-package #:miser-internal/sockets/conditions)

;; Allow explicit reloads of miser-socket.tape; sockets.lisp re-locks MISER-SOCKET at the end.
(unlock-package "MISER-SOCKET")

;;;; Error-kind constants (must match src/layout.lisp; tape headers enforce MISER_ABI_FINGERPRINT)

(defconstant +err-other+ 0)
(defconstant +err-interrupted+ 1)
(defconstant +err-bad-fd+ 2)
(defconstant +err-not-permitted+ 3)
(defconstant +err-invalid-arg+ 4)
(defconstant +err-out-of-memory+ 5)
(defconstant +err-no-buffers+ 6)
(defconstant +err-protocol-not-supported+ 7)
(defconstant +err-socket-type-not-supported+ 8)
(defconstant +err-op-not-supported+ 9)
(defconstant +err-address-in-use+ 10)
(defconstant +err-address-not-available+ 11)
(defconstant +err-network-down+ 12)
(defconstant +err-network-unreachable+ 13)
(defconstant +err-network-reset+ 14)
(defconstant +err-connection-aborted+ 15)
(defconstant +err-connection-reset+ 16)
(defconstant +err-already-shutdown+ 17)
(defconstant +err-timeout+ 18)
(defconstant +err-would-block+ 19)
(defconstant +err-connection-refused+ 20)
(defconstant +err-host-down+ 21)
(defconstant +err-host-unreachable+ 22)
(defconstant +err-not-connected+ 23)
(defconstant +err-in-progress+ 24)
(defconstant +err-host-not-found+ 25)
(defconstant +err-try-again+ 26)
(defconstant +err-no-recovery+ 27)

;;;; Conditions

(defun %report-socket-error (condition stream)
  (let ((operation (%socket-error-operation condition))
        (socket (socket-error-socket condition))
        (code (socket-error-code condition))
        (detail (%socket-error-detail condition)))
    (format stream "Socket error~@[ during ~A~]~@[ on ~S~]: ~A"
            operation socket
            (or detail
                (and (integerp code) (< code 0) (%primitive 'os-error-message code))
                (socket-error-kind condition)
                (type-of condition)))))

(define-condition socket-error (error)
  ((socket :initarg :socket :initform nil :reader socket-error-socket)
   (kind :initarg :kind :initform ':other :reader socket-error-kind)
   (code :initarg :code :initform nil :reader socket-error-code)
   (operation :initarg :operation :initform nil :reader %socket-error-operation)
   (detail :initarg :detail :initform nil :reader %socket-error-detail))
  (:report %report-socket-error)
  (:documentation "The base error of all socket and name-resolution failures."))

(setf (documentation 'socket-error-socket 'function)
      "Return the socket associated with CONDITION, or NIL.")
(setf (documentation 'socket-error-kind 'function)
      "Return the canonical error-kind keyword of CONDITION.")
(setf (documentation 'socket-error-code 'function)
      "Return the OS error code of CONDITION, or NIL.")

(define-condition socket-stream-error (socket-error stream-error)
  ()
  (:documentation "A SOCKET-ERROR that occurred while reading from or writing to a socket stream.
It inherits from both SOCKET-ERROR and CL:STREAM-ERROR."))

(define-condition socket-timeout-error (socket-error)
  ()
  (:default-initargs :kind ':timeout)
  (:documentation "A socket connect, accept, read, or write timed out."))

(define-condition connection-refused-error (socket-error)
  ()
  (:default-initargs :kind ':connection-refused)
  (:documentation "The remote host actively refused the connection."))

(define-condition connection-reset-error (socket-error)
  ()
  (:default-initargs :kind ':connection-reset)
  (:documentation "The connection was reset by the peer."))

(define-condition address-in-use-error (socket-error)
  ()
  (:default-initargs :kind ':address-in-use)
  (:documentation "The local address and port are already in use."))

(define-condition invalid-address-error (socket-error)
  ()
  (:default-initargs :kind ':invalid-address)
  (:documentation "The supplied network address is malformed or unsupported."))

(define-condition %stream-socket-timeout-error (socket-timeout-error socket-stream-error) ())
(define-condition %stream-connection-refused-error (connection-refused-error socket-stream-error) ())
(define-condition %stream-connection-reset-error (connection-reset-error socket-stream-error) ())

;;;; Name-resolution conditions

(defun %report-name-error (condition stream)
  (let ((host (name-resolution-error-host condition))
        (code (socket-error-code condition)))
    (format stream "Name resolution failed~@[ for ~S~]: ~A"
            host
            (cond ((and (integerp code) (< code 0)) (%primitive 'os-error-message code))
                  (t (socket-error-kind condition))))))

(define-condition name-resolution-error (socket-error)
  ((host :initarg :host :initform nil :reader name-resolution-error-host))
  (:report %report-name-error)
  (:documentation "A SOCKET-ERROR raised when DNS or reverse-DNS resolution fails."))

(setf (documentation 'name-resolution-error-host 'function)
      "Return the host or address whose resolution failed.")

(define-condition host-not-found-error (name-resolution-error)
  ()
  (:default-initargs :kind ':host-not-found)
  (:documentation "The requested host name or address has no DNS record."))

(define-condition temporary-name-error (name-resolution-error)
  ()
  (:default-initargs :kind ':try-again)
  (:documentation "A temporary failure occurred during name resolution; retrying may succeed."))

;;;; Error mapping

(defun %error-kind-keyword (kind)
  "Map an OS-SOCKET-ERROR-KIND integer constant to its canonical keyword."
  (case kind
    ((#.+err-interrupted+) ':interrupted)
    ((#.+err-bad-fd+) ':bad-file-descriptor)
    ((#.+err-not-permitted+) ':operation-not-permitted)
    ((#.+err-invalid-arg+) ':invalid-argument)
    ((#.+err-out-of-memory+) ':out-of-memory)
    ((#.+err-no-buffers+) ':no-buffers)
    ((#.+err-protocol-not-supported+) ':protocol-not-supported)
    ((#.+err-socket-type-not-supported+) ':socket-type-not-supported)
    ((#.+err-op-not-supported+) ':operation-not-supported)
    ((#.+err-address-in-use+) ':address-in-use)
    ((#.+err-address-not-available+) ':address-not-available)
    ((#.+err-network-down+) ':network-down)
    ((#.+err-network-unreachable+) ':network-unreachable)
    ((#.+err-network-reset+) ':network-reset)
    ((#.+err-connection-aborted+) ':connection-aborted)
    ((#.+err-connection-reset+) ':connection-reset)
    ((#.+err-already-shutdown+) ':already-shutdown)
    ;; All Miser sockets stay blocking; EAGAIN/EWOULDBLOCK on I/O means SO_RCVTIMEO/SO_SNDTIMEO.
    ((#.+err-timeout+ #.+err-would-block+) ':timeout)
    ((#.+err-connection-refused+) ':connection-refused)
    ((#.+err-host-down+) ':host-down)
    ((#.+err-host-unreachable+) ':host-unreachable)
    ((#.+err-not-connected+) ':not-connected)
    ((#.+err-in-progress+) ':in-progress)
    ((#.+err-host-not-found+) ':host-not-found)
    ((#.+err-try-again+) ':try-again)
    ((#.+err-no-recovery+) ':no-recovery)
    (otherwise ':other)))

(defun %socket-error-type (keyword stream-p)
  "Return the condition type for canonical error KEYWORD, choosing a
STREAM-ERROR-inheriting subclass when STREAM-P is true."
  (cond (stream-p
         (case keyword
           ((:timeout) '%stream-socket-timeout-error)
           ((:connection-refused) '%stream-connection-refused-error)
           ((:connection-reset) '%stream-connection-reset-error)
           (otherwise 'socket-stream-error)))
        (t
         (case keyword
           ((:timeout) 'socket-timeout-error)
           ((:connection-refused) 'connection-refused-error)
           ((:connection-reset) 'connection-reset-error)
           ((:address-in-use) 'address-in-use-error)
           (otherwise 'socket-error)))))

(defun signal-os-socket-error (code &key socket operation)
  "Signal the MISER-SOCKET error condition corresponding to negative OS error CODE."
  (let ((keyword (%error-kind-keyword (%primitive 'os-socket-error-kind code))))
    (error (%socket-error-type keyword nil)
           :socket socket :kind keyword :code code :operation operation)))

(defun signal-socket-stream-error (stream socket code)
  "Signal a SOCKET-STREAM-ERROR (inheriting from both STREAM-ERROR and any
matching specific socket error) for OS error CODE on STREAM."
  (let ((keyword (%error-kind-keyword (%primitive 'os-socket-error-kind code))))
    (error (%socket-error-type keyword t)
           :stream stream :socket socket :kind keyword :code code :operation "stream I/O")))

(defun signal-name-resolution-error (host code &key socket)
  "Signal the NAME-RESOLUTION-ERROR (or SOCKET-ERROR on out-of-memory)
corresponding to OS lookup error CODE."
  (let ((keyword (cond ((and (integerp code) (< code 0))
                        (%error-kind-keyword (%primitive 'os-socket-error-kind code)))
                       (t ':host-not-found))))
    (case keyword
      ((:host-not-found)
       (error 'host-not-found-error :host host :kind ':host-not-found :code code :socket socket))
      ((:try-again)
       (error 'temporary-name-error :host host :kind ':try-again :code code :socket socket))
      ((:out-of-memory)
       (error 'socket-error :kind ':out-of-memory :socket socket :code code
                            :operation "name resolution"))
      (otherwise
       (error 'name-resolution-error :host host :kind keyword :code code :socket socket)))))
