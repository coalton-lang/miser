;;; Load before compiling applications for Wasm with the native Miser VM.
;;; Match the Node module layout without loading JFFI into the saved world.
(let ((wasm (merge-pathnames "wasm/" (first miser-ext:*module-directories*))))
  (pushnew wasm miser-ext:*module-directories* :test #'equal))
