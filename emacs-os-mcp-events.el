;;; emacs-os-mcp-events.el --- What happened in Emacs, for emacs-os-mcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 emacs-os

;; Author: emacs-os
;; Package-Requires: ((emacs "30.1"))
;; Keywords: comm, tools
;; URL: https://github.com/emacs-os/emacs-os-mcp

;; This program is free software; you can redistribute it and/or modify
;; it under the terms of the GNU General Public License as published by
;; the Free Software Foundation, either version 3 of the License, or
;; (at your option) any later version.

;; This program is distributed in the hope that it will be useful,
;; but WITHOUT ANY WARRANTY; without even the implied warranty of
;; MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
;; GNU General Public License for more details.

;; You should have received a copy of the GNU General Public License
;; along with this program.  If not, see <https://www.gnu.org/licenses/>.

;;; Commentary:

;; A journal of what happens in the live Emacs, so the agent notices
;; things the way a person at the keyboard would: windows showing or
;; hiding buffers, frames opening and closing, command errors, echo
;; area messages (including errors from timers and process filters),
;; minibuffer prompts opening and closing, and EMMS tracks starting
;; and stopping.  Every tool result ends with the events since the
;; previous result; the `wait' tool can block until a matching event.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)

(declare-function emms-track-description "emms")
(declare-function emms-playlist-current-selected-track "emms")

(defvar emacs-os-mcp-events-max 1000 "Events kept in the journal.")

(defvar emacs-os-mcp-events--log nil "Events, newest first: (SEQ TIME TYPE TEXT).")
(defvar emacs-os-mcp-events--seq 0 "Sequence number of the newest event.")
(defvar emacs-os-mcp-events--delivered 0 "Newest event already reported.")
(defvar emacs-os-mcp-events--windows (make-hash-table :test 'eq :weakness 'key)
  "Frame -> buffer names visible in it, as of the last check.")
(defvar emacs-os-mcp-events--last-message nil "Last message recorded.")
(defvar emacs-os-mcp-events-listeners nil
  "Functions called with each new event (SEQ TIME TYPE TEXT).")

(defun emacs-os-mcp-events-record (type text)
  "Record an event of TYPE (a symbol) described by TEXT."
  (let ((event (list (cl-incf emacs-os-mcp-events--seq) (current-time) type
                     (string-trim (substring-no-properties (format "%s" text))))))
    (push event emacs-os-mcp-events--log)
    (when (> (length emacs-os-mcp-events--log) (* 2 emacs-os-mcp-events-max))
      (setq emacs-os-mcp-events--log
            (seq-take emacs-os-mcp-events--log emacs-os-mcp-events-max)))
    (dolist (fn emacs-os-mcp-events-listeners)
      (ignore-errors (funcall fn event)))
    event))

(defun emacs-os-mcp-events-since (seq &optional types)
  "Return events newer than SEQ, oldest first, optionally only TYPES."
  (let (out)
    (catch 'done
      (dolist (event emacs-os-mcp-events--log)
        (if (<= (car event) seq)
            (throw 'done nil)
          (when (or (null types) (memq (nth 2 event) types))
            (push event out)))))
    out))

(defun emacs-os-mcp-events-format (events &optional max-chars)
  "Format EVENTS as lines, keeping at most MAX-CHARS (default 4000)."
  (let* ((lines (mapcar (lambda (e)
                          (format "[%s] %s: %s"
                                  (format-time-string "%T" (nth 1 e))
                                  (nth 2 e)
                                  (truncate-string-to-width
                                   (replace-regexp-in-string "\n" " ⏎ " (nth 3 e))
                                   300 nil nil "…")))
                        events))
         (text (string-join lines "\n"))
         (limit (or max-chars 4000)))
    (if (> (length text) limit)
        (concat "[" (number-to-string (length events)) " events, oldest dropped]\n"
                (substring text (- (length text) limit)))
      text)))

(defun emacs-os-mcp-events-take ()
  "Return events not yet reported, and mark them reported."
  (prog1 (emacs-os-mcp-events-since emacs-os-mcp-events--delivered)
    (setq emacs-os-mcp-events--delivered emacs-os-mcp-events--seq)))

;;; Sources

(defvar-local emacs-os-mcp-private nil
  "Non-nil in a buffer whose text this server must not read out.
A package sets it, with `setq-local', in a buffer that shows text an
agent driving this Emacs should not take in: untrusted text from a
sandboxed agent, say, or a draft awaiting the user's review.  In such
a buffer the state tool shows no visible text, buffer_read refuses,
and screenshot refuses while the buffer is in a window of the frame.

This guards against reading by accident; it is not a boundary.  The
eval, run_command and send_keys tools still reach every buffer.  And
it covers a buffer's text only: the echo area, minibuffer prompts,
frame titles and messages are reported whatever this says, so a
package must keep such text out of those, except that a message made
while it is current or selected, and the echo area while it is
selected, are reported without their text.

A package can tell that the Emacs it runs in honors the mark with
\=(default-boundp \='emacs-os-mcp-private).")
(put 'emacs-os-mcp-private 'permanent-local t)

(defvar read-passwd-map)

(defun emacs-os-mcp-events-secret-minibuffer-p (&optional buffer)
  "Return t if BUFFER (default: current) is a password prompt."
  (with-current-buffer (or buffer (current-buffer))
    (and (minibufferp)
         (or (bound-and-true-p read-passwd-mode)
             (and (boundp 'read-passwd-map) (eq (current-local-map) read-passwd-map)))
         t)))

(defun emacs-os-mcp-events--window-change (frame)
  "Record buffers shown or hidden in FRAME since the last check."
  (when (frame-live-p frame)
    (let* ((now (mapcar (lambda (w) (buffer-name (window-buffer w)))
                        (window-list frame 'never)))
           (before (gethash frame emacs-os-mcp-events--windows 'unknown)))
      (puthash frame now emacs-os-mcp-events--windows)
      (unless (eq before 'unknown)
        (dolist (name (cl-set-difference now before :test #'equal))
          (emacs-os-mcp-events-record 'window (format "shown %s" name)))
        (dolist (name (cl-set-difference before now :test #'equal))
          (emacs-os-mcp-events-record 'window (format "hidden %s" name)))))))

(defun emacs-os-mcp-events--frame-made (frame)
  "Record that FRAME was created."
  (emacs-os-mcp-events-record 'frame (format "created %s" (frame-parameter frame 'name))))

(defun emacs-os-mcp-events--frame-deleted (frame)
  "Record that FRAME is being deleted."
  (remhash frame emacs-os-mcp-events--windows)
  (emacs-os-mcp-events-record 'frame (format "deleted %s" (frame-parameter frame 'name))))

(defun emacs-os-mcp-events--command-error (data context _caller)
  "Record command error DATA raised in CONTEXT."
  (emacs-os-mcp-events-record
   'error (format "%s%s" (or context "") (error-message-string data))))

(defun emacs-os-mcp-events-private-here-p ()
  "Return non-nil if a message now could come from a private buffer.
That is when the current buffer, or the buffer of the selected window
\(or of the window the minibuffer was entered from), carries the mark
`emacs-os-mcp-private': Emacs's own messages quote a buffer's text
\(\"Copied text until ...\", a search's match), and the command the
user is running there makes them."
  (cl-some (lambda (buffer)
             (and (buffer-live-p buffer)
                  (buffer-local-value 'emacs-os-mcp-private buffer)))
           (list (current-buffer)
                 (window-buffer (or (minibuffer-selected-window)
                                    (selected-window))))))

(defun emacs-os-mcp-events--message (message)
  "Record echo area MESSAGE; return nil so it is still displayed.
A message made in a private buffer is recorded without its text."
  (when (and (stringp message) (not (string-empty-p message))
             (not (equal message emacs-os-mcp-events--last-message)))
    (setq emacs-os-mcp-events--last-message message)
    (emacs-os-mcp-events-record
     (if (string-match-p "\\`Error \\|error in process\\|\\`\\(Wrong\\|Symbol’s\\|Invalid\\)" message)
         'error 'message)
     (if (emacs-os-mcp-events-private-here-p)
         "(made in a private buffer; its text is not shown)"
       message)))
  nil)

(defun emacs-os-mcp-events--minibuffer-open ()
  "Record that a minibuffer prompt opened."
  (emacs-os-mcp-events-record
   'prompt (format "opened %S (depth %d)" (minibuffer-prompt) (minibuffer-depth))))

(defun emacs-os-mcp-events--minibuffer-close ()
  "Record that a minibuffer prompt closed."
  (emacs-os-mcp-events-record
   'prompt (if (emacs-os-mcp-events-secret-minibuffer-p)
               (format "closed %S (password input hidden)" (minibuffer-prompt))
             (format "closed %S with %S" (minibuffer-prompt)
                     (minibuffer-contents-no-properties)))))

(defun emacs-os-mcp-events--emms-started ()
  "Record that EMMS started a track."
  (emacs-os-mcp-events-record
   'media (format "emms playing %s"
                  (ignore-errors
                    (replace-regexp-in-string
                     "api_key=[^&]+" "api_key=…"
                     (emms-track-description (emms-playlist-current-selected-track)))))))

(defun emacs-os-mcp-events--emms-stopped ()
  "Record that EMMS stopped."
  (emacs-os-mcp-events-record 'media "emms stopped"))

(defun emacs-os-mcp-events--emms-hooks (add)
  "Add EMMS hooks when ADD is non-nil, else remove them."
  (dolist (pair '((emms-player-started-hook . emacs-os-mcp-events--emms-started)
                  (emms-player-stopped-hook . emacs-os-mcp-events--emms-stopped)
                  (emms-player-finished-hook . emacs-os-mcp-events--emms-stopped)))
    (if add (add-hook (car pair) (cdr pair)) (remove-hook (car pair) (cdr pair)))))

(defun emacs-os-mcp-events-start ()
  "Start recording events."
  (dolist (frame (frame-list))
    (puthash frame (mapcar (lambda (w) (buffer-name (window-buffer w)))
                           (window-list frame 'never))
             emacs-os-mcp-events--windows))
  (add-hook 'window-buffer-change-functions #'emacs-os-mcp-events--window-change)
  (add-hook 'after-make-frame-functions #'emacs-os-mcp-events--frame-made)
  (add-hook 'delete-frame-functions #'emacs-os-mcp-events--frame-deleted)
  (add-hook 'minibuffer-setup-hook #'emacs-os-mcp-events--minibuffer-open)
  (add-hook 'minibuffer-exit-hook #'emacs-os-mcp-events--minibuffer-close)
  (add-function :before command-error-function #'emacs-os-mcp-events--command-error)
  (unless (memq #'emacs-os-mcp-events--message set-message-functions)
    (setq set-message-functions (cons #'emacs-os-mcp-events--message set-message-functions)))
  ;; Hook variables may be set before EMMS loads; its defcustoms keep them.
  (emacs-os-mcp-events--emms-hooks t)
  (setq emacs-os-mcp-events--delivered emacs-os-mcp-events--seq))

(defun emacs-os-mcp-events-stop ()
  "Stop recording events."
  (remove-hook 'window-buffer-change-functions #'emacs-os-mcp-events--window-change)
  (remove-hook 'after-make-frame-functions #'emacs-os-mcp-events--frame-made)
  (remove-hook 'delete-frame-functions #'emacs-os-mcp-events--frame-deleted)
  (remove-hook 'minibuffer-setup-hook #'emacs-os-mcp-events--minibuffer-open)
  (remove-hook 'minibuffer-exit-hook #'emacs-os-mcp-events--minibuffer-close)
  (remove-function command-error-function #'emacs-os-mcp-events--command-error)
  (setq set-message-functions (delq #'emacs-os-mcp-events--message set-message-functions))
  (emacs-os-mcp-events--emms-hooks nil))

(provide 'emacs-os-mcp-events)
;;; emacs-os-mcp-events.el ends here
