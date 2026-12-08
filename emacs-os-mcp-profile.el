;;; emacs-os-mcp-profile.el --- Start sandboxed Emacsen from your own -*- lexical-binding: t; -*-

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

;; A profile is one Emacs in a sandbox, serving emacs-os-mcp solo on a
;; unix socket for one agent.  The sandbox is made by the script
;; tools/emacs-os-mcp-profile, which reads no setting: every value
;; reaches it as an argument, and it refuses what would break its rules
;; whatever it is told.  This file is only the way from your Emacs to
;; that script: the setting `emacs-os-mcp-profiles' and the commands
;; that turn one of its entries into the script's arguments.
;;
;;   M-x emacs-os-mcp-profile-start     start a profile and show it
;;   M-x emacs-os-mcp-profile-show      open its terminal window again
;;   M-x emacs-os-mcp-profile-stop
;;   M-x emacs-os-mcp-profile-restart   a clean one, after any doubt
;;   M-x emacs-os-mcp-profile-status
;;   M-x emacs-os-mcp-profile-command   copy the command line instead
;;
;; A sandboxed Emacs is shown in a terminal window of its own, never in
;; a terminal inside this Emacs: its screen would then be one of your
;; buffers, which an agent driving this Emacs could read.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defgroup emacs-os-mcp-profile nil
  "Sandboxed Emacsen for agents."
  :group 'emacs-os-mcp
  :prefix "emacs-os-mcp-profile")

(defcustom emacs-os-mcp-profiles nil
  "The sandboxed Emacsen you can start, an alist of (NAME . PLIST).
NAME is 1-32 characters of A-Z a-z 0-9 _ . -.  PLIST may hold:

:init-directory DIR   the profile's own init directory (early-init.el
                      and init.el), with nothing personal in it.
:packages (DIR...)    package directories it needs, each visible inside
                      read-only at its real place.
:network none or open  no network at all (the default), or the web
                      through a network namespace of the profile's own
                      (pasta).  An open profile gets no data.
:read-only ((HOST . INSIDE)...)  data it may read: HOST is a file or
                      directory of yours, INSIDE where the sandbox sees
                      it, under its home (\"~/Mail/\").
:writable ((HOST . INSIDE)...)   the same for directories it may write.
:overlay (INSIDE...)  read-only places that get a throwaway writable
                      layer, for a program that insists on writing.
:frame terminal or graphical  draw on a terminal (the default), or in a
                      graphical window of its own: an X server of its own
                      (a rootful Xwayland) on your Wayland desktop, sharing
                      no clipboard with it.  Linux on Wayland only.

For example:

  ((\"mail\" :init-directory \"~/.emacs.d/profiles/mail/\"
           :network none
           :read-only ((\"~/sandbox/mail/\" . \"~/Mail/\"))
           :writable ((\"~/sandbox/outbox/\" . \"~/outbox/\"))))

The sandbox's home is empty but for these.  The launcher refuses a
value that would let more in (your home, your Emacs directory whole,
a secret place, data under a dot directory or /tmp) and creates no
directory for you."
  :type '(alist :key-type string :value-type plist))

(defcustom emacs-os-mcp-profile-terminal
  (if (eq system-type 'darwin) 'terminal-app '("konsole" "-e"))
  "The terminal program a profile is shown in, and its arguments.
The launcher's show command and the profile's name are added at the
end.  It must be a terminal window of its own, not one inside Emacs.
The symbol `terminal-app' (the default on macOS) opens a window of
macOS's Terminal that runs the show command alone, through osascript."
  :type '(choice (const :tag "macOS Terminal" terminal-app)
                 (repeat string)))

(defcustom emacs-os-mcp-profile-show-on-start nil
  "Non-nil shows a profile in a terminal window when it starts.
By default a profile runs with no window: its agent drives it, and you
talk to the agent from your own Emacs.  `emacs-os-mcp-profile-show'
opens a window at any time, and `emacs-os-mcp-profile-peek' shows the
screen as text in a buffer of yours."
  :type 'boolean)

(defcustom emacs-os-mcp-profile-mixed nil
  "Non-nil lets a profile holding data run beside one with the network.
Several profiles may be up at once.  By default the launcher still
refuses one pair: a profile with a bind of your data (mail) while a
profile with an open network (browse) is up, either way round.  Two
sandboxed Emacsen on one machine can signal each other, so that pair
could carry your data to the web.  Set this to allow it anyway."
  :type 'boolean)

(defconst emacs-os-mcp-profile--script
  (let* ((file (or load-file-name buffer-file-name))
         (source (and file (concat (file-name-sans-extension file) ".el"))))
    (expand-file-name "tools/emacs-os-mcp-profile"
                      (file-name-directory
                       (cond ((and source (file-exists-p source))
                              (file-truename source))
                             (file)
                             (t default-directory)))))
  "The launcher script.
A package manager's build directory (Elpaca's, straight's) holds the
compiled files and links to the sources, but not tools/, so the script
is looked for beside the file the source's link leads to.")

(defun emacs-os-mcp-profile--read (prompt)
  "Read the name of a profile in `emacs-os-mcp-profiles' with PROMPT."
  (unless emacs-os-mcp-profiles
    (user-error "No profile is set up; see `emacs-os-mcp-profiles'"))
  (completing-read prompt (mapcar #'car emacs-os-mcp-profiles) nil t))

(defun emacs-os-mcp-profile--arguments (name)
  "Return the launcher's arguments that start the profile NAME."
  (let ((plist (or (cdr (assoc name emacs-os-mcp-profiles))
                   (user-error "No profile is called \"%s\"" name))))
    (cl-flet ((host (file) (expand-file-name file)))
      (append
       (list "start" name)
       (when-let* ((dir (plist-get plist :init-directory)))
         (list "--init-directory" (host dir)))
       (mapcan (lambda (dir) (list "--package" (host dir)))
               (copy-sequence (plist-get plist :packages)))
       (list "--network" (format "%s" (or (plist-get plist :network) 'none)))
       (mapcan (lambda (bind) (list "--read-only" (host (car bind)) (cdr bind)))
               (copy-sequence (plist-get plist :read-only)))
       (mapcan (lambda (bind) (list "--writable" (host (car bind)) (cdr bind)))
               (copy-sequence (plist-get plist :writable)))
       (mapcan (lambda (inside) (list "--overlay" inside))
               (copy-sequence (plist-get plist :overlay)))
       (when-let* ((frame (plist-get plist :frame)))
         (list "--frame" (format "%s" frame)))
       (when emacs-os-mcp-profile-mixed (list "--mixed"))))))

(defun emacs-os-mcp-profile--run (&rest arguments)
  "Run the launcher with ARGUMENTS; return its output, or signal its refusal."
  (with-temp-buffer
    (let* ((default-directory "/")
           (status (apply #'call-process emacs-os-mcp-profile--script nil t nil
                          arguments))
           (output (string-trim (buffer-string))))
      (if (eql status 0)
          output
        (user-error "%s" (if (string-empty-p output)
                             (format "The launcher failed (%s)" status)
                           output))))))

;;;###autoload
(defun emacs-os-mcp-profile-command (name)
  "Copy the command line that starts the profile NAME; return it.
It is what `emacs-os-mcp-profile-start' runs, for a terminal or a
service of your own."
  (interactive (list (emacs-os-mcp-profile--read "Command line of profile: ")))
  (let ((command (mapconcat #'shell-quote-argument
                            (cons emacs-os-mcp-profile--script
                                  (emacs-os-mcp-profile--arguments name))
                            " ")))
    (when (called-interactively-p 'interactive)
      (kill-new command)
      (message "Copied: %s" command))
    command))

(defun emacs-os-mcp-profile--terminal-command (name)
  "Return the program and arguments that show the profile NAME."
  (let ((show (list emacs-os-mcp-profile--script "show" name)))
    (if (eq emacs-os-mcp-profile-terminal 'terminal-app)
        (cl-flet ((applescript (text)
                    (concat "\"" (replace-regexp-in-string
                                  "[\\\"]" (lambda (c) (concat "\\" c)) text t t)
                            "\"")))
          ;; exec: the window's shell becomes the show command, so nothing
          ;; is left behind it when the window closes.
          (list "osascript"
                "-e" (concat "tell application \"Terminal\" to do script "
                             (applescript
                              (concat "exec " (mapconcat #'shell-quote-argument show " "))))
                "-e" "tell application \"Terminal\" to activate"))
      (append emacs-os-mcp-profile-terminal show))))

;;;###autoload
(defun emacs-os-mcp-profile-show (name)
  "Open a terminal window on the sandboxed Emacs of profile NAME.
The window is `emacs-os-mcp-profile-terminal', never a terminal inside
this Emacs.  Closing it leaves the profile running."
  (interactive (list (emacs-os-mcp-profile--read "Show profile: ")))
  (let ((default-directory "/")
        (process-environment (cl-remove-if (lambda (v) (string-prefix-p "INSIDE_EMACS=" v))
                                           process-environment)))
    ;; Detached: the window outlives this command, and this Emacs.
    (let ((command (emacs-os-mcp-profile--terminal-command name)))
      (apply #'call-process (car command) nil 0 nil (cdr command))))
  (message "Profile \"%s\" is shown in its own terminal window" name))

;;;###autoload
(defun emacs-os-mcp-profile-start (name &optional show)
  "Start the sandboxed Emacs of profile NAME.
It runs with no window: its agent drives it, and you talk to the agent
from your own Emacs.  With SHOW (a prefix argument), or with
`emacs-os-mcp-profile-show-on-start' set, it is also shown in a
terminal window of its own; `emacs-os-mcp-profile-show' opens one
later, and `emacs-os-mcp-profile-peek' shows its screen as text in a
buffer.  The launcher refuses whatever would break its rules, and its
sentence is this command's error."
  (interactive (list (emacs-os-mcp-profile--read "Start profile: ")
                     current-prefix-arg))
  (let ((answer (apply #'emacs-os-mcp-profile--run
                       (emacs-os-mcp-profile--arguments name))))
    (when (or show emacs-os-mcp-profile-show-on-start)
      (emacs-os-mcp-profile-show name))
    (message "%s" answer)))

;;; Peek: its screen as text, in a buffer of yours

(defvar emacs-os-mcp-private)

(defvar emacs-os-mcp-profile-peek-seconds 2
  "How often a visible peek buffer is refreshed, in seconds.")

(defvar-local emacs-os-mcp-profile--peek-name nil
  "The profile a peek buffer shows.")

(defvar-local emacs-os-mcp-profile--peek-timer nil
  "The timer that refreshes a peek buffer.")

(defun emacs-os-mcp-profile--plain (text)
  "Return TEXT with nothing that could act or reorder itself on screen.
Every control character but tab and newline goes (C0, DEL, C1), and so
do the marks and overrides that change the direction of text (a line
could otherwise show its words in another order than they are)."
  (apply #'string
         (cl-remove-if (lambda (c)
                         (or (and (< c 32) (not (memq c '(?\t ?\n))))
                             (<= 127 c 159)
                             (memq c '(#x61c #x200e #x200f))
                             (<= #x202a c #x202e)
                             (<= #x2066 c #x2069)))
                       (string-to-list text))))

(define-derived-mode emacs-os-mcp-profile-peek-mode special-mode "Sandbox"
  "A picture of a sandboxed Emacs's screen, as text.
It is what a program in the sandbox chose to show: nothing in it is
acted on, it has no links, and an agent driving your Emacs does not
read it (`emacs-os-mcp-private').  \\<emacs-os-mcp-profile-peek-mode-map>\\[quit-window] hides it."
  (setq-local emacs-os-mcp-private t)
  (setq-local font-lock-defaults nil)
  (setq-local truncate-lines t)
  (buffer-disable-undo))

(defun emacs-os-mcp-profile--peek-refresh (buffer)
  "Show the current screen of BUFFER's profile in BUFFER."
  (with-current-buffer buffer
    (let* ((name emacs-os-mcp-profile--peek-name)
           (screen (condition-case err
                       (emacs-os-mcp-profile--run "capture" name)
                     (user-error (format "[%s]" (cadr err)))))
           (line (line-number-at-pos))
           (inhibit-read-only t))
      (erase-buffer)
      (insert (emacs-os-mcp-profile--plain screen) "\n")
      (goto-char (point-min))
      (forward-line (1- line))
      (setq header-line-format
            (format " SANDBOX: %s  (its screen as text, refreshed every %ss; nothing here is acted on)"
                    name emacs-os-mcp-profile-peek-seconds)))))

(defun emacs-os-mcp-profile--peek-tick (buffer)
  "Refresh BUFFER if it is shown in a window.
Its timer is cancelled when it is killed."
  (when (and (buffer-live-p buffer) (get-buffer-window buffer t))
    (let ((debug-on-error nil))
      (condition-case nil
          (emacs-os-mcp-profile--peek-refresh buffer)
        (error nil)))))

(defun emacs-os-mcp-profile--peek-cancel ()
  "Stop refreshing this peek buffer."
  (when (timerp emacs-os-mcp-profile--peek-timer)
    (cancel-timer emacs-os-mcp-profile--peek-timer)))

;;;###autoload
(defun emacs-os-mcp-profile-peek (name)
  "Show the screen of the sandboxed Emacs of profile NAME, as text.
A read-only buffer of yours, refreshed while it is shown: a plain-text
picture with no escape sequence, no control character and no link,
marked private so that an agent driving this Emacs does not read it.
For looking, never for typing: you talk to its agent from your Emacs,
and a sandbox never needs a password."
  (interactive (list (emacs-os-mcp-profile--read "Peek at profile: ")))
  (let ((buffer (get-buffer-create (format "*sandbox: %s*" name))))
    (with-current-buffer buffer
      (unless (derived-mode-p 'emacs-os-mcp-profile-peek-mode)
        (emacs-os-mcp-profile-peek-mode))
      (setq emacs-os-mcp-profile--peek-name name)
      (emacs-os-mcp-profile--peek-cancel)
      (setq emacs-os-mcp-profile--peek-timer
            (run-with-timer emacs-os-mcp-profile-peek-seconds
                            emacs-os-mcp-profile-peek-seconds
                            #'emacs-os-mcp-profile--peek-tick buffer))
      (add-hook 'kill-buffer-hook #'emacs-os-mcp-profile--peek-cancel nil t))
    (emacs-os-mcp-profile--peek-refresh buffer)
    (pop-to-buffer buffer)
    buffer))

;;;###autoload
(defun emacs-os-mcp-profile-stop (name)
  "Stop the sandboxed Emacs of profile NAME.
Its home is in memory only, so everything it held but what it wrote
into a writable bind is gone."
  (interactive (list (emacs-os-mcp-profile--read "Stop profile: ")))
  (message "%s" (emacs-os-mcp-profile--run "stop" name)))

;;;###autoload
(defun emacs-os-mcp-profile-restart (name &optional show)
  "Stop the profile NAME and start a clean one.
An agent runs Lisp in a sandboxed Emacs and can leave it changed for
the next conversation; this is the reset.  SHOW is as for
`emacs-os-mcp-profile-start'."
  (interactive (list (emacs-os-mcp-profile--read "Restart profile: ")
                     current-prefix-arg))
  (emacs-os-mcp-profile--run "stop" name)
  (emacs-os-mcp-profile-start name show))

;;;###autoload
(defun emacs-os-mcp-profile-status ()
  "Say which profiles are up."
  (interactive)
  (message "%s" (emacs-os-mcp-profile--run "status")))

(provide 'emacs-os-mcp-profile)
;;; emacs-os-mcp-profile.el ends here
