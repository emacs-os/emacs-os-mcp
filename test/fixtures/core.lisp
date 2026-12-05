(in-package #:mcp-fixture)

(defvar *counter* 0
  "How many times BUMP ran.")

(defun helper (x)
  "Double X."
  (* x 2))

(defun caller-a (y)
  (helper y))

(defun caller-b ()
  (+ 1 (helper 3)))

(defun bump ()
  (incf *counter*))

(defmacro twice (form)
  `(progn ,form ,form))

(defun uses-twice ()
  (twice (bump)))

(defun spin (seconds)
  "Busy-wait for SECONDS."
  (let ((end (+ (get-internal-real-time)
                (* seconds internal-time-units-per-second))))
    (loop while (< (get-internal-real-time) end))
    :done))
