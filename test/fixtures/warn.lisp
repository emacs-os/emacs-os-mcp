(in-package #:mcp-fixture)

(defun fine (a)
  (+ a 1))

(defun broken (a)
  (let ((unused 1))
    (+ a undefined-variable)))
