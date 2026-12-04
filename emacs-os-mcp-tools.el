;;; emacs-os-mcp-tools.el --- The tools emacs-os-mcp gives an agent -*- lexical-binding: t; -*-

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

;; Everything a person does at the keyboard, as MCP tools:
;;
;; - look:   state, screenshot, buffer_list, buffer_read
;; - act:    run_command, send_keys, type_text, minibuffer, eval,
;;           file_open, buffer_edit, buffer_insert, buffer_save,
;;           buffer_kill, wait
;; - learn:  describe, apropos, find_source, info
;;
;; Commands and keys go through the real command loop (as typed input),
;; so hooks, undo boundaries, completion UIs and prompts behave as they
;; do for a person.  Tools that act wait until Emacs settles (idle with
;; no queued input) and then report what the screen looks like, so a
;; prompt that opened, a buffer that popped up or an error is seen.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'help-fns)
(require 'find-func)
(require 'emacs-os-mcp-protocol)
(require 'emacs-os-mcp-events)

(declare-function emms-track-description "emms")
(declare-function emms-playlist-current-selected-track "emms")
(declare-function Info-goto-node "info")
(declare-function Info-index "info")
(defvar emms-player-playing-p)
(defvar emms-player-paused-p)
(defvar vertico--candidates)
(defvar vertico--index)
(defvar vertico--total)
(defvar jellyfin--mpv-process)
(defvar jellyfin--mpv-position)
(defvar jellyfin--mpv-paused)

(defvar emacs-os-mcp-max-chars 20000
  "Default limit on the text a single tool returns.")

;;; Printing helpers

(defun emacs-os-mcp--clip (text &optional max)
  "Return TEXT cut to MAX characters (default `emacs-os-mcp-max-chars')."
  (let ((max (or max emacs-os-mcp-max-chars)))
    (if (> (length text) max)
        (concat (substring text 0 max)
                (format "\n…[truncated: %d of %d chars shown]" max (length text)))
      text)))

(defun emacs-os-mcp--print (value &optional max)
  "Print VALUE readably for the agent, at most MAX characters."
  (emacs-os-mcp--clip
   (if (stringp value)
       (substring-no-properties value)
     (let ((print-length 200) (print-level 12) (print-circle t)
           (print-escape-newlines nil))
       (cl-prin1-to-string value)))
   max))

(defun emacs-os-mcp--redact (text)
  "Hide Jellyfin api keys in TEXT."
  (replace-regexp-in-string "api_key=[^&\" \n]+" "api_key=…" text))

(defun emacs-os-mcp--buffer (name)
  "Return the live buffer NAME, or the selected window's buffer if NAME is nil."
  (if (or (null name) (string-empty-p name))
      (window-buffer (selected-window))
    (or (get-buffer name)
        (emacs-os-mcp-protocol-tool-throw
         (format "No buffer named %S. Use buffer_list to see buffers." name)))))

;;; State snapshot

(defun emacs-os-mcp--window-line (window index text)
  "Describe WINDOW numbered INDEX; include visible text when TEXT."
  (with-current-buffer (window-buffer window)
    (let* ((point (window-point window))
           (start (window-start window))
           (end (window-end window t))
           (line (line-number-at-pos point t))
           (col (save-excursion (goto-char point) (current-column))))
      (concat
       (format "  window %d%s: %s  [%s%s%s] line %d col %d, showing lines %d-%d of %d%s"
               index
               (if (eq window (selected-window)) " (selected)" "")
               (buffer-name)
               (format-mode-line mode-name)
               (if buffer-read-only ", read-only" "")
               (if (and buffer-file-name (buffer-modified-p)) ", modified" "")
               line col
               (line-number-at-pos start t)
               (line-number-at-pos end t)
               (line-number-at-pos (point-max) t)
               (if buffer-file-name (format "  file %s" (abbreviate-file-name buffer-file-name)) ""))
       (when (and text (not (minibufferp)))
         (let ((visible (buffer-substring-no-properties start end)))
           (concat "\n    ┌ visible text\n"
                   (replace-regexp-in-string
                    "^" "    │ "
                    (emacs-os-mcp--redact (emacs-os-mcp--clip visible 4000)))
                   "\n    └")))))))

(defun emacs-os-mcp--minibuffer-state (&optional limit)
  "Describe the active minibuffer and up to LIMIT completion candidates."
  (when-let* ((window (active-minibuffer-window)))
    (with-current-buffer (window-buffer window)
      (let* ((contents (minibuffer-contents-no-properties))
             (limit (or limit 30))
             (cands
              (cond
               ((bound-and-true-p vertico--candidates)
                (list (seq-take vertico--candidates limit) vertico--total vertico--index))
               (minibuffer-completion-table
                (let* ((all (completion-all-completions
                             contents minibuffer-completion-table
                             minibuffer-completion-predicate (length contents)))
                       (last (last all)))
                  (when last (setcdr last nil))
                  (list (seq-take all limit) (length all) nil))))))
        (concat
         (format "Minibuffer prompt (depth %d): %S\n  input: %S"
                 (minibuffer-depth) (minibuffer-prompt) contents)
         (when cands
           (format "\n  candidates (%d total%s):\n%s"
                   (nth 1 cands)
                   (if (and (nth 2 cands) (>= (nth 2 cands) 0))
                       (format ", #%d highlighted" (nth 2 cands)) "")
                   (mapconcat (lambda (c) (concat "    - " (substring-no-properties
                                                           (format "%s" c))))
                              (car cands) "\n"))))))))

(defun emacs-os-mcp--media-state ()
  "Describe what is playing, if anything."
  (string-join
   (delq nil
         (list
          (when (and (featurep 'emms) (bound-and-true-p emms-player-playing-p))
            (format "EMMS %s: %s"
                    (if (bound-and-true-p emms-player-paused-p) "paused" "playing")
                    (emacs-os-mcp--redact
                     (or (ignore-errors
                           (emms-track-description (emms-playlist-current-selected-track)))
                         "?"))))
          (when (and (boundp 'jellyfin--mpv-process)
                     (process-live-p jellyfin--mpv-process))
            (format "Jellyfin video (mpv) %s at %ss"
                    (if (bound-and-true-p jellyfin--mpv-paused) "paused" "playing")
                    (or (bound-and-true-p jellyfin--mpv-position) "?")))))
   "\n"))

(defun emacs-os-mcp--state-text (&optional text candidates)
  "Return the state snapshot; TEXT includes visible text, CANDIDATES limits."
  (let ((lines nil))
    (push (format "Emacs %s, %s" emacs-version
                  (format-time-string "%F %T"))
          lines)
    (dolist (frame (visible-frame-list))
      (push (format "Frame %S%s %dx%d px"
                    (frame-parameter frame 'name)
                    (if (eq frame (selected-frame)) " (selected)" "")
                    (frame-pixel-width frame) (frame-pixel-height frame))
            lines)
      (let ((i 0))
        (dolist (w (window-list frame 'never))
          (push (emacs-os-mcp--window-line w (cl-incf i) text) lines))))
    (let ((mini (emacs-os-mcp--minibuffer-state candidates)))
      (push (or mini "No minibuffer prompt open.") lines))
    (when-let* ((msg (current-message)))
      (push (format "Echo area: %S" (substring-no-properties msg)) lines))
    (let ((flags
           (delq nil
                 (list (when (> (recursion-depth) (minibuffer-depth))
                         (format "inside %d recursive edit(s) (e.g. *Backtrace*); C-] or top-level exits"
                                 (- (recursion-depth) (minibuffer-depth))))
                       (when (bound-and-true-p transient--prefix)
                         (format "transient menu open: %s" (bound-and-true-p transient--prefix)))
                       (when overriding-terminal-local-map "a modal key map is active (reading keys)")
                       (when defining-kbd-macro "recording a keyboard macro")))))
      (when flags (push (concat "Note: " (string-join flags "; ")) lines)))
    (let ((media (emacs-os-mcp--media-state)))
      (unless (string-empty-p media) (push media lines)))
    (push (format "Buffers: %d (buffer_list for all). Last command: %s"
                  (length (buffer-list)) last-command)
          lines)
    (emacs-os-mcp--redact (string-join (nreverse lines) "\n"))))

(defun emacs-os-mcp-state (&optional include_text candidates)
  "Snapshot of the screen: frames, windows, prompt, echo area, media.

MCP Parameters:
  include_text - true to include the visible text of every window
  candidates - how many completion candidates to list (default 30)"
  (emacs-os-mcp--state-text include_text candidates))

;;; Screenshot

(defun emacs-os-mcp-screenshot (&optional frame)
  "Return a PNG of a frame.

MCP Parameters:
  frame - frame name (default: the selected frame)"
  (let ((f (if (and frame (not (string-empty-p frame)))
               (or (seq-find (lambda (f) (equal (frame-parameter f 'name) frame))
                             (frame-list))
                   (emacs-os-mcp-protocol-tool-throw (format "No frame named %S" frame)))
             (selected-frame))))
    (unless (fboundp 'x-export-frames)
      (emacs-os-mcp-protocol-tool-throw
       "This Emacs cannot export frames (needs a cairo build)."))
    (unless (display-graphic-p f)
      (emacs-os-mcp-protocol-tool-throw
       "That frame is on a text terminal; use state with include_text instead."))
    (unless (frame-visible-p f)
      (emacs-os-mcp-protocol-tool-throw "That frame is not visible."))
    (redisplay t)
    (list :content
          (list (emacs-os-mcp-protocol-text
                 (format "Frame %S, %dx%d px, selected window shows %s"
                         (frame-parameter f 'name)
                         (frame-pixel-width f) (frame-pixel-height f)
                         (buffer-name (window-buffer (frame-selected-window f)))))
                (emacs-os-mcp-protocol-image (x-export-frames f 'png) "image/png")))))

;;; Driving the command loop

(defvar emacs-os-mcp--drive-queue nil
  "Closures waiting to run inside the command loop, oldest first.")

(defvar emacs-os-mcp--answers nil
  "Answers to feed to the next minibuffer prompts, in order.")

(defun emacs-os-mcp--dispatch ()
  "Run the next closure queued by emacs-os-mcp, as a command."
  (interactive)
  (let ((fn (pop emacs-os-mcp--drive-queue)))
    (setq this-command last-command)
    (when fn (funcall fn))))

(define-key global-map [emacs-os-mcp-dispatch] #'emacs-os-mcp--dispatch)

(defun emacs-os-mcp--inject (fn)
  "Run FN inside the command loop, as if it were a key the user pressed."
  (setq emacs-os-mcp--drive-queue (append emacs-os-mcp--drive-queue (list fn)))
  (setq unread-command-events
        (append unread-command-events (list 'emacs-os-mcp-dispatch))))

(defun emacs-os-mcp--answer-prompt ()
  "Answer a newly opened minibuffer prompt from `emacs-os-mcp--answers'."
  (when emacs-os-mcp--answers
    (let ((answer (pop emacs-os-mcp--answers))
          (mini (current-buffer)))
      (emacs-os-mcp-events-record 'prompt (format "answering with %S" answer))
      (emacs-os-mcp--inject
       (lambda ()
         (when (and (buffer-live-p mini) (minibufferp mini)
                    (eq (window-buffer (active-minibuffer-window)) mini))
           (with-selected-window (active-minibuffer-window)
             (delete-minibuffer-contents)
             (insert answer)
             (exit-minibuffer))))))))

(add-hook 'minibuffer-setup-hook #'emacs-os-mcp--answer-prompt)

(defun emacs-os-mcp--settled-p (settle)
  "Return non-nil if Emacs has consumed our input and idled SETTLE seconds."
  (and (null unread-command-events)
       (null emacs-os-mcp--drive-queue)
       (not executing-kbd-macro)
       (let ((idle (current-idle-time)))
         (and idle (>= (float-time idle) settle)))))

(defun emacs-os-mcp--after-settle (respond what &optional settle timeout)
  "When Emacs settles, call RESPOND with a report on WHAT happened.
SETTLE is the idle time in seconds that counts as settled (default
0.4); TIMEOUT gives up after that many seconds (default 30)."
  (let* ((settle (or settle 0.4))
         (deadline (+ (float-time) (min (or timeout 30) 55)))
         (timer nil))
    (setq timer
          (run-at-time
           0.05 0.05
           (lambda ()
             (let ((settled (emacs-os-mcp--settled-p settle))
                   (late (> (float-time) deadline)))
               (when (or settled late)
                 (cancel-timer timer)
                 (let ((unused emacs-os-mcp--answers))
                   (setq emacs-os-mcp--answers nil)
                   (when late
                     (setq emacs-os-mcp--drive-queue nil))
                   (funcall
                    respond
                    (concat
                     what
                     (if late
                         "\nEmacs did not settle before the timeout (still busy, or input still queued)."
                       "")
                     (if unused (format "\nUnused answers (no prompt asked for them): %S" unused) "")
                     "\n\n"
                     (emacs-os-mcp--state-text)))))))))))

(defun emacs-os-mcp--prefix (prefix)
  "Turn PREFIX from JSON (number or string like \"C-u\") into a prefix arg."
  (cond ((null prefix) nil)
        ((numberp prefix) prefix)
        ((equal prefix "-") '-)
        ((string-match-p "\\`C-u\\( C-u\\)*\\'" prefix)
         (list (expt 4 (length (split-string prefix " " t)))))
        ((string-match-p "\\`-?[0-9]+\\'" prefix) (string-to-number prefix))
        (t (emacs-os-mcp-protocol-tool-throw
            (format "prefix_arg must be a number, \"-\" or \"C-u\"...: %S" prefix)))))

(defun emacs-os-mcp-run-command (command &optional answers prefix_arg settle_seconds timeout_seconds)
  "Run an interactive command, like M-x COMMAND, answering its prompts.

MCP Parameters:
  command - command name, e.g. \"find-file\" or \"jellyfin-browse-movies\"
  answers - strings typed into the minibuffer prompts it opens, in order;
      each is inserted and submitted exactly as given (use exact candidate
      names). Prompts left unanswered stay open: see them in the result
      and answer with the minibuffer tool.
  prefix_arg - prefix argument: a number, \"-\", or \"C-u\" / \"C-u C-u\"
  settle_seconds - idle time that counts as done (default 0.4)
  timeout_seconds - give up waiting after this long (default 30, max 55)"
  (let ((cmd (intern-soft command)))
    (unless (and cmd (commandp cmd))
      (emacs-os-mcp-protocol-tool-throw
       (format "%S is not a command. Use apropos to find one." command)))
    (let ((respond (emacs-os-mcp-protocol-defer))
          (prefix (emacs-os-mcp--prefix prefix_arg)))
      (setq emacs-os-mcp--answers (mapcar (lambda (a) (format "%s" a)) answers))
      (emacs-os-mcp--inject
       (lambda ()
         (let ((debug-on-error nil))
           (setq this-command cmd
                 real-this-command cmd
                 prefix-arg nil)
           (let ((current-prefix-arg prefix))
             (command-execute cmd 'record)))))
      (emacs-os-mcp--after-settle
       respond (format "Ran M-x %s." command) settle_seconds timeout_seconds)
      respond)))

(defun emacs-os-mcp-send-keys (keys &optional settle_seconds timeout_seconds)
  "Press KEYS, exactly as if typed at the keyboard.

MCP Parameters:
  keys - key sequence in `kbd' syntax, e.g. \"C-x C-f\", \"M-x\", \"RET\",
      \"q\", \"C-c C-c\", \"<down> <down> RET\".  Spaces separate keys, so
      for literal text use type_text.
  settle_seconds - idle time that counts as done (default 0.4)
  timeout_seconds - give up waiting after this long (default 30, max 55)"
  (let ((events (listify-key-sequence (kbd keys)))
        (respond (emacs-os-mcp-protocol-defer)))
    (unless events (emacs-os-mcp-protocol-tool-throw "No keys given."))
    (setq unread-command-events (append unread-command-events events))
    (emacs-os-mcp--after-settle
     respond (format "Pressed %s." keys) settle_seconds timeout_seconds)
    respond))

(defun emacs-os-mcp-type-text (text &optional settle_seconds)
  "Type TEXT character by character, as if typed at the keyboard.
Self-insert runs with all its hooks and electric pairs.

MCP Parameters:
  text - literal text to type; newlines are typed as RET
  settle_seconds - idle time that counts as done (default 0.4)"
  (let ((respond (emacs-os-mcp-protocol-defer)))
    (setq unread-command-events
          (append unread-command-events
                  (mapcar (lambda (c) (pcase c (?\n ?\r) (_ c))) (string-to-list text))))
    (emacs-os-mcp--after-settle
     respond (format "Typed %d characters." (length text)) settle_seconds 55)
    respond))

(defun emacs-os-mcp-minibuffer (action &optional text index)
  "Act on the open minibuffer prompt.

MCP Parameters:
  action - \"answer\" (replace input with TEXT and submit it),
      \"insert\" (replace input with TEXT, do not submit),
      \"select\" (submit candidate number INDEX, 0-based as listed),
      \"cancel\" (abort the prompt, like C-g),
      \"top-level\" (leave every prompt and recursive edit, like C-])
  text - the text for answer or insert
  index - candidate number for select"
  (let ((window (active-minibuffer-window)))
    (unless (or window (member action '("top-level")))
      (emacs-os-mcp-protocol-tool-throw "No minibuffer prompt is open."))
    (let ((respond (emacs-os-mcp-protocol-defer)))
      (emacs-os-mcp--inject
       (lambda ()
         (let ((window (active-minibuffer-window)))
           (pcase action
             ((or "answer" "insert")
              (with-selected-window window
                (delete-minibuffer-contents)
                (insert (or text ""))
                (when (equal action "answer") (exit-minibuffer))))
             ("select"
              (with-selected-window window
                (let* ((cands (if (bound-and-true-p vertico--candidates)
                                  vertico--candidates
                                (let ((all (completion-all-completions
                                            (minibuffer-contents)
                                            minibuffer-completion-table
                                            minibuffer-completion-predicate
                                            (length (minibuffer-contents)))))
                                  (when (last all) (setcdr (last all) nil))
                                  all)))
                       (choice (and index (nth index cands))))
                  (unless choice (user-error "No candidate number %s" index))
                  (delete-minibuffer-contents)
                  (insert (substring-no-properties choice))
                  (exit-minibuffer))))
             ("cancel" (with-selected-window window (abort-recursive-edit)))
             ("top-level" (top-level))
             (_ (user-error "Unknown minibuffer action %s" action))))))
      (emacs-os-mcp--after-settle respond (format "Minibuffer %s." action))
      respond)))

;;; Eval

(defun emacs-os-mcp--read-forms (code)
  "Read every form in the string CODE."
  (let ((pos 0) forms)
    (condition-case nil
        (while t
          (let ((r (read-from-string code pos)))
            (push (car r) forms)
            (setq pos (cdr r))))
      (end-of-file nil))
    (nreverse forms)))

(defun emacs-os-mcp-eval (code &optional async timeout_seconds max_chars)
  "Evaluate Emacs Lisp in the live Emacs and return the printed value.

MCP Parameters:
  code - one or more forms; run with lexical binding in the selected
      window's buffer.  Changes to windows, buffers and state stick.
  async - true: the code must call (funcall respond VALUE) later, e.g.
      from a timer, process sentinel or hook; the result is VALUE
  timeout_seconds - for async: give up after this long (default 30, max 55)
  max_chars - cut the printed value at this length (default 20000)"
  (let ((forms (condition-case err (emacs-os-mcp--read-forms code)
                 (error (emacs-os-mcp-protocol-tool-throw
                         (format "Cannot read the code: %s" (error-message-string err)))))))
    (unless forms (emacs-os-mcp-protocol-tool-throw "No forms to evaluate."))
    (if (not async)
        (let ((value nil))
          (with-current-buffer (window-buffer (selected-window))
            (dolist (form forms) (setq value (eval form t))))
          (emacs-os-mcp--print value max_chars))
      (let* ((respond (emacs-os-mcp-protocol-defer))
             (done nil)
             (finish (lambda (value)
                       (unless done
                         (setq done t)
                         (funcall respond (emacs-os-mcp--print value max_chars))))))
        (run-at-time (min (or timeout_seconds 30) 55) nil
                     (lambda ()
                       (unless done
                         (setq done t)
                         (funcall respond (list :content (list (emacs-os-mcp-protocol-text
                                                                "Timed out: respond was never called."))
                                                :is-error t)))))
        (with-current-buffer (window-buffer (selected-window))
          (dolist (form forms) (eval form `((respond . ,finish)))))
        respond))))

;;; Buffers and files

(defun emacs-os-mcp-buffer-list (&optional include_hidden)
  "List buffers: name, mode, size, file, modified flag, visibility.

MCP Parameters:
  include_hidden - true to include internal buffers (names starting
      with a space)"
  (let (lines)
    (dolist (b (buffer-list))
      (let ((name (buffer-name b)))
        (unless (and (not include_hidden) (string-prefix-p " " name))
          (with-current-buffer b
            (push (format "%s  [%s] %d chars%s%s%s"
                          name (format-mode-line mode-name) (buffer-size)
                          (if buffer-file-name (concat "  " (abbreviate-file-name buffer-file-name)) "")
                          (if (and buffer-file-name (buffer-modified-p)) "  modified" "")
                          (if (get-buffer-window b 'visible) "  visible" ""))
                  lines)))))
    (string-join (nreverse lines) "\n")))

(defun emacs-os-mcp-buffer-read (&optional buffer start_line end_line tail_lines max_chars)
  "Read a buffer's text with line numbers.

MCP Parameters:
  buffer - buffer name (default: the selected window's buffer)
  start_line - first line to read (default 1)
  end_line - last line to read (default: start_line + 400)
  tail_lines - read only the last N lines (e.g. of *Messages*);
      overrides start_line and end_line
  max_chars - cut the text at this length (default 20000)"
  (with-current-buffer (emacs-os-mcp--buffer buffer)
    (save-restriction
      (widen)
      (let* ((total (line-number-at-pos (point-max) t))
             (start (if tail_lines (max 1 (- total tail_lines -1)) (max 1 (or start_line 1))))
             (end (min total (or (and (not tail_lines) end_line) (+ start 400))))
             (lines nil))
        (save-excursion
          (goto-char (point-min))
          (forward-line (1- start))
          (let ((n start))
            (while (and (<= n end) (not (eobp)))
              (push (format "%6d\t%s" n (buffer-substring-no-properties
                                         (line-beginning-position) (line-end-position)))
                    lines)
              (setq n (1+ n))
              (forward-line 1))))
        (emacs-os-mcp--redact
         (emacs-os-mcp--clip
          (format "%s: lines %d-%d of %d, point at line %d%s\n%s"
                  (buffer-name) start end total (line-number-at-pos (point) t)
                  (if buffer-read-only " (read-only)" "")
                  (string-join (nreverse lines) "\n"))
          max_chars))))))

(defun emacs-os-mcp-buffer-edit (buffer old_text new_text &optional replace_all inhibit_read_only)
  "Replace exact text in a buffer (one undoable change), like a precise edit.

MCP Parameters:
  buffer - buffer name (empty for the selected window's buffer)
  old_text - exact text to replace; must occur exactly once unless replace_all
  new_text - replacement text
  replace_all - true to replace every occurrence
  inhibit_read_only - true to edit a read-only buffer anyway"
  (with-current-buffer (emacs-os-mcp--buffer buffer)
    (save-excursion
      (save-restriction
        (widen)
        (let ((count 0) (inhibit-read-only inhibit_read_only) positions)
          (goto-char (point-min))
          (while (search-forward old_text nil t)
            (push (match-beginning 0) positions))
          (setq count (length positions))
          (cond ((zerop count)
                 (emacs-os-mcp-protocol-tool-throw "old_text not found in the buffer."))
                ((and (> count 1) (not replace_all))
                 (emacs-os-mcp-protocol-tool-throw
                  (format "old_text occurs %d times; add context or set replace_all." count))))
          (undo-boundary)
          (dolist (pos positions)           ; last first, so positions stay valid
            (goto-char pos)
            (delete-region pos (+ pos (length old_text)))
            (insert new_text))
          (undo-boundary)
          (format "Replaced %d occurrence%s in %s%s." count (if (= count 1) "" "s")
                  (buffer-name)
                  (if buffer-file-name " (not saved; use buffer_save)" "")))))))

(defun emacs-os-mcp-buffer-insert (text &optional buffer where)
  "Insert TEXT into a buffer without typing it.
No electric pairs and no per-key hooks run.

MCP Parameters:
  text - text to insert
  buffer - buffer name (default: the selected window's buffer)
  where - \"point\" (default), \"start\", \"end\", or a line number like \"12\""
  (with-current-buffer (emacs-os-mcp--buffer buffer)
    (let ((pos (pcase where
                 ((or 'nil "point") (point))
                 ("start" (point-min))
                 ("end" (point-max))
                 ((pred stringp)
                  (save-excursion (goto-char (point-min))
                                  (forward-line (1- (string-to-number where)))
                                  (point)))
                 (_ (point)))))
      (save-excursion (goto-char pos) (insert text))
      (when (equal where "point") (goto-char (+ pos (length text))))
      (format "Inserted %d characters into %s." (length text) (buffer-name)))))

(defun emacs-os-mcp-file-open (path &optional line column other_window)
  "Visit a file in the selected window (or another), like C-x C-f.

MCP Parameters:
  path - file name: absolute, ~/..., or relative to the selected
      buffer's directory
  line - line to go to
  column - column to go to
  other_window - true to show it in another window (like C-x 4 f)"
  (let ((respond (emacs-os-mcp-protocol-defer))
        (file (expand-file-name path (with-current-buffer (window-buffer (selected-window))
                                       default-directory))))
    (emacs-os-mcp--inject
     (lambda ()
       (let ((debug-on-error nil))
         (if other_window (find-file-other-window file) (find-file file))
         (when line (goto-char (point-min)) (forward-line (1- line)))
         (when column (move-to-column column)))))
    (emacs-os-mcp--after-settle respond (format "Opened %s." file))
    respond))

(defun emacs-os-mcp-buffer-save (&optional buffer)
  "Save a buffer to its file, like C-x C-s (save hooks run; prompts are visible).

MCP Parameters:
  buffer - buffer name (default: the selected window's buffer)"
  (let ((b (emacs-os-mcp--buffer buffer))
        (respond (emacs-os-mcp-protocol-defer)))
    (emacs-os-mcp--inject
     (lambda () (let ((debug-on-error nil)) (with-current-buffer b (save-buffer)))))
    (emacs-os-mcp--after-settle respond (format "Saved %s." (buffer-name b)))
    respond))

(defun emacs-os-mcp-buffer-kill (buffer &optional force)
  "Kill a buffer, like C-x k.

MCP Parameters:
  buffer - buffer name
  force - true to discard unsaved changes without asking"
  (let ((b (emacs-os-mcp--buffer buffer))
        (respond (emacs-os-mcp-protocol-defer)))
    (emacs-os-mcp--inject
     (lambda ()
       (let ((debug-on-error nil))
         (when force (with-current-buffer b (set-buffer-modified-p nil)))
         (kill-buffer b))))
    (emacs-os-mcp--after-settle respond (format "Killed %s." buffer))
    respond))

;;; Waiting

(defun emacs-os-mcp-wait (&optional until event_types buffer timeout_seconds)
  "Wait until something happens in Emacs, then report it.

MCP Parameters:
  until - Emacs Lisp expression; done when it returns non-nil
  event_types - done when an event of one of these types arrives:
      window, frame, error, message, prompt, media
  buffer - done when a buffer whose name matches this regexp is visible
  timeout_seconds - give up after this long (default 20, max 55)"
  (let* ((respond (emacs-os-mcp-protocol-defer))
         (start-seq emacs-os-mcp-events--seq)
         (types (mapcar #'intern event_types))
         (form (and until (car (read-from-string until))))
         (deadline (+ (float-time) (min (or timeout_seconds 20) 55)))
         (timer nil))
    (setq timer
          (run-at-time
           0.1 0.1
           (lambda ()
             (let* ((hit-form (and form (ignore-errors (let ((debug-on-error nil))
                                                         (eval form t)))))
                    (hit-event (and types (emacs-os-mcp-events-since start-seq types)))
                    (hit-buffer (and buffer
                                     (seq-find (lambda (w) (string-match-p
                                                            buffer (buffer-name (window-buffer w))))
                                               (window-list-1 nil 'never 'visible))))
                    (late (> (float-time) deadline)))
               (when (or hit-form hit-event hit-buffer late)
                 (cancel-timer timer)
                 (funcall respond
                          (concat (cond (hit-form (format "Condition met: %s"
                                                          (emacs-os-mcp--print hit-form 500)))
                                        (hit-event "Event arrived.")
                                        (hit-buffer (format "Buffer %s is visible."
                                                            (buffer-name (window-buffer hit-buffer))))
                                        (t "Timed out; nothing matched."))
                                  "\n\n" (emacs-os-mcp--state-text))))))))
    respond))

;;; Learning: the help system

(defun emacs-os-mcp--help-text (thunk)
  "Run THUNK, which fills *Help*, and return the help text."
  (let ((help-window-select nil))
    (save-window-excursion
      (funcall thunk)
      (with-current-buffer (help-buffer)
        (buffer-substring-no-properties (point-min) (point-max))))))

(defun emacs-os-mcp-describe (name &optional kind buffer)
  "Read Emacs help for something, like C-h f / C-h v / C-h k / C-h m.

MCP Parameters:
  name - function, variable or face name; key sequence for kind key
      (kbd syntax, e.g. \"C-x C-f\"); ignored for kind mode
  kind - \"function\" (default), \"variable\", \"face\", \"key\", \"mode\",
      \"package\", or \"bindings\" (every key binding active in BUFFER)
  buffer - buffer whose local values, keys and modes to use"
  (with-current-buffer (emacs-os-mcp--buffer buffer)
    (emacs-os-mcp--clip
     (pcase (or kind "function")
       ("function" (let ((s (intern-soft name)))
                     (unless (fboundp s) (emacs-os-mcp-protocol-tool-throw
                                          (format "No function %s (try apropos)" name)))
                     (emacs-os-mcp--help-text (lambda () (describe-function s)))))
       ("variable" (let ((s (intern-soft name)))
                     (unless (boundp s) (emacs-os-mcp-protocol-tool-throw
                                         (format "No variable %s (try apropos)" name)))
                     (emacs-os-mcp--help-text (lambda () (describe-variable s)))))
       ("face" (emacs-os-mcp--help-text (lambda () (describe-face (intern name)))))
       ("key" (let* ((keys (kbd name)) (def (key-binding keys t)))
                (concat (format "%s runs %S\n\n" name def)
                        (if (and def (symbolp def) (fboundp def))
                            (emacs-os-mcp--help-text (lambda () (describe-function def)))
                          ""))))
       ("mode" (emacs-os-mcp--help-text (lambda () (describe-mode))))
       ("bindings" (emacs-os-mcp--help-text (lambda () (describe-bindings))))
       ("package" (emacs-os-mcp--help-text (lambda () (describe-package (intern name)))))
       (_ (emacs-os-mcp-protocol-tool-throw (format "Unknown kind %s" kind)))))))

(defun emacs-os-mcp--apropos-matcher (pattern)
  "Return a predicate on names for apropos PATTERN.
PATTERN is an Emacs regexp; a bare | also means alternation.  Several
space-separated words match names containing all of them."
  (let ((pattern (replace-regexp-in-string "\\(?:^\\|[^\\\\]\\)\\(|\\)" "\\\\|" pattern nil nil 1)))
    (if (and (string-match-p " " pattern) (not (string-match-p "\\\\|" pattern)))
        (let ((words (split-string pattern " " t)))
          (lambda (name) (cl-every (lambda (w) (string-match-p w name)) words)))
      (lambda (name) (string-match-p pattern name)))))

(defun emacs-os-mcp-apropos (pattern &optional kind limit)
  "Find commands, functions or variables whose names match, like M-x apropos.

MCP Parameters:
  pattern - Emacs regexp matched against names, e.g. \"^jellyfin-\" or
      \"emms.*pause\"; a|b means either; space-separated words must all match
  kind - \"command\" (default), \"function\", \"variable\", or \"all\"
  limit - maximum results (default 80)"
  (let* ((kind (or kind "command"))
         (match (emacs-os-mcp--apropos-matcher pattern))
         (pred (pcase kind
                 ("command" #'commandp)
                 ("function" #'fboundp)
                 ("variable" #'boundp)
                 (_ (lambda (s) (or (fboundp s) (boundp s))))))
         (hits nil))
    (mapatoms (lambda (s) (when (and (funcall match (symbol-name s))
                                     (funcall pred s))
                            (push s hits))))
    (setq hits (sort hits (lambda (a b) (string< (symbol-name a) (symbol-name b)))))
    (let ((shown (seq-take hits (or limit 80))))
      (concat
       (format "%d match%s for %s (%s)%s\n" (length hits) (if (= 1 (length hits)) "" "es")
               pattern kind (if (> (length hits) (length shown))
                                (format ", first %d" (length shown)) ""))
       (mapconcat
        (lambda (s)
          (let* ((doc (ignore-errors (if (fboundp s) (documentation s t)
                                       (documentation-property s 'variable-documentation t))))
                 (first (and doc (car (split-string doc "\n"))))
                 (keys (and (commandp s) (where-is-internal s nil t))))
            (format "%s%s — %s" s
                    (if keys (format " (%s)" (key-description keys)) "")
                    (or first "undocumented"))))
        shown "\n")))))

(defun emacs-os-mcp-find-source (name &optional kind context_lines)
  "Show where a function or variable is defined, with its source text.

MCP Parameters:
  name - function or variable name
  kind - \"function\" (default) or \"variable\"
  context_lines - lines of source to show from the definition (default 60)"
  (let* ((sym (intern-soft name))
         (before (buffer-list))
         (loc (condition-case err
                  (save-window-excursion
                    (if (equal kind "variable")
                        (find-variable-noselect sym)
                      (find-function-noselect sym t)))
                (error (emacs-os-mcp-protocol-tool-throw
                        (format "Cannot find source of %s: %s" name
                                (error-message-string err)))))))
    (prog1
        (with-current-buffer (car loc)
          (save-excursion
            (goto-char (or (cdr loc) (point-min)))
            (let ((start (point)))
              (forward-line (or context_lines 60))
              (format "%s:%d\n%s"
                      (or buffer-file-name (buffer-name))
                      (line-number-at-pos start t)
                      (buffer-substring-no-properties start (point))))))
      ;; Do not leave a source buffer behind that the user never opened.
      (unless (memq (car loc) before) (kill-buffer (car loc))))))

(defun emacs-os-mcp-info (&optional node search manual max_chars)
  "Read the Info manuals, like C-h i.

MCP Parameters:
  node - node to read, e.g. \"(emacs)Buffers\" or \"(elisp)Timers\"
  search - look a term up in a manual's index (with manual)
  manual - manual for search, e.g. \"emacs\", \"elisp\", \"gnus\", \"emms\"
  max_chars - cut the text at this length (default 20000)"
  (require 'info)
  (let ((buf (get-buffer-create " *emacs-os-mcp-info*")))
    (with-current-buffer buf
      (unless (derived-mode-p 'Info-mode) (Info-mode))
      (condition-case err
          (progn
            (cond (search
                   (Info-goto-node (format "(%s)Top" (or manual "emacs")))
                   (Info-index search))
                  (node (Info-goto-node node))
                  (t (Info-goto-node "(dir)Top")))
            (emacs-os-mcp--clip
             (format "Node %s\n\n%s" (bound-and-true-p Info-current-node)
                     (buffer-substring-no-properties (point-min) (point-max)))
             max_chars))
        (error (emacs-os-mcp-protocol-tool-throw
                (format "Info: %s" (error-message-string err))))))))

;;; Registration

(defun emacs-os-mcp-tools-register ()
  "Register every emacs-os-mcp tool."
  (let ((ro '((readOnlyHint . t) (openWorldHint . :json-false)))
        (act '((readOnlyHint . :json-false) (destructiveHint . t)
               (openWorldHint . :json-false)))
        (big '((anthropic/maxResultSizeChars . 200000))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-state :id "state" :title "Look at Emacs"
     :description "See the live Emacs like a person looking at the screen: every window (buffer, mode, cursor line/column, visible line range, file), the open minibuffer prompt with its input and completion candidates, the echo area, recursive edits, transient menus, and what is playing. Call it first and whenever unsure. include_text adds the visible text of each window."
     :annotations ro
     :param-schemas '(("include_text" (type . "boolean")) ("candidates" (type . "integer"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-screenshot :id "screenshot" :title "Screenshot"
     :description "PNG image of an Emacs frame, exactly as drawn: images, posters, galleries, colors, layout. Use it when text is not enough (image buffers, the Jellyfin gallery, embr web pages)."
     :annotations ro)
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-run-command :id "run_command" :title "M-x"
     :description "Run any interactive command as M-x would, inside the real command loop, feeding `answers' to the minibuffer prompts it opens. Waits until Emacs settles, then reports the screen, so prompts left open, buffers that popped up and errors are visible. Use apropos to discover commands and describe to learn their prompts."
     :annotations act
     :param-schemas '(("answers" (type . "array") (items . ((type . "string"))))
                      ("prefix_arg" (type . ["integer" "string"]))
                      ("settle_seconds" (type . "number"))
                      ("timeout_seconds" (type . "number"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-send-keys :id "send_keys" :title "Press keys"
     :description "Press keys in the live Emacs exactly as if typed (kbd syntax: \"C-x b\", \"RET\", \"q\", \"<f5>\", \"M-x\"). Works in any mode, prompt, transient menu or y/n question. Waits until Emacs settles and reports the screen."
     :annotations act
     :param-schemas '(("settle_seconds" (type . "number")) ("timeout_seconds" (type . "number"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-type-text :id "type_text" :title "Type text"
     :description "Type literal text as keystrokes (self-insert with all its hooks, electric pairs, completion popups), into the selected window or the open prompt."
     :annotations act
     :param-schemas '(("settle_seconds" (type . "number"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-minibuffer :id "minibuffer" :title "Answer prompt"
     :description "Answer, fill, pick a candidate in, or cancel the open minibuffer prompt (see state for the prompt and numbered candidates). top-level leaves every prompt and recursive edit (e.g. a *Backtrace*)."
     :annotations act
     :param-schemas '(("action" (type . "string")
                       (enum . ["answer" "insert" "select" "cancel" "top-level"]))
                      ("index" (type . "integer"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-eval :id "eval" :title "Eval Emacs Lisp"
     :description "Evaluate Emacs Lisp in the live Emacs (total control: any function, variable, buffer, window, process). Returns the printed value; errors come back as tool errors. Keep it quick: never block or wait for user input here (use run_command, send_keys and wait for that). For async work set async and call (funcall respond VALUE)."
     :annotations act :meta big
     :param-schemas '(("async" (type . "boolean")) ("timeout_seconds" (type . "number"))
                      ("max_chars" (type . "integer"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-wait :id "wait" :title "Wait"
     :description "Block until something happens: an elisp condition becomes true, an event arrives (window, frame, error, message, prompt, media), or a buffer becomes visible. For things that finish later: web pages, playback starting, fetches, processes."
     :annotations ro
     :param-schemas '(("event_types" (type . "array")
                       (items . ((type . "string")
                                 (enum . ["window" "frame" "error" "message" "prompt" "media"]))))
                      ("timeout_seconds" (type . "number"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-buffer-list :id "buffer_list" :title "Buffers"
     :description "List every buffer with its mode, size, file, modified flag and whether it is visible."
     :annotations ro
     :param-schemas '(("include_hidden" (type . "boolean"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-buffer-read :id "buffer_read" :title "Read buffer"
     :description "Read any buffer's text with line numbers (files, *Messages*, *Backtrace*, *Help*, mail, eww pages, shells). tail_lines reads the end, e.g. of *Messages*."
     :annotations ro :meta big
     :param-schemas '(("start_line" (type . "integer")) ("end_line" (type . "integer"))
                      ("tail_lines" (type . "integer")) ("max_chars" (type . "integer"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-buffer-edit :id "buffer_edit" :title "Edit buffer"
     :description "Replace exact text in a buffer as one undoable change (the buffer stays unsaved until buffer_save). Read the buffer first so old_text matches exactly."
     :annotations act
     :param-schemas '(("replace_all" (type . "boolean")) ("inhibit_read_only" (type . "boolean"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-buffer-insert :id "buffer_insert" :title "Insert text"
     :description "Insert text into a buffer at point, start, end or a line, without simulating keystrokes."
     :annotations act)
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-file-open :id "file_open" :title "Open file"
     :description "Visit a file like C-x C-f (in the selected window, or another), optionally at a line and column; reports the screen afterwards, including any prompt the visit raised."
     :annotations act
     :param-schemas '(("line" (type . "integer")) ("column" (type . "integer"))
                      ("other_window" (type . "boolean"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-buffer-save :id "buffer_save" :title "Save buffer"
     :description "Save a buffer like C-x C-s (before-save hooks run, e.g. whitespace cleanup)."
     :annotations act)
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-buffer-kill :id "buffer_kill" :title "Kill buffer"
     :description "Kill a buffer like C-x k; force discards unsaved changes."
     :annotations act
     :param-schemas '(("force" (type . "boolean"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-describe :id "describe" :title "Help"
     :description "Emacs's own help, the way to learn anything on the fly: C-h f (function), C-h v (variable), C-h k (key), C-h m (current modes and their keys), face, package, or every key binding in a buffer."
     :annotations ro :meta big
     :param-schemas '(("kind" (type . "string")
                       (enum . ["function" "variable" "face" "key" "mode" "bindings" "package"]))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-apropos :id "apropos" :title "Apropos"
     :description "Find commands, functions or variables by name regexp, with key bindings and first doc line (e.g. \"^jellyfin-\", \"^emms-\", \"^gnus-group-\", \"^embr-\")."
     :annotations ro
     :param-schemas '(("kind" (type . "string") (enum . ["command" "function" "variable" "all"]))
                      ("limit" (type . "integer"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-find-source :id "find_source" :title "Find source"
     :description "Show the file, line and source text where a function or variable is defined."
     :annotations ro :meta big
     :param-schemas '(("kind" (type . "string") (enum . ["function" "variable"]))
                      ("context_lines" (type . "integer"))))
    (emacs-os-mcp-protocol-register-tool
     #'emacs-os-mcp-info :id "info" :title "Info manuals"
     :description "Read the Info manuals (Emacs, Elisp, Gnus, EMMS, ...): a node by name, or an index lookup in a manual."
     :annotations ro :meta big
     :param-schemas '(("max_chars" (type . "integer"))))))

(provide 'emacs-os-mcp-tools)
;;; emacs-os-mcp-tools.el ends here
