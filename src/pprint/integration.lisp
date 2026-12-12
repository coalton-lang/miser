(defpackage #:miser-internal/pprint/integration
  (:use #:cl)
  (:local-nicknames (#:pp #:miser-internal/pprint/pprint)
                    (#:printer #:miser-internal/kernel/printer))
  (:documentation "Install the pretty printer for objects checked by the kernel printer."))

(in-package #:miser-internal/pprint/integration)

(setf printer:*pretty-printer-function*
      (lambda (object stream) (pp:write-object object stream t)))
