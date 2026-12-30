#+miser
(asdf:defsystem "miser-repl"
  :description "Miser's read-eval-print loop with line editing, history, commands, and a debugger"
  :depends-on ("miser-term")
  :perform (asdf:load-op (op system)
             (require "miser-repl" (asdf:system-relative-pathname system "miser-repl.tape"))))
