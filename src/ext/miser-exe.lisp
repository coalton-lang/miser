(defpackage #:miser-exe
  (:use)
  (:export
   #:save-the-world
   #:world-pathname
   #:world-save-error
   #:save-executable
   #:run-world
   #:world-run-error
   #:define-executable-feature
   #:*save-hooks*)
  (:documentation
   "Saving worlds and executables: SAVE-THE-WORLD saves the running world as a
world file, and SAVE-EXECUTABLE as an executable. Either can first strip the
world of what a program does not need, at a level from 0 to 4, and
DEFINE-EXECUTABLE-FEATURE defines more that stripping can remove. Executables
hold the VM and the world's image in a container that the platform's tools
can sign and strip: a PE overlay on Windows, an ELF note on Linux, and a
Mach-O segment on macOS, which SAVE-EXECUTABLE signs ad hoc. SAVE-EXECUTABLE
can write an executable for another platform from that platform's VM.
RUN-WORLD replaces the running world with another. *SAVE-HOOKS* run before a
world is saved; MISER-SYS holds the hooks of starting and exiting.

Stripping at level 2 and above removes this package's definitions from the
saved world, unless :KEEP-EXE is true."))
