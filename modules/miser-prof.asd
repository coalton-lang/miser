#+miser
(asdf:defsystem "miser-prof"
  :description "Miser's statistical profiler"
  :depends-on ("miser-thread")
  :perform (asdf:load-op (op system)
             (require "miser-prof" (asdf:system-relative-pathname system "miser-prof.tape"))))
