;;; emacs-os-mcp.el --- Let an AI agent live inside your Emacs over MCP -*- lexical-binding: t; -*-

;; Copyright (C) 2026 emacs-os

;; Author: emacs-os
;; Version: 0.1.0
;; Package-Requires: ((emacs "30.1"))
;; Keywords: comm, tools, convenience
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

;; emacs-os-mcp runs a Model Context Protocol server inside your live
;; Emacs, in pure Emacs Lisp, so an agent in another terminal (Claude
;; Code, OpenCode, anything that speaks MCP over HTTP) can use Emacs
;; the way you do: M-x any command and answer its prompts, press keys,
;; type, open, edit, save and kill buffers, look at every window and
;; take screenshots, read the help system and the manuals, evaluate
;; Lisp, and notice windows popping up, errors and messages as they
;; happen.  No emacsclient, no external process.
;;
;; The server listens on 127.0.0.1 only and requires a bearer token
;; (kept in `emacs-os-mcp-token-file').  It gives the agent total
;; control of Emacs, and so of your user account: only connect agents
;; you trust.
;;
;; Setup:
;;
;;   (use-package emacs-os-mcp
;;     :ensure (:host github :repo "emacs-os/emacs-os-mcp")
;;     :demand t
;;     :config (emacs-os-mcp-mode 1))
;;
;; Then connect a client (both commands copy the setup to the kill ring):
;;
;;   M-x emacs-os-mcp-claude-code-setup   ; a `claude mcp add' command
;;   M-x emacs-os-mcp-opencode-setup      ; an opencode.json "mcp" entry

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'emacs-os-mcp-protocol)
(require 'emacs-os-mcp-http)
(require 'emacs-os-mcp-events)
(require 'emacs-os-mcp-tools)
;; Optional: the Common Lisp tools (SLIME itself is never loaded here).
(require 'emacs-os-mcp-slime nil t)

(declare-function emacs-os-mcp-slime-register "emacs-os-mcp-slime")
(declare-function emacs-os-mcp-slime-enable "emacs-os-mcp-slime")
(declare-function emacs-os-mcp-slime-disable "emacs-os-mcp-slime")
(defvar emacs-os-mcp-slime-instructions)

(defgroup emacs-os-mcp nil
  "Let an AI agent use Emacs over the Model Context Protocol."
  :group 'comm
  :prefix "emacs-os-mcp-")

(defcustom emacs-os-mcp-port 8731
  "TCP port on 127.0.0.1 the MCP server listens on."
  :type 'integer)

(defcustom emacs-os-mcp-token-file (locate-user-emacs-file "emacs-os-mcp-token")
  "File holding the bearer token clients must send.
Created with a random token, readable only by you, on first start."
  :type 'file)

(defcustom emacs-os-mcp-server-name "emacs"
  "Name used for the server in client setup snippets."
  :type 'string)

(defconst emacs-os-mcp-version "0.1.0")

(defconst emacs-os-mcp-instructions
  "You are inside the user's live GNU Emacs; these tools are your hands and eyes in it, exactly like the user at the keyboard. The user watches the same screen.
Look: call `state` first and whenever unsure (windows, cursor, open prompt with candidates, echo area, media). `screenshot` shows images (galleries, posters, web pages). `buffer_read` reads any buffer; *Messages* (tail_lines) shows what happened.
Act like a person: `run_command` = M-x with `answers` for its prompts; `send_keys` for keys in any mode (q, n, RET, C-c C-c, y/n questions, transient menus); `type_text` to type; `minibuffer` to answer/select/cancel an open prompt; `file_open`, `buffer_edit`, `buffer_save`, `buffer_kill` for files. Every tool result ends with events since your last call (windows shown/hidden, errors, messages, prompts, media). Read them: they are what popped up.
Learn on the fly: `apropos` finds commands (e.g. ^jellyfin-, ^emms-, ^gnus-, ^embr-, ^eww); `describe` is C-h f / C-h v / C-h k / C-h m; `info` reads manuals; `find_source` shows code. Look things up instead of guessing.
`eval` runs any Lisp (total control) but must not block or prompt; use run_command/send_keys for anything interactive, and `wait` for things that finish later (page loads, playback, fetches).
Actions run one at a time. If a prompt is open, answer or cancel it before other commands; if a command is reading keys itself (a y/n or choice question, a transient menu), answer with send_keys. send_keys \"C-g\" interrupts a busy command. Password prompts are the user's: never try to answer them. A *Backtrace* means a recursive edit: press q or use minibuffer top-level. Prefer the modes' own commands over raw edits in special buffers (gnus, emms, eww, dired, magit).
User media: jellyfin-* commands browse and play movies/shows/music (completing-read prompts; galleries are image buffers, use screenshot); EMMS plays audio (emms-pause, emms-next, emms-stop); browse-url opens the embr browser."
  "The `instructions' sent to MCP clients.")

;;; Token

(defun emacs-os-mcp--new-token ()
  "Return a new random token (32 hex digits)."
  (or (ignore-errors (substring (secure-hash 'sha256 'iv-auto 32) 0 32))
      (progn (random t)
             (secure-hash 'sha256 (format "%s%s%s%s" (random) (random) (current-time)
                                          (emacs-pid))))))

(defun emacs-os-mcp-token ()
  "Return the bearer token, creating `emacs-os-mcp-token-file' if needed."
  (if (file-readable-p emacs-os-mcp-token-file)
      (string-trim (with-temp-buffer
                     (insert-file-contents emacs-os-mcp-token-file)
                     (buffer-string)))
    (let ((token (emacs-os-mcp--new-token))
          (umask (default-file-modes)))
      (unwind-protect
          (progn
            (set-default-file-modes #o600)
            (with-temp-file emacs-os-mcp-token-file (insert token)))
        (set-default-file-modes umask))
      (set-file-modes emacs-os-mcp-token-file #o600)
      token)))

(defun emacs-os-mcp-rotate-token ()
  "Make a new token; connected clients must be set up again."
  (interactive)
  (when (file-exists-p emacs-os-mcp-token-file)
    (delete-file emacs-os-mcp-token-file))
  (emacs-os-mcp-token)
  (when (emacs-os-mcp-http-running-p) (emacs-os-mcp-start))
  (message "emacs-os-mcp: new token in %s" emacs-os-mcp-token-file))

;;; Start and stop

(defun emacs-os-mcp-url ()
  "Return the MCP endpoint URL."
  (format "http://127.0.0.1:%d/mcp" emacs-os-mcp-port))

;;;###autoload
(defun emacs-os-mcp-start ()
  "Start the MCP server."
  (interactive)
  (emacs-os-mcp-protocol-clear-tools)
  (emacs-os-mcp-tools-register)
  (let ((lisp (and (featurep 'emacs-os-mcp-slime) (emacs-os-mcp-slime-register))))
    (setq emacs-os-mcp-protocol-server-info
          `((name . "emacs-os-mcp") (title . "Live Emacs") (version . ,emacs-os-mcp-version))
          emacs-os-mcp-protocol-instructions
          (concat emacs-os-mcp-instructions (and lisp emacs-os-mcp-slime-instructions))
          emacs-os-mcp-protocol-result-filter #'emacs-os-mcp--append-events))
  ;; Listen first: if the port is taken, nothing else gets installed.
  (emacs-os-mcp-http-start emacs-os-mcp-port (emacs-os-mcp-token))
  (emacs-os-mcp-events-start)
  (emacs-os-mcp-tools-enable)
  (when (featurep 'emacs-os-mcp-slime) (emacs-os-mcp-slime-enable))
  (message "emacs-os-mcp listening on %s" (emacs-os-mcp-url)))

(defun emacs-os-mcp-stop ()
  "Stop the MCP server."
  (interactive)
  (emacs-os-mcp-http-stop)
  (emacs-os-mcp-tools-disable)
  (when (featurep 'emacs-os-mcp-slime) (emacs-os-mcp-slime-disable))
  (emacs-os-mcp-events-stop)
  (message "emacs-os-mcp stopped"))

;;;###autoload
(define-minor-mode emacs-os-mcp-mode
  "Serve this Emacs to MCP agents on 127.0.0.1 (see `emacs-os-mcp-port')."
  :global t
  :group 'emacs-os-mcp
  (if emacs-os-mcp-mode
      (condition-case err
          (emacs-os-mcp-start)
        (error (ignore-errors (emacs-os-mcp-stop))
               (setq emacs-os-mcp-mode nil)
               (display-warning
                'emacs-os-mcp
                (format "Not started: %s.  If port %d is in use by something else, clients configured for it may send their token there; set `emacs-os-mcp-port' or free the port."
                        (error-message-string err) emacs-os-mcp-port)
                :error)))
    (emacs-os-mcp-stop)))

(defun emacs-os-mcp--append-events (result)
  "Append unreported events to tool RESULT."
  (let ((events (emacs-os-mcp-events-take)))
    (if (null events)
        result
      (plist-put (copy-sequence result) :content
                 (append (plist-get result :content)
                         (list (emacs-os-mcp-protocol-text
                                (concat "── events since your last call ──\n"
                                        (emacs-os-mcp--redact
                                         (emacs-os-mcp-events-format events))))))))))

(defun emacs-os-mcp-status ()
  "Show whether the server runs, where, and recent requests."
  (interactive)
  (message "emacs-os-mcp: %s, %d tools, %d events recorded"
           (if (emacs-os-mcp-http-running-p) (concat "listening on " (emacs-os-mcp-url)) "stopped")
           (hash-table-count emacs-os-mcp-protocol--tools)
           emacs-os-mcp-events--seq))

;;; Client setup

(defun emacs-os-mcp-claude-code-setup ()
  "Copy a `claude mcp add' command for this server to the kill ring."
  (interactive)
  (let ((cmd (format "claude mcp add --scope user --transport http %s %s --header \"Authorization: Bearer $(cat %s)\""
                     emacs-os-mcp-server-name (emacs-os-mcp-url)
                     (shell-quote-argument (expand-file-name emacs-os-mcp-token-file)))))
    (emacs-os-mcp-token)
    (kill-new cmd)
    (message "Copied: %s" cmd)
    cmd))

(defun emacs-os-mcp-opencode-setup ()
  "Copy this server's entry for opencode.json (OpenCode 2.x) to the kill ring.
It goes under \"mcp\" → \"servers\" in ~/.config/opencode/opencode.json.
The token is read from `emacs-os-mcp-token-file' by OpenCode itself."
  (interactive)
  (emacs-os-mcp-token)
  (let ((json (format "\"%s\": {\n  \"type\": \"remote\",\n  \"url\": \"%s\",\n  \"oauth\": false,\n  \"timeout\": { \"execution\": 70000 },\n  \"headers\": { \"Authorization\": \"Bearer {file:%s}\" }\n}"
                      emacs-os-mcp-server-name (emacs-os-mcp-url)
                      (abbreviate-file-name emacs-os-mcp-token-file))))
    (kill-new json)
    (message "Copied: add it under \"mcp\" → \"servers\" in ~/.config/opencode/opencode.json")
    json))

(provide 'emacs-os-mcp)
;;; emacs-os-mcp.el ends here
