#+miser
(asdf:defsystem "miser-ffi"
  :description "Miser's foreign function interface"
  :perform (asdf:load-op (op system)
             (require "miser-ffi" (asdf:system-relative-pathname system "miser-ffi.tape"))))
