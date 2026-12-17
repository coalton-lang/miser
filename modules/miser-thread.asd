#+miser
(asdf:defsystem "miser-thread"
  :description "Miser's native threads"
  :perform (asdf:load-op (op system)
             (require "miser-thread" (asdf:system-relative-pathname system "miser-thread.tape"))))
