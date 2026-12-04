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
;; Streamable HTTP transport (JSON responses, no SSE):
;;
;; - binds 127.0.0.1 only; requires "Authorization: Bearer TOKEN";
;;   refuses any request that carries an Origin header (browsers, DNS
;;   rebinding) and any Host that is not loopback;
;; - reads bodies by Content-Length (or chunked), however they arrive;
;; - the process filter only parses and queues; requests run one at a
;;   time from a timer, outside the filter, so a tool can be quit with
;;   C-g and a tool that waits on Emacs answers later on the same
;;   connection;
;; - POST /mcp → JSON (or 202 for notifications); GET, DELETE → 405;
;;   errors are 4xx with a JSON-RPC body, never 5xx (Claude Code treats
;;   a 5xx during its protocol probe as a connection failure).

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'emacs-os-mcp-protocol)

(defvar emacs-os-mcp-http--server nil "The listening network process.")
(defvar emacs-os-mcp-http--queue nil "Pending (PROC . BODY) requests, oldest first.")
(defvar emacs-os-mcp-http--busy nil "Non-nil while a request is running.")
(defvar emacs-os-mcp-http--token nil "The bearer token clients must send.")
(defvar emacs-os-mcp-http--port nil "The port the server listens on.")

(defconst emacs-os-mcp-http--max-body (* 64 1024 1024)
  "Largest request body accepted, in bytes.")

;;; Responses

(defun emacs-os-mcp-http--send (proc status &optional body headers)
  "Send an HTTP response with STATUS and BODY (bytes) to PROC, then close.
HEADERS is an alist of extra headers."
  (when (process-live-p proc)
    (condition-case nil
        (progn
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
          (process-send-eof proc))
      (error nil))
    (run-at-time 1 nil (lambda () (when (process-live-p proc) (delete-process proc))))))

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
  "Decode chunked DATA; return (BODY . REST) or nil if incomplete."
  (let ((pos 0) (body nil) (done nil) (bad nil))
    (while (and (not done) (not bad))
      (let ((eol (string-search "\r\n" data pos)))
        (if (not eol)
            (setq bad 'incomplete)
          (let ((size (string-to-number
                       (car (split-string (substring data pos eol) ";")) 16)))
            (if (zerop size)
                ;; Last chunk: "0\r\n", optional trailers, then "\r\n".
                (if-let* ((end (string-search "\r\n\r\n" data eol)))
                    (setq done (+ end 4))
                  (setq bad 'incomplete))
              (if (< (length data) (+ eol 2 size 2))
                  (setq bad 'incomplete)
                (push (substring data (+ eol 2) (+ eol 2 size)) body)
                (setq pos (+ eol 2 size 2))))))))
    (when done
      (cons (apply #'concat (nreverse body)) (substring data done)))))

(defun emacs-os-mcp-http--filter (proc chunk)
  "Accumulate CHUNK from client PROC and handle complete requests."
  (let ((data (concat (or (process-get proc :data) "") chunk)))
    (process-put proc :data data)
    (when-let* ((head-end (string-search "\r\n\r\n" data)))
      (let ((parsed (emacs-os-mcp-http--parse-head (substring data 0 head-end)))
            (rest (substring data (+ head-end 4))))
        (if (not parsed)
            (emacs-os-mcp-http--send-error
             proc "400 Bad Request" emacs-os-mcp-protocol-error-invalid-request
             "Malformed HTTP request")
          (pcase-let* ((`(,method ,path ,headers) parsed)
                       (chunked (string-match-p
                                 "chunked" (or (emacs-os-mcp-http--header
                                                headers "transfer-encoding")
                                               "")))
                       (length (string-to-number
                                (or (emacs-os-mcp-http--header headers "content-length")
                                    "0"))))
            (cond
             ((> length emacs-os-mcp-http--max-body)
              (emacs-os-mcp-http--send-error
               proc "413 Content Too Large"
               emacs-os-mcp-protocol-error-invalid-request "Body too large"))
             (chunked
              (when-let* ((decoded (emacs-os-mcp-http--dechunk rest)))
                (process-put proc :data nil)
                (emacs-os-mcp-http--route proc method path headers (car decoded))))
             ((>= (length rest) length)
              (process-put proc :data nil)
              (emacs-os-mcp-http--route
               proc method path headers (substring rest 0 length))))))))))

;;; Routing and checks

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

(defun emacs-os-mcp-http--route (proc method path headers body)
  "Answer the request METHOD PATH with HEADERS and BODY from PROC."
  (cond
   ((emacs-os-mcp-http--header headers "origin")
    (emacs-os-mcp-http--send-error
     proc "403 Forbidden" emacs-os-mcp-protocol-error-invalid-request
     "Requests with an Origin header are refused"))
   ((not (emacs-os-mcp-http--host-ok-p headers))
    (emacs-os-mcp-http--send-error
     proc "403 Forbidden" emacs-os-mcp-protocol-error-invalid-request
     "Host must be loopback"))
   ((not (string-match-p "\\`/mcp/?\\(\\?.*\\)?\\'" path))
    (emacs-os-mcp-http--send-error
     proc "404 Not Found" emacs-os-mcp-protocol-error-invalid-request
     "Not found; the MCP endpoint is /mcp"))
   ((not (emacs-os-mcp-http--token-ok-p headers))
    (emacs-os-mcp-http--send
     proc "401 Unauthorized"
     (emacs-os-mcp-protocol--error nil emacs-os-mcp-protocol-error-invalid-request
                                   "Missing or wrong bearer token")
     '(("WWW-Authenticate" . "Bearer"))))
   ((not (equal method "POST"))
    (emacs-os-mcp-http--send-error
     proc "405 Method Not Allowed" emacs-os-mcp-protocol-error-invalid-request
     "Only POST is supported")
    nil)
   (t
    (setq emacs-os-mcp-http--queue
          (append emacs-os-mcp-http--queue (list (cons proc body))))
    (emacs-os-mcp-http--kick))))

;;; Execution

(defun emacs-os-mcp-http--kick ()
  "Run the next queued request from a timer, if none is running."
  (when (and emacs-os-mcp-http--queue (not emacs-os-mcp-http--busy))
    (setq emacs-os-mcp-http--busy t)
    (run-at-time 0 nil #'emacs-os-mcp-http--run-next)))

(defun emacs-os-mcp-http--run-next ()
  "Run the oldest queued request."
  (let ((item (pop emacs-os-mcp-http--queue)))
    (unwind-protect
        (when item
          (let* ((proc (car item))
                 (reply
                  (condition-case err
                      (with-local-quit
                        (emacs-os-mcp-protocol-process
                         (cdr item)
                         (lambda (json)
                           (emacs-os-mcp-http--send proc "200 OK" json))))
                    (error (emacs-os-mcp-protocol--error
                            nil emacs-os-mcp-protocol-error-internal
                            (format "Internal error: %s" (error-message-string err)))))))
            ;; nil means deferred: the tool answers later on this connection.
            (cond ((stringp reply) (emacs-os-mcp-http--send proc "200 OK" reply))
                  ((eq reply 'notification)
                   (emacs-os-mcp-http--send proc "202 Accepted")))))
      (setq emacs-os-mcp-http--busy nil)
      (emacs-os-mcp-http--kick))))

;;; Server lifecycle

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
         :sentinel #'ignore
         :log (lambda (_server client _message)
                (set-process-query-on-exit-flag client nil)))
        emacs-os-mcp-http--port
        (process-contact emacs-os-mcp-http--server :service)))

(defun emacs-os-mcp-http-stop ()
  "Stop listening and drop pending requests."
  (when (process-live-p emacs-os-mcp-http--server)
    (delete-process emacs-os-mcp-http--server))
  (dolist (p (process-list))
    (when (and (eq (process-type p) 'network)
               (string-prefix-p "emacs-os-mcp <" (process-name p)))
      (delete-process p)))
  (setq emacs-os-mcp-http--server nil
        emacs-os-mcp-http--queue nil
        emacs-os-mcp-http--busy nil))

(defun emacs-os-mcp-http-running-p ()
  "Return non-nil if the server is listening."
  (process-live-p emacs-os-mcp-http--server))

(provide 'emacs-os-mcp-http)
;;; emacs-os-mcp-http.el ends here
