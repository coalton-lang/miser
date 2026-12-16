(defpackage #:miser-bench/sudoku
  (:use #:cl)
  (:export #:run))

(in-package #:miser-bench/sudoku)

(defun valid-group-p (group)
  (equal (sort (copy-list group) #'<) '(1 2 3 4 5 6 7 8 9)))

(defun run ()
  (dolist (clues (list screamer-user::*sudoku-problem-1*
                       screamer-user::*sudoku-problem-2*
                       screamer-user::*sudoku-problem-3*))
    (let ((grid (screamer-user::sudoku clues)))
      (unless (and (= 81 (length grid))
                   (every (lambda (clue digit) (or (not (numberp clue)) (= clue digit))) clues grid)
                   (every #'valid-group-p (screamer-user::rows grid))
                   (every #'valid-group-p (screamer-user::columns grid))
                   (every #'valid-group-p (screamer-user::boxes grid)))
        (error "Incorrect solution for ~S." clues)))))
