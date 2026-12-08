;;; emacs-os-mcp-http.el --- Streamable HTTP transport for emacs-os-mcp -*- lexical-binding: t; -*-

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

;; A small HTTP/1.1 server, in pure Emacs Lisp, that carries MCP's
;; Streamable HTTP transport (JSON responses, no SSE).
;;
;; It listens on 127.0.0.1 ports and, for an Emacs that must have no port
;; at all (a sandboxed profile), on a unix socket.  A unix socket asks
;; for no token: its file is mode 600 in a directory only its owner can
;; enter, so whoever can connect is already allowed to.
;;
;; Robustness rules, because anything local can connect:
;; - bind 127.0.0.1 only; check Origin, Host, path, method and the bearer
;;   token as soon as the headers arrive, before reading any body;
;; - parse strictly (Content-Length digits only, chunk sizes hex only),
;;   cap header, body and connection counts, drop idle connections;
;; - the process filter never signals: any parse failure is a 400;
;; - requests run one at a time from a timer, outside the filter, so a
;;   tool can be quit with C-g; every request gets exactly one reply,
;;   even when the tool exits non-locally (`top-level', a `throw');
;; - errors are 4xx with a JSON-RPC body, never 5xx (Claude Code treats a
;;   5xx during its protocol probe as a connection failure).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'emacs-os-mcp-protocol)

(defvar emacs-os-mcp-http--servers nil
  "The listening network processes, oldest first.
Every instance has its own port; the front door also listens on the
shared front-door port (see emacs-os-mcp-registry.el).  An Emacs that
serves solo listens on one unix socket instead.")
(defvar emacs-os-mcp-http--queue nil "Pending (PROC ID . BODY) requests, oldest first.")
(defvar emacs-os-mcp-http--running nil
  "Recursion depths at which requests are running, innermost first.
A request may start while another is blocked in a nested command loop
\(say, a synchronous eval waiting in a prompt), so the minibuffer tool
can still answer that prompt.")
(defvar emacs-os-mcp-http--scheduled nil "Non-nil while a run is scheduled.")
(defvar emacs-os-mcp-http--token nil
  "The bearer token clients must send over TCP, or nil.
With nil, no request over TCP is accepted.")

(defconst emacs-os-mcp-http--max-head (* 64 1024) "Largest request head, in bytes.")
(defconst emacs-os-mcp-http--max-body (* 16 1024 1024) "Largest request body, in bytes.")
(defconst emacs-os-mcp-http--max-connections 32 "Most client connections at once.")
(defconst emacs-os-mcp-http--request-timeout 10
  "Seconds a client has to send a complete request.")
(defconst emacs-os-mcp-http--max-response (* 64 1024 1024)
  "Largest response `emacs-os-mcp-http-post' accepts, in bytes.")
(defconst emacs-os-mcp-http--max-socket-name 100
  "Longest unix socket file name accepted, in bytes.
The kernel's limit is 108, and a client may reach it by a longer path.")

;;; Responses

(defun emacs-os-mcp-http--close (proc)
  "Close client PROC and forget its state."
  (when-let* ((timer (process-get proc :timer))) (cancel-timer timer))
  (process-put proc :closed t)
  (process-put proc :data nil)
  (when (process-live-p proc) (delete-process proc)))

(defun emacs-os-mcp-http--send (proc status &optional body headers)
  "Send an HTTP response with STATUS and BODY (bytes) to PROC, then close.
HEADERS is an alist of extra headers.  Return non-nil if it was sent."
  (prog1
      (and (process-live-p proc)
           (not (process-get proc :replied))
           (condition-case nil
               (progn
                 (process-put proc :replied t)
                 (process-send-string
                  proc
                  (concat
                   (format "HTTP/1.1 %s\r\n" status)
                   (mapconcat (lambda (h) (format "%s: %s\r\n" (car h) (cdr h)))
                              headers "")
                   (if body
                       (format "Content-Type: application/json\r\nContent-Length: %d\r\n"
                               (string-bytes body))
                     "Content-Length: 0\r\n")
                   "Connection: close\r\n\r\n"
                   (or body "")))
                 (process-send-eof proc)
                 t)
             (error nil)))
    (when-let* ((timer (process-get proc :timer))) (cancel-timer timer))
    (process-put proc :closed t)
    (run-at-time 2 nil (lambda () (when (process-live-p proc) (delete-process proc))))))

(defun emacs-os-mcp-http--send-error (proc status code message)
  "Send HTTP STATUS to PROC with a JSON-RPC error CODE and MESSAGE."
  (emacs-os-mcp-http--send
   proc status (emacs-os-mcp-protocol--error nil code message)))

;;; Request parsing

(defun emacs-os-mcp-http--header (headers name)
  "Return the value of header NAME (lowercase) in HEADERS."
  (cdr (assoc name headers)))

(defun emacs-os-mcp-http--parse-head (head)
  "Parse request HEAD into (METHOD PATH HEADERS), or nil if malformed."
  (let* ((lines (split-string head "\r\n"))
         (request-line (car lines)))
    (when (string-match "\\`\\([A-Z]+\\) \\([^ ]+\\) HTTP/1\\.[01]\\'" request-line)
      (let ((method (match-string 1 request-line))
            (path (match-string 2 request-line))
            headers)
        (dolist (line (cdr lines))
          (when (string-match "\\`\\([^:]+\\):[ \t]*\\(.*?\\)[ \t]*\\'" line)
            (push (cons (downcase (match-string 1 line)) (match-string 2 line))
                  headers)))
        (list method path (nreverse headers))))))

(defun emacs-os-mcp-http--dechunk (data)
  "Decode chunked DATA.
Return (BODY . REST) when complete, `incomplete' when more data is
needed, `malformed' or `too-large' when the request must be refused."
  (let ((pos 0) (parts nil) (total 0) (result nil))
    (while (not result)
      (let ((eol (string-search "\r\n" data pos)))
        (if (not eol)
            (setq result (if (> (- (length data) pos) 1024) 'malformed 'incomplete))
          (let ((line (substring data pos eol)))
            (if (not (string-match "\\`\\([0-9A-Fa-f]\\{1,8\\}\\)[ \t]*\\(;.*\\)?\\'" line))
                (setq result 'malformed)
              (let ((size (string-to-number (match-string 1 line) 16)))
                (cond
                 ((> (+ total size) emacs-os-mcp-http--max-body)
                  (setq result 'too-large))
                 ((zerop size)
                  ;; Last chunk: optional trailers, then an empty line.
                  (if-let* ((end (string-search "\r\n\r\n" data eol)))
                      (setq result (cons (apply #'concat (nreverse parts))
                                         (substring data (+ end 4))))
                    (setq result 'incomplete)))
                 ((< (length data) (+ eol 2 size 2))
                  (setq result 'incomplete))
                 ((not (equal (substring data (+ eol 2 size) (+ eol 4 size)) "\r\n"))
                  (setq result 'malformed))
                 (t
                  (push (substring data (+ eol 2) (+ eol 2 size)) parts)
                  (setq total (+ total size)
                        pos (+ eol 4 size))))))))))
    result))

(defun emacs-os-mcp-http--filter (proc chunk)
  "Accumulate CHUNK from client PROC and handle a complete request."
  (condition-case nil
      (unless (process-get proc :closed)
        (if (process-get proc :head)
            (emacs-os-mcp-http--add-body proc chunk)
          (let* ((data (concat (or (process-get proc :data) "") chunk))
                 (head-end (string-search "\r\n\r\n" data)))
            (process-put proc :data data)
            (cond
             ((and (not head-end) (> (length data) emacs-os-mcp-http--max-head))
              (emacs-os-mcp-http--send-error
               proc "431 Request Header Fields Too Large"
               emacs-os-mcp-protocol-error-invalid-request "Request head too large"))
             (head-end
              (let ((parsed (emacs-os-mcp-http--parse-head (substring data 0 head-end))))
                (process-put proc :data nil)
                (if (not parsed)
                    (emacs-os-mcp-http--send-error
                     proc "400 Bad Request" emacs-os-mcp-protocol-error-invalid-request
                     "Malformed HTTP request")
                  (process-put proc :head parsed)
                  (process-put proc :parts nil)
                  (process-put proc :len 0)
                  (when (emacs-os-mcp-http--check proc parsed)
                    (emacs-os-mcp-http--add-body proc (substring data (+ head-end 4)))))))))))
    (error
     (ignore-errors
       (emacs-os-mcp-http--send-error
        proc "400 Bad Request" emacs-os-mcp-protocol-error-invalid-request
        "Malformed HTTP request")))))

(defun emacs-os-mcp-http--add-body (proc chunk)
  "Add body bytes CHUNK from PROC; queue the request once it is complete."
  (pcase-let* ((`(,_method ,_path ,headers) (process-get proc :head))
               (te (emacs-os-mcp-http--header headers "transfer-encoding"))
               (cl (emacs-os-mcp-http--header headers "content-length"))
               (len (+ (process-get proc :len) (length chunk)))
               (tail (let ((s (concat (or (process-get proc :tail) "") chunk)))
                       (substring s (max 0 (- (length s) 4))))))
    (process-put proc :len len)
    (process-put proc :tail tail)
    (unless (string-empty-p chunk) (process-put proc :parts (cons chunk (process-get proc :parts))))
    (cl-flet ((body () (apply #'concat (reverse (process-get proc :parts))))
              (refuse (status message)
                (emacs-os-mcp-http--send-error
                 proc status emacs-os-mcp-protocol-error-invalid-request message)))
      (cond
       ((and te cl) (refuse "400 Bad Request" "Both Content-Length and Transfer-Encoding"))
       ((and cl (not (string-match-p "\\`[0-9]\\{1,10\\}\\'" cl)))
        (refuse "400 Bad Request" "Bad Content-Length"))
       ((or (> len (* 2 emacs-os-mcp-http--max-body))
            (> (string-to-number (or cl "0")) emacs-os-mcp-http--max-body))
        (refuse "413 Content Too Large" "Body too large"))
       (te
        (cond
         ((not (string-match-p "\\`[ \t]*chunked[ \t]*\\'" te))
          (refuse "501 Not Implemented" "Only chunked transfer encoding is supported"))
         ;; A chunked body ends with an empty line; decode only then.
         ((string-suffix-p "\r\n\r\n" tail)
          (pcase (emacs-os-mcp-http--dechunk (body))
            ('incomplete (emacs-os-mcp-http--continue proc headers))
            ('too-large (refuse "413 Content Too Large" "Body too large"))
            ('malformed (refuse "400 Bad Request" "Malformed chunked body"))
            (`(,decoded . ,_) (emacs-os-mcp-http--enqueue proc decoded))))
         (t (emacs-os-mcp-http--continue proc headers))))
       ((>= len (string-to-number (or cl "0")))
        (emacs-os-mcp-http--enqueue proc (substring (body) 0 (string-to-number (or cl "0")))))
       (t (emacs-os-mcp-http--continue proc headers))))))

(defun emacs-os-mcp-http--continue (proc headers)
  "Tell PROC to send its body, once, if HEADERS ask for 100-continue."
  (unless (process-get proc :continued)
    (process-put proc :continued t)
    (when (string-equal-ignore-case
           (or (emacs-os-mcp-http--header headers "expect") "") "100-continue")
      (process-send-string proc "HTTP/1.1 100 Continue\r\n\r\n"))))

;;; Checks, done as soon as the head is parsed

(defun emacs-os-mcp-http--token-ok-p (headers)
  "Return non-nil if HEADERS carry the right bearer token."
  (let ((auth (or (emacs-os-mcp-http--header headers "authorization") "")))
    (and emacs-os-mcp-http--token
         (string-match "\\`[Bb]earer[ \t]+\\(.+\\)\\'" auth)
         (let ((given (match-string 1 auth))
               (want emacs-os-mcp-http--token))
           ;; Constant time in the token length.
           (and (= (length given) (length want))
                (zerop (cl-loop for a across given for b across want
                                sum (logxor a b))))))))

(defun emacs-os-mcp-http--host-ok-p (headers)
  "Return non-nil if the Host header in HEADERS names this machine."
  (let ((host (emacs-os-mcp-http--header headers "host")))
    (or (null host)
        (string-match-p "\\`\\(127\\.0\\.0\\.1\\|localhost\\|\\[::1\\]\\)\\(:[0-9]+\\)?\\'"
                        host))))

(defun emacs-os-mcp-http--check (proc parsed)
  "Refuse the request PARSED from PROC if it fails a check; else return t."
  (pcase-let ((`(,method ,path ,headers) parsed)
              (bad (lambda (status message)
                     (emacs-os-mcp-http--send-error
                      proc status emacs-os-mcp-protocol-error-invalid-request message)
                     nil)))
    (cond
     ((emacs-os-mcp-http--header headers "origin")
      (funcall bad "403 Forbidden" "Requests with an Origin header are refused"))
     ((not (emacs-os-mcp-http--host-ok-p headers))
      (funcall bad "403 Forbidden" "Host must be loopback"))
     ((not (string-match-p "\\`/mcp/?\\(\\?.*\\)?\\'" path))
      (funcall bad "404 Not Found" "Not found; the MCP endpoint is /mcp"))
     ;; A unix socket's file permissions already decided who may connect.
     ((not (or (process-get proc :emacs-os-mcp-local)
               (emacs-os-mcp-http--token-ok-p headers)))
      (emacs-os-mcp-http--send
       proc "401 Unauthorized"
       (emacs-os-mcp-protocol--error nil emacs-os-mcp-protocol-error-invalid-request
                                     "Missing or wrong bearer token")
       '(("WWW-Authenticate" . "Bearer")))
      nil)
     ((not (equal method "POST"))
      (emacs-os-mcp-http--send
       proc "405 Method Not Allowed"
       (emacs-os-mcp-protocol--error nil emacs-os-mcp-protocol-error-invalid-request
                                     "Only POST is supported")
       '(("Allow" . "POST")))
      nil)
     ((let ((v (emacs-os-mcp-http--header headers "mcp-protocol-version")))
        (and v (not (member v emacs-os-mcp-protocol-versions))))
      (funcall bad "400 Bad Request" "Unsupported MCP-Protocol-Version"))
     (t t))))

;;; Queue and execution

(defun emacs-os-mcp-http--request-id (body)
  "Return the JSON-RPC id and method in BODY as (ID . METHOD), cheaply."
  (ignore-errors
    (let ((msg (emacs-os-mcp-protocol-parse body)))
      (cons (alist-get 'id msg) (alist-get 'method msg)))))

(defun emacs-os-mcp-http--enqueue (proc body)
  "Queue BODY from PROC, or handle a cancellation right away."
  (process-put proc :parts nil)
  (process-put proc :queued t)
  (when-let* ((timer (process-get proc :timer))) (cancel-timer timer))
  (let ((info (emacs-os-mcp-http--request-id body)))
    (if (equal (cdr info) "notifications/cancelled")
        (let ((target (ignore-errors
                        (alist-get 'requestId
                                   (alist-get 'params
                                              (emacs-os-mcp-protocol-parse body))))))
          (setq emacs-os-mcp-http--queue
                (cl-remove-if (lambda (item)
                                (when (equal (nth 1 item) target)
                                  (emacs-os-mcp-http--close (car item))
                                  t))
                              emacs-os-mcp-http--queue))
          (emacs-os-mcp-http--send proc "202 Accepted"))
      (setq emacs-os-mcp-http--queue
            (append emacs-os-mcp-http--queue (list (list proc (car info) body))))
      (emacs-os-mcp-http--kick))))

(defun emacs-os-mcp-http--may-run-p ()
  "Return non-nil if a request may start now."
  (or (null emacs-os-mcp-http--running)
      (> (recursion-depth) (car emacs-os-mcp-http--running))))

(defun emacs-os-mcp-http--kick ()
  "Run the next queued request from a timer, when one may start."
  (when (and emacs-os-mcp-http--queue (not emacs-os-mcp-http--scheduled))
    (setq emacs-os-mcp-http--scheduled t)
    (run-at-time 0 nil #'emacs-os-mcp-http--run-next)))

(defun emacs-os-mcp-http--run-next ()
  "Run the next queued request if none is running at this depth."
  (setq emacs-os-mcp-http--scheduled nil)
  (when (emacs-os-mcp-http--may-run-p)
    (emacs-os-mcp-http--run-one)))

(defun emacs-os-mcp-http--run-one ()
  "Run the oldest queued request whose client is still connected."
  (let ((item nil) (outcome nil))
    (push (recursion-depth) emacs-os-mcp-http--running)
    (while (and emacs-os-mcp-http--queue (not item))
      (let ((next (pop emacs-os-mcp-http--queue)))
        (when (process-live-p (car next)) (setq item next))))
    (unwind-protect
        (when item
          (let* ((proc (car item))
                 (reply
                  (condition-case err
                      (with-local-quit
                        (emacs-os-mcp-protocol-process
                         (nth 2 item)
                         (lambda (json) (emacs-os-mcp-http--send proc "200 OK" json))
                         (lambda () (and (process-live-p proc)
                                         (not (process-get proc :replied))))))
                    (error (emacs-os-mcp-protocol--error
                            (nth 1 item) emacs-os-mcp-protocol-error-internal
                            (format "Internal error: %s" (error-message-string err)))))))
            (setq outcome
                  (cond ((stringp reply) (emacs-os-mcp-http--send proc "200 OK" reply) 'sent)
                        ((eq reply 'notification)
                         (emacs-os-mcp-http--send proc "202 Accepted") 'sent)
                        ((eq reply 'deferred) 'deferred)
                        (t nil)))))
      ;; Exactly one reply per request: a quit, or a non-local exit such
      ;; as `top-level' or a `throw' out of a tool, still gets an answer.
      (when (and item (not outcome))
        (emacs-os-mcp-http--send
         (car item) "200 OK"
         (emacs-os-mcp-protocol--response
          (nth 1 item)
          `((content . [((type . "text")
                         (text . "The tool exited non-locally (quit, top-level, or a throw out of the code). Emacs did what the code asked up to that point; call state to see where things are."))])
            (isError . t)))))
      (pop emacs-os-mcp-http--running)
      (emacs-os-mcp-http--kick))))

;;; Server lifecycle

(defun emacs-os-mcp-http--client-p (proc)
  "Return non-nil if PROC is a client connection to one of our listeners."
  (and (eq (process-type proc) 'network)
       (process-get proc :emacs-os-mcp-client)))

(defun emacs-os-mcp-http--accept (server client _message)
  "Set up CLIENT, a connection newly accepted by the listener SERVER."
  (when (processp client)
    (set-process-query-on-exit-flag client nil)
    (process-put client :emacs-os-mcp-client t)
    (when (and (processp server) (process-get server :emacs-os-mcp-local))
      (process-put client :emacs-os-mcp-local t))
    ;; A connection counts until it has its answer, not until the client
    ;; closes it: a client at the cap opens its next connection as soon as
    ;; an answer arrives, before its close of the old one reaches us.
    (if (> (cl-count-if (lambda (p) (and (emacs-os-mcp-http--client-p p)
                                         (process-live-p p)
                                         (not (process-get p :closed))))
                        (process-list))
           emacs-os-mcp-http--max-connections)
        (delete-process client)
      (process-put client :timer
                   (run-at-time emacs-os-mcp-http--request-timeout nil
                                (lambda ()
                                  (unless (process-get client :queued)
                                    (emacs-os-mcp-http--close client))))))))

(defun emacs-os-mcp-http--sentinel (proc _event)
  "Clean up client PROC when it closes."
  (unless (process-live-p proc)
    (when-let* ((timer (process-get proc :timer))) (cancel-timer timer))
    (process-put proc :data nil)
    (process-put proc :parts nil)))

(defun emacs-os-mcp-http--hang-up (_server client _message)
  "Close CLIENT at once: it reached a listener that only holds its port."
  (when (processp client) (delete-process client)))

(defun emacs-os-mcp-http-listen (port &optional hold)
  "Also listen on 127.0.0.1:PORT (0 picks a free port).
With HOLD, only hold the port: every connection is closed unread.
Return the listening process; `process-contact' with :service gives
the port.  Signal `file-error' if the port is taken."
  (let ((proc (make-network-process
               :name "emacs-os-mcp"
               :server emacs-os-mcp-http--max-connections
               :host "127.0.0.1"
               :service port
               :family 'ipv4
               :coding 'binary
               :noquery t
               :filter (if hold #'ignore #'emacs-os-mcp-http--filter)
               :sentinel (if hold #'ignore #'emacs-os-mcp-http--sentinel)
               :log (if hold #'emacs-os-mcp-http--hang-up
                      #'emacs-os-mcp-http--accept))))
    (setq emacs-os-mcp-http--servers
          (append emacs-os-mcp-http--servers (list proc)))
    proc))

(defun emacs-os-mcp-http--socket-p (file)
  "Return non-nil if FILE is a unix socket."
  (when-let* ((attrs (file-attributes file)))
    (string-prefix-p "s" (file-attribute-modes attrs))))

(defun emacs-os-mcp-http--socket-answers-p (file)
  "Return non-nil if a process accepts connections on the socket FILE."
  (condition-case nil
      (let ((probe (make-network-process :name "emacs-os-mcp-probe" :family 'local
                                         :service file :coding 'binary :noquery t)))
        (delete-process probe)
        t)
    (error nil)))

(defun emacs-os-mcp-http--private-directory (dir)
  "Make DIR if it is missing; signal an error unless only you can enter it."
  (unless (file-directory-p dir)
    (with-file-modes #o700 (make-directory dir t)))
  (let ((attrs (file-attributes dir 'integer)))
    (unless (and attrs
                 (eql (file-attribute-user-id attrs) (user-uid))
                 (zerop (logand (file-modes dir) #o077)))
      (error "The socket's directory %s must be yours and mode 700 (chmod 700 it)"
             dir))))

(defun emacs-os-mcp-http-listen-local (file &optional token take)
  "Also listen on the unix socket FILE, where no token is asked for.
With TOKEN non-nil, the bearer token is asked for there as on a port.
The file's permissions are the check: FILE gets mode 600, in a
directory that is yours with mode 700 (made if missing).  A socket
left there by a dead Emacs is replaced, and with TAKE a live one too
\(the caller holds what makes the name its own).  Signal an error if
the directory is open to others, if FILE's name is too long for a
socket, if FILE is something other than a socket, or if a live
process answers on it.  Return the listening process."
  (let ((file (expand-file-name file)))
    (when (> (string-bytes file) emacs-os-mcp-http--max-socket-name)
      (error "Socket name too long (%d bytes, at most %d): %s"
             (string-bytes file) emacs-os-mcp-http--max-socket-name file))
    (emacs-os-mcp-http--private-directory (file-name-directory file))
    (when (file-attributes file)
      (cond ((not (emacs-os-mcp-http--socket-p file))
             (error "Not a socket, so not replaced: %s" file))
            ((and (not take) (emacs-os-mcp-http--socket-answers-p file))
             (error "Another process already answers on %s" file))
            (t (delete-file file))))
    (let ((proc (with-file-modes #o600
                  (make-network-process
                   :name "emacs-os-mcp"
                   ;; The queue of connections not yet accepted (the
                   ;; backlog; Emacs's default is 5) holds a burst up to
                   ;; the cap: a connect that does not wait is refused
                   ;; at once when the queue is full.
                   :server emacs-os-mcp-http--max-connections
                   :family 'local
                   :service file
                   :coding 'binary
                   :noquery t
                   :filter #'emacs-os-mcp-http--filter
                   :sentinel #'emacs-os-mcp-http--sentinel
                   :log #'emacs-os-mcp-http--accept))))
      (process-put proc :emacs-os-mcp-file file)
      (unless token (process-put proc :emacs-os-mcp-local t))
      (set-file-modes file #o600)
      (setq emacs-os-mcp-http--servers
            (append emacs-os-mcp-http--servers (list proc)))
      ;; Emacs does not remove a socket's file when it exits.
      (add-hook 'kill-emacs-hook #'emacs-os-mcp-http-stop)
      proc)))

(defun emacs-os-mcp-http-unlisten (proc)
  "Stop the listener PROC; connections it accepted are left alone.
A unix socket's file is removed with it."
  (setq emacs-os-mcp-http--servers (delq proc emacs-os-mcp-http--servers))
  (let ((file (process-get proc :emacs-os-mcp-file))
        (live (process-live-p proc)))
    (when live (delete-process proc))
    ;; Only while it was ours: a dead listener's name may be another's now.
    (when (and file live) (ignore-errors (delete-file file)))))

(defun emacs-os-mcp-http-start (port token)
  "Listen on 127.0.0.1:PORT only, requiring bearer TOKEN.
PORT 0 picks a free port.  Return the port."
  (emacs-os-mcp-http-stop)
  (setq emacs-os-mcp-http--token token)
  (process-contact (emacs-os-mcp-http-listen port) :service))

(defun emacs-os-mcp-http-start-local (file)
  "Listen on the unix socket FILE only: no TCP port and no token.
See `emacs-os-mcp-http-listen-local'.  Return FILE, expanded."
  (emacs-os-mcp-http-stop)
  (setq emacs-os-mcp-http--token nil)
  (process-get (emacs-os-mcp-http-listen-local file) :emacs-os-mcp-file))

(defun emacs-os-mcp-http-stop ()
  "Stop every listener and drop pending requests."
  (remove-hook 'kill-emacs-hook #'emacs-os-mcp-http-stop)
  (mapc #'emacs-os-mcp-http-unlisten emacs-os-mcp-http--servers)
  (dolist (p (process-list))
    (when (emacs-os-mcp-http--client-p p)
      (emacs-os-mcp-http--close p)))
  (setq emacs-os-mcp-http--servers nil
        emacs-os-mcp-http--queue nil
        emacs-os-mcp-http--scheduled nil))

(defun emacs-os-mcp-http-running-p ()
  "Return non-nil if the server is listening."
  (cl-some #'process-live-p emacs-os-mcp-http--servers))

;;; Client: forwarding a request to another instance

(defun emacs-os-mcp-http--parse-response (data)
  "Parse the complete HTTP response DATA into (STATUS . BODY), or nil."
  (when-let* ((head-end (string-search "\r\n\r\n" data))
              (head (substring data 0 head-end))
              ((string-match "\\`HTTP/1\\.[01] \\([0-9]\\{3\\}\\)" head)))
    (let ((status (string-to-number (match-string 1 head)))
          (body (substring data (+ head-end 4))))
      (if (string-match "^[Cc]ontent-[Ll]ength:[ \t]*\\([0-9]+\\)" head)
          (let ((len (string-to-number (match-string 1 head))))
            (and (>= (length body) len) (cons status (substring body 0 len))))
        (cons status body)))))

(defun emacs-os-mcp-http-post (port token body callback &optional timeout)
  "POST BODY (UTF-8 bytes) to http://127.0.0.1:PORT/mcp without blocking.
PORT may instead be the file name of a unix socket to post to.  Send
bearer TOKEN unless it is nil.  Call CALLBACK once, from a sentinel or
timer, with (STATUS RESPONSE-BODY) on an answer, or (nil REASON) on
failure: REASON is `refused' when nothing listens there, `timeout'
after TIMEOUT seconds (default 57), or a string."
  (let* ((done nil) (proc nil) (timer nil)
         (finish
          (lambda (status data)
            (unless done
              (setq done t)
              (when timer (cancel-timer timer))
              (when (processp proc)
                (process-put proc :parts nil)
                (when (process-live-p proc) (delete-process proc)))
              (let ((debug-on-error nil))
                (condition-case err
                    (funcall callback status data)
                  (error (message "emacs-os-mcp: forward callback failed: %s"
                                  (error-message-string err))))))))
         (request
          (concat "POST /mcp HTTP/1.1\r\n"
                  (if (stringp port)
                      "Host: localhost\r\n"
                    (format "Host: 127.0.0.1:%d\r\n" port))
                  (if token (format "Authorization: Bearer %s\r\n" token) "")
                  "Content-Type: application/json\r\n"
                  "Accept: application/json, text/event-stream\r\n"
                  (format "Content-Length: %d\r\n" (string-bytes body))
                  "Connection: close\r\n\r\n"
                  body)))
    (condition-case err
        (setq proc
              (apply
               #'make-network-process
               :name "emacs-os-mcp-forward"
               :coding 'binary :nowait t :noquery t
               :filter
               (lambda (p chunk)
                 (process-put p :parts (cons chunk (process-get p :parts)))
                 (when (> (cl-incf (process-get p :len) (length chunk))
                          emacs-os-mcp-http--max-response)
                   (funcall finish nil "Response too large")))
               :sentinel
               (lambda (p event)
                 (cond
                  ((string-prefix-p "open" event)
                   ;; No EOF after the request: the server would take a
                   ;; half-close for a client that hung up.
                   (condition-case nil (process-send-string p request) (error nil)))
                  ((eq (process-status p) 'failed) (funcall finish nil 'refused))
                  ((not (process-live-p p))
                   (let ((parsed (emacs-os-mcp-http--parse-response
                                  (apply #'concat (reverse (process-get p :parts))))))
                     (if parsed
                         (funcall finish (car parsed) (cdr parsed))
                       (funcall finish nil (format "Connection closed without a \
complete answer (%s)" (string-trim event))))))))
               (if (stringp port)
                   (list :family 'local :service (expand-file-name port))
                 (list :host "127.0.0.1" :service port :family 'ipv4))))
      (error (funcall finish nil (if (string-match-p "refused\\|No such file"
                                                     (error-message-string err))
                                     'refused
                                   (error-message-string err)))))
    ;; A unix socket nobody listens on fails at once, with no sentinel call.
    (when (and (processp proc) (not done) (eq (process-status proc) 'failed))
      (funcall finish nil 'refused))
    (when (processp proc)
      (process-put proc :len 0)
      (unless done
        (setq timer (run-at-time (or timeout 57) nil
                                 (lambda () (funcall finish nil 'timeout))))))
    proc))

(provide 'emacs-os-mcp-http)
;;; emacs-os-mcp-http.el ends here
