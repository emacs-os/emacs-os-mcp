;;; emacs-os-mcp-registry.el --- Several Emacsen behind one front door -*- lexical-binding: t; -*-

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

;; One door, many Emacsen.  Every Emacs that runs `emacs-os-mcp-mode'
;; is an instance with a unique name.  Each listens on its own free
;; 127.0.0.1 port and writes a JSON file about itself into a private
;; registry directory, one per front-door port:
;;
;;   $XDG_RUNTIME_DIR/emacs-os-mcp/8731/main.json
;;
;; Whichever instance also holds the front-door port (8731) is the
;; front door: clients only ever talk to it.  A tool call whose `emacs'
;; argument names another instance is forwarded, without blocking, to
;; that instance's own port and its answer is relayed byte for byte.
;; Every instance retries the front-door port from a timer, so when the
;; front door goes away another takes over within a second or so; the
;; kernel lets only one of them bind it.
;;
;; Names are claimed with a hard link (atomic, fails if the name
;; exists), so two Emacsen starting together never share a name.  A
;; file whose pid is dead, or whose pid now belongs to a process that
;; started after the file was written (a reused pid), is stale and is
;; deleted by whoever notices.  So is a file whose port refuses a
;; forwarded call.  Each instance rewrites its own file when it is
;; missing or when what it shows (selected buffer, directory, project,
;; frame, role) changes.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'emacs-os-mcp-protocol)
(require 'emacs-os-mcp-http)

(declare-function project-current "project")
(declare-function project-root "project")

;; Options, defined in emacs-os-mcp.el.
(defvar emacs-os-mcp-instance-name)
(defvar emacs-os-mcp-registry-directory)
(defvar emacs-os-mcp-failover-seconds)
(defvar emacs-os-mcp-tcp)

(defconst emacs-os-mcp-registry-forward-timeout 57
  "Seconds the front door waits for another instance to answer.
Tools cap their own waits at 55 s, and Claude Code waits 60 s.")

(defvar emacs-os-mcp-registry--name nil "This instance's name, or nil when stopped.")
(defvar emacs-os-mcp-registry--dir nil "The registry directory in use, or nil.")
(defvar emacs-os-mcp-registry--door nil "The front-door port.")
(defvar emacs-os-mcp-registry--door-proc nil
  "The front-door listener while this instance is the front door.")
(defvar emacs-os-mcp-registry--port nil
  "This instance's own port, or nil when it serves on its socket only.")
(defvar emacs-os-mcp-registry--socket nil "This instance's own unix socket.")
(defvar emacs-os-mcp-registry--door-socket-proc nil
  "The front door's unix socket listener while this instance is the front door.")
(defvar emacs-os-mcp-registry--token nil "The bearer token, sent when forwarding.")
(defvar emacs-os-mcp-registry--started nil "When this instance registered (float time).")
(defvar emacs-os-mcp-registry--timer nil "The heartbeat timer.")
(defvar emacs-os-mcp-registry--written nil "The entry last written to our file.")
(defvar emacs-os-mcp-registry--wanted nil
  "The value of `emacs-os-mcp-instance-name' last acted on.")
(defvar emacs-os-mcp-registry--project-cache nil
  "(DIRECTORY . PROJECT-ROOT) for the last directory looked up.")
(defvar emacs-os-mcp-registry--ticks 0 "Heartbeats since start.")
(defvar emacs-os-mcp-registry--warned nil
  "Non-nil once we warned that a stranger holds the front-door port.")

;;; Files

(defun emacs-os-mcp-registry-directory (door)
  "Return the private registry directory for front-door port DOOR.
Create it, and its parent, with mode 700."
  (let* ((base (or emacs-os-mcp-registry-directory
                   (let ((xdg (getenv "XDG_RUNTIME_DIR")))
                     (if (and xdg (file-directory-p xdg) (file-writable-p xdg))
                         (expand-file-name "emacs-os-mcp" xdg)
                       (locate-user-emacs-file "emacs-os-mcp-instances")))))
         (dir (file-name-as-directory
               (expand-file-name (number-to-string door) base))))
    (dolist (d (list base dir))
      (unless (file-directory-p d)
        (with-file-modes #o700 (make-directory d t)))
      (ignore-errors (set-file-modes d #o700)))
    dir))

(defun emacs-os-mcp-registry--file (name)
  "Return the registry file of instance NAME."
  (expand-file-name (concat name ".json") emacs-os-mcp-registry--dir))

(defun emacs-os-mcp-registry--read (file)
  "Return the entry in FILE, or nil if it is missing or unreadable."
  (ignore-errors
    (let ((entry (with-temp-buffer
                   (set-buffer-multibyte nil)
                   (insert-file-contents-literally file)
                   (emacs-os-mcp-protocol-parse (buffer-string)))))
      (and (consp entry)
           (stringp (alist-get 'name entry))
           (integerp (alist-get 'pid entry))
           entry))))

(defun emacs-os-mcp-registry--write (file entry &optional new)
  "Write ENTRY to FILE so readers never see it half written.
With NEW, create FILE only if it does not exist and return nil if it
does; this is how a name is claimed.  Return non-nil on success."
  (let ((tmp (expand-file-name (format ".%s.%d.tmp" (file-name-nondirectory file)
                                       (emacs-pid))
                               (file-name-directory file)))
        (json (emacs-os-mcp-protocol--encode entry))
        (coding-system-for-write 'no-conversion))
    (with-file-modes #o600
      (if (not new)
          (progn (write-region json nil tmp nil 'silent)
                 (rename-file tmp file t)
                 t)
        (write-region json nil tmp nil 'silent)
        (unwind-protect
            (condition-case nil
                (progn (add-name-to-file tmp file) t)
              (file-already-exists nil)
              ;; No hard links on this file system: exclusive create.
              (file-error
               (condition-case nil
                   (progn (write-region json nil file nil 'silent nil 'excl) t)
                 (file-already-exists nil))))
          (ignore-errors (delete-file tmp)))))))

(defun emacs-os-mcp-registry--alive-p (entry)
  "Return non-nil if the Emacs that wrote ENTRY still runs.
A pid whose process started after ENTRY was written has been reused."
  (let ((pid (alist-get 'pid entry))
        (started (alist-get 'started entry)))
    (when-let* ((attrs (and (integerp pid) (> pid 0) (process-attributes pid))))
      (let ((start (alist-get 'start attrs)))
        (or (null start) (not (numberp started))
            (<= (float-time start) (+ started 5)))))))

(defun emacs-os-mcp-registry--delete-if-same (file entry)
  "Delete FILE if it still holds ENTRY (or is still unreadable, if nil).
ENTRY's socket goes with it when nothing answers there."
  (when (equal (emacs-os-mcp-registry--read file) entry)
    (ignore-errors (delete-file file))
    (let ((socket (alist-get 'socket entry)))
      (when (and (stringp socket)
                 (equal (file-name-directory socket) emacs-os-mcp-registry--dir)
                 (emacs-os-mcp-http--socket-p socket)
                 (not (emacs-os-mcp-http--socket-answers-p socket)))
        (ignore-errors (delete-file socket))))))

(defun emacs-os-mcp-registry-instances ()
  "Return the entries of the live instances, front door first.
Stale files are deleted on the way."
  (when emacs-os-mcp-registry--dir
    (let (live)
      (dolist (file (directory-files emacs-os-mcp-registry--dir t
                                     "\\`[^.].*\\.json\\'" t))
        (let ((entry (emacs-os-mcp-registry--read file)))
          (cond
           ((and entry
                 (equal (concat (alist-get 'name entry) ".json")
                        (file-name-nondirectory file))
                 (emacs-os-mcp-registry--alive-p entry))
            (push entry live))
           ;; Garbage is left a few seconds, in case it is being written
           ;; by the exclusive-create fallback.
           ((or entry
                (when-let* ((attrs (file-attributes file)))
                  (time-less-p (file-attribute-modification-time attrs)
                               (time-subtract nil 10))))
            (emacs-os-mcp-registry--delete-if-same file entry)))))
      (sort live (lambda (a b)
                   (let ((fa (eq (alist-get 'front a) t))
                         (fb (eq (alist-get 'front b) t)))
                     (if (eq fa fb)
                         (< (or (alist-get 'started a) 0) (or (alist-get 'started b) 0))
                       fa)))))))

(defun emacs-os-mcp-registry--front-name ()
  "Return the name of the live front door, or nil."
  (alist-get 'name (cl-find-if (lambda (e) (eq (alist-get 'front e) t))
                               (emacs-os-mcp-registry-instances))))

;;; This instance

(defun emacs-os-mcp-registry-front-p ()
  "Return t if this instance is the front door."
  (and (process-live-p emacs-os-mcp-registry--door-proc) t))

(defun emacs-os-mcp-registry--project (dir)
  "Return the abbreviated project root of DIR, or nil; cached per DIR."
  (cond ((or (null dir) (file-remote-p dir)) nil)
        ((equal dir (car emacs-os-mcp-registry--project-cache))
         (cdr emacs-os-mcp-registry--project-cache))
        (t (let ((root (ignore-errors
                         (when-let* ((pr (project-current nil dir)))
                           (abbreviate-file-name (project-root pr))))))
             (setq emacs-os-mcp-registry--project-cache (cons dir root))
             root))))

(defun emacs-os-mcp-registry--context ()
  "Return what tells this instance apart: its selected window's context."
  (let* ((win (selected-window))
         (win (if (window-minibuffer-p win) (or (minibuffer-selected-window) win) win))
         (buf (window-buffer win))
         (dir (buffer-local-value 'default-directory buf))
         (dir (and (stringp dir) (abbreviate-file-name dir))))
    `((directory . ,dir)
      (project . ,(emacs-os-mcp-registry--project dir))
      (buffer . ,(buffer-name buf))
      (frame . ,(frame-parameter (window-frame win) 'name)))))

(defun emacs-os-mcp-registry--entry (&optional name)
  "Return this instance's registry entry, under NAME if given."
  `((name . ,(or name emacs-os-mcp-registry--name))
    (pid . ,(emacs-pid))
    (port . ,emacs-os-mcp-registry--port)
    (socket . ,emacs-os-mcp-registry--socket)
    (door . ,emacs-os-mcp-registry--door)
    (front . ,(if (emacs-os-mcp-registry-front-p) t :json-false))
    (started . ,emacs-os-mcp-registry--started)
    (emacs_version . ,emacs-version)
    ,@(emacs-os-mcp-registry--context)))

(defun emacs-os-mcp-registry-valid-name-p (name)
  "Return non-nil if NAME can be an instance name."
  (and (stringp name)
       (string-match-p "\\`[A-Za-z0-9_][A-Za-z0-9_.-]\\{0,31\\}\\'" name)))

(defun emacs-os-mcp-registry--claim (name)
  "Make NAME this instance's name in the registry if no live Emacs has it.
Return non-nil on success."
  (let ((file (emacs-os-mcp-registry--file name))
        (entry (emacs-os-mcp-registry--entry name)))
    (or (emacs-os-mcp-registry--write file entry t)
        (let ((old (emacs-os-mcp-registry--read file)))
          (cond
           ;; Ours from an earlier start in this same Emacs.
           ((and old (eql (alist-get 'pid old) (emacs-pid)))
            (emacs-os-mcp-registry--write file entry))
           ((and old (emacs-os-mcp-registry--alive-p old)) nil)
           (t (emacs-os-mcp-registry--delete-if-same file old)
              (emacs-os-mcp-registry--write file entry t)))))))

(defun emacs-os-mcp-registry--pick-name (wanted)
  "Claim and return a free name: WANTED, else WANTED2, WANTED3...
With WANTED nil, try \"main\", then \"emacs2\", \"emacs3\"..."
  (or (cl-find-if #'emacs-os-mcp-registry--claim
                  (cons (or wanted "main")
                        (cl-loop for i from 2 to 99
                                 collect (format "%s%d" (or wanted "emacs") i))))
      (error "No free instance name in %s" emacs-os-mcp-registry--dir)))

(defun emacs-os-mcp-registry--remove-file (name)
  "Delete the registry file of NAME if it is this Emacs's."
  (when-let* ((dir emacs-os-mcp-registry--dir)
              (file (expand-file-name (concat name ".json") dir))
              (old (emacs-os-mcp-registry--read file)))
    (when (eql (alist-get 'pid old) (emacs-pid))
      (ignore-errors (delete-file file)))))

(defun emacs-os-mcp-registry--refresh (&optional force)
  "Rewrite this instance's file if FORCE, or if it changed or is gone.
If another live Emacs took our name meanwhile, pick a new one."
  (when emacs-os-mcp-registry--name
    (let ((entry (emacs-os-mcp-registry--entry))
          (file (emacs-os-mcp-registry--file emacs-os-mcp-registry--name)))
      (when (or force
                (not (equal entry emacs-os-mcp-registry--written))
                (not (file-exists-p file)))
        (let ((old (emacs-os-mcp-registry--read file)))
          (if (and old (not (eql (alist-get 'pid old) (emacs-pid)))
                   (emacs-os-mcp-registry--alive-p old))
              (let ((lost emacs-os-mcp-registry--name))
                (setq emacs-os-mcp-registry--name
                      (emacs-os-mcp-registry--pick-name nil)
                      emacs-os-mcp-registry--written nil)
                (message "emacs-os-mcp: another Emacs took the name \"%s\"; this one is now \"%s\""
                         lost emacs-os-mcp-registry--name)
                (emacs-os-mcp-registry--refresh t))
            (emacs-os-mcp-registry--write file entry)
            (setq emacs-os-mcp-registry--written entry)))))))

(defun emacs-os-mcp-registry-rename (name)
  "Rename this instance to NAME; signal `user-error' if it is taken."
  (unless emacs-os-mcp-registry--name
    (user-error "The emacs-os-mcp server is not running"))
  (unless (emacs-os-mcp-registry-valid-name-p name)
    (user-error "Instance names are 1-32 characters of A-Z a-z 0-9 _ . - (not starting with . or -): %S"
                name))
  (unless (equal name emacs-os-mcp-registry--name)
    (unless (emacs-os-mcp-registry--claim name)
      (user-error "Another live Emacs is already called \"%s\"" name))
    (let ((old emacs-os-mcp-registry--name))
      (setq emacs-os-mcp-registry--name name
            emacs-os-mcp-registry--written nil)
      (emacs-os-mcp-registry--remove-file old)
      (emacs-os-mcp-registry--refresh t)
      (message "emacs-os-mcp: this Emacs is now \"%s\" (was \"%s\")" name old)))
  name)

;;; The front door

(defun emacs-os-mcp-registry-door-socket (&optional dir)
  "Return the front door's unix socket in DIR (default: the one in use)."
  (expand-file-name "door.sock" (or dir emacs-os-mcp-registry--dir)))

(defun emacs-os-mcp-registry--try-door ()
  "Become the front door if its port is free; return non-nil if so.
The port is the lock: the kernel lets one Emacs bind it, and that one
also serves the front door's unix socket.  Without `emacs-os-mcp-tcp'
the port is only held, and every connection to it is closed unread."
  (condition-case nil
      (progn
        (setq emacs-os-mcp-registry--door-proc
              (emacs-os-mcp-http-listen emacs-os-mcp-registry--door
                                        (not emacs-os-mcp-tcp)))
        (condition-case err
            (setq emacs-os-mcp-registry--door-socket-proc
                  (emacs-os-mcp-http-listen-local
                   (emacs-os-mcp-registry-door-socket) t t))
          (error (message "emacs-os-mcp: no front-door socket: %s"
                          (error-message-string err))))
        t)
    (error nil)))

(defun emacs-os-mcp-registry--door-where ()
  "Return where the front door answers, for messages."
  (concat (if emacs-os-mcp-tcp
              (format "http://127.0.0.1:%d/mcp and " emacs-os-mcp-registry--door)
            "")
          (abbreviate-file-name (emacs-os-mcp-registry-door-socket))))

(defun emacs-os-mcp-registry--drop-door ()
  "Stop serving as the front door."
  (when (processp emacs-os-mcp-registry--door-socket-proc)
    (emacs-os-mcp-http-unlisten emacs-os-mcp-registry--door-socket-proc))
  (when (processp emacs-os-mcp-registry--door-proc)
    (emacs-os-mcp-http-unlisten emacs-os-mcp-registry--door-proc))
  (setq emacs-os-mcp-registry--door-proc nil
        emacs-os-mcp-registry--door-socket-proc nil))

(defun emacs-os-mcp-registry--check-stranger ()
  "Warn once if the front-door port is held by something not registered."
  (when (and (not emacs-os-mcp-registry--warned)
             (zerop (% emacs-os-mcp-registry--ticks 5))
             (not (emacs-os-mcp-registry--front-name)))
    (setq emacs-os-mcp-registry--warned t)
    (display-warning
     'emacs-os-mcp
     (format "Port %d is held by something that is not a registered Emacs, so no Emacs can be the front door.  Clients set up for that port may send their token there; free the port or set `emacs-os-mcp-port'."
             emacs-os-mcp-registry--door)
     :error)))

(defun emacs-os-mcp-registry--follow-name ()
  "Rename this instance when `emacs-os-mcp-instance-name' was changed.
That covers `emacs --eval \\='(setq emacs-os-mcp-instance-name ...)\\=''
running after the server started."
  (let ((wanted emacs-os-mcp-instance-name))
    (unless (or (not (stringp wanted))
                (equal wanted emacs-os-mcp-registry--wanted))
      (setq emacs-os-mcp-registry--wanted wanted)
      (unless (equal wanted emacs-os-mcp-registry--name)
        (condition-case err
            (emacs-os-mcp-registry-rename wanted)
          (error (message "emacs-os-mcp: cannot rename this Emacs to \"%s\": %s"
                          wanted (error-message-string err))))))))

(defun emacs-os-mcp-registry--tick ()
  "Heartbeat: follow the wanted name, take the front door if free, refresh."
  (let ((debug-on-error nil))
    (condition-case err
        (progn
          (cl-incf emacs-os-mcp-registry--ticks)
          (emacs-os-mcp-registry--follow-name)
          (cond
           ((emacs-os-mcp-registry-front-p))
           (emacs-os-mcp-registry--door-proc
            (emacs-os-mcp-registry--drop-door)
            (message "emacs-os-mcp: \"%s\" lost the front-door port %d"
                     emacs-os-mcp-registry--name emacs-os-mcp-registry--door))
           ((emacs-os-mcp-registry--try-door)
            (message "emacs-os-mcp: \"%s\" took over the front door, %s"
                     emacs-os-mcp-registry--name (emacs-os-mcp-registry--door-where)))
           (t (emacs-os-mcp-registry--check-stranger)))
          (emacs-os-mcp-registry--refresh))
      (error (message "emacs-os-mcp: registry heartbeat failed: %s"
                      (error-message-string err))))))

(defun emacs-os-mcp-registry--remove-own ()
  "Delete this instance's registry file (for `kill-emacs-hook')."
  (when emacs-os-mcp-registry--name
    (emacs-os-mcp-registry--remove-file emacs-os-mcp-registry--name)))

(defun emacs-os-mcp-registry-start (wanted door token dir)
  "Serve this Emacs as one instance behind front-door port DOOR.
Listen on a free port and, if it is free, on DOOR too.  WANTED is the
preferred name (nil for automatic), TOKEN the bearer token and DIR the
registry directory.  Return non-nil if this instance is the front door."
  (emacs-os-mcp-registry-stop)
  (emacs-os-mcp-http-stop)
  (setq emacs-os-mcp-http--token token
        emacs-os-mcp-registry--dir dir
        emacs-os-mcp-registry--port
        (and emacs-os-mcp-tcp
             (process-contact (emacs-os-mcp-http-listen 0) :service))
        emacs-os-mcp-registry--socket
        (condition-case err
            (process-get (emacs-os-mcp-http-listen-local
                          (expand-file-name (format "%d.sock" (emacs-pid)) dir)
                          t t)
                         :emacs-os-mcp-file)
          ;; With a port to serve on, a socket that cannot be made (a
          ;; registry directory with too long a name) is only a loss.
          (error (if (not emacs-os-mcp-tcp)
                     (signal (car err) (cdr err))
                   (display-warning
                    'emacs-os-mcp
                    (format "No socket of its own, serving on its port only: %s"
                            (error-message-string err)))
                   nil)))
        emacs-os-mcp-registry--token token
        emacs-os-mcp-registry--door door
        emacs-os-mcp-registry--dir dir
        emacs-os-mcp-registry--started (float-time)
        emacs-os-mcp-registry--wanted wanted
        emacs-os-mcp-registry--written nil
        emacs-os-mcp-registry--ticks 0
        emacs-os-mcp-registry--warned nil)
  (when (and wanted (not (emacs-os-mcp-registry-valid-name-p wanted)))
    (message "emacs-os-mcp: %S is not a valid instance name; picking one" wanted)
    (setq wanted nil))
  (setq emacs-os-mcp-registry--name (emacs-os-mcp-registry--pick-name wanted))
  (emacs-os-mcp-registry--try-door)
  (emacs-os-mcp-registry--refresh t)
  (setq emacs-os-mcp-protocol-route-function #'emacs-os-mcp-registry--route)
  (add-hook 'kill-emacs-hook #'emacs-os-mcp-registry--remove-own)
  (setq emacs-os-mcp-registry--timer
        (run-at-time emacs-os-mcp-failover-seconds emacs-os-mcp-failover-seconds
                     #'emacs-os-mcp-registry--tick))
  (emacs-os-mcp-registry-front-p))

(defun emacs-os-mcp-registry-stop ()
  "Unregister this instance and stop listening."
  (when (timerp emacs-os-mcp-registry--timer)
    (cancel-timer emacs-os-mcp-registry--timer))
  (remove-hook 'kill-emacs-hook #'emacs-os-mcp-registry--remove-own)
  (ignore-errors (emacs-os-mcp-registry--remove-own))
  (setq emacs-os-mcp-protocol-route-function nil
        emacs-os-mcp-registry--timer nil
        emacs-os-mcp-registry--door-proc nil
        emacs-os-mcp-registry--door-socket-proc nil
        emacs-os-mcp-registry--socket nil
        emacs-os-mcp-registry--port nil
        emacs-os-mcp-registry--name nil
        emacs-os-mcp-registry--written nil)
  (emacs-os-mcp-http-stop))

;;; Forwarding

(defun emacs-os-mcp-registry--summary ()
  "Return a one-line list of the live instances."
  (let ((entries (emacs-os-mcp-registry-instances)))
    (if (null entries)
        "No Emacs is registered."
      (concat "Live Emacsen: "
              (mapconcat (lambda (e)
                           (concat (alist-get 'name e)
                                   (and (eq (alist-get 'front e) t)
                                        " (default, front door)")))
                         entries ", ")
              ". Call emacs_list for details."))))

(defun emacs-os-mcp-registry--forget (entry)
  "Delete ENTRY's registry file: its port did not answer."
  (emacs-os-mcp-registry--delete-if-same
   (emacs-os-mcp-registry--file (alist-get 'name entry)) entry))

(defun emacs-os-mcp-registry--http-error (body)
  "Return the error message in the JSON-RPC error BODY, or BODY clipped."
  (or (ignore-errors
        (alist-get 'message (alist-get 'error (emacs-os-mcp-protocol-parse body))))
      (truncate-string-to-width (format "%s" body) 200)))

(defun emacs-os-mcp-registry--forward (entry id params respond)
  "Send tools/call PARAMS, request ID, to instance ENTRY; RESPOND later.
The answer is relayed unchanged, so it carries that instance's events."
  (let* ((name (alist-get 'name entry))
         (socket (alist-get 'socket entry))
         ;; Its socket when it has one: nothing else on this machine can
         ;; reach that, whereas any local program can reach a port.
         (port (if (and (stringp socket) (file-exists-p socket))
                   socket
                 (alist-get 'port entry))))
    (emacs-os-mcp-http-post
     port emacs-os-mcp-registry--token
     (emacs-os-mcp-protocol--encode
      `((jsonrpc . "2.0") (id . ,id) (method . "tools/call") (params . ,params)))
     (lambda (status body)
       (funcall
        respond
        (cond
         ((eql status 200) body)
         ((integerp status)
          (emacs-os-mcp-protocol-error-response
           id (format "Emacs \"%s\" refused the call (HTTP %d: %s)"
                      name status (emacs-os-mcp-registry--http-error body))))
         ((eq body 'refused)
          (emacs-os-mcp-registry--forget entry)
          (emacs-os-mcp-protocol-error-response
           id (format "Emacs \"%s\" is gone (nothing answers on %s). %s"
                      name port (emacs-os-mcp-registry--summary))))
         ((eq body 'timeout)
          (emacs-os-mcp-protocol-error-response
           id (format "Emacs \"%s\" did not answer within %d s; it may be busy or waiting in a prompt. Call state with emacs=\"%s\" to look."
                      name emacs-os-mcp-registry-forward-timeout name)))
         (t (emacs-os-mcp-protocol-error-response
             id (format "Could not reach Emacs \"%s\": %s" name body))))))
     emacs-os-mcp-registry-forward-timeout)))

(defun emacs-os-mcp-registry--route (name id params respond _alive-p)
  "Run tools/call PARAMS (request ID) in the instance called NAME.
Return nil when NAME is this instance, else `deferred' (RESPOND gets the
relayed answer) or an isError response when no live Emacs has NAME."
  (unless (equal name emacs-os-mcp-registry--name)
    (if-let* ((entry (cl-find name (emacs-os-mcp-registry-instances)
                              :key (lambda (e) (alist-get 'name e)) :test #'equal)))
        (progn (emacs-os-mcp-registry--forward entry id params respond)
               'deferred)
      (emacs-os-mcp-protocol-error-response
       id (format "No live Emacs is called \"%s\". %s"
                  name (emacs-os-mcp-registry--summary))))))

;;; The emacs_list tool and status

(defun emacs-os-mcp-registry--describe (entry)
  "Return a line or two describing instance ENTRY."
  (let-alist entry
    (let ((up (max 0 (- (float-time) (or .started (float-time))))))
      (concat
       (format "%s%s%s  pid %s, %s, Emacs %s, up %s\n"
               .name
               (if (eq .front t) "  [default, front door]" "")
               (if (equal .name emacs-os-mcp-registry--name) "  [this one]" "")
               .pid (if .port (format "port %s" .port) "socket only")
               .emacs_version
               (if (< up 3600) (format "%dm" (/ up 60))
                 (format "%dh%02dm" (/ up 3600) (% (/ (truncate up) 60) 60))))
       (format "  buffer %S%s  directory %s  frame %S\n"
               (or .buffer "") (if .project (format "  project %s" .project) "")
               (or .directory "?") (or .frame ""))))))

(defun emacs-os-mcp-emacs-list ()
  "List the live Emacs instances this MCP server can reach."
  (emacs-os-mcp-registry--refresh)
  (let ((entries (emacs-os-mcp-registry-instances)))
    (concat
     (format "%d Emacs%s. Pass a name as the `emacs' argument of any tool to act in that Emacs; without it, calls go to the default (the front door).\n"
             (length entries) (if (= (length entries) 1) "" "en"))
     (mapconcat #'emacs-os-mcp-registry--describe entries ""))))

(defun emacs-os-mcp-registry-register ()
  "Register the emacs_list tool."
  (emacs-os-mcp-protocol-register-tool
   #'emacs-os-mcp-emacs-list :id "emacs_list" :title "List Emacsen"
   :description "List the live Emacs instances you can reach (one per project, mail, Org...): name, pid, which is the default (the front door), and what each shows (project, directory, selected buffer, frame). Pass a name as the `emacs' argument of any other tool to act in that Emacs."
   :annotations '((readOnlyHint . t) (openWorldHint . :json-false))))

(defun emacs-os-mcp-registry-status ()
  "Return a one-line description of this instance and the others."
  (if (not emacs-os-mcp-registry--name)
      "stopped"
    (let ((others (cl-remove emacs-os-mcp-registry--name
                             (emacs-os-mcp-registry-instances)
                             :key (lambda (e) (alist-get 'name e)) :test #'equal)))
      (concat
       (format "\"%s\", %s, own %s"
               emacs-os-mcp-registry--name
               (if (emacs-os-mcp-registry-front-p)
                   (format "front door on %s" (emacs-os-mcp-registry--door-where))
                 (format "behind the front door %s on port %d"
                         (let ((f (emacs-os-mcp-registry--front-name)))
                           (if f (format "\"%s\"" f) "(none yet)"))
                         emacs-os-mcp-registry--door))
               (if emacs-os-mcp-registry--port
                   (format "port %d and socket" emacs-os-mcp-registry--port)
                 "socket only"))
       (if others
           (concat "; others: "
                   (mapconcat (lambda (e) (format "%s (pid %s)" (alist-get 'name e)
                                                  (alist-get 'pid e)))
                              others ", "))
         "; no other Emacs")))))

(provide 'emacs-os-mcp-registry)
;;; emacs-os-mcp-registry.el ends here
