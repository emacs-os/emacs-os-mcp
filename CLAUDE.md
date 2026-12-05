# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Project Overview

**emacs-os-mcp** is a Model Context Protocol server written in pure Emacs Lisp. It runs inside the user's live Emacs and lets an agent in another terminal (Claude Code, OpenCode, any MCP client speaking Streamable HTTP) use Emacs the way a person does. The agent can:

- `M-x` commands and answer their prompts
- press keys and type
- edit files
- look at the screen
- read the help system
- evaluate Lisp
- notice what happens

Total control is the point. There are no allowlists or confirmation prompts. Safety comes from the edges: the server binds `127.0.0.1`, requires a bearer token, and refuses `Origin` headers. Do not add per-tool restrictions unless asked.

## Architecture

```
MCP client (claude / opencode)  ──HTTP POST /mcp──▶  emacs-os-mcp-http.el   (parse, auth, queue)
                                                         │ timer, one request at a time
                                                         ▼
                                                     emacs-os-mcp-protocol.el (JSON-RPC, tool registry)
                                                         │
                                                         ▼
                                                     emacs-os-mcp-tools.el   (the tools)
                                                         │ unread-command-events
                                                         ▼
                                                     the real command loop  ──▶  events.el journal
```

- **emacs-os-mcp.el** is the entry point. It holds the `defcustom`s, `emacs-os-mcp-mode` (a global minor mode that starts and stops everything), the token file, `emacs-os-mcp-instructions` (sent to clients; keep it under 4096 chars) and the client setup commands.
- **emacs-os-mcp-http.el** is HTTP/1.1 on `make-network-process` (`:coding 'binary`, so lengths are bytes).
  - Anything local can connect, so the filter is hostile-input code. It never signals (`condition-case` around everything, errors become 400), parses strictly (Content-Length digits only, chunk sizes hex only), and caps the head (64 KB), body (16 MB), live connections (32) and time to send a request (10 s).
  - `emacs-os-mcp-http--check` runs Origin, Host, path, token, method and protocol-version checks as soon as the head is parsed, before any body is read.
  - Body bytes are collected in a list and joined once; never re-concatenate per chunk.
  - Requests run from a timer (`emacs-os-mcp-http--run-one`), wrapped in `with-local-quit`. Normally one at a time, but `emacs-os-mcp-http--running` is a stack of recursion depths: a request may start while another is blocked in a nested command loop (a sync eval waiting in a prompt), so the prompt can still be answered.
  - Every request gets exactly one reply: the `unwind-protect` in `--run-one` sends an isError result when a tool exits non-locally (`top-level`, a `throw`, a quit). The protocol returns `deferred` for tools that answer later; nil means nothing was sent.
  - `notifications/cancelled` is handled in the filter path and drops the queued request it names. Requests from clients that hung up are skipped.
  - Responses: JSON or 202. GET and DELETE get 405. A request with an `Origin` header gets 403. A bad token gets 401. Never send a 5xx: Claude Code's protocol probe treats a 5xx as a connection failure.
- **emacs-os-mcp-protocol.el** is a hard fork of mcp-server-lib.el 0.5.0 (GPLv3, credited in the header).
  - Tool schemas come from the handler's `MCP Parameters:` docstring block, plus `:param-schemas`.
  - It handles `initialize` (version negotiation), `ping`, `tools/list` and `tools/call`.
  - Tool failures, including arguments that fail the schema, come back as results with `isError: true`. JSON-RPC errors are only for unknown tools and malformed requests.
  - It does not bind `debug-on-error`: a plain `condition-case` already keeps the debugger out, and binding it would swallow an agent's `(setq debug-on-error ...)`.
  - Deferred results go through `emacs-os-mcp-protocol-defer`.
  - JSON goes through the native `json-parse-string` and `json-serialize`, never `json.el`. Build objects as alists with symbol keys (or a hash table for `{}`), arrays as vectors, nil for null and `:json-false` for false. A list is never an array. Invalid Unicode in strings is replaced with U+FFFD, not an error.
- **emacs-os-mcp-events.el** is the event journal: window and frame changes, `command-error-function`, `set-message-functions`, minibuffer open and close, and EMMS. `emacs-os-mcp--append-events` adds the new events to every tool result.
- **emacs-os-mcp-tools.el** holds the tools and `emacs-os-mcp-tools-register`.
- **emacs-os-mcp-slime.el** holds the optional Common Lisp tools (`lisp_*`). It is loaded with `(require 'emacs-os-mcp-slime nil t)` and never loads SLIME: SLIME functions are `declare-function`ed and every tool checks for SLIME and a connection first. Requests to Lisp are jobs sent with `slime-dispatch-event` (never the synchronous `slime-eval`) in a new worker thread; `slime-event-hooks` sees `:debug` / `:debug-return`, and a job whose rex id is in a `:debug` event's continuations is "in the debugger". Lisp tells Emacs a job's thread (for interrupts) and its output before an error through `:ed-rpc-no-wait` calls to `emacs-os-mcp-slime--from-lisp`. Test fixtures are in `test/fixtures/`.

## Key Design Patterns

- **Act through the command loop, not around it.** Anything a person would do interactively (commands, keys, answering prompts, visiting files, saving) is injected as input:
  - keys go onto `unread-command-events`;
  - closures are queued by `emacs-os-mcp--inject` and run by the private event `emacs-os-mcp-dispatch`, which `emacs-os-mcp-mode` binds in `global-map`.

  That way hooks, undo boundaries, completion UIs and prompts behave as they do for the user.
- **The dispatch event must stay a plain symbol.** A list event such as `(emacs-os-mcp-dispatch ID)` is treated like a mouse click: its second element is read as a buffer position (`args-out-of-range` in short buffers), and `y-or-n-p` answers it with a dialog box.
- **Driving calls run one at a time** (`emacs-os-mcp--drive`). Each call injects its input, waits until Emacs settles, reports, and only then does the next call start. Emacs drops pending input when a command signals, so a finished call clears every closure and dispatch event it left and reports the ones that never ran. Escapes (`minibuffer` cancel and top-level, `send_keys "C-g"` during a command) pass `:now`, skip the queue and run from a timer, so they work while a command is busy or reading keys.
- **Do not inject into a modal reader.** `emacs-os-mcp--modal-reader` refuses closure injection while a transient menu is open, a key sequence is half typed, or a command is reading keys itself (`this-command` is non-nil while Emacs waits). In those cases the agent answers with `send_keys`.
- **Never block on input inside a tool.** A tool that acts defers its reply (`emacs-os-mcp-protocol-defer`) and answers when its driving call finishes. Emacs counts as settled when it is idle for `settle_seconds` with no queued input. The reply is the state snapshot, so the agent sees an open prompt instead of a hung request.
- **Prompt answers belong to one call.** `run_command` let-binds `emacs-os-mcp--answers` to its call's cell around `command-execute`, and the call disarms the cell when it finishes. `minibuffer-setup-hook` pops an answer and injects a closure that delivers it. Calling `exit-minibuffer` directly inside the setup hook fails, because the recursive edit doesn't exist yet. `emacs-os-mcp--deliver` presses a single-key answer as a key when the prompt binds that key to its own command (y/n, `save-some-buffers`), maps "yes"/"no" to y/n, and otherwise inserts the text and exits.
- **Secrets stay hidden.** Password prompts (`emacs-os-mcp-events-secret-minibuffer-p`) are never answered automatically, and their input never reaches the journal or the state snapshot.
- **Read-only tools** (state, buffer_read, help) run directly in the request timer.
- **Bound every output.** Use `emacs-os-mcp--clip`, `emacs-os-mcp--print` (with `print-length` / `print-level` / `print-circle`) and `emacs-os-mcp--redact` (Jellyfin `api_key`).
- **Timeouts:** Claude Code waits 60 s for the first byte by default, so waits are capped at 55 s.
- **Errors:** the user's config has `debug-on-error t`. Bind `debug-on-error nil` inside injected closures and timer bodies that nothing catches, or a `*Backtrace*` recursive edit will catch the error. Code under the protocol's `condition-case` needs no binding.
- **Window positions can be stale** until the next redisplay (`window-end` of a buffer just switched in). Clamp them to the buffer before using them.

## Development Notes

- Emacs 30.1+ is required. Screenshots (`x-export-frames`) need a cairo build and a graphical frame.
- The user loads the package with Elpaca straight from this checkout (`:ensure (:repo "~/repos/emacs-os-mcp")` in `~/.emacs.d/lisp/media.el`), so edits are live after a reload or restart.
- **Never test against the user's running Emacs, and never use `emacsclient`.** Start a disposable `emacs -Q -nw` in tmux with the server on a spare port and a token file in a temp dir:

  ```sh
  cat > /tmp/eomcp-boot.el <<'EOF'
  ;; -*- lexical-binding: t -*-
  (add-to-list 'load-path "~/repos/emacs-os-mcp")
  (require 'emacs-os-mcp)
  (setq emacs-os-mcp-port 18731 emacs-os-mcp-token-file "/tmp/eomcp-token")
  (setq debug-on-error t)          ; like the user's config
  (emacs-os-mcp-mode 1)
  EOF
  tmux new-session -d -s eomcp -x 200 -y 50 "emacs -Q -nw -l /tmp/eomcp-boot.el"
  python3 tools/mcp-test.py 18731 /tmp/eomcp-token call state
  python3 tools/mcp-test.py 18731 /tmp/eomcp-token call run_command '{"command":"find-file","answers":["/tmp/x"]}'
  ```

  For a real client: `claude -p --mcp-config <json> --strict-mcp-config --allowedTools "mcp__emacs__state,..." -- "prompt" < /dev/null`, or `opencode run` from a directory with an `opencode.json` that uses the OpenCode 2.x format (`"mcp": {"servers": {...}}`).

## Git Policy

Never stage, commit, or push unless explicitly told to do so. Any such instruction is a one-time approval for that specific action only — never treat it as recurring authorization for future operations.

## Validation

After modifying code, always run `make test` before finishing. It runs `make checkparens` (balanced parens) and `make bytecompile` (byte-compiles every file with no warnings). Do not consider the task complete if any check fails. For behavior changes, also exercise the change in a disposable Emacs as described above.

## Emacs Lisp Standards

All Elisp follows the GNU Coding Standards and the Emacs Lisp Tips and Conventions (https://www.gnu.org/software/emacs/manual/html_node/elisp/Tips.html).

- **Prefixes:** `emacs-os-mcp-` (public) and `emacs-os-mcp--` (private). Per-file prefixes are `emacs-os-mcp-http-`, `emacs-os-mcp-protocol-` and `emacs-os-mcp-events-`.
- **Tool handlers:**
  - Named `emacs-os-mcp-<tool>`.
  - Their argument names *are* the JSON parameter names, so use snake_case (`prefix_arg`, `timeout_seconds`).
  - Every parameter must be documented under `MCP Parameters:`, indented 2-4 spaces, with continuation lines indented 6+.
- Lexical binding; `cl-lib`, never `cl`. No `defadvice`. Use `add-function` on function variables only.
- **Loading the package must not change Emacs.** Hooks, bindings and advice are installed by `emacs-os-mcp-mode` and removed when it is turned off.
- **Docstrings:** first line is a complete imperative sentence, at most 74 characters. Arguments in UPPERCASE. Lines no wider than 80 characters.
- Error messages start with a capital letter and have no trailing period. Tool-facing failures use `emacs-os-mcp-protocol-tool-throw` and say what to do next.
- Never put closing parens on their own line. No trailing whitespace.

## Working with the Code

To add a tool:
1. Write `emacs-os-mcp-<name>` in `emacs-os-mcp-tools.el`, with an `MCP Parameters:` section.
2. Register it in `emacs-os-mcp-tools-register` with a model-facing `:description`, `:annotations` (`ro` for read-only, `act` otherwise) and `:param-schemas` for every non-string parameter (`integer`, `boolean`, `array` with `items`, `enum`).
3. If it acts interactively, wrap it in `emacs-os-mcp--drive`. Its start function injects through `emacs-os-mcp--inject` or `unread-command-events`. Pass `:check t` when it injects closures. Return what `emacs-os-mcp--drive` returns.
4. Mention it in `emacs-os-mcp-instructions` if the agent would otherwise not know when to use it, and in the README tool table.

## Keeping Docs in Sync

- **README.md tool table:** update it whenever a tool is added, removed, renamed, or changes what it does.
- **README.md client snippets:** they must match `emacs-os-mcp-claude-code-setup` and `emacs-os-mcp-opencode-setup` exactly.
- **`emacs-os-mcp-instructions`:** it is what the agent reads first. Keep tool names in it accurate.
