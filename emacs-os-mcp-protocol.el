;;; emacs-os-mcp-protocol.el --- MCP JSON-RPC core for emacs-os-mcp -*- lexical-binding: t; -*-

;; Copyright (C) 2025-2026 Laurynas Biveinis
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

;; The Model Context Protocol (JSON-RPC 2.0) layer of emacs-os-mcp:
;; tool registry, input schemas generated from handler docstrings,
;; protocol version negotiation, and `initialize' / `ping' /
;; `tools/list' / `tools/call' dispatch.
;;
;; This is a hard fork of mcp-server-lib.el 0.5.0 by Laurynas
;; Biveinis (https://github.com/laurynas-biveinis/mcp-server-lib.el,
;; commit e93ef3a), GPLv3.  Kept from upstream: the "MCP Parameters:"
;; docstring convention and its parser, `:param-schemas' validation and
;; schema generation, JSON-RPC validation.  Changed for emacs-os-mcp:
;;
;; - transport-agnostic entry point that can answer later (deferred
;;   tool results, needed by tools that wait on the live Emacs);
;; - tool results may carry several content blocks, including images;
;; - every failure inside a tool is a result with isError, never a
;;   JSON-RPC internal error, so the model can read it and adapt;
;; - protocol version negotiation (2025-11-25, 2025-06-18, 2025-03-26),
;;   `ping', tool annotations and `_meta', deterministic tool order;
;; - JSON `false' arguments arrive as nil, arrays as lists; bad
;;   arguments are a result with isError, not a JSON-RPC error;
;; - no metrics, no resources, no emacsclient stdio script;
;; - an optional `emacs' argument on every tool, added here, which names
;;   the Emacs instance to run the call in (`emacs-os-mcp-protocol-route-function').
;;
;; Writing a tool:
;;
;;   (defun my-tool (path &optional line)
;;     "Open PATH.
;;
;;   MCP Parameters:
;;     path - file to open
;;     line - line to jump to"
;;     ...)
;;   (emacs-os-mcp-protocol-register-tool
;;    #'my-tool :id "open" :description "Open a file."
;;    :param-schemas '(("line" (type . "integer"))))
;;
;; A handler returns a string, nil, or a result plist
;; (:content LIST-OF-BLOCKS :is-error BOOL).  Build blocks with
;; `emacs-os-mcp-protocol-text' and `emacs-os-mcp-protocol-image'.
;; To answer later, take `(emacs-os-mcp-protocol-defer)' (a function of
;; one argument, the eventual handler result) and return it unchanged.

;;; Code:

(require 'cl-lib)
(require 'subr-x)
(require 'help-fns)

;;; Constants

(defconst emacs-os-mcp-protocol-versions
  '("2025-11-25" "2025-06-18" "2025-03-26")
  "MCP protocol versions this server speaks, newest first.")

(defconst emacs-os-mcp-protocol-error-parse -32700)
(defconst emacs-os-mcp-protocol-error-invalid-request -32600)
(defconst emacs-os-mcp-protocol-error-method-not-found -32601)
(defconst emacs-os-mcp-protocol-error-invalid-params -32602)
(defconst emacs-os-mcp-protocol-error-internal -32603)

(define-error 'emacs-os-mcp-protocol-tool-error "MCP tool error" 'user-error)
(define-error 'emacs-os-mcp-protocol-invalid-params "MCP invalid parameters")

(defconst emacs-os-mcp-protocol--param-indent-min 2)
(defconst emacs-os-mcp-protocol--param-indent-max 4)
(defconst emacs-os-mcp-protocol--continuation-indent-min 6)

;;; State

(defvar emacs-os-mcp-protocol--tools (make-hash-table :test 'equal)
  "Tool id -> plist (:handler :description :schema :title :annotations :meta).")

(defvar emacs-os-mcp-protocol--tool-order nil
  "Tool ids in registration order, for a deterministic `tools/list'.")

(defvar emacs-os-mcp-protocol-server-info
  '((name . "emacs-os-mcp") (title . "Live Emacs") (version . "0.1.0"))
  "The `serverInfo' object sent in `initialize'.")

(defvar emacs-os-mcp-protocol-instructions nil
  "The `instructions' string sent in `initialize', or nil.")

(defvar emacs-os-mcp-protocol-result-filter nil
  "Function called with each tool result plist before it is sent.
It receives (:content LIST :is-error BOOL) and returns a plist of the
same shape.  emacs-os-mcp uses it to append the live event journal.")

(defvar emacs-os-mcp-protocol-log nil
  "When non-nil, log every JSON-RPC message to *emacs-os-mcp-log*.")

(defvar emacs-os-mcp-protocol-route-function nil
  "Function that routes tool calls to other Emacs instances, or nil.
When non-nil, every tool gets an optional string argument `emacs'.  A
tools/call that sets it calls this function with (NAME ID PARAMS
RESPOND ALIVE-P), where PARAMS no longer hold `emacs'.  It returns nil
to run the call here, or what `emacs-os-mcp-protocol-process' returns:
a JSON response, or `deferred' after arranging for RESPOND to be called
with the response bytes later.")

(defconst emacs-os-mcp-protocol--route-schema
  '((type . "string")
    (description . "Name of the Emacs to run this in (see emacs_list); omit for the default Emacs"))
  "Input schema of the `emacs' argument every tool gets when routing.")

(defvar emacs-os-mcp-protocol--deferring nil
  "Inside a tool handler: the function that sends its eventual result.")

;;; JSON helpers

;; The native JSON functions (always built in since Emacs 30): objects
;; are alists with symbol keys (or hash tables), arrays are vectors, nil
;; is null and `:json-false' is false.  A list is never an array.

(defun emacs-os-mcp-protocol-parse (string)
  "Parse the JSON in STRING (UTF-8 bytes or text) into Lisp.
Objects become alists with symbol keys, arrays vectors, null and {}
nil, false `:json-false' and true t."
  (json-parse-string string :object-type 'alist :array-type 'array
                     :null-object nil :false-object :json-false))

(defun emacs-os-mcp-protocol--clean (object)
  "Return OBJECT with every string turned into valid Unicode.
Raw bytes and lone surrogates become U+FFFD."
  (cond ((stringp object)
         (concat (mapcar (lambda (c)
                           (if (or (>= c #x110000) (<= #xD800 c #xDFFF)) #xFFFD c))
                         (if (multibyte-string-p object)
                             object
                           (string-to-multibyte object)))))
        ((vectorp object) (vconcat (mapcar #'emacs-os-mcp-protocol--clean object)))
        ((consp object)
         (mapcar (lambda (cell)
                   (if (consp cell)
                       (cons (car cell) (emacs-os-mcp-protocol--clean (cdr cell)))
                     cell))
                 object))
        (t object)))

(defun emacs-os-mcp-protocol--encode (object)
  "Encode OBJECT as a JSON string of UTF-8 bytes.
Strings that are not valid Unicode, such as text read from a binary
file, are cleaned with `emacs-os-mcp-protocol--clean' and retried."
  (condition-case nil
      (json-serialize object :null-object nil :false-object :json-false)
    (wrong-type-argument
     (json-serialize (emacs-os-mcp-protocol--clean object)
                     :null-object nil :false-object :json-false))))

(defun emacs-os-mcp-protocol--response (id result)
  "Return a JSON-RPC response for ID with RESULT."
  (emacs-os-mcp-protocol--encode
   `((jsonrpc . "2.0") (id . ,id) (result . ,result))))

(defun emacs-os-mcp-protocol--error (id code message &optional data)
  "Return a JSON-RPC error for ID with CODE, MESSAGE and optional DATA."
  (emacs-os-mcp-protocol--encode
   `((jsonrpc . "2.0") (id . ,id)
     (error . ((code . ,code) (message . ,message)
               ,@(when data `((data . ,data))))))))

(defun emacs-os-mcp-protocol--log (direction text)
  "Log TEXT in DIRECTION (\"->\" or \"<-\") when logging is on."
  (when emacs-os-mcp-protocol-log
    (with-current-buffer (get-buffer-create "*emacs-os-mcp-log*")
      (let ((inhibit-read-only t))
        (goto-char (point-max))
        (insert (format-time-string "%T ") direction " "
                (if (> (length text) 2000)
                    (concat (substring text 0 2000) "...[truncated]")
                  text)
                "\n")))))

(defun emacs-os-mcp-protocol--json-value (value)
  "Turn parsed JSON VALUE into plain Lisp: false is nil, arrays are lists."
  (cond ((eq value :json-false) nil)
        ((vectorp value) (mapcar #'emacs-os-mcp-protocol--json-value value))
        ((and (consp value) (consp (car value)) (symbolp (caar value)))
         (mapcar (lambda (cell)
                   (cons (car cell)
                         (emacs-os-mcp-protocol--json-value (cdr cell))))
                 value))
        (t value)))

;;; Content blocks

(defun emacs-os-mcp-protocol-text (text)
  "Return a text content block holding TEXT."
  `((type . "text") (text . ,(if (stringp text) text (format "%s" text)))))

(defun emacs-os-mcp-protocol-image (data mime-type)
  "Return an image content block of raw bytes DATA with MIME-TYPE."
  `((type . "image")
    (data . ,(base64-encode-string
              (if (multibyte-string-p data)
                  (encode-coding-string data 'binary)
                data)
              t))
    (mimeType . ,mime-type)))

(defun emacs-os-mcp-protocol-tool-throw (message)
  "Fail the current tool with MESSAGE (sent as a result with isError)."
  (signal 'emacs-os-mcp-protocol-tool-error (list message)))

(defun emacs-os-mcp-protocol-defer ()
  "Defer the current tool call; return the function that answers it.
Call this inside a tool handler and return its value from the handler.
Later, call the returned function once with the handler result (a
string, nil, or a result plist).  Calling it more than once is a no-op."
  (or emacs-os-mcp-protocol--deferring
      (error "emacs-os-mcp-protocol-defer called outside a tool handler")))

;;; Docstring parameters and schemas (from mcp-server-lib.el)

(defun emacs-os-mcp-protocol--param-matches-p (param-name arg)
  "Return t if PARAM-NAME is the name of ARG."
  (string= param-name (symbol-name arg)))

(defun emacs-os-mcp-protocol--check-param (param-name arglist descriptions)
  "Signal unless PARAM-NAME is a new parameter of ARGLIST.
DESCRIPTIONS holds the parameters seen so far."
  (when (assoc param-name descriptions)
    (error "Duplicate parameter '%s' in MCP Parameters" param-name))
  (unless (cl-member param-name arglist
                     :test #'emacs-os-mcp-protocol--param-matches-p)
    (error "Parameter '%s' in MCP Parameters not in function args %S"
           param-name arglist)))

(defun emacs-os-mcp-protocol--param-descriptions (docstring arglist)
  "Return an alist of parameter descriptions parsed from DOCSTRING.
The docstring has an \"MCP Parameters:\" section; each parameter is a
line indented 2-4 spaces, \"name - description\", optionally followed
by continuation lines indented 6 or more spaces.  Every parameter in
ARGLIST must be described."
  (dolist (arg arglist)
    (unless (symbolp arg)
      (error "Non-symbol in function arglist: %S" arg)))
  (let ((descriptions nil))
    (when (and docstring
               (string-match
                "MCP Parameters:[\n\r]+\\(\\(?:[ \t]+[^ \t\n\r].*[\n\r]*\\)*\\)"
                docstring))
      (let ((params-text (match-string 1 docstring))
            (param-regex
             (format "^[ ]\\{%d,%d\\}\\([^ \t\n\r]+\\)[ \t]*-[ \t]*\\(.*\\)$"
                     emacs-os-mcp-protocol--param-indent-min
                     emacs-os-mcp-protocol--param-indent-max))
            (continuation-regex
             (format "^[ ]\\{%d,\\}\\(.*\\)$"
                     emacs-os-mcp-protocol--continuation-indent-min))
            current-param current-desc)
        (with-temp-buffer
          (insert params-text)
          (goto-char (point-min))
          (while (not (eobp))
            (cond
             ((looking-at param-regex)
              (when current-param
                (emacs-os-mcp-protocol--check-param
                 current-param arglist descriptions)
                (push (cons current-param (string-trim current-desc))
                      descriptions))
              (setq current-param (match-string 1)
                    current-desc (match-string 2)))
             ((looking-at continuation-regex)
              (unless current-param
                (error "Continuation line without parameter: %S"
                       (string-trim (match-string 0))))
              (setq current-desc (concat current-desc " " (match-string 1)))))
            (forward-line))
          (when current-param
            (emacs-os-mcp-protocol--check-param
             current-param arglist descriptions)
            (push (cons current-param (string-trim current-desc))
                  descriptions)))))
    (dolist (arg arglist)
      (let ((name (symbol-name arg)))
        (unless (or (member name '("&optional" "&rest"))
                    (assoc name descriptions))
          (error "Function parameter '%s' missing from MCP Parameters"
                 name))))
    descriptions))

(defconst emacs-os-mcp-protocol--schema-types
  '("string" "number" "integer" "boolean" "array" "object" "null"))

(defun emacs-os-mcp-protocol--schema-field (schema name)
  "Return the field of alist SCHEMA whose key is spelled NAME."
  (cl-find name schema :key (lambda (f) (format "%s" (car f)))
           :test #'string=))

(defun emacs-os-mcp-protocol--schema-type-p (type)
  "Return non-nil if TYPE is a JSON Schema type name or vector of them."
  (let ((name-p (lambda (n) (and (stringp n)
                                 (member n emacs-os-mcp-protocol--schema-types)))))
    (if (vectorp type)
        (let ((names (append type nil)))
          (and names (cl-every name-p names)
               (equal names (delete-dups (copy-sequence names)))))
      (funcall name-p type))))

(defun emacs-os-mcp-protocol--check-param-schemas (param-schemas arglist)
  "Signal unless PARAM-SCHEMAS is a valid schema alist for ARGLIST."
  (unless (proper-list-p param-schemas)
    (error "Tool :param-schemas must be a list"))
  (let (seen)
    (dolist (entry param-schemas)
      (unless (and (consp entry) (stringp (car entry)))
        (error "Tool :param-schemas names must be strings, got %S" entry))
      (let ((name (car entry)) (schema (cdr entry)))
        (when (member name seen)
          (error "Duplicate parameter '%s' in :param-schemas" name))
        (push name seen)
        (unless (and (not (string= name "&optional"))
                     (cl-member name arglist
                                :test #'emacs-os-mcp-protocol--param-matches-p))
          (error "Parameter '%s' in :param-schemas not in function args %S"
                 name arglist))
        (unless (and (consp schema) (proper-list-p schema)
                     (cl-every #'consp schema))
          (error "Schema for '%s' must be a non-empty alist" name))
        (condition-case nil
            (ignore (json-serialize schema :null-object nil :false-object :json-false))
          (error (error "Schema for '%s' cannot be encoded as JSON \
(use symbol keys and vectors for arrays): %S" name schema)))
        (when (emacs-os-mcp-protocol--schema-field schema "description")
          (error "Schema for '%s' must not set description" name))
        (when-let* ((type (emacs-os-mcp-protocol--schema-field schema "type")))
          (unless (emacs-os-mcp-protocol--schema-type-p (cdr type))
            (error "Schema for '%s' has an invalid type: %S"
                   name (cdr type))))))))

(defun emacs-os-mcp-protocol--schema (func &optional param-schemas)
  "Return the JSON input schema of tool handler FUNC.
PARAM-SCHEMAS maps parameter names to schema fragments that replace
the default string type."
  (let ((arglist (help-function-arglist func t)))
    (when (memq '&rest arglist)
      (error "MCP tool handlers do not support &rest parameters"))
    (emacs-os-mcp-protocol--check-param-schemas param-schemas arglist)
    (let ((descriptions (emacs-os-mcp-protocol--param-descriptions
                         (documentation func t) arglist))
          properties required seen-optional)
      (dolist (arg arglist)
        (let ((name (symbol-name arg)))
          (if (string= name "&optional")
              (setq seen-optional t)
            (let ((schema (or (cdr (assoc name param-schemas))
                              '((type . "string"))))
                  (description (cdr (assoc name descriptions))))
              (when description
                (setq schema (cons `(description . ,description) schema)))
              (push (cons (intern name) schema) properties)
              (unless seen-optional (push name required))))))
      (if properties
          `((type . "object")
            (properties . ,(nreverse properties))
            (required . ,(vconcat (nreverse required)))
            (additionalProperties . :json-false))
        `((type . "object")
          (properties . ,(make-hash-table))
          (additionalProperties . :json-false))))))

;;; Registry

(cl-defun emacs-os-mcp-protocol-register-tool
    (handler &key id description title annotations meta param-schemas)
  "Register HANDLER as the MCP tool ID.
DESCRIPTION is what the model reads.  TITLE is a human label.
ANNOTATIONS is an alist of MCP tool annotations, for example
\\='((readOnlyHint . t)).  META is an alist sent as the tool's `_meta'.
PARAM-SCHEMAS maps parameter names to JSON schema fragments.
Registering an existing ID replaces it."
  (unless (functionp handler) (error "Tool handler must be a function"))
  (unless (and (stringp id) (string-match-p "\\`[A-Za-z0-9_.-]\\{1,64\\}\\'" id))
    (error "Tool :id must be 1-64 chars of [A-Za-z0-9_.-]: %S" id))
  (unless (stringp description) (error "Tool %s needs a :description" id))
  (puthash id (list :handler handler
                    :description description
                    :title title
                    :annotations annotations
                    :meta meta
                    :schema (emacs-os-mcp-protocol--schema handler param-schemas))
           emacs-os-mcp-protocol--tools)
  (unless (member id emacs-os-mcp-protocol--tool-order)
    (setq emacs-os-mcp-protocol--tool-order
          (append emacs-os-mcp-protocol--tool-order (list id))))
  id)

(defun emacs-os-mcp-protocol-unregister-tool (id)
  "Remove the tool ID."
  (remhash id emacs-os-mcp-protocol--tools)
  (setq emacs-os-mcp-protocol--tool-order
        (delete id emacs-os-mcp-protocol--tool-order)))

(defun emacs-os-mcp-protocol-clear-tools ()
  "Remove every registered tool."
  (clrhash emacs-os-mcp-protocol--tools)
  (setq emacs-os-mcp-protocol--tool-order nil))

;;; Method handlers

(defun emacs-os-mcp-protocol--initialize (id params)
  "Answer `initialize' request ID with PARAMS, negotiating the version."
  (let* ((asked (alist-get 'protocolVersion params))
         (version (if (member asked emacs-os-mcp-protocol-versions)
                      asked
                    (car emacs-os-mcp-protocol-versions))))
    (emacs-os-mcp-protocol--response
     id
     `((protocolVersion . ,version)
       (capabilities . ((tools . ((listChanged . :json-false)))))
       (serverInfo . ,emacs-os-mcp-protocol-server-info)
       ,@(when emacs-os-mcp-protocol-instructions
           `((instructions . ,emacs-os-mcp-protocol-instructions)))))))

(defun emacs-os-mcp-protocol--routed-schema (schema)
  "Return input SCHEMA with the `emacs' argument added when routing."
  (if (not emacs-os-mcp-protocol-route-function)
      schema
    (let ((props (alist-get 'properties schema)))
      (cons `(properties
              . ,(append (and (consp props) props)
                         `((emacs . ,emacs-os-mcp-protocol--route-schema))))
            (assq-delete-all 'properties (copy-alist schema))))))

(defun emacs-os-mcp-protocol-error-response (id message)
  "Return a JSON-RPC response for ID with an isError result saying MESSAGE.
The result filter is not applied."
  (emacs-os-mcp-protocol--response
   id `((content . [((type . "text") (text . ,message))])
        (isError . t))))

(defun emacs-os-mcp-protocol--tools-list (id)
  "Answer `tools/list' request ID."
  (emacs-os-mcp-protocol--response
   id
   `((tools
      . ,(vconcat
          (mapcar
           (lambda (tool-id)
             (let ((tool (gethash tool-id emacs-os-mcp-protocol--tools)))
               `((name . ,tool-id)
                 ,@(when (plist-get tool :title)
                     `((title . ,(plist-get tool :title))))
                 (description . ,(plist-get tool :description))
                 (inputSchema . ,(emacs-os-mcp-protocol--routed-schema
                                  (plist-get tool :schema)))
                 ,@(when (plist-get tool :annotations)
                     `((annotations . ,(plist-get tool :annotations))))
                 ,@(when (plist-get tool :meta)
                     `((_meta . ,(plist-get tool :meta)))))))
           (cl-remove-if-not
            (lambda (tool-id) (gethash tool-id emacs-os-mcp-protocol--tools))
            emacs-os-mcp-protocol--tool-order)))))))

(defun emacs-os-mcp-protocol--normalize-result (result)
  "Turn handler RESULT into a plist (:content LIST :is-error BOOL)."
  (cond ((null result) (list :content (list (emacs-os-mcp-protocol-text ""))))
        ((stringp result)
         (list :content (list (emacs-os-mcp-protocol-text result))))
        ((and (consp result) (keywordp (car result)))
         (list :content (or (plist-get result :content)
                            (list (emacs-os-mcp-protocol-text "")))
               :is-error (plist-get result :is-error)))
        (t (list :content (list (emacs-os-mcp-protocol-text
                                 (format "%S" result)))))))

(defun emacs-os-mcp-protocol--error-result (err)
  "Return a result plist with isError describing condition ERR."
  (list :content
        (list (emacs-os-mcp-protocol-text
               (if (memq (car err) '(emacs-os-mcp-protocol-tool-error user-error))
                   (error-message-string err)
                 (format "Lisp error: %s\n%S"
                         (error-message-string err) err))))
        :is-error t))

(defun emacs-os-mcp-protocol--result-json (id result &optional alive-p)
  "Return the JSON-RPC response for request ID carrying tool RESULT plist.
ALIVE-P, when given and returning nil, skips the result filter, so
nothing (such as the event journal) is consumed for a dead client."
  (let ((result (if (and emacs-os-mcp-protocol-result-filter
                         (or (null alive-p) (funcall alive-p)))
                    (condition-case err
                        (funcall emacs-os-mcp-protocol-result-filter result)
                      (error
                       (plist-put result :content
                                  (append (plist-get result :content)
                                          (list (emacs-os-mcp-protocol-text
                                                 (format "[result filter failed: %S]"
                                                         err)))))))
                  result)))
    (emacs-os-mcp-protocol--response
     id
     `((content . ,(vconcat (plist-get result :content)))
       (isError . ,(if (plist-get result :is-error) t :json-false))))))

(defun emacs-os-mcp-protocol--arguments (handler args)
  "Return the positional argument list for HANDLER from JSON ARGS alist."
  (let ((arglist (help-function-arglist handler t))
        (provided (mapcar #'car args))
        required expected values seen-optional)
    (dolist (param arglist)
      (if (eq param '&optional)
          (setq seen-optional t)
        (push param expected)
        (unless seen-optional (push param required))))
    (dolist (param required)
      (unless (memq param provided)
        (signal 'emacs-os-mcp-protocol-invalid-params
                (list (format "Missing required parameter: %s" param)))))
    (dolist (param provided)
      (unless (memq param expected)
        (signal 'emacs-os-mcp-protocol-invalid-params
                (list (format "Unexpected parameter: %s" param)))))
    (dolist (param arglist)
      (unless (eq param '&optional)
        (push (emacs-os-mcp-protocol--json-value (alist-get param args))
              values)))
    (nreverse values)))

(defun emacs-os-mcp-protocol--tools-call (id params respond alive-p)
  "Run the tool named in PARAMS for request ID, here or in another Emacs.
Return the JSON response, or `deferred' after arranging for RESPOND to
be called with it later.  ALIVE-P tells whether the client is still
connected.  The `emacs' argument is taken out of PARAMS here, before
the tool sees its arguments; see `emacs-os-mcp-protocol-route-function'."
  (let* ((args (alist-get 'arguments params))
         (target (and emacs-os-mcp-protocol-route-function
                      (consp args) (assq 'emacs args)
                      (cdr (assq 'emacs args)))))
    (when (and emacs-os-mcp-protocol-route-function (consp args) (assq 'emacs args))
      (setq params (cons (cons 'arguments (assq-delete-all 'emacs (copy-alist args)))
                         (assq-delete-all 'arguments (copy-alist params)))))
    (cond
     ((and target (not (stringp target)))
      (emacs-os-mcp-protocol-error-response
       id "The emacs argument must be an instance name (a string); see emacs_list"))
     ((or (null target) (string-empty-p target))
      (emacs-os-mcp-protocol--tools-call-here id params respond alive-p))
     (t
      (or (funcall emacs-os-mcp-protocol-route-function target id params respond alive-p)
          (emacs-os-mcp-protocol--tools-call-here id params respond alive-p))))))

(defun emacs-os-mcp-protocol--tools-call-here (id params respond alive-p)
  "Run the tool named in PARAMS for request ID in this Emacs.
See `emacs-os-mcp-protocol--tools-call' for RESPOND and ALIVE-P."
  (let* ((name (alist-get 'name params))
         (tool (and (stringp name) (gethash name emacs-os-mcp-protocol--tools))))
    (if (not tool)
        (emacs-os-mcp-protocol--error
         id emacs-os-mcp-protocol-error-invalid-params
         (format "Unknown tool: %s" name))
      (let* ((handler (plist-get tool :handler))
             (answered nil)
             (deferred
              (lambda (result)
                (unless answered
                  (setq answered t)
                  (funcall respond
                           (emacs-os-mcp-protocol--result-json
                            id (condition-case err
                                   (emacs-os-mcp-protocol--normalize-result result)
                                 (error (emacs-os-mcp-protocol--error-result err)))
                            alive-p)))))
             (outcome
              (condition-case err
                  (let* ((args (emacs-os-mcp-protocol--arguments
                                handler (alist-get 'arguments params)))
                         (emacs-os-mcp-protocol--deferring deferred)
                         (value (apply handler args)))
                    (if (eq value deferred)
                        'deferred
                      (emacs-os-mcp-protocol--normalize-result value)))
                (emacs-os-mcp-protocol-invalid-params (cons 'invalid err))
                (quit (list :content (list (emacs-os-mcp-protocol-text
                                            "Quit: the tool was interrupted (C-g)."))
                            :is-error t))
                (error (emacs-os-mcp-protocol--error-result err)))))
        (pcase outcome
          ('deferred 'deferred)
          ;; Bad arguments are a tool result the model can read and fix.
          (`(invalid . ,err)
           (setq answered t)
           (emacs-os-mcp-protocol--result-json
            id (list :content (list (emacs-os-mcp-protocol-text
                                     (concat (cadr err) ". Check the tool's input schema.")))
                     :is-error t)
            alive-p))
          (_ (setq answered t)
             (emacs-os-mcp-protocol--result-json id outcome alive-p)))))))

;;; Entry point

(defun emacs-os-mcp-protocol-process (json-bytes respond &optional alive-p)
  "Process one JSON-RPC message JSON-BYTES (UTF-8 bytes or a string).
Return the JSON response as UTF-8 bytes, `notification' when the
message needs no answer, or `deferred' when the answer will come later
through RESPOND, a function of one argument (the response bytes).
ALIVE-P, if given, returns nil once the client has gone away."
  (emacs-os-mcp-protocol--log "->" (if (multibyte-string-p json-bytes)
                                       json-bytes
                                     (decode-coding-string json-bytes 'utf-8 t)))
  (let ((respond (lambda (json)
                   (emacs-os-mcp-protocol--log "<-" json)
                   (funcall respond json)))
        request reply)
    (condition-case err
        (setq request (emacs-os-mcp-protocol-parse json-bytes))
      (error (setq reply (emacs-os-mcp-protocol--error
                          nil emacs-os-mcp-protocol-error-parse
                          (format "Parse error: %s" (error-message-string err))))))
    (unless reply
      (setq reply
            (condition-case err
                (emacs-os-mcp-protocol--dispatch request respond alive-p)
              (error (emacs-os-mcp-protocol--error
                      (and (listp request) (alist-get 'id request))
                      emacs-os-mcp-protocol-error-internal
                      (format "Internal error: %s" (error-message-string err)))))))
    (when (stringp reply) (emacs-os-mcp-protocol--log "<-" reply))
    reply))

(defun emacs-os-mcp-protocol--dispatch (request respond alive-p)
  "Validate and dispatch parsed JSON-RPC REQUEST.
See `emacs-os-mcp-protocol-process' for RESPOND and ALIVE-P."
  (if (not (and (listp request) (consp (car-safe request))))
      (emacs-os-mcp-protocol--error
       nil emacs-os-mcp-protocol-error-invalid-request
       "Invalid Request: expected a single JSON-RPC object")
    (let* ((id (alist-get 'id request))
           (has-id (assq 'id request))
           (method (alist-get 'method request))
           (params (alist-get 'params request)))
      (cond
       ((not (equal (alist-get 'jsonrpc request) "2.0"))
        (emacs-os-mcp-protocol--error
         id emacs-os-mcp-protocol-error-invalid-request
         "Invalid Request: not JSON-RPC 2.0"))
       ;; Responses to server requests and notifications need no answer.
       ((not method) 'notification)
       ((not has-id) 'notification)
       ((equal method "initialize")
        (emacs-os-mcp-protocol--initialize id params))
       ((equal method "ping")
        (emacs-os-mcp-protocol--response id (make-hash-table)))
       ((equal method "tools/list")
        (emacs-os-mcp-protocol--tools-list id))
       ((equal method "tools/call")
        (emacs-os-mcp-protocol--tools-call id params respond alive-p))
       (t
        (emacs-os-mcp-protocol--error
         id emacs-os-mcp-protocol-error-method-not-found
         (format "Method not found: %s" method)))))))

(provide 'emacs-os-mcp-protocol)
;;; emacs-os-mcp-protocol.el ends here
