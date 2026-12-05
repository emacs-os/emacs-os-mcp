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

(defvar emacs-os-mcp-http--server nil "The listening network process.")
(defvar emacs-os-mcp-http--queue nil "Pending (PROC ID . BODY) requests, oldest first.")
(defvar emacs-os-mcp-http--running nil
  "Recursion depths at which requests are running, innermost first.
A request may start while another is blocked in a nested command loop
\(say, a synchronous eval waiting in a prompt), so the minibuffer tool
can still answer that prompt.")
(defvar emacs-os-mcp-http--scheduled nil "Non-nil while a run is scheduled.")
(defvar emacs-os-mcp-http--token nil "The bearer token clients must send.")
(defvar emacs-os-mcp-http--port nil "The port the server listens on.")

(defconst emacs-os-mcp-http--max-head (* 64 1024) "Largest request head, in bytes.")
(defconst emacs-os-mcp-http--max-body (* 16 1024 1024) "Largest request body, in bytes.")
(defconst emacs-os-mcp-http--max-connections 32 "Most client connections at once.")
(defconst emacs-os-mcp-http--request-timeout 10
  "Seconds a client has to send a complete request.")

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
     ((not (emacs-os-mcp-http--token-ok-p headers))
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
    (let* ((json-object-type 'alist) (json-key-type 'symbol)
           (msg (json-read-from-string (decode-coding-string body 'utf-8 t))))
      (cons (alist-get 'id msg) (alist-get 'method msg)))))

(defun emacs-os-mcp-http--enqueue (proc body)
  "Queue BODY from PROC, or handle a cancellation right away."
  (process-put proc :parts nil)
  (process-put proc :queued t)
  (when-let* ((timer (process-get proc :timer))) (cancel-timer timer))
  (let ((info (emacs-os-mcp-http--request-id body)))
    (if (equal (cdr info) "notifications/cancelled")
        (let ((target (ignore-errors
                        (let ((json-object-type 'alist) (json-key-type 'symbol))
                          (alist-get 'requestId
                                     (alist-get 'params
                                                (json-read-from-string
                                                 (decode-coding-string body 'utf-8 t))))))))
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

(defun emacs-os-mcp-http--accept (_server client _message)
  "Set up a newly accepted CLIENT connection."
  (when (processp client)
    (set-process-query-on-exit-flag client nil)
    (if (> (cl-count-if (lambda (p) (and (eq (process-type p) 'network)
                                         (process-live-p p)
                                         (string-prefix-p "emacs-os-mcp <" (process-name p))))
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

(defun emacs-os-mcp-http-start (port token)
  "Listen on 127.0.0.1:PORT, requiring bearer TOKEN.  Return the port."
  (emacs-os-mcp-http-stop)
  (setq emacs-os-mcp-http--token token
        emacs-os-mcp-http--server
        (make-network-process
         :name "emacs-os-mcp"
         :server t
         :host "127.0.0.1"
         :service port
         :family 'ipv4
         :coding 'binary
         :noquery t
         :filter #'emacs-os-mcp-http--filter
         :sentinel #'emacs-os-mcp-http--sentinel
         :log #'emacs-os-mcp-http--accept)
        emacs-os-mcp-http--port
        (process-contact emacs-os-mcp-http--server :service)))

(defun emacs-os-mcp-http-stop ()
  "Stop listening and drop pending requests."
  (when (process-live-p emacs-os-mcp-http--server)
    (delete-process emacs-os-mcp-http--server))
  (dolist (p (process-list))
    (when (and (eq (process-type p) 'network)
               (string-prefix-p "emacs-os-mcp <" (process-name p)))
      (emacs-os-mcp-http--close p)))
  (setq emacs-os-mcp-http--server nil
        emacs-os-mcp-http--queue nil
        emacs-os-mcp-http--scheduled nil))

(defun emacs-os-mcp-http-running-p ()
  "Return non-nil if the server is listening."
  (process-live-p emacs-os-mcp-http--server))

(provide 'emacs-os-mcp-http)
;;; emacs-os-mcp-http.el ends here
