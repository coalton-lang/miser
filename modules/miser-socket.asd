#+miser
(asdf:defsystem "miser-socket"
  :description "Miser's networking library"
  :perform (asdf:load-op (op system)
             (require "miser-socket" (asdf:system-relative-pathname system "miser-socket.tape"))))
