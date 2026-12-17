#+miser
(asdf:defsystem "miser-gray"
  :description "Miser's Gray streams"
  :perform (asdf:load-op (op system)
             (require "miser-gray" (asdf:system-relative-pathname system "miser-gray.tape"))))
