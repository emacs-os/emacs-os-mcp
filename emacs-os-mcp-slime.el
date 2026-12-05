;;; emacs-os-mcp-slime.el --- Common Lisp tools over SLIME for emacs-os-mcp -*- lexical-binding: t; -*-

;; Copyright (C) 2026 emacs-os

;; Author: emacs-os
;; Package-Requires: ((emacs "30.1"))
;; Keywords: comm, tools, lisp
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

;; Tools that let the agent work in a Common Lisp image through the
;; user's SLIME connection, the way the user does at the REPL and in
;; SLDB, but with answers as data:
;;
;;   lisp_eval        evaluate forms asynchronously, with a timeout
;;   lisp_compile     compile a file, one toplevel form or an ASDF system
;;   lisp_debugger    look at and drive the SLDB debugger
;;   lisp_xref        who-calls, who-references, ... (swank xref)
;;   lisp_describe    describe, documentation, arglist, apropos, M-.
;;   lisp_macroexpand macroexpand-1, macroexpand, macroexpand-all
;;   lisp_status      the connection, debuggers and jobs
;;
;; Every request to Lisp is a "job" sent with `slime-dispatch-event',
;; never the synchronous `slime-eval', so Emacs never waits on Lisp.
;; Evaluation runs in a fresh swank worker thread, so the REPL thread,
;; its history and `*' / `**' are left alone.  A tool answers when its
;; job returns, enters the debugger, or times out (then the job keeps
;; running and can be collected or interrupted later).
;;
;; When a job signals, SLIME pops up SLDB for the user exactly as it
;; always does; the tool result carries the same condition, restarts
;; and frames, and `lisp_debugger' invokes restarts in that SLDB.
;;
;; SLIME is a soft dependency: nothing here loads it.  The tools are
;; registered when SLIME is installed (see `emacs-os-mcp-slime-tools')
;; and explain what to do when it is not loaded or not connected.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'seq)
(require 'emacs-os-mcp-protocol)
(require 'emacs-os-mcp-events)
(require 'emacs-os-mcp-tools)

(declare-function slime-dispatch-event "slime")
;; Connection variables, defined by `slime-def-connection-var'.
(declare-function slime-rex-continuations "slime" (&optional process) t)
(declare-function slime-lisp-package "slime-repl" (&optional process) t)
(declare-function slime-lisp-implementation-type "slime" (&optional process) t)
(declare-function slime-lisp-implementation-version "slime" (&optional process) t)
(declare-function slime-connection-name "slime" (&optional process) t)
(declare-function slime-communication-style "slime" (&optional process) t)
(declare-function slime-pid "slime" (&optional process) t)
(declare-function slime-use-sigint-for-interrupt "slime")
(declare-function slime-send-sigint "slime")
(declare-function slime-location-offset "slime")
(declare-function slime-search-buffer-package "slime")
(declare-function slime-to-lisp-filename "slime")
(declare-function slime-from-lisp-filename "slime")
(declare-function slime-highlight-notes "slime")
(declare-function slime-show-note-counts "slime")
(declare-function slime-flash-region "slime")
(declare-function sldb-buffers "slime")
(declare-function sldb-find-buffer "slime")
(defvar slime-net-processes)
(defvar slime-default-connection)
(defvar slime-dispatching-connection)
(defvar slime-compile-file-options)
(defvar slime-last-compilation-result)
(defvar slime-current-thread)
(defvar slime-buffer-connection)
(defvar sldb-level)
(defvar sldb-condition)
(defvar sldb-restarts)
(defvar lisp-mode-syntax-table)

(defcustom emacs-os-mcp-slime-tools 'auto
  "Whether to offer the Common Lisp (SLIME) tools to agents.
`auto' offers them when SLIME is installed (on `load-path'), t
always, nil never.  Changes apply when the server next starts."
  :type '(choice (const :tag "When SLIME is installed" auto)
                 (const :tag "Always" t)
                 (const :tag "Never" nil))
  :group 'emacs-os-mcp)

(defvar emacs-os-mcp-slime--enabled nil
  "Non-nil while the server runs and wants SLIME events.")

;;; Jobs

;; A job is one request to Lisp (or a short chain of them, such as
;; compile then load).  Its status is `running', `debugger' (a debugger
;; is open in its thread; restarts decide what happens next), `done' or
;; `aborted'.  Tools wait on jobs; jobs outlive the tool call that
;; started them, so a slow one can be collected or interrupted later.

(cl-defstruct (emacs-os-mcp-slime--job (:constructor emacs-os-mcp-slime--job-create)
                                       (:copier nil))
  id kind what conn package (thread-spec t) rex thread status result
  output debug on-ok format extra waiters reported started finished)

(defvar emacs-os-mcp-slime--jobs nil "Jobs, newest first.")
(defvar emacs-os-mcp-slime--next-id 0 "Last job id handed out.")
(defvar emacs-os-mcp-slime--last-debugger nil
  "(CONNECTION THREAD LEVEL) of the debugger entered most recently.")
(defvar emacs-os-mcp-slime--debug-seq 0
  "Count of debugger entries and exits seen.")
(defvar-local emacs-os-mcp-slime--source-file nil
  "In a temporary source buffer: the file its text came from.")

(defconst emacs-os-mcp-slime--keep 30 "Finished jobs kept for lisp_status.")

(defun emacs-os-mcp-slime--settled-p (job)
  "Return non-nil if JOB is finished or waiting in the debugger."
  (memq (emacs-os-mcp-slime--job-status job) '(done aborted debugger)))

(defun emacs-os-mcp-slime--find-job (id)
  "Return the job numbered ID, or fail the tool."
  (or (seq-find (lambda (j) (eql (emacs-os-mcp-slime--job-id j) id))
                emacs-os-mcp-slime--jobs)
      (emacs-os-mcp-protocol-tool-throw
       (format "No job %s. lisp_status lists the recent jobs." id))))

(defun emacs-os-mcp-slime--prune ()
  "Forget old finished jobs."
  (let ((finished 0))
    (setq emacs-os-mcp-slime--jobs
          (seq-filter (lambda (j)
                        (or (not (memq (emacs-os-mcp-slime--job-status j) '(done aborted)))
                            (<= (cl-incf finished) emacs-os-mcp-slime--keep)))
                      emacs-os-mcp-slime--jobs))))

(defun emacs-os-mcp-slime--notify (job)
  "Run JOB's waiters, now that it settled."
  (let ((waiters (emacs-os-mcp-slime--job-waiters job)))
    (setf (emacs-os-mcp-slime--job-waiters job) nil)
    (dolist (w waiters)
      (condition-case err (funcall w job)
        (error (message "emacs-os-mcp-slime: %s" (error-message-string err)))))
    (when (and (null waiters) (emacs-os-mcp-slime--job-reported job)
               (memq (emacs-os-mcp-slime--job-status job) '(done aborted)))
      ;; The agent was told it was still running: say it ended.
      (emacs-os-mcp-events-record
       'lisp (format "job %d (%s) %s; lisp_eval with job=%d shows the result"
                     (emacs-os-mcp-slime--job-id job) (emacs-os-mcp-slime--job-kind job)
                     (if (eq (emacs-os-mcp-slime--job-status job) 'done) "finished" "was aborted")
                     (emacs-os-mcp-slime--job-id job))))))

(defun emacs-os-mcp-slime--finish (job status result)
  "Mark JOB finished with STATUS (`done' or `aborted') and RESULT."
  (setf (emacs-os-mcp-slime--job-status job) status
        (emacs-os-mcp-slime--job-result job) result
        (emacs-os-mcp-slime--job-debug job) nil
        (emacs-os-mcp-slime--job-finished job) (float-time))
  (emacs-os-mcp-slime--notify job))

(defun emacs-os-mcp-slime--reply (job reply)
  "Handle swank's REPLY to JOB's current request."
  (condition-case err
      (pcase reply
        (`(:ok ,value)
         (let ((next (emacs-os-mcp-slime--job-on-ok job)))
           (setf (emacs-os-mcp-slime--job-on-ok job) nil)
           (if next
               (funcall next job value)
             (emacs-os-mcp-slime--finish job 'done value))))
        (`(:abort ,condition)
         (emacs-os-mcp-slime--finish job 'aborted condition))
        (_ (emacs-os-mcp-slime--finish job 'aborted (format "Unexpected reply %S" reply))))
    (error (emacs-os-mcp-slime--finish
            job 'aborted (format "Internal error: %s" (error-message-string err))))))

(defun emacs-os-mcp-slime--send (job form)
  "Send FORM to Lisp as JOB's current request."
  (let ((slime-dispatching-connection (emacs-os-mcp-slime--job-conn job)))
    (slime-dispatch-event
     (list :emacs-rex
           ;; Tell Emacs the thread first, so the job can be interrupted.
           `(cl:progn
             (swank::send-to-emacs
              (cl:list :ed-rpc-no-wait "emacs-os-mcp-slime--from-lisp"
                       ,(emacs-os-mcp-slime--job-id job) :thread (swank::current-thread-id)))
             ,form)
           (emacs-os-mcp-slime--job-package job)
           (emacs-os-mcp-slime--job-thread-spec job)
           (lambda (reply) (emacs-os-mcp-slime--reply job reply))))
    (setf (emacs-os-mcp-slime--job-rex job)
          (car (car (slime-rex-continuations (emacs-os-mcp-slime--job-conn job)))))))

(defun emacs-os-mcp-slime--from-lisp (id key value)
  "Note VALUE for KEY (:thread or :output) sent by Lisp for job ID."
  (when-let* ((job (seq-find (lambda (j) (eql (emacs-os-mcp-slime--job-id j) id))
                             emacs-os-mcp-slime--jobs)))
    (pcase key
      (:thread (setf (emacs-os-mcp-slime--job-thread job) value))
      (:output (setf (emacs-os-mcp-slime--job-output job) value))))
  nil)

;; Lisp sends these with :ed-rpc-no-wait; SLIME only calls functions so
;; marked (what its `defslimefun' does).
(put 'emacs-os-mcp-slime--from-lisp 'slime-rpc t)

(cl-defun emacs-os-mcp-slime--start (kind what form &key conn package thread
                                          on-ok format extra)
  "Start a job of KIND described by WHAT that sends FORM; return it.
CONN is the connection, PACKAGE the package name to read in, THREAD
the swank thread (default t, a new worker).  ON-OK, if non-nil, gets
\(JOB VALUE) instead of finishing the job.  FORMAT turns a done job
into its report.  EXTRA is an alist added to every report."
  (let ((job (emacs-os-mcp-slime--job-create
              :id (cl-incf emacs-os-mcp-slime--next-id)
              :kind kind :what what :conn conn :package package
              :thread-spec (or thread t) :status 'running
              :on-ok on-ok :format format :extra extra
              :started (float-time))))
    (push job emacs-os-mcp-slime--jobs)
    (emacs-os-mcp-slime--prune)
    (emacs-os-mcp-slime--send job form)
    job))

(defun emacs-os-mcp-slime--await (job timeout respond)
  "Answer RESPOND with JOB's report once it settles or TIMEOUT secs pass."
  (if (emacs-os-mcp-slime--settled-p job)
      (funcall respond (emacs-os-mcp-slime--report job))
    (let* ((timer nil)
           (waiter (lambda (j)
                     (when timer (cancel-timer timer))
                     (funcall respond (emacs-os-mcp-slime--report j)))))
      (push waiter (emacs-os-mcp-slime--job-waiters job))
      (setq timer
            (run-at-time
             (min (max (or timeout 10) 0) 55) nil
             (lambda ()
               (setf (emacs-os-mcp-slime--job-waiters job)
                     (delq waiter (emacs-os-mcp-slime--job-waiters job)))
               (funcall respond
                        (condition-case err (emacs-os-mcp-slime--report job)
                          (error (list :content (list (emacs-os-mcp-protocol-text
                                                       (error-message-string err)))
                                       :is-error t)))))))))
  respond)

(defun emacs-os-mcp-slime--poll (pred timeout then)
  "Call THEN once PRED returns non-nil or TIMEOUT seconds pass."
  (let* ((deadline (+ (float-time) (min timeout 55)))
         (timer nil))
    (setq timer
          (run-at-time
           0.05 0.05
           (lambda ()
             (let ((done (or (> (float-time) deadline)
                             (condition-case nil (funcall pred) (error t)))))
               (when done
                 (cancel-timer timer)
                 (condition-case err (funcall then)
                   (error (message "emacs-os-mcp-slime: %s" (error-message-string err)))))))))))

;;; SLIME events: the debugger and compilations

(defun emacs-os-mcp-slime--condition-type (condition)
  "Return the type name in swank CONDITION (MESSAGE TYPE-LINE EXTRAS)."
  (let ((line (or (nth 1 condition) "")))
    (if (string-match "\\[Condition of type \\(.*\\)\\]" line)
        (match-string 1 line)
      (string-trim line))))

(defun emacs-os-mcp-slime--event (event)
  "Watch SLIME EVENT for debugger entries and exits; return nil."
  (condition-case err
      (pcase event
        (`(:debug ,thread ,level ,condition ,restarts ,frames ,conts)
         (let ((conn slime-dispatching-connection)
               (info (list thread level condition restarts frames)))
           (cl-incf emacs-os-mcp-slime--debug-seq)
           (setq emacs-os-mcp-slime--last-debugger (list conn thread level))
           (dolist (job emacs-os-mcp-slime--jobs)
             (when (and (eq (emacs-os-mcp-slime--job-conn job) conn)
                        (memq (emacs-os-mcp-slime--job-rex job) conts)
                        (memq (emacs-os-mcp-slime--job-status job) '(running debugger)))
               (setf (emacs-os-mcp-slime--job-debug job)
                     (cons info (seq-remove (lambda (d) (and (equal (car d) thread)
                                                             (>= (nth 1 d) level)))
                                            (emacs-os-mcp-slime--job-debug job)))
                     (emacs-os-mcp-slime--job-status job) 'debugger)
               (emacs-os-mcp-slime--notify job)))
           (emacs-os-mcp-events-record
            'lisp (format "debugger entered (thread %s, level %d): %s [%s]; lisp_debugger shows it"
                          thread level
                          (truncate-string-to-width (or (car condition) "") 200 nil nil "…")
                          (emacs-os-mcp-slime--condition-type condition)))))
        (`(:debug-return ,thread ,level . ,_)
         (let ((conn slime-dispatching-connection))
           (cl-incf emacs-os-mcp-slime--debug-seq)
           (dolist (job emacs-os-mcp-slime--jobs)
             (when (and (eq (emacs-os-mcp-slime--job-conn job) conn)
                        (emacs-os-mcp-slime--job-debug job))
               (setf (emacs-os-mcp-slime--job-debug job)
                     (seq-remove (lambda (d) (and (equal (car d) thread) (>= (nth 1 d) level)))
                                 (emacs-os-mcp-slime--job-debug job)))
               (when (and (null (emacs-os-mcp-slime--job-debug job))
                          (eq (emacs-os-mcp-slime--job-status job) 'debugger))
                 (setf (emacs-os-mcp-slime--job-status job) 'running))))
           (emacs-os-mcp-events-record
            'lisp (format "debugger left (thread %s, level %d)" thread level)))))
    (error (message "emacs-os-mcp-slime: %s" (error-message-string err))))
  nil)

(defun emacs-os-mcp-slime--note-counts (notes)
  "Return a short summary of compiler NOTES, e.g. \"2 warnings\"."
  (if (null notes)
      "no notes"
    (let (counts)
      (dolist (n notes)
        (let ((sev (string-remove-prefix ":" (format "%s" (plist-get n :severity)))))
          (setf (alist-get sev counts nil nil #'equal)
                (1+ (alist-get sev counts 0 nil #'equal)))))
      (mapconcat (lambda (c) (format "%d %s%s" (cdr c) (car c) (if (= (cdr c) 1) "" "s")))
                 (nreverse counts) ", "))))

(defun emacs-os-mcp-slime--compiled (notes)
  "Record that a compilation the user started finished with NOTES."
  (ignore-errors
    (emacs-os-mcp-events-record
     'lisp (format "compilation finished: %s" (emacs-os-mcp-slime--note-counts notes)))))

(defun emacs-os-mcp-slime--install ()
  "Watch SLIME's events, if SLIME is loaded and the server runs."
  (when (and emacs-os-mcp-slime--enabled (featurep 'slime))
    (add-hook 'slime-event-hooks #'emacs-os-mcp-slime--event)
    (add-hook 'slime-compilation-finished-hook #'emacs-os-mcp-slime--compiled)))

(defun emacs-os-mcp-slime-enable ()
  "Start watching SLIME (now, or when it loads)."
  (setq emacs-os-mcp-slime--enabled t)
  (emacs-os-mcp-slime--install))

(defun emacs-os-mcp-slime-disable ()
  "Stop watching SLIME and drop the waiters of pending jobs."
  (setq emacs-os-mcp-slime--enabled nil)
  (remove-hook 'slime-event-hooks #'emacs-os-mcp-slime--event)
  (remove-hook 'slime-compilation-finished-hook #'emacs-os-mcp-slime--compiled)
  (dolist (job emacs-os-mcp-slime--jobs)
    (setf (emacs-os-mcp-slime--job-waiters job) nil)))

;; SLIME usually loads after the server started (on the first Lisp
;; file or M-x slime).  The hooks go in only while the server runs.
(with-eval-after-load 'slime (emacs-os-mcp-slime--install))

;;; Connection

(defun emacs-os-mcp-slime--connection ()
  "Return the SLIME connection to use, or fail the tool saying why."
  (unless (featurep 'slime)
    (emacs-os-mcp-protocol-tool-throw
     "SLIME is not loaded. Start it the way the user does: run_command \"slime\" (M-x slime starts the Lisp and connects), or run_command \"slime-connect\" for a running swank server."))
  (let ((conn (or (and (processp slime-default-connection)
                       (eq (process-status slime-default-connection) 'open)
                       slime-default-connection)
                  (seq-find (lambda (p) (eq (process-status p) 'open)) slime-net-processes))))
    (unless conn
      (emacs-os-mcp-protocol-tool-throw
       "SLIME is loaded but not connected to a Lisp. Start one with run_command \"slime\", or connect with run_command \"slime-connect\"."))
    conn))

(defun emacs-os-mcp-slime--repl-package (conn)
  "Return the REPL's current package name on CONN."
  (or (and (fboundp 'slime-lisp-package)
           (ignore-errors (slime-lisp-package conn)))
      "COMMON-LISP-USER"))

;;; Reports

(defun emacs-os-mcp-slime--json (object)
  "Return OBJECT as a JSON text (alists are objects, vectors arrays)."
  (decode-coding-string
   (json-serialize object :null-object nil :false-object :json-false)
   'utf-8))

(defun emacs-os-mcp-slime--bool (value)
  "Return VALUE as a JSON boolean."
  (if value t :json-false))

(defun emacs-os-mcp-slime--clip (text &optional max)
  "Return TEXT (a string, or nil) cut to MAX characters (default 2000)."
  (and text (emacs-os-mcp--clip (substring-no-properties text) (or max 2000))))

(defun emacs-os-mcp-slime--user-frames (frames)
  "Return FRAMES without swank's own frames below the evaluated code."
  (let ((cut (seq-position
              frames nil
              (lambda (f _)
                (string-match-p
                 "\\`(SWANK::\\(CALL-WITH-BUFFER-SYNTAX\\|EVAL-FOR-EMACS\\|PROCESS-REQUESTS\\) "
                 (or (nth 1 f) ""))))))
    (if (not cut)
        frames
      ;; Also drop the anonymous wrapper lambda just above it.
      (when (and (> cut 0) (equal (nth 1 (nth (1- cut) frames)) "((LAMBDA ()))"))
        (cl-decf cut))
      (seq-take frames cut))))

(defun emacs-os-mcp-slime--debugger-json (info &optional nframes)
  "Describe debugger INFO (THREAD LEVEL CONDITION RESTARTS FRAMES).
Show at most NFRAMES frames (default 12)."
  (pcase-let ((`(,thread ,level ,condition ,restarts ,frames) info))
    `((thread . ,thread)
      (level . ,level)
      (condition . ((type . ,(emacs-os-mcp-slime--condition-type condition))
                    (message . ,(emacs-os-mcp-slime--clip (car condition)))))
      (restarts . ,(vconcat
                    (cl-loop for (name description) in restarts
                             for i from 0
                             collect `((index . ,i)
                                       (name . ,(string-remove-prefix "*" name))
                                       (description . ,(emacs-os-mcp-slime--clip description 300))))))
      (frames . ,(vconcat
                  (cl-loop for frame in (seq-take (emacs-os-mcp-slime--user-frames frames)
                                                  (or nframes 12))
                           collect `((index . ,(car frame))
                                     (call . ,(emacs-os-mcp-slime--clip (nth 1 frame) 400))))))
      ,@(when-let* ((buffer (ignore-errors (sldb-find-buffer thread))))
          `((buffer . ,(buffer-name buffer)))))))

(defun emacs-os-mcp-slime--report (job)
  "Return the tool result reporting JOB."
  (let ((report (emacs-os-mcp-slime--report-alist job)))
    (list :content (list (emacs-os-mcp-protocol-text (emacs-os-mcp-slime--json report)))
          :is-error (or (eq (emacs-os-mcp-slime--job-status job) 'aborted)
                        (equal (alist-get 'status report) "error")))))

(defun emacs-os-mcp-slime--report-alist (job)
  "Return the report of JOB as an alist for JSON."
  (let* ((status (emacs-os-mcp-slime--job-status job))
         (id (emacs-os-mcp-slime--job-id job))
         (elapsed (- (or (emacs-os-mcp-slime--job-finished job) (float-time))
                     (emacs-os-mcp-slime--job-started job)))
         (head `((job . ,id)
                 (status . ,(pcase status
                              ('done "ok") ('aborted "aborted")
                              ('debugger "debugger") (_ "running")))
                 (seconds . ,(/ (round (* elapsed 100)) 100.0))))
         (body
          (pcase status
            ('done (funcall (or (emacs-os-mcp-slime--job-format job)
                                (lambda (j) `((value . ,(emacs-os-mcp--print
                                                          (emacs-os-mcp-slime--job-result j))))))
                            job))
            ('aborted
             `(,@(let ((c (emacs-os-mcp-slime--job-result job)))
                   (unless (member c '(nil "NIL"))
                     `((condition . ,(emacs-os-mcp-slime--clip (format "%s" c))))))
               (note . "The request was aborted (a restart such as ABORT unwound it); no value.")))
            ('debugger
             `((debugger . ,(emacs-os-mcp-slime--debugger-json
                             (car (emacs-os-mcp-slime--job-debug job))))
               ,@(when-let* ((out (emacs-os-mcp-slime--job-output job)))
                   (unless (string-empty-p out)
                     `((output . ,(emacs-os-mcp-slime--clip out 8000)))))
               (next . "Lisp signaled and its debugger (SLDB) is open in the user's Emacs, waiting. Pick a restart with lisp_debugger action restart (restart=index), or inspect first with lisp_debugger action frame / eval. Do not leave it open.")))
            (_
             `((thread . ,(emacs-os-mcp-slime--job-thread job))
               (next . ,(format "Still running in Lisp; Emacs is not blocked. Collect it with %s job=%d (waits again), or break in with lisp_debugger action interrupt job=%d."
                                (if (equal (emacs-os-mcp-slime--job-kind job) "compile")
                                    "lisp_compile" "lisp_eval")
                                id id))))))
         (extra (emacs-os-mcp-slime--job-extra job)))
    ;; Until its final result was shown, its end is worth an event.
    (setf (emacs-os-mcp-slime--job-reported job) (not (memq status '(done aborted))))
    ;; A done job whose answer is a failure (unreadable code, unknown
    ;; package) says so with its own status.
    (append (if (assq 'status body) (assq-delete-all 'status head) head)
            body extra)))

;;; Source locations

(defun emacs-os-mcp-slime--source-buffer (file &optional text)
  "Return a new temporary buffer holding TEXT, or FILE's text on disk."
  (let ((buf (generate-new-buffer " *emacs-os-mcp-slime-src*" t)))
    (with-current-buffer buf
      (if text (insert text) (insert-file-contents file))
      (set-syntax-table lisp-mode-syntax-table)
      (setq emacs-os-mcp-slime--source-file file))
    buf))

(defun emacs-os-mcp-slime--location-buffer (where texts)
  "Return a buffer for swank buffer spec WHERE, or nil.
TEXTS maps buffer names to (FILE . TEXT) for buffers that do not exist.
Files are read from disk into a temporary source buffer, which the
caller kills."
  (pcase where
    (`(:file ,file)
     (let ((file (slime-from-lisp-filename file)))
       (when (file-readable-p file)
         (emacs-os-mcp-slime--source-buffer file))))
    (`(:buffer ,name)
     (or (get-buffer name)
         (when-let* ((saved (cdr (assoc name texts))))
           (emacs-os-mcp-slime--source-buffer (car saved) (cdr saved)))))
    (`(:buffer-and-file ,name ,file)
     (emacs-os-mcp-slime--location-buffer
      (if (get-buffer name) `(:buffer ,name) `(:file ,file)) texts))))

(defun emacs-os-mcp-slime--location (location &optional texts)
  "Return an alist (file line column) for swank LOCATION, or nil.
LINE is 1-based and COLUMN 0-based, as in Emacs.  TEXTS is passed to
`emacs-os-mcp-slime--location-buffer'."
  (condition-case err
      (pcase location
        (`(:location ,where ,_position ,_hints)
         (let ((buf (emacs-os-mcp-slime--location-buffer where texts)))
           (when buf
             (unwind-protect
                 (with-current-buffer buf
                   (save-excursion
                     (save-restriction
                       (widen)
                       (goto-char (slime-location-offset location))
                       `((file . ,(or buffer-file-name emacs-os-mcp-slime--source-file
                                      (buffer-name)))
                         (line . ,(line-number-at-pos nil t))
                         (column . ,(current-column))))))
               (when (buffer-local-value 'emacs-os-mcp-slime--source-file buf)
                 (kill-buffer buf))))))
        (`(:error ,message) `((error . ,message))))
    (error `((error . ,(format "Cannot resolve the location: %s" (error-message-string err)))))))

(defun emacs-os-mcp-slime--xrefs-json (xrefs)
  "Return swank XREFS ((DSPEC LOCATION) ...) as a vector of objects."
  (vconcat
   (mapcar (lambda (x)
             (cons `(name . ,(emacs-os-mcp-slime--clip (format "%s" (car x)) 300))
                   (emacs-os-mcp-slime--location (cadr x))))
           xrefs)))

(defun emacs-os-mcp-slime--notes-json (notes &optional texts)
  "Return compiler NOTES as a vector of objects; TEXTS as for locations."
  (vconcat
   (mapcar (lambda (n)
             `((severity . ,(string-remove-prefix
                             ":" (format "%s" (plist-get n :severity))))
               (message . ,(emacs-os-mcp-slime--clip (plist-get n :message)))
               ,@(emacs-os-mcp-slime--location (plist-get n :location) texts)
               ,@(when-let* ((ctx (plist-get n :source-context)))
                   `((context . ,(emacs-os-mcp-slime--clip ctx 500))))))
           notes)))

;;; lisp_eval

(defun emacs-os-mcp-slime--eval-form (id code package)
  "Return the Lisp form that evaluates CODE in PACKAGE for job ID.
It reads and evaluates the forms one by one, like the REPL, captures
their output and returns the printed values of the last one."
  `(cl:if (cl:and ,package (cl:not (swank::guess-package ,package)))
       (cl:list :no-package ,package)
     (swank::with-buffer-syntax ()
       (cl:let ((out (cl:make-string-output-stream))
                (eof (cl:list nil))
                (values nil))
         (cl:block run
           (cl:handler-bind
               ((cl:serious-condition
                 (cl:lambda (c)
                   (cl:declare (cl:ignore c))
                   ;; Going to the debugger, probably: send the output so far.
                   (cl:let ((text (cl:get-output-stream-string out)))
                     (cl:write-string text out)
                     (swank::send-to-emacs
                      (cl:list :ed-rpc-no-wait "emacs-os-mcp-slime--from-lisp"
                               ,id :output text))))))
             (cl:let ((cl:*standard-output* out)
                      (cl:*error-output* out)
                      (cl:*trace-output* out))
               (cl:with-input-from-string (in ,code)
                 (cl:loop
                  (cl:let ((form (cl:handler-case (cl:read in nil eof)
                                   (cl:error (e)
                                     (cl:return-from run
                                       (cl:list :read-error (cl:princ-to-string e)
                                                :output (cl:get-output-stream-string out)))))))
                    (cl:when (cl:eq form eof) (cl:return))
                    (cl:setq values (cl:multiple-value-list (cl:eval form))))))))
           (cl:let ((cl:*print-length* (cl:or cl:*print-length* 100))
                    (cl:*print-level* (cl:or cl:*print-level* 12))
                    (cl:*print-readably* nil))
             (cl:list :values (cl:mapcar (cl:function cl:prin1-to-string) values)
                      :output (cl:get-output-stream-string out)
                      :package (cl:package-name cl:*package*))))))))

(defun emacs-os-mcp-slime--eval-report (max-chars)
  "Return a function formatting a done eval job, cutting at MAX-CHARS."
  (lambda (job)
    (let ((r (emacs-os-mcp-slime--job-result job))
          (max (or max-chars 20000)))
      (pcase r
        (`(:no-package ,name)
         `((status . "error")
           (error . ,(format "No package %s in the Lisp image." name))))
        (`(:read-error ,message . ,_)
         `((status . "error")
           (error . ,(concat "Cannot read the code: " message))
           (output . ,(emacs-os-mcp-slime--clip (plist-get (cddr r) :output) max))))
        (_
         `((values . ,(vconcat (mapcar (lambda (v) (emacs-os-mcp-slime--clip v max))
                                       (plist-get r :values))))
           (output . ,(emacs-os-mcp-slime--clip (plist-get r :output) max))
           (package . ,(plist-get r :package))))))))

(defun emacs-os-mcp-lisp-eval (&optional code package timeout_seconds job max_chars)
  "Evaluate Common Lisp forms in the SLIME-connected Lisp, asynchronously.

MCP Parameters:
  code - one or more Common Lisp forms, read and evaluated in order
      like the REPL does; the result is the printed values of the last
  package - package to read and evaluate in (default: the REPL's
      current package)
  timeout_seconds - wait at most this long (default 10, max 55); a
      slower evaluation keeps running and the result says how to
      collect or interrupt it
  job - instead of code: wait again for an earlier job that was still
      running
  max_chars - cut each printed value and the output at this length
      (default 20000)"
  (let ((conn (emacs-os-mcp-slime--connection)))
    (cond
     (job (emacs-os-mcp-slime--await (emacs-os-mcp-slime--find-job job)
                                     timeout_seconds (emacs-os-mcp-protocol-defer)))
     ((or (null code) (string-blank-p code))
      (emacs-os-mcp-protocol-tool-throw "Give code to evaluate, or job to collect."))
     (t
      (let* ((package (or package (emacs-os-mcp-slime--repl-package conn)))
             (id (1+ emacs-os-mcp-slime--next-id)))
        (emacs-os-mcp-slime--await
         (emacs-os-mcp-slime--start
          "eval" (emacs-os-mcp-slime--clip code 200)
          (emacs-os-mcp-slime--eval-form id (substring-no-properties code) package)
          :conn conn :package package
          :format (emacs-os-mcp-slime--eval-report max_chars))
         timeout_seconds (emacs-os-mcp-protocol-defer)))))))

;;; lisp_compile

(defun emacs-os-mcp-slime--toplevel-region (line)
  "Return (START . END) of the toplevel form at LINE in this buffer."
  (save-excursion
    (save-restriction
      (widen)
      (goto-char (point-min))
      (unless (zerop (forward-line (1- line)))
        (emacs-os-mcp-protocol-tool-throw (format "There is no line %d." line)))
      (back-to-indentation)
      (let* ((ppss (syntax-ppss))
             (start (cond ((nth 9 ppss) (car (nth 9 ppss)))
                          ((nth 4 ppss) nil)
                          ((looking-at "[^ \t\n;]") (point)))))
        (unless start
          (emacs-os-mcp-protocol-tool-throw
           (format "No toplevel form starts on or encloses line %d." line)))
        (cons start (or (ignore-errors (scan-sexps start 1))
                        (emacs-os-mcp-protocol-tool-throw
                         (format "The form at line %d is not balanced." line))))))))

(defun emacs-os-mcp-slime--compilation (result texts loaded)
  "Return report fields for swank compilation RESULT.
TEXTS maps buffer names for locations.  LOADED says what loading did."
  (pcase-let ((`(:compilation-result ,notes ,successp ,duration ,_loadp ,_fasl) result))
    `((success . ,(emacs-os-mcp-slime--bool successp))
      (compile_seconds . ,(if (numberp duration) (/ (round (* duration 100)) 100.0) duration))
      (summary . ,(emacs-os-mcp-slime--note-counts notes))
      (notes . ,(emacs-os-mcp-slime--notes-json notes texts))
      ,@(when loaded `((loaded . ,loaded))))))

(defun emacs-os-mcp-slime--show-notes (result)
  "Show compilation RESULT to the user as \\[slime-compile-file] would.
Notes are highlighted only in buffers that are already open."
  (ignore-errors
    (pcase-let ((`(:compilation-result ,notes ,successp ,duration . ,_) result))
      (setq slime-last-compilation-result result)
      (let ((live (seq-filter
                   (lambda (n)
                     (pcase (plist-get n :location)
                       (`(:location (:file ,f) . ,_)
                        (find-buffer-visiting (slime-from-lisp-filename f)))
                       (`(:location (:buffer ,b) . ,_) (get-buffer b))
                       (`(:location (:buffer-and-file ,b ,_) . ,_) (get-buffer b))))
                   notes)))
        (when live (slime-highlight-notes live)))
      (slime-show-note-counts notes duration successp))))

(defun emacs-os-mcp-slime--compile-file (conn file load timeout respond)
  "Compile FILE on CONN, then LOAD it; answer RESPOND within TIMEOUT."
  (let* ((buffer (find-buffer-visiting file))
         (options (and (boundp 'slime-compile-file-options) slime-compile-file-options))
         (lisp-file (slime-to-lisp-filename file)))
    (when (and buffer (buffer-modified-p buffer))
      (emacs-os-mcp-protocol-tool-throw
       (format "%s has unsaved changes; compile-file reads the file on disk. Save it first (buffer_save), or compile one form with line."
               (buffer-name buffer))))
    (emacs-os-mcp-slime--await
     (emacs-os-mcp-slime--start
      "compile" (format "compile-file %s" (abbreviate-file-name file))
      `(swank:compile-file-for-emacs
        ,lisp-file ,(and load t)
        ,@(cl-loop for (k v) on options by #'cddr when v append (list k `(quote ,v))))
      :conn conn
      :format (lambda (j) (emacs-os-mcp-slime--job-result j))
      :on-ok
      (lambda (job result)
        (emacs-os-mcp-slime--show-notes result)
        (pcase-let ((`(:compilation-result ,_ ,successp ,_ ,_ ,fasl) result))
          (cond
           ((and load fasl successp)
            ;; Like C-c C-k: load the fasl as a second request.
            (setf (emacs-os-mcp-slime--job-extra job)
                  (emacs-os-mcp-slime--compilation result nil "loading")
                  (emacs-os-mcp-slime--job-on-ok job)
                  (lambda (job value)
                    (setf (emacs-os-mcp-slime--job-extra job) nil)
                    (emacs-os-mcp-slime--finish
                     job 'done
                     (append (emacs-os-mcp-slime--compilation result nil "yes")
                             `((load_value . ,(emacs-os-mcp-slime--clip (format "%s" value) 500)))))))
            (emacs-os-mcp-slime--send job `(swank:load-file ,fasl)))
           (t
            (emacs-os-mcp-slime--finish
             job 'done
             (emacs-os-mcp-slime--compilation
              result nil (cond ((not load) nil)
                               ((not successp) "no: compilation failed, the fasl was not loaded")
                               (t "no fasl")))))))))
     timeout respond)))

(defun emacs-os-mcp-slime--compile-form (conn file line timeout respond)
  "Compile the toplevel form at LINE of FILE on CONN, like \\`C-c C-c'.
Answer RESPOND within TIMEOUT."
  (let* ((visiting (find-buffer-visiting file))
         (buffer (or visiting (emacs-os-mcp-slime--source-buffer file))))
    (unwind-protect
        (with-current-buffer buffer
          (pcase-let* ((`(,start . ,end) (emacs-os-mcp-slime--toplevel-region line))
                       (string (buffer-substring-no-properties start end))
                       (name (if visiting (buffer-name visiting)
                               (format "%s (on disk)" (file-name-nondirectory file))))
                       (texts (unless visiting
                                (list (cons name (cons file (buffer-substring-no-properties
                                                             (point-min) (point-max)))))))
                       (package (save-excursion (goto-char start) (slime-search-buffer-package)))
                       (lines (format "%d-%d" (line-number-at-pos start t)
                                      (line-number-at-pos end t)))
                       (position (save-excursion
                                   (goto-char start)
                                   `((:position ,start)
                                     (:line ,(line-number-at-pos nil t) ,(1+ (current-column)))))))
            (when visiting (ignore-errors (slime-flash-region start end)))
            (emacs-os-mcp-slime--await
             (emacs-os-mcp-slime--start
              "compile" (format "compile form at %s:%s" (abbreviate-file-name file) lines)
              `(swank:compile-string-for-emacs
                ,string ,name (quote ,position) ,(slime-to-lisp-filename file) nil)
              :conn conn :package package
              :format (lambda (j) (emacs-os-mcp-slime--job-result j))
              :on-ok (lambda (job result)
                       (emacs-os-mcp-slime--show-notes result)
                       (emacs-os-mcp-slime--finish
                        job 'done
                        (append
                         `((form . ,(emacs-os-mcp-slime--clip string 200))
                           (lines . ,lines))
                         (emacs-os-mcp-slime--compilation result texts "yes (compiled into the image)")))))
             timeout respond)))
      (unless visiting (kill-buffer buffer)))))

(defun emacs-os-mcp-slime--compile-system (conn system timeout respond)
  "Load ASDF SYSTEM on CONN collecting compiler notes; answer RESPOND."
  (emacs-os-mcp-slime--await
   (emacs-os-mcp-slime--start
    "compile" (format "asdf:load-system %s" system)
    ;; ASDF's symbols are read only after this first request loaded it.
    '(cl:progn (cl:require :asdf) t)
    :conn conn
    :format (lambda (j) (emacs-os-mcp-slime--job-result j))
    :on-ok
    (lambda (job _)
      (setf (emacs-os-mcp-slime--job-on-ok job)
            (lambda (job result)
              (emacs-os-mcp-slime--show-notes result)
              (emacs-os-mcp-slime--finish
               job 'done
               (append `((system . ,system))
                       (emacs-os-mcp-slime--compilation
                        result nil (if (nth 2 result) "yes" "no: the build failed"))))))
      (emacs-os-mcp-slime--send
       job
       `(swank::collect-notes
         (cl:lambda ()
           (cl:handler-case
               (swank/backend::call-with-compilation-hooks
                (cl:lambda () (asdf:load-system ,system) t))
             ((cl:or asdf::compile-error uiop::compile-file-error) () nil)))))))
   timeout respond))

(defun emacs-os-mcp-lisp-compile (&optional file line system no_load timeout_seconds job)
  "Compile Lisp code like C-c C-k / C-c C-c and return the compiler notes.

MCP Parameters:
  file - Lisp source file to compile and load; absolute or ~/...
  line - with file: compile only the toplevel form on or around this
      line (like C-c C-c), from the open buffer if the file is visited
      (unsaved edits included), else from disk
  system - instead of file: an ASDF system to load with asdf:load-system,
      collecting the notes of everything it compiles
  no_load - with file: true to compile without loading the fasl
  timeout_seconds - wait at most this long (default 30, max 55); a
      slower build keeps running and can be collected with job
  job - wait again for an earlier compile job that was still running"
  (let ((conn (emacs-os-mcp-slime--connection))
        (timeout (or timeout_seconds 30))
        (respond (emacs-os-mcp-protocol-defer)))
    (cond
     (job (emacs-os-mcp-slime--await (emacs-os-mcp-slime--find-job job) timeout respond))
     (system (emacs-os-mcp-slime--compile-system conn system timeout respond))
     (file
      (let ((file (expand-file-name file)))
        (unless (file-readable-p file)
          (emacs-os-mcp-protocol-tool-throw (format "Cannot read %s." file)))
        (if line
            (emacs-os-mcp-slime--compile-form conn file line timeout respond)
          (emacs-os-mcp-slime--compile-file conn file (not no_load) timeout respond))))
     (t (emacs-os-mcp-protocol-tool-throw "Give file (optionally with line), system, or job.")))))

;;; lisp_debugger

(defun emacs-os-mcp-slime--debuggers (conn)
  "Return the SLDB buffers of CONN, most recently entered first."
  (let* ((buffers (seq-filter (lambda (b) (eq (buffer-local-value 'slime-buffer-connection b) conn))
                              (sldb-buffers)))
         (last emacs-os-mcp-slime--last-debugger)
         (recent (and (eq (car last) conn) (sldb-find-buffer (nth 1 last) conn))))
    (if (memq recent buffers) (cons recent (delq recent buffers)) buffers)))

(defun emacs-os-mcp-slime--debugger (conn thread)
  "Return the SLDB buffer for THREAD on CONN (default: the latest)."
  (or (if thread
          (or (sldb-find-buffer thread conn)
              (emacs-os-mcp-protocol-tool-throw
               (format "No debugger is open in thread %s. lisp_status lists the open ones." thread)))
        (car (emacs-os-mcp-slime--debuggers conn)))
      (emacs-os-mcp-protocol-tool-throw "No Lisp debugger (SLDB) is open.")))

(defun emacs-os-mcp-slime--debugger-jobs (conn thread)
  "Return the jobs waiting in the debugger of THREAD on CONN."
  (seq-filter (lambda (j) (and (eq (emacs-os-mcp-slime--job-conn j) conn)
                               (seq-find (lambda (d) (equal (car d) thread))
                                         (emacs-os-mcp-slime--job-debug j))))
              emacs-os-mcp-slime--jobs))

(defun emacs-os-mcp-slime--sldb-state (buffer)
  "Return (THREAD LEVEL CONDITION RESTARTS) of SLDB BUFFER."
  (with-current-buffer buffer
    (list slime-current-thread sldb-level sldb-condition sldb-restarts)))

(defun emacs-os-mcp-slime--in-debugger (conn buffer kind what form timeout respond format)
  "Send FORM to the thread debugged in SLDB BUFFER on CONN.
KIND and WHAT describe the job; FORMAT builds its report from the value.
Answer RESPOND within TIMEOUT."
  (pcase-let ((`(,thread ,level ,_ ,_) (emacs-os-mcp-slime--sldb-state buffer)))
    (emacs-os-mcp-slime--await
     (emacs-os-mcp-slime--start
      kind what form :conn conn :thread thread
      :package (emacs-os-mcp-slime--repl-package conn)
      :extra `((in_debugger . ((thread . ,thread) (level . ,level))))
      :format (lambda (j) (funcall format (emacs-os-mcp-slime--job-result j))))
     timeout respond)))

(defun emacs-os-mcp-slime--restart (conn buffer index timeout respond)
  "Invoke restart INDEX of SLDB BUFFER on CONN; answer RESPOND.
The answer comes once the debugger left (or went deeper) and the jobs
that waited in it finished, or after TIMEOUT."
  (pcase-let* ((`(,thread ,level ,_ ,restarts) (emacs-os-mcp-slime--sldb-state buffer))
               (restart (nth index restarts))
               (waiting (emacs-os-mcp-slime--debugger-jobs conn thread)))
    (unless (and restart (>= index 0))
      (emacs-os-mcp-protocol-tool-throw
       (format "No restart %d; this debugger has %d (0-%d)."
               index (length restarts) (1- (length restarts)))))
    ;; This call reports the waiting jobs' outcome: no extra event.
    (dolist (j waiting) (setf (emacs-os-mcp-slime--job-reported j) nil))
    (let* ((seq emacs-os-mcp-slime--debug-seq)
           (job (emacs-os-mcp-slime--start
                 "restart" (format "restart %d %s" index (car restart))
                 `(swank:invoke-nth-restart-for-emacs ,level ,index)
                 :conn conn :thread thread)))
      (emacs-os-mcp-slime--poll
       (lambda ()
         (or (active-minibuffer-window)  ; the restart asks for a value
             (> emacs-os-mcp-slime--debug-seq seq)      ; the debugger moved
             (memq (emacs-os-mcp-slime--job-status job) '(done aborted))))
       timeout
       (lambda ()
         ;; The waiting jobs resume: give a value about to arrive time
         ;; to arrive, or a new debugger time to open.
         (emacs-os-mcp-slime--poll
          (lambda () (cl-every (lambda (j) (memq (emacs-os-mcp-slime--job-status j)
                                                 '(done aborted debugger)))
                               waiting))
          (if (active-minibuffer-window) 0 0.5)
          (lambda ()
            (let* ((b (sldb-find-buffer thread conn))
                   (prompt (active-minibuffer-window)))
              (funcall
               respond
               (list
                :content
                (list (emacs-os-mcp-protocol-text
                       (emacs-os-mcp-slime--json
                        `((invoked . ((index . ,index)
                                      (name . ,(string-remove-prefix "*" (car restart)))
                                      (thread . ,thread) (level . ,level)))
                          (restart_job
                           . ((job . ,(emacs-os-mcp-slime--job-id job))
                              (status . ,(pcase (emacs-os-mcp-slime--job-status job)
                                           ('aborted "unwound (normal: the restart transferred control)")
                                           ('done "returned (the debugger stays open)")
                                           (s (symbol-name s))))))
                          (debugger_now
                           . ,(if b
                                  `((thread . ,thread)
                                    (level . ,(buffer-local-value 'sldb-level b))
                                    (buffer . ,(buffer-name b)))
                                "closed"))
                          ,@(when prompt
                              `((prompt . ,(format "The restart asks for input in the minibuffer: %S. Answer it with the minibuffer tool."
                                                   (with-current-buffer (window-buffer prompt)
                                                     (minibuffer-prompt))))))
                          (jobs . ,(vconcat (mapcar #'emacs-os-mcp-slime--report-alist
                                                    waiting)))))))))))))))
    respond))

(defun emacs-os-mcp-slime--interrupt (conn job timeout respond)
  "Break into the debugger in JOB's thread on CONN; answer RESPOND."
  (unless (eq (emacs-os-mcp-slime--job-status job) 'running)
    (emacs-os-mcp-protocol-tool-throw
     (format "Job %d is not running (it is %s)." (emacs-os-mcp-slime--job-id job)
             (emacs-os-mcp-slime--job-status job))))
  (let ((thread (emacs-os-mcp-slime--job-thread job))
        (slime-dispatching-connection conn))
    (cond ((slime-use-sigint-for-interrupt conn) (slime-send-sigint))
          (thread (slime-dispatch-event `(:emacs-interrupt ,thread)))
          (t (emacs-os-mcp-protocol-tool-throw
              "The job's Lisp thread is not known yet; try again in a moment.")))
    (emacs-os-mcp-slime--await job timeout respond)))

(defun emacs-os-mcp-lisp-debugger (&optional action restart frame code thread job frames timeout_seconds)
  "Look at and drive the Lisp debugger (SLDB) the user also sees.

MCP Parameters:
  action - \"show\" (default: condition, restarts, backtrace),
      \"restart\" (invoke restart number RESTART, like pressing its
      number in SLDB), \"frame\" (locals, catch tags and source
      location of frame FRAME), \"eval\" (evaluate CODE in frame FRAME,
      like e in SLDB), \"interrupt\" (break a running JOB into the
      debugger, like C-c C-b)
  restart - restart index for restart, as listed by show
  frame - frame index for frame and eval (default 0)
  code - Lisp form for eval
  thread - Lisp thread of the debugger (default: the one entered last)
  job - job to interrupt (default: the newest running job)
  frames - how many backtrace frames show lists (default 20)
  timeout_seconds - wait at most this long (default 5, max 55)"
  (let* ((conn (emacs-os-mcp-slime--connection))
         (action (or action "show"))
         (timeout (or timeout_seconds 5))
         (frame (or frame 0)))
    (if (equal action "interrupt")
        (emacs-os-mcp-slime--interrupt
         conn
         (if job (emacs-os-mcp-slime--find-job job)
           (or (seq-find (lambda (j) (and (eq (emacs-os-mcp-slime--job-status j) 'running)
                                          (eq (emacs-os-mcp-slime--job-conn j) conn)))
                         emacs-os-mcp-slime--jobs)
               (emacs-os-mcp-protocol-tool-throw "No job is running.")))
         timeout (emacs-os-mcp-protocol-defer))
      (let ((buffer (emacs-os-mcp-slime--debugger conn thread))
            (respond (emacs-os-mcp-protocol-defer)))
        (pcase action
          ("show"
           (pcase-let ((`(,th ,level ,condition ,restarts) (emacs-os-mcp-slime--sldb-state buffer)))
             (emacs-os-mcp-slime--in-debugger
              conn buffer "debugger" "backtrace" `(swank:backtrace 0 ,(or frames 20))
              timeout respond
              (lambda (backtrace)
                (append
                 (emacs-os-mcp-slime--debugger-json
                  (list th level condition restarts backtrace) (or frames 20))
                 `((jobs . ,(vconcat (mapcar #'emacs-os-mcp-slime--job-id
                                             (emacs-os-mcp-slime--debugger-jobs conn th))))
                   (open . ,(vconcat
                             (mapcar (lambda (b)
                                       (pcase-let ((`(,th ,lv ,c ,_) (emacs-os-mcp-slime--sldb-state b)))
                                         `((thread . ,th) (level . ,lv)
                                           (condition . ,(emacs-os-mcp-slime--clip (car c) 200)))))
                                     (emacs-os-mcp-slime--debuggers conn))))))))))
          ("restart"
           (unless restart
             (emacs-os-mcp-protocol-tool-throw "Action restart needs restart (an index from show)."))
           (emacs-os-mcp-slime--restart conn buffer restart timeout respond))
          ("frame"
           (emacs-os-mcp-slime--in-debugger
            conn buffer "debugger" (format "frame %d" frame)
            `(cl:list (swank:frame-locals-and-catch-tags ,frame)
                      (swank:frame-source-location ,frame))
            timeout respond
            (lambda (value)
              (pcase-let ((`((,locals ,tags) ,location) value))
                `((frame . ,frame)
                  (locals . ,(vconcat (mapcar (lambda (l)
                                                `((name . ,(plist-get l :name))
                                                  (value . ,(emacs-os-mcp-slime--clip
                                                             (plist-get l :value) 1000))))
                                              locals)))
                  (catch_tags . ,(vconcat tags))
                  (source . ,(emacs-os-mcp-slime--location location)))))))
          ("eval"
           (unless code (emacs-os-mcp-protocol-tool-throw "Action eval needs code."))
           (emacs-os-mcp-slime--in-debugger
            conn buffer "debugger" (format "eval in frame %d" frame)
            `(swank:pprint-eval-string-in-frame
              ,(substring-no-properties code) ,frame (swank:frame-package-name ,frame))
            timeout respond
            (lambda (value) `((frame . ,frame)
                              (value . ,(emacs-os-mcp-slime--clip (string-trim value) 20000))))))
          (_ (emacs-os-mcp-protocol-tool-throw (format "Unknown action %s" action))))
        respond))))

;;; lisp_xref, lisp_describe, lisp_macroexpand

(defun emacs-os-mcp-slime--ask (kind what form package timeout format)
  "Send FORM in PACKAGE as a quick job; FORMAT the value for the report.
KIND and WHAT describe the job.  Answer within TIMEOUT."
  (let ((conn (emacs-os-mcp-slime--connection)))
    (emacs-os-mcp-slime--await
     (emacs-os-mcp-slime--start
      kind what form :conn conn
      :package (or package (emacs-os-mcp-slime--repl-package conn))
      :format (lambda (j) (funcall format (emacs-os-mcp-slime--job-result j))))
     (or timeout 10) (emacs-os-mcp-protocol-defer))))

(defconst emacs-os-mcp-slime--xref-types
  '(("who-calls" . :calls) ("calls-who" . :calls-who)
    ("who-references" . :references) ("who-binds" . :binds)
    ("who-sets" . :sets) ("who-macroexpands" . :macroexpands)
    ("who-specializes" . :specializes))
  "Tool xref types and the swank xref keyword for each.")

(defun emacs-os-mcp-lisp-xref (symbol &optional type package timeout_seconds)
  "Find who calls, references, binds or sets SYMBOL (swank xref).

MCP Parameters:
  symbol - symbol name, e.g. \"foo\" or \"pkg::foo\"
  type - \"who-calls\" (default), \"calls-who\", \"who-references\",
      \"who-binds\", \"who-sets\", \"who-macroexpands\",
      \"who-specializes\"
  package - package to read SYMBOL in (default: the REPL's package)
  timeout_seconds - wait at most this long (default 10, max 55)"
  (let ((key (or (cdr (assoc (or type "who-calls") emacs-os-mcp-slime--xref-types))
                 (emacs-os-mcp-protocol-tool-throw (format "Unknown xref type %s" type)))))
    (emacs-os-mcp-slime--ask
     "xref" (format "%s %s" (or type "who-calls") symbol)
     (if (eq key :calls-who)
         ;; SBCL's swank has no :calls-who, but lists callees.
         `(cl:let ((r (swank:xref :calls-who ,symbol)))
            (cl:if (cl:eq r :not-implemented) (swank:xref :callees ,symbol) r))
       `(swank:xref (quote ,key) ,symbol))
     package timeout_seconds
     (lambda (value)
       (if (eq value :not-implemented)
           `((status . "error")
             (error . ,(format "%s is not implemented by this Lisp." (or type "who-calls"))))
         `((type . ,(or type "who-calls")) (symbol . ,symbol)
           (count . ,(length value))
           (results . ,(emacs-os-mcp-slime--xrefs-json value))))))))

(defun emacs-os-mcp-lisp-describe (name &optional kind package timeout_seconds)
  "Describe a Lisp symbol, like C-c C-d d, C-c C-d a, M-. in SLIME.

MCP Parameters:
  name - symbol name (for apropos: a substring)
  kind - \"symbol\" (default, describe), \"function\", \"documentation\",
      \"arglist\", \"definitions\" (source locations, like M-.),
      \"apropos\" (matching symbols with their kinds and first doc line)
  package - package to read NAME in (default: the REPL's package)
  timeout_seconds - wait at most this long (default 10, max 55)"
  (let* ((kind (or kind "symbol"))
         (text (lambda (value) `((text . ,(emacs-os-mcp-slime--clip (format "%s" (or value "")) 20000))))))
    (pcase kind
      ("symbol" (emacs-os-mcp-slime--ask "describe" name `(swank:describe-symbol ,name)
                                         package timeout_seconds text))
      ("function" (emacs-os-mcp-slime--ask "describe" name `(swank:describe-function ,name)
                                           package timeout_seconds text))
      ("documentation" (emacs-os-mcp-slime--ask "describe" name `(swank:documentation-symbol ,name)
                                                package timeout_seconds text))
      ("arglist"
       (emacs-os-mcp-slime--ask
        "describe" name `(swank:operator-arglist ,name (cl:package-name swank::*buffer-package*))
        package timeout_seconds
        (lambda (value) `((arglist . ,(or value :json-false))))))
      ("definitions"
       (emacs-os-mcp-slime--ask
        "describe" name `(swank:find-definitions-for-emacs ,name) package timeout_seconds
        (lambda (value) `((name . ,name) (definitions . ,(emacs-os-mcp-slime--xrefs-json value))))))
      ("apropos"
       (emacs-os-mcp-slime--ask
        "describe" name `(swank:apropos-list-for-emacs ,name nil nil nil) package timeout_seconds
        (lambda (value)
          `((count . ,(length value))
            (symbols
             . ,(vconcat
                 (mapcar
                  (lambda (p)
                    (cons `(symbol . ,(plist-get p :designator))
                          (cl-loop for (k v) on (cddr p) by #'cddr
                                   collect (cons (intern (string-remove-prefix ":" (symbol-name k)))
                                                 (if (stringp v) (emacs-os-mcp-slime--clip v 200)
                                                   (format "%s" v))))))
                  (seq-take value 200))))))))
      (_ (emacs-os-mcp-protocol-tool-throw (format "Unknown kind %s" kind))))))

(defun emacs-os-mcp-lisp-macroexpand (form &optional mode package timeout_seconds)
  "Macroexpand a Lisp form, like C-c RET and C-c M-m in SLIME.

MCP Parameters:
  form - the form, e.g. \"(with-slots (a) x a)\"
  mode - \"1\" (default, macroexpand-1), \"full\" (macroexpand the
      outer form until it is no macro), \"all\" (every subform),
      \"compiler-macro\" (one compiler-macro expansion)
  package - package to read FORM in (default: the REPL's package)
  timeout_seconds - wait at most this long (default 10, max 55)"
  (let ((fn (pcase (or mode "1")
              ("1" 'swank:swank-macroexpand-1)
              ("full" 'swank:swank-macroexpand)
              ("all" 'swank:swank-macroexpand-all)
              ("compiler-macro" 'swank:swank-compiler-macroexpand-1)
              (_ (emacs-os-mcp-protocol-tool-throw (format "Unknown mode %s" mode))))))
    (emacs-os-mcp-slime--ask
     "macroexpand" (emacs-os-mcp-slime--clip form 200)
     `(,fn ,(substring-no-properties form)) package timeout_seconds
     (lambda (value) `((expansion . ,(emacs-os-mcp-slime--clip value 20000)))))))

;;; lisp_status

(defun emacs-os-mcp-lisp-status ()
  "Report the SLIME connection, open debuggers and recent jobs."
  (let ((conn (and (featurep 'slime)
                   (condition-case nil (emacs-os-mcp-slime--connection) (error nil)))))
    (emacs-os-mcp-slime--json
     (if (not conn)
         `((connected . :json-false)
           (slime_loaded . ,(emacs-os-mcp-slime--bool (featurep 'slime)))
           (next . "Start a Lisp with run_command \"slime\" (or \"slime-connect\" for a running swank)."))
       (let ((slime-dispatching-connection conn))
         `((connected . t)
           (connection . ,(slime-connection-name conn))
           (implementation . ,(format "%s %s" (slime-lisp-implementation-type conn)
                                      (slime-lisp-implementation-version conn)))
           (style . ,(format "%s" (slime-communication-style conn)))
           (pid . ,(slime-pid conn))
           (package . ,(emacs-os-mcp-slime--repl-package conn))
           (pending_requests . ,(length (slime-rex-continuations conn)))
           (debuggers
            . ,(vconcat
                (mapcar (lambda (b)
                          (pcase-let ((`(,th ,lv ,c ,r) (emacs-os-mcp-slime--sldb-state b)))
                            `((thread . ,th) (level . ,lv)
                              (condition . ,(emacs-os-mcp-slime--clip (car c) 200))
                              (type . ,(emacs-os-mcp-slime--condition-type c))
                              (restarts . ,(length r))
                              (buffer . ,(buffer-name b))
                              (visible . ,(emacs-os-mcp-slime--bool (get-buffer-window b 'visible))))))
                        (emacs-os-mcp-slime--debuggers conn))))
           (jobs
            . ,(vconcat
                (mapcar (lambda (j)
                          `((job . ,(emacs-os-mcp-slime--job-id j))
                            (kind . ,(emacs-os-mcp-slime--job-kind j))
                            (status . ,(symbol-name (emacs-os-mcp-slime--job-status j)))
                            (what . ,(emacs-os-mcp-slime--job-what j))
                            (seconds . ,(/ (round (* 100 (- (or (emacs-os-mcp-slime--job-finished j)
                                                                (float-time))
                                                             (emacs-os-mcp-slime--job-started j))))
                                           100.0))))
                        (seq-take (seq-remove (lambda (j) (member (emacs-os-mcp-slime--job-kind j)
                                                                  '("debugger" "restart")))
                                              emacs-os-mcp-slime--jobs)
                                  10))))))))))

;;; Registration

(defun emacs-os-mcp-slime-wanted-p ()
  "Return non-nil if the Common Lisp tools should be offered."
  (pcase emacs-os-mcp-slime-tools
    ('auto (or (featurep 'slime) (locate-library "slime") nil))
    (value value)))

(defconst emacs-os-mcp-slime-instructions
  "\nCommon Lisp (SLIME): lisp_eval evaluates asynchronously and never blocks Emacs; if Lisp signals, the result has the condition, restarts and backtrace while SLDB stays open for the user: settle it with lisp_debugger (restart, frame locals, eval in frame, interrupt a slow job). lisp_compile (file, form at line, ASDF system) returns compiler notes with file:line. lisp_xref, lisp_describe (incl. definitions = M-.), lisp_macroexpand, lisp_status. Start a Lisp with run_command slime."
  "Appended to the server instructions when the Lisp tools are offered.")

(defun emacs-os-mcp-slime-register ()
  "Register the Common Lisp tools if wanted; return non-nil if so."
  (when (emacs-os-mcp-slime-wanted-p)
    (let ((ro '((readOnlyHint . t) (openWorldHint . :json-false)))
          (act '((readOnlyHint . :json-false) (destructiveHint . t)
                 (openWorldHint . :json-false)))
          (big '((anthropic/maxResultSizeChars . 200000))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-eval :id "lisp_eval" :title "Eval Common Lisp"
       :description "Evaluate Common Lisp forms in the Lisp the user's SLIME is connected to, in a fresh worker thread (the REPL and its history are untouched). Asynchronous: Emacs never blocks. Returns JSON: printed values, captured output and the package. If Lisp signals, status is \"debugger\": the condition (type, message), the restarts and the top frames, and the SLDB buffer is open for the user; continue with lisp_debugger. If it takes longer than timeout_seconds, status is \"running\" with a job number: collect it later with job, or interrupt it with lisp_debugger."
       :annotations act :meta big
       :param-schemas '(("timeout_seconds" (type . "number")) ("job" (type . "integer"))
                        ("max_chars" (type . "integer"))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-compile :id "lisp_compile" :title "Compile Lisp"
       :description "Compile and load Lisp code the way C-c C-k (a file), C-c C-c (the toplevel form at a line) or asdf:load-system (a system) do, and return JSON: success, a summary, and every compiler note as {severity, message, file, line, column, context} (line 1-based, column 0-based as in Emacs, so file_open takes them as they are). Notes are also highlighted in open buffers, as for the user. Errors while loading open the debugger, as lisp_eval does."
       :annotations act :meta big
       :param-schemas '(("line" (type . "integer")) ("no_load" (type . "boolean"))
                        ("timeout_seconds" (type . "number")) ("job" (type . "integer"))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-debugger :id "lisp_debugger" :title "Lisp debugger"
       :description "The SLDB debugger, shared with the user (its buffer stays on their screen): show the condition, restarts and backtrace; invoke a restart by index (the reply says whether the debugger closed and what the waiting evaluation returned); see a frame's locals and source location; evaluate a form in a frame; or interrupt a running job into the debugger."
       :annotations act
       :param-schemas '(("action" (type . "string")
                         (enum . ["show" "restart" "frame" "eval" "interrupt"]))
                        ("restart" (type . "integer")) ("frame" (type . "integer"))
                        ("thread" (type . "integer")) ("job" (type . "integer"))
                        ("frames" (type . "integer")) ("timeout_seconds" (type . "number"))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-xref :id "lisp_xref" :title "Lisp cross-reference"
       :description "Cross-reference a Common Lisp symbol through swank: who calls it, what it calls, who references, binds or sets a variable, who macroexpands a macro, who specializes a class. Returns JSON results with file, line and column."
       :annotations ro
       :param-schemas `(("type" (type . "string")
                         (enum . ,(vconcat (mapcar #'car emacs-os-mcp-slime--xref-types))))
                        ("timeout_seconds" (type . "number"))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-describe :id "lisp_describe" :title "Describe Lisp symbol"
       :description "Ask the Lisp image about a symbol: describe it, its function, documentation or arglist, where it is defined (like M-.: file, line, column), or apropos for matching symbols."
       :annotations ro :meta big
       :param-schemas '(("kind" (type . "string")
                         (enum . ["symbol" "function" "documentation" "arglist"
                                  "definitions" "apropos"]))
                        ("timeout_seconds" (type . "number"))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-macroexpand :id "lisp_macroexpand" :title "Macroexpand"
       :description "Macroexpand a Common Lisp form in the image: once, fully at the top, every subform, or one compiler-macro step."
       :annotations ro
       :param-schemas '(("mode" (type . "string") (enum . ["1" "full" "all" "compiler-macro"]))
                        ("timeout_seconds" (type . "number"))))
      (emacs-os-mcp-protocol-register-tool
       #'emacs-os-mcp-lisp-status :id "lisp_status" :title "Lisp status"
       :description "Whether SLIME is connected, to which Lisp (implementation, version, communication style, pid), the REPL's package, open debuggers (thread, level, condition) and recent jobs. Call it before other lisp_* tools if unsure."
       :annotations ro)
      t)))

(provide 'emacs-os-mcp-slime)
;;; emacs-os-mcp-slime.el ends here
