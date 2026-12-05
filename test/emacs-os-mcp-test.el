;;; emacs-os-mcp-test.el --- ERT tests for emacs-os-mcp -*- lexical-binding: t; -*-

;;; Commentary:

;; Contracts of the multi-Emacs registry: unique names, registry files
;; and stale cleanup, the central `emacs' argument, forwarding, and
;; front-door failover.  Every test uses a temporary registry directory,
;; a temporary token file and a free front-door port; it never touches
;; port 8731 or the real registry.  The only processes it starts are
;; `sleep' and `true' children it owns, plus local network processes.
;;
;; Run with: make ert

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'emacs-os-mcp)

;;; Helpers

(defun eomcp-test--free-port ()
  "Return a TCP port on 127.0.0.1 that was free a moment ago."
  (let* ((p (make-network-process :name "eomcp-test-port" :server t :host "127.0.0.1"
                                  :service 0 :family 'ipv4 :noquery t))
         (port (process-contact p :service)))
    (delete-process p)
    port))

(defun eomcp-test--hold-port (port)
  "Listen on PORT with a listener that never answers; return it."
  (make-network-process :name "eomcp-test-hold" :server t :host "127.0.0.1"
                        :service port :family 'ipv4 :noquery t))

(defun eomcp-test--wait-until (pred &optional seconds)
  "Process input until PRED returns non-nil or SECONDS (default 10) pass."
  (let ((deadline (+ (float-time) (or seconds 10))))
    (while (and (not (funcall pred)) (< (float-time) deadline))
      (accept-process-output nil 0.05))
    (funcall pred)))

(defun eomcp-test--dead-pid ()
  "Return the pid of a child process that has already exited."
  (let ((proc (make-process :name "eomcp-test-true" :command '("true") :noquery t)))
    (eomcp-test--wait-until (lambda () (not (process-live-p proc))))
    (process-id proc)))

(defun eomcp-test--live-child ()
  "Start and return a `sleep' child; its pid stands for another Emacs."
  (make-process :name "eomcp-test-sleep" :command '("sleep" "60") :noquery t))

(defun eomcp-test--entry (name pid port &optional started)
  "Return a registry entry for NAME with PID, PORT and STARTED."
  `((name . ,name) (pid . ,pid) (port . ,port) (door . 0) (front . :json-false)
    (started . ,(or started (float-time))) (emacs_version . ,emacs-version)))

(defun eomcp-test--plant (name pid port &optional started)
  "Write a registry file for instance NAME as another Emacs would."
  (emacs-os-mcp-registry--write (emacs-os-mcp-registry--file name)
                                (eomcp-test--entry name pid port started)))

(defun eomcp-test--echo (text)
  "Return TEXT, and whether it was asked over HTTP.

MCP Parameters:
  text - what to return"
  (concat "echo: " text (and emacs-os-mcp-http--running " (over http)")))

(defun eomcp-test--noargs ()
  "Return the name of the Emacs that ran this."
  (format "ran in %s" emacs-os-mcp-registry--name))

(defun eomcp-test--register-tools ()
  "Register the test tools only."
  (emacs-os-mcp-protocol-clear-tools)
  (emacs-os-mcp-protocol-register-tool #'eomcp-test--echo :id "echo" :description "Echo.")
  (emacs-os-mcp-protocol-register-tool #'eomcp-test--noargs :id "noargs" :description "No args.")
  (emacs-os-mcp-registry-register))

(defmacro eomcp-test--with-instance (spec &rest body)
  "Run BODY with a private registry, token and front-door port.
SPEC is (DOOR-VAR); DOOR-VAR is bound to the free front-door port.
Everything is cleaned up after."
  (declare (indent 1))
  (let ((door (car spec)) (tmp (make-symbol "tmp")))
    `(let* ((,tmp (make-temp-file "eomcp-test" t))
            (emacs-os-mcp-registry-directory (expand-file-name "registry" ,tmp))
            (emacs-os-mcp-token-file (expand-file-name "token" ,tmp))
            (emacs-os-mcp-instance-name nil)
            (emacs-os-mcp-failover-seconds 3600)
            (emacs-os-mcp-protocol-result-filter nil)
            (,door (eomcp-test--free-port))
            (emacs-os-mcp-port ,door))
       (unwind-protect
           (progn
             (eomcp-test--register-tools)
             (setq emacs-os-mcp-registry--dir (emacs-os-mcp-registry-directory ,door))
             ,@body)
         (emacs-os-mcp-registry-stop)
         (setq emacs-os-mcp-registry--dir nil)
         (emacs-os-mcp-protocol-clear-tools)
         (delete-directory ,tmp t)))))

(defun eomcp-test--start (door &optional name)
  "Start this Emacs as an instance wanting NAME behind DOOR."
  (emacs-os-mcp-registry-start name door (emacs-os-mcp-token)
                               (emacs-os-mcp-registry-directory door)))

(defun eomcp-test--call (tool args)
  "Call TOOL with ARGS through the protocol; return the parsed response.
Deferred answers are waited for."
  (let* ((got nil)
         (reply (emacs-os-mcp-protocol-process
                 (emacs-os-mcp-protocol--encode
                  `((jsonrpc . "2.0") (id . 7) (method . "tools/call")
                    (params . ((name . ,tool) (arguments . ,args)))))
                 (lambda (json) (setq got json)))))
    (when (eq reply 'deferred)
      (eomcp-test--wait-until (lambda () got) 15)
      (setq reply got))
    (should (stringp reply))
    (emacs-os-mcp-protocol-parse reply)))

(defun eomcp-test--texts (response)
  "Return the text blocks of tool RESPONSE joined by newlines."
  (mapconcat (lambda (c) (alist-get 'text c))
             (alist-get 'content (alist-get 'result response)) "\n"))

(defun eomcp-test--error-p (response)
  "Return non-nil if RESPONSE is a tool result with isError."
  (eq (alist-get 'isError (alist-get 'result response)) t))

;;; Naming

(ert-deftest eomcp-names-first-is-main-then-unique ()
  "The first Emacs is \"main\"; later ones get a free name, never a taken one."
  (eomcp-test--with-instance (door)
    (let ((other (eomcp-test--live-child)))
      (unwind-protect
          (progn
            (eomcp-test--start door)
            (should (equal emacs-os-mcp-registry--name "main"))
            (emacs-os-mcp-registry-stop)
            ;; Another live Emacs is "main": we must not take it.
            (eomcp-test--plant "main" (process-id other) 1)
            (eomcp-test--start door)
            (should (equal emacs-os-mcp-registry--name "emacs2"))
            (emacs-os-mcp-registry-stop)
            ;; An explicit name that is taken gets a number.
            (eomcp-test--plant "mail" (process-id other) 1)
            (eomcp-test--start door "mail")
            (should (equal emacs-os-mcp-registry--name "mail2"))
            (should (equal (alist-get 'pid (emacs-os-mcp-registry--read
                                            (emacs-os-mcp-registry--file "mail")))
                           (process-id other))))
        (delete-process other)))))

(ert-deftest eomcp-names-stale-holder-is-replaced ()
  "A name held by a dead Emacs is free again."
  (eomcp-test--with-instance (door)
    (eomcp-test--plant "main" (eomcp-test--dead-pid) 1)
    (eomcp-test--start door)
    (should (equal emacs-os-mcp-registry--name "main"))
    (should (eql (alist-get 'pid (emacs-os-mcp-registry--read
                                  (emacs-os-mcp-registry--file "main")))
                 (emacs-pid)))))

(ert-deftest eomcp-names-rename ()
  "Renaming moves the registry file and refuses taken or invalid names."
  (eomcp-test--with-instance (door)
    (let ((other (eomcp-test--live-child)))
      (unwind-protect
          (progn
            (eomcp-test--start door)
            (eomcp-test--plant "mail" (process-id other) 1)
            (should-error (emacs-os-mcp-registry-rename "mail") :type 'user-error)
            (should-error (emacs-os-mcp-registry-rename "../x") :type 'user-error)
            (should (equal emacs-os-mcp-registry--name "main"))
            (emacs-os-mcp-registry-rename "org")
            (should (equal emacs-os-mcp-registry--name "org"))
            (should-not (file-exists-p (emacs-os-mcp-registry--file "main")))
            (should (eql (alist-get 'pid (emacs-os-mcp-registry--read
                                          (emacs-os-mcp-registry--file "org")))
                         (emacs-pid))))
        (delete-process other)))))

(ert-deftest eomcp-names-follow-the-variable ()
  "Setting `emacs-os-mcp-instance-name' after start renames on the next tick."
  (eomcp-test--with-instance (door)
    (eomcp-test--start door)
    (should (equal emacs-os-mcp-registry--name "main"))
    (setq emacs-os-mcp-instance-name "mail")
    (emacs-os-mcp-registry--tick)
    (should (equal emacs-os-mcp-registry--name "mail"))
    (should (file-exists-p (emacs-os-mcp-registry--file "mail")))))

;;; Registry files

(ert-deftest eomcp-registry-file-is-private-and-removed-on-stop ()
  "Each instance has a 0600 file in a 0700 directory, gone after stop."
  (eomcp-test--with-instance (door)
    (eomcp-test--start door)
    (let* ((file (emacs-os-mcp-registry--file "main"))
           (entry (emacs-os-mcp-registry--read file)))
      (should (= (file-modes file) #o600))
      (should (= (file-modes emacs-os-mcp-registry--dir) #o700))
      (dolist (key '(name pid port door front started emacs_version directory buffer frame))
        (should (assq key entry)))
      (should (eql (alist-get 'port entry) emacs-os-mcp-registry--port))
      (should (eql (alist-get 'door entry) door))
      (should (eq (alist-get 'front entry) t))
      (should (memq #'emacs-os-mcp-registry--remove-own kill-emacs-hook))
      (emacs-os-mcp-registry-stop)
      (should-not (file-exists-p file))
      (should-not (memq #'emacs-os-mcp-registry--remove-own kill-emacs-hook)))))

(ert-deftest eomcp-registry-stale-files-are-deleted ()
  "Listing drops dead pids, reused pids and old garbage, keeps the living."
  (eomcp-test--with-instance (door)
    (let ((other (eomcp-test--live-child)))
      (unwind-protect
          (progn
            (eomcp-test--start door)
            (eomcp-test--plant "dead" (eomcp-test--dead-pid) 1)
            ;; Our pid, but written long before this process started.
            (eomcp-test--plant "reused" (emacs-pid) 1 1.0)
            (eomcp-test--plant "alive" (process-id other) 1)
            (let ((junk (expand-file-name "junk.json" emacs-os-mcp-registry--dir)))
              (write-region "{not json" nil junk nil 'silent)
              (set-file-times junk (time-subtract nil 60)))
            (should (equal (mapcar (lambda (e) (alist-get 'name e))
                                   (emacs-os-mcp-registry-instances))
                           '("main" "alive")))
            (should (equal (sort (directory-files emacs-os-mcp-registry--dir nil "\\.json\\'")
                                 #'string<)
                           '("alive.json" "main.json"))))
        (delete-process other)))))

;;; The emacs argument

(ert-deftest eomcp-emacs-argument-is-added-to-every-tool ()
  "With routing on, every tool's schema has an optional `emacs' string."
  (eomcp-test--with-instance (door)
    (let ((list-tools
           (lambda ()
             (append (alist-get 'tools (alist-get 'result
                                                  (emacs-os-mcp-protocol-parse
                                                   (emacs-os-mcp-protocol--tools-list 1))))
                     nil))))
      (should-not (cl-some (lambda (tool)
                             (assq 'emacs (alist-get 'properties (alist-get 'inputSchema tool))))
                           (funcall list-tools)))
      (eomcp-test--start door)
      (dolist (tool (funcall list-tools))
        (let ((schema (alist-get 'inputSchema tool)))
          (should (equal (alist-get 'type (alist-get 'emacs (alist-get 'properties schema)))
                         "string"))
          (should-not (seq-contains-p (alist-get 'required schema) "emacs")))))))

(ert-deftest eomcp-emacs-argument-naming-this-instance-runs-here ()
  "`emacs' naming this Emacs runs the tool here; the tool never sees it."
  (eomcp-test--with-instance (door)
    (eomcp-test--start door)
    (let ((r (eomcp-test--call "echo" '((text . "hi") (emacs . "main")))))
      (should-not (eomcp-test--error-p r))
      (should (equal (eomcp-test--texts r) "echo: hi")))
    (should (equal (eomcp-test--texts (eomcp-test--call "noargs" '((emacs . "main"))))
                   "ran in main"))
    (should (eomcp-test--error-p (eomcp-test--call "noargs" '((emacs . 3)))))))

;;; Forwarding

(ert-deftest eomcp-forward-relays-the-other-instance-answer ()
  "A call for another instance goes over HTTP and comes back unchanged."
  (eomcp-test--with-instance (door)
    (eomcp-test--start door)
    ;; "other" is this same Emacs behind its own port, so the call makes
    ;; the full trip: protocol -> HTTP client -> HTTP server -> tool.
    (eomcp-test--plant "other" (emacs-pid) emacs-os-mcp-registry--port)
    (let ((filtered 0))
      (setq emacs-os-mcp-protocol-result-filter
            (lambda (result)
              (cl-incf filtered)
              (plist-put result :content
                         (append (plist-get result :content)
                                 (list (emacs-os-mcp-protocol-text "[events]"))))))
      (let ((r (eomcp-test--call "echo" '((text . "far") (emacs . "other")))))
        (should (eql (alist-get 'id r) 7))
        (should-not (eomcp-test--error-p r))
        ;; The target's events, once: the front door adds nothing.
        (should (equal (eomcp-test--texts r) "echo: far (over http)\n[events]"))
        (should (= filtered 1))))
    ;; A tool the target lacks: its JSON-RPC error is relayed.
    (let ((r (eomcp-test--call "nope" '((emacs . "other")))))
      (should (string-match-p "Unknown tool" (alist-get 'message (alist-get 'error r)))))))

(ert-deftest eomcp-forward-to-unknown-or-dead-instance-fails-clearly ()
  "Unknown, dead and unreachable instances give isError listing the living."
  (eomcp-test--with-instance (door)
    (eomcp-test--start door)
    (let ((r (eomcp-test--call "echo" '((text . "x") (emacs . "nobody")))))
      (should (eomcp-test--error-p r))
      (should (string-match-p "No live Emacs is called \"nobody\"" (eomcp-test--texts r)))
      (should (string-match-p "main (default, front door)" (eomcp-test--texts r))))
    (eomcp-test--plant "dead" (eomcp-test--dead-pid) emacs-os-mcp-registry--port)
    (let ((r (eomcp-test--call "echo" '((text . "x") (emacs . "dead")))))
      (should (eomcp-test--error-p r))
      (should (string-match-p "No live Emacs" (eomcp-test--texts r)))
      (should-not (file-exists-p (emacs-os-mcp-registry--file "dead"))))
    ;; Alive pid, but nothing listens on its port: stale too.
    (eomcp-test--plant "deaf" (emacs-pid) (eomcp-test--free-port))
    (let ((r (eomcp-test--call "echo" '((text . "x") (emacs . "deaf")))))
      (should (eomcp-test--error-p r))
      (should (string-match-p "\"deaf\" is gone" (eomcp-test--texts r)))
      (should-not (file-exists-p (emacs-os-mcp-registry--file "deaf"))))))

(ert-deftest eomcp-forward-times-out-without-blocking ()
  "An instance that never answers gives isError after the timeout."
  (eomcp-test--with-instance (door)
    (eomcp-test--start door)
    (let* ((mute (eomcp-test--hold-port 0))
           (emacs-os-mcp-registry-forward-timeout 1))
      (unwind-protect
          (progn
            (eomcp-test--plant "mute" (emacs-pid) (process-contact mute :service))
            (let ((r (eomcp-test--call "echo" '((text . "x") (emacs . "mute")))))
              (should (eomcp-test--error-p r))
              (should (string-match-p "did not answer" (eomcp-test--texts r)))))
        (delete-process mute)))))

;;; Front door and failover

(ert-deftest eomcp-failover-takes-the-free-front-door ()
  "A second instance starts quietly and takes the port when it frees."
  (eomcp-test--with-instance (door)
    (let ((front (eomcp-test--hold-port door)))
      (unwind-protect
          (progn
            (should-not (eomcp-test--start door))
            (should-not (emacs-os-mcp-registry-front-p))
            (should (eq (alist-get 'front (emacs-os-mcp-registry--read
                                           (emacs-os-mcp-registry--file "main")))
                        :json-false))
            (emacs-os-mcp-registry--tick)
            (should-not (emacs-os-mcp-registry-front-p))
            ;; The front door goes away.
            (delete-process front)
            (emacs-os-mcp-registry--tick)
            (should (emacs-os-mcp-registry-front-p))
            (should (eq (alist-get 'front (emacs-os-mcp-registry--read
                                           (emacs-os-mcp-registry--file "main")))
                        t))
            ;; Nobody else can bind it now, and it answers MCP.
            (should-error (eomcp-test--hold-port door) :type 'file-error)
            (let (status)
              (emacs-os-mcp-http-post
               door (emacs-os-mcp-token)
               "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"tools/list\"}"
               (lambda (s _body) (setq status s)) 5)
              (eomcp-test--wait-until (lambda () status))
              (should (eql status 200))))
        (when (process-live-p front) (delete-process front))))))

(ert-deftest eomcp-mode-second-emacs-is-not-a-warning ()
  "Turning the mode on while another Emacs is the front door just works."
  (eomcp-test--with-instance (door)
    (let ((front (eomcp-test--hold-port door))
          (warned nil))
      (unwind-protect
          (cl-letf (((symbol-function 'display-warning)
                     (lambda (&rest args) (push args warned))))
            (emacs-os-mcp-mode 1)
            (should emacs-os-mcp-mode)
            (should emacs-os-mcp-registry--name)
            (should-not (emacs-os-mcp-registry-front-p))
            (should-not warned))
        (emacs-os-mcp-mode -1)
        (delete-process front)))))

(ert-deftest eomcp-emacs-list-names-the-default ()
  "emacs_list shows every live instance and marks the front door default."
  (eomcp-test--with-instance (door)
    (let ((other (eomcp-test--live-child)))
      (unwind-protect
          (progn
            (eomcp-test--start door)
            (eomcp-test--plant "mail" (process-id other) 1)
            (let ((text (eomcp-test--texts (eomcp-test--call "emacs_list" nil))))
              (should (string-match-p "^2 Emacsen" text))
              (should (string-match-p "^main  \\[default, front door\\]  \\[this one\\]" text))
              (should (string-match-p "^mail  pid" text))))
        (delete-process other)))))

(provide 'emacs-os-mcp-test)
;;; emacs-os-mcp-test.el ends here
