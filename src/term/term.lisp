(defpackage #:miser-internal/term/term
  (:use #:cl #:miser-internal/kernel/primitives)
  (:import-from #:miser-internal/kernel/widetags #:+widetag-u8-vector+)
  (:import-from #:miser-internal/streams/fd #:file-stream-p #:file-stream-fd)
  (:import-from #:miser-internal/kernel/system
                #:*system-init-functions* #:*system-save-functions*)
  (:import-from #:miser-sys #:*exit-hooks*)
  (:import-from #:miser-ext #:lock-package #:unlock-package)
  (:import-from #:miser-term
                #:terminal-p
                #:enable-raw-mode
                #:disable-raw-mode
                #:with-raw-mode
                #:terminal-size
                #:read-bytes
                #:combining-char-p
                #:char-display-width
                #:string-display-width)
  (:documentation
   "Terminal control, raw byte input with resize notification, and Unicode
display widths for MISER-TERM."))

(in-package #:miser-internal/term/term)

;; Allow explicit reloads of miser-term.tape; re-locked at the end.
(unlock-package "MISER-TERM")

;;;; Terminal state and lifecycle

(defvar *raw-mode-active* nil
  "True if ENABLE-RAW-MODE enabled raw terminal mode in this process.")

(defun %unwrap-stream (stream)
  "Resolve synonym and two-way streams to their underlying input stream."
  (loop
    (cond ((typep stream 'synonym-stream)
           (setq stream (symbol-value (synonym-stream-symbol stream))))
          ((typep stream 'two-way-stream)
           (setq stream (two-way-stream-input-stream stream)))
          (t (return stream)))))

(defun terminal-p (&optional (stream *standard-input*))
  "True if STREAM (default *STANDARD-INPUT*) is backed by an interactive
terminal or console."
  (let* ((resolved (%unwrap-stream stream))
         (fd (and (file-stream-p resolved) (file-stream-fd resolved))))
    (and fd (%primitive 'os-terminal-p fd) t)))

(defun enable-raw-mode ()
  "Save the current terminal mode and enable raw virtual-terminal mode on
standard input and output. On POSIX, also install a SIGWINCH resize watcher.
Return T. Idempotent when raw mode is already enabled."
  (let ((code (%primitive 'os-term-enable-raw)))
    (when (< code 0)
      (error "Can't enable raw terminal mode: ~A" (%primitive 'os-error-message code)))
    (setq *raw-mode-active* t)
    t))

(defun disable-raw-mode ()
  "Restore the terminal mode saved by ENABLE-RAW-MODE and clean up any resize
watcher. Return T. Safe to call when raw mode is not active."
  (setq *raw-mode-active* nil)
  (let ((code (%primitive 'os-term-disable-raw)))
    (when (< code 0)
      (error "Can't disable raw terminal mode: ~A" (%primitive 'os-error-message code)))
    t))

(defmacro with-raw-mode (() &body body)
  "Evaluate BODY with raw terminal mode enabled, restoring the terminal on exit."
  `(progn
     (enable-raw-mode)
     (unwind-protect (progn ,@body)
       (ignore-errors (disable-raw-mode)))))

(defun terminal-size ()
  "Return the terminal dimensions as (VALUES ROWS COLS) in character cells, or
(VALUES NIL NIL) if standard input/output is not a terminal."
  (let ((size (%primitive 'os-term-size)))
    (cond ((simple-vector-p size) (values (svref size 0) (svref size 1)))
          (t (values nil nil)))))

(defun read-bytes (buffer &key (start 0) end timeout)
  "Wait for raw bytes on standard input into BUFFER, a
(SIMPLE-ARRAY (UNSIGNED-BYTE 8) (*)), from START to END, for at most TIMEOUT
seconds (NIL waits indefinitely; 0 polls without blocking).

Return (VALUES COUNT EVENT) where EVENT is one of:
  :DATA        -- COUNT > 0 bytes were stored in BUFFER[START..START+COUNT).
  :RESIZE      -- the terminal was resized (COUNT is 0).
  :TIMEOUT     -- TIMEOUT elapsed with no input (COUNT is 0).
  :EOF         -- standard input reached end of file (COUNT is 0).
  :INTERRUPTED -- the wait was interrupted (COUNT is 0)."
  (unless (= (%type-code buffer) +widetag-u8-vector+)
    (error 'type-error :datum buffer :expected-type '(simple-array (unsigned-byte 8) (*))))
  (let* ((length (%header-info buffer))
         (end (or end length)))
    (unless (and (integerp start) (<= 0 start length))
      (error 'type-error :datum start :expected-type `(integer 0 ,length)))
    (unless (and (integerp end) (<= start end length))
      (error 'type-error :datum end :expected-type `(integer ,start ,length)))
    (let ((timeout-us
            (cond ((null timeout) nil)
                  ((and (realp timeout) (>= timeout 0))
                   (values (round (* timeout 1000000))))
                  (t (error 'type-error :datum timeout :expected-type '(or null (real 0)))))))
      (let ((result (%primitive 'os-term-read buffer start end timeout-us)))
        (cond ((null result) (values 0 ':timeout))
              ((eq result t) (values 0 ':resize))
              ((consp result) (values 0 ':interrupted))
              ((eql result 0) (values 0 ':eof))
              ((> result 0) (values result ':data))
              (t (error "Can't read from terminal: ~A"
                        (%primitive 'os-error-message result))))))))

(defun %cleanup-on-exit ()
  (when *raw-mode-active*
    (ignore-errors (disable-raw-mode))))

(defun %reset-for-world-save ()
  (when *raw-mode-active*
    (ignore-errors (disable-raw-mode)))
  (setq *raw-mode-active* nil))

(defun %init-after-world-load ()
  (setq *raw-mode-active* nil))

(pushnew '%cleanup-on-exit *exit-hooks*)
(pushnew '%reset-for-world-save *system-save-functions*)
(pushnew '%init-after-world-load *system-init-functions*)

;;;; Unicode display widths
;;;
;;; Sorted inclusive (low high) code point ranges matching Unicode 16
;;; combining marks (canonical combining class > 0) and East Asian Wide /
;;; Fullwidth characters (W / F).

(defparameter *combining-ranges*
  #(#x300 #x34E #x350 #x36F #x483 #x487 #x591 #x5BD
    #x5BF #x5BF #x5C1 #x5C2 #x5C4 #x5C5 #x5C7 #x5C9
    #x610 #x61A #x64B #x65F #x670 #x670 #x6D6 #x6DC
    #x6DF #x6E4 #x6E7 #x6E8 #x6EA #x6ED #x711 #x711
    #x730 #x74A #x7EB #x7F3 #x7FD #x7FD #x816 #x819
    #x81B #x823 #x825 #x827 #x829 #x82D #x859 #x85B
    #x897 #x89F #x8CA #x8E1 #x8E3 #x8FF #x93C #x93C
    #x94D #x94D #x951 #x954 #x9BC #x9BC #x9CD #x9CD
    #x9FE #x9FE #xA3C #xA3C #xA4D #xA4D #xABC #xABC
    #xACD #xACD #xB3C #xB3C #xB4D #xB4D #xBCD #xBCD
    #xC3C #xC3C #xC4D #xC4D #xC55 #xC56 #xCBC #xCBC
    #xCCD #xCCD #xD3B #xD3C #xD4D #xD4D #xDCA #xDCA
    #xE38 #xE3A #xE48 #xE4B #xEB8 #xEBA #xEC8 #xECB
    #xF18 #xF19 #xF35 #xF35 #xF37 #xF37 #xF39 #xF39
    #xF71 #xF72 #xF74 #xF74 #xF7A #xF7D #xF80 #xF80
    #xF82 #xF84 #xF86 #xF87 #xFC6 #xFC6 #x1037 #x1037
    #x1039 #x103A #x108D #x108D #x135D #x135F #x1714 #x1715
    #x1734 #x1734 #x17D2 #x17D2 #x17DD #x17DD #x18A9 #x18A9
    #x1939 #x193B #x1A17 #x1A18 #x1A60 #x1A60 #x1A75 #x1A7C
    #x1A7F #x1A7F #x1AB0 #x1ABD #x1ABF #x1AF0 #x1B34 #x1B34
    #x1B44 #x1B44 #x1B6B #x1B73 #x1BAA #x1BAB #x1BE6 #x1BE6
    #x1BF2 #x1BF3 #x1C37 #x1C37 #x1CD0 #x1CD2 #x1CD4 #x1CE0
    #x1CE2 #x1CE8 #x1CED #x1CED #x1CF4 #x1CF4 #x1CF8 #x1CF9
    #x1DC0 #x1DFF #x20D0 #x20DC #x20E1 #x20E1 #x20E5 #x20F0
    #x2CEF #x2CF1 #x2D7F #x2D7F #x2DE0 #x2DFF #x302A #x302F
    #x3099 #x309A #xA66F #xA66F #xA674 #xA67D #xA69E #xA69F
    #xA6F0 #xA6F1 #xA806 #xA806 #xA82C #xA82C #xA8C4 #xA8C4
    #xA8E0 #xA8F1 #xA92B #xA92D #xA953 #xA953 #xA9B3 #xA9B3
    #xA9C0 #xA9C0 #xAAB0 #xAAB0 #xAAB2 #xAAB4 #xAAB7 #xAAB8
    #xAABE #xAABF #xAAC1 #xAAC1 #xAAF6 #xAAF6 #xABED #xABED
    #xFB1E #xFB1E #xFE20 #xFE2F #x101FD #x101FD #x102E0 #x102E0
    #x10376 #x1037A #x10A0D #x10A0D #x10A0F #x10A0F #x10A38 #x10A3A
    #x10A3F #x10A3F #x10AE5 #x10AE6 #x10D24 #x10D27 #x10D69 #x10D6D
    #x10EAB #x10EAC #x10ECB #x10ECF #x10EF0 #x10EFB #x10EFD #x10EFF
    #x10F46 #x10F50 #x10F82 #x10F85 #x11046 #x11046 #x11070 #x11070
    #x1107F #x1107F #x110B9 #x110BA #x11100 #x11102 #x11133 #x11134
    #x11173 #x11173 #x111C0 #x111C0 #x111CA #x111CA #x11235 #x11236
    #x112E9 #x112EA #x1133B #x1133C #x1134D #x1134D #x11366 #x1136C
    #x11370 #x11374 #x113CE #x113D0 #x11442 #x11442 #x11446 #x11446
    #x1145E #x1145E #x114C2 #x114C3 #x115BF #x115C0 #x1163F #x1163F
    #x116B6 #x116B7 #x1172B #x1172B #x11839 #x1183A #x1193D #x1193E
    #x11943 #x11943 #x119E0 #x119E0 #x11A34 #x11A34 #x11A47 #x11A47
    #x11A99 #x11A99 #x11C3F #x11C3F #x11D42 #x11D42 #x11D44 #x11D45
    #x11D97 #x11D97 #x11F41 #x11F42 #x1612F #x1612F #x16AF0 #x16AF4
    #x16B30 #x16B36 #x16FF0 #x16FF1 #x1BC9E #x1BC9E #x1D127 #x1D128
    #x1D165 #x1D169 #x1D16D #x1D172 #x1D17B #x1D182 #x1D185 #x1D18B
    #x1D1AA #x1D1AD #x1D242 #x1D244 #x1D250 #x1D252 #x1D25B #x1D25C
    #x1D25F #x1D25F #x1D280 #x1D281 #x1E000 #x1E006 #x1E008 #x1E018
    #x1E01B #x1E021 #x1E023 #x1E024 #x1E026 #x1E02A #x1E08F #x1E08F
    #x1E130 #x1E136 #x1E2AE #x1E2AE #x1E2EC #x1E2EF #x1E4EC #x1E4EF
    #x1E5EE #x1E5EF #x1E6E3 #x1E6E3 #x1E6E6 #x1E6E6 #x1E6EE #x1E6EF
    #x1E6F5 #x1E6F5 #x1E8D0 #x1E8D6 #x1E944 #x1E94A))

(defparameter *wide-ranges*
  #(#x1100 #x115F #x231A #x231B #x2329 #x232A #x23E9 #x23EC
    #x23F0 #x23F0 #x23F3 #x23F3 #x25FD #x25FE #x2614 #x2615
    #x2630 #x2637 #x2648 #x2653 #x267F #x267F #x268A #x268F
    #x2693 #x2693 #x26A1 #x26A1 #x26AA #x26AB #x26BD #x26BE
    #x26C4 #x26C5 #x26CE #x26CE #x26D4 #x26D4 #x26EA #x26EA
    #x26F2 #x26F3 #x26F5 #x26F5 #x26FA #x26FA #x26FD #x26FD
    #x2705 #x2705 #x270A #x270B #x2728 #x2728 #x274C #x274C
    #x274E #x274E #x2753 #x2755 #x2757 #x2757 #x2795 #x2797
    #x27B0 #x27B0 #x27BF #x27BF #x2B1B #x2B1C #x2B50 #x2B50
    #x2B55 #x2B55 #x2E80 #x2E99 #x2E9B #x2EF3 #x2F00 #x2FD5
    #x2FF0 #x303E #x3041 #x3096 #x3099 #x30FF #x3105 #x312F
    #x3131 #x318E #x3190 #x31E5 #x31EF #x321E #x3220 #x3247
    #x3250 #xA48C #xA490 #xA4C6 #xA960 #xA97C #xAC00 #xD7A3
    #xF900 #xFAFF #xFE10 #xFE19 #xFE30 #xFE52 #xFE54 #xFE66
    #xFE68 #xFE6B #xFF01 #xFF60 #xFFE0 #xFFE6 #x16FE0 #x16FE4
    #x16FF0 #x16FF6 #x17000 #x18CDA #x18CFF #x18D20 #x18D80 #x18DF2
    #x18E00 #x19191 #x191A0 #x191D2 #x1AFF0 #x1AFF3 #x1AFF5 #x1AFFB
    #x1AFFD #x1AFFE #x1B000 #x1B128 #x1B132 #x1B132 #x1B150 #x1B152
    #x1B155 #x1B155 #x1B164 #x1B168 #x1B170 #x1B2FB #x1D300 #x1D356
    #x1D360 #x1D376 #x1F004 #x1F004 #x1F0CF #x1F0CF #x1F18E #x1F18E
    #x1F191 #x1F19A #x1F1AE #x1F1AE #x1F200 #x1F202 #x1F210 #x1F23B
    #x1F240 #x1F248 #x1F250 #x1F251 #x1F260 #x1F265 #x1F300 #x1F320
    #x1F32D #x1F335 #x1F337 #x1F37C #x1F37E #x1F393 #x1F3A0 #x1F3CA
    #x1F3CF #x1F3D3 #x1F3E0 #x1F3F0 #x1F3F4 #x1F3F4 #x1F3F8 #x1F43E
    #x1F440 #x1F440 #x1F442 #x1F4FC #x1F4FF #x1F53D #x1F54B #x1F54E
    #x1F550 #x1F567 #x1F57A #x1F57A #x1F595 #x1F596 #x1F5A4 #x1F5A4
    #x1F5FB #x1F64F #x1F680 #x1F6C5 #x1F6CC #x1F6CC #x1F6D0 #x1F6D2
    #x1F6D5 #x1F6D9 #x1F6DC #x1F6DF #x1F6EB #x1F6EC #x1F6F4 #x1F6FC
    #x1F7DA #x1F7DA #x1F7E0 #x1F7EB #x1F7F0 #x1F7F0 #x1F90C #x1F93A
    #x1F93C #x1F945 #x1F947 #x1F9FF #x1FA70 #x1FA7C #x1FA80 #x1FAC6
    #x1FAC8 #x1FAC8 #x1FACC #x1FADD #x1FADF #x1FAEB #x1FAEF #x1FAFA
    #x20000 #x2FFFD #x30000 #x3FFFD))

(defun %in-ranges-p (code table)
  "True if CODE falls within any inclusive [low, high] pair in TABLE."
  (let ((low 0)
        (high (1- (ash (length table) -1))))
    (loop
      (when (> low high)
        (return nil))
      (let* ((mid (ash (+ low high) -1))
             (base (ash mid 1))
             (start (svref table base)))
        (cond ((< code start) (setq high (1- mid)))
              ((> code (svref table (1+ base))) (setq low (1+ mid)))
              (t (return t)))))))

(defun combining-char-p (character)
  "True if CHARACTER is a Unicode combining character (nonzero combining class)."
  (unless (characterp character)
    (error 'type-error :datum character :expected-type 'character))
  (let ((code (char-code character)))
    (and (>= code #x300) (%in-ranges-p code *combining-ranges*))))

(defun char-display-width (character)
  "Return the terminal cell width of CHARACTER: 0 for control and combining
characters, 2 for East Asian Wide and Fullwidth characters, and 1 otherwise."
  (unless (characterp character)
    (error 'type-error :datum character :expected-type 'character))
  (let ((code (char-code character)))
    (cond ((< code 32) 0)
          ((< code #x300) 1)
          ((%in-ranges-p code *combining-ranges*) 0)
          ((and (>= code #x1100) (%in-ranges-p code *wide-ranges*)) 2)
          (t 1))))

(defun string-display-width (string &key (start 0) end)
  "Return the total terminal cell width of characters START to END of STRING."
  (unless (stringp string)
    (error 'type-error :datum string :expected-type 'string))
  (let* ((length (length string))
         (end (or end length)))
    (unless (and (integerp start) (<= 0 start length))
      (error 'type-error :datum start :expected-type `(integer 0 ,length)))
    (unless (and (integerp end) (<= start end length))
      (error 'type-error :datum end :expected-type `(integer ,start ,length)))
    (let ((total 0))
      (do ((i start (1+ i)))
          ((>= i end) total)
        (setq total (+ total (char-display-width (char string i))))))))

(lock-package "MISER-TERM")
(provide "miser-term")
(provide "MISER-TERM")
