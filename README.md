# emacs-os-mcp

https://github.com/user-attachments/assets/fdb2aeda-ed8c-4570-8f6f-dbaa72fb033a

Let an AI agent live inside your Emacs.

emacs-os-mcp runs a [Model Context Protocol](https://modelcontextprotocol.io)
server inside your live Emacs, written in pure Emacs Lisp. An agent in
another terminal (Claude Code, OpenCode, or any MCP client that speaks
Streamable HTTP) then uses Emacs the way you do:

- `M-x` any command and answer the prompts it opens
- press keys and type text through the real command loop, so hooks,
  undo, completion UIs, transient menus and y/n questions behave as they
  do for you
- open, edit, save and kill files and buffers
- look at every window and the open prompt, and take screenshots
- learn on the fly from Emacs's own help (`C-h f`, `C-h v`, `C-h k`,
  `C-h m`, apropos, Info, the source)
- evaluate any Lisp
- notice what happens: every tool result ends with the events since the
  last one (windows popping up or closing, errors, echo area messages,
  prompts, media starting and stopping), and `wait` blocks until
  something happens

There is no emacsclient and no external process. The server listens on
`127.0.0.1` only and requires a bearer token.

Run as many Emacsen as you like (one per project, one for mail and
Org): the agent reaches all of them through the same URL and picks one
by name. See [Several Emacsen](#several-emacsen).

> **This gives the agent total control of Emacs, and through it of your
> user account.** There are no allowlists by design. Only connect agents
> you trust.

## Why another Emacs MCP server

The other Emacs MCP servers give an agent functions to call: evaluate
Lisp, read or edit the current buffer, find references, list
diagnostics. That suits coding. It does not let the agent use Emacs the
way you do. A command that opens a prompt, asks y/n, pops up a buffer or
waits for a key leaves the agent stuck or blind.

emacs-os-mcp is built around the user's own loop: act, look, react.

- **It acts through the real command loop.** Commands, keys and answers
  go in as input events, as if typed. Hooks, undo, `this-command`,
  completion UIs, transient menus and `y-or-n-p` all behave as they do
  for you.
- **It sees the screen.** It sees the windows, the open prompt with its
  candidates, the echo area, recursive edits, transient menus and what
  is playing. It can take screenshots.
- **It reacts to what happens.** Every result ends with the events since
  the last one: windows opening or closing, errors, messages, prompts,
  and media. `wait` blocks until something happens. It knows when a
  command is reading keys itself and answers with keys, and `C-g` works.
- **It learns from Emacs itself.** `describe`, `apropos`, `find_source`
  and `info` let it work out a package it has never seen.
- **It is general-purpose, not an IDE plugin.** Mail, music, the web
  and your own commands are driven the same way as code.
- **It has one dependency: Emacs.** It is pure Emacs Lisp with native
  JSON, and needs no emacsclient, wrapper script, socat, Python or
  Node.
- **Any client connects by URL.** It speaks Streamable HTTP on
  loopback, with a bearer token, and checks Origin and Host to stop DNS
  rebinding. Claude Code and OpenCode connect by URL alone.

## Install

Emacs 30.1 or newer. Screenshots need a cairo build.

```elisp
(use-package emacs-os-mcp
  :ensure (:host github :repo "emacs-os/emacs-os-mcp")
  :defer t
  :hook (elpaca-after-init . emacs-os-mcp-mode))
```

Without Elpaca, put the files on your `load-path`, `(require 'emacs-os-mcp)`
and `(emacs-os-mcp-mode 1)`.

The first start creates a random token in `~/.emacs.d/emacs-os-mcp-token`
(mode 600). `M-x emacs-os-mcp-rotate-token` replaces it.

## Connect a client

### Claude Code

`M-x emacs-os-mcp-claude-code-setup` copies this command:

```sh
claude mcp add --scope user --transport http emacs http://127.0.0.1:8731/mcp \
  --header "Authorization: Bearer $(cat /home/you/.emacs.d/emacs-os-mcp-token)"
```

The token path is the full path of `emacs-os-mcp-token-file`. Claude Code
stores the token in its own config.

Tools show up as `mcp__emacs__state`, `mcp__emacs__run_command`, and so on.

### OpenCode (2.x)

`M-x emacs-os-mcp-opencode-setup` copies an entry for
`~/.config/opencode/opencode.json`, under `"mcp"` → `"servers"`:

```json
"emacs": {
  "type": "remote",
  "url": "http://127.0.0.1:8731/mcp",
  "oauth": false,
  "timeout": { "execution": 70000 },
  "headers": { "Authorization": "Bearer {file:~/.emacs.d/emacs-os-mcp-token}" }
}
```

## Several Emacsen

Every Emacs that turns on `emacs-os-mcp-mode` is an *instance* with a
name. The first one is `main`, later ones `emacs2`, `emacs3` and so on,
unless you name them:

```sh
emacs --eval '(setq emacs-os-mcp-instance-name "mail")'
```

or set `emacs-os-mcp-instance-name` in that Emacs's config. Setting the
variable while the server runs renames the Emacs within a second, so
`--eval` works whenever the server starts. `M-x
emacs-os-mcp-rename-instance` renames the current Emacs. Names are
unique among running Emacsen: a name that is taken gets a number
(`mail2`).

One Emacs holds the front-door port (`emacs-os-mcp-port`, 8731) and is
the only one clients talk to. Every Emacs also listens on a free port
of its own and registers itself in a private directory
(`$XDG_RUNTIME_DIR/emacs-os-mcp/8731/`, one file per Emacs, mode 600).
When a tool call names another Emacs, the front door forwards it there
without blocking and passes the answer back unchanged, including that
Emacs's events. If the front door exits or crashes, another Emacs takes
the port over within about a second. New Emacsen need no client setup
and no reconnect.

For the agent:

- `emacs_list` lists the running Emacsen: name, pid, which one is the
  default (the front door), and what each shows (project, directory,
  selected buffer, frame).
- Every tool takes an optional `emacs` argument, the name of the Emacs
  to act in. Without it the call runs in the front door.

`M-x emacs-os-mcp-status` shows this Emacs's name, whether it is the
front door, its ports and the other Emacsen. Starting as a second
Emacs is normal and is not a warning. If the front-door port is held by
something that is not a registered Emacs, you get a warning: clients
set up for that port would send their token to it.

All Emacsen share the token file. After `M-x emacs-os-mcp-rotate-token`,
restart `emacs-os-mcp-mode` in every Emacs.

## Tools

Every tool also takes the optional `emacs` argument described above.

| Tool | What it does |
|---|---|
| `state` | Frames and windows (buffer, mode, cursor, visible lines, file), the open prompt with its candidates, the echo area, recursive edits, transient menus, what is playing. `include_text` adds each window's visible text. |
| `screenshot` | PNG of a frame, as drawn. |
| `run_command` | `M-x COMMAND`, with `answers` fed to its prompts in order (text prompts get the text, y/n and other key prompts get the key), and an optional prefix argument. |
| `send_keys` | Keys in `kbd` syntax: `"C-x C-f"`, `"q"`, `"<down> RET"`. `"C-g"` alone also interrupts a busy command. |
| `type_text` | Literal text typed key by key. |
| `minibuffer` | Answer, fill, select a candidate in, or cancel the open prompt, or go to `top-level`. |
| `eval` | Evaluate Lisp. It can be async: the code calls `(funcall respond VALUE)` later. |
| `wait` | Block until a Lisp condition is true, an event arrives, or a buffer becomes visible. |
| `buffer_list`, `buffer_read` | List buffers. Read any buffer with line numbers, or its tail. |
| `buffer_edit`, `buffer_insert` | Exact-text replacement as one undoable change, or a plain insert. |
| `file_open`, `buffer_save`, `buffer_kill` | `C-x C-f`, `C-x C-s`, `C-x k`. |
| `describe`, `apropos`, `find_source`, `info` | The help system and the manuals. |
| `emacs_list` | The running Emacsen, which one is the default, and what each shows. |

Actions that go through the command loop run one at a time and wait
until Emacs settles, meaning it is idle with no queued input, and then
report the screen. That way a prompt that opened, a buffer that popped
up or an error is in the result.

Password prompts (`read-passwd`) are never answered for the agent, and
what you type into them is hidden from it.

### Common Lisp (SLIME)

When SLIME is installed, the agent also gets tools for the Lisp your
SLIME is connected to. They never call the synchronous `slime-eval`, so
Emacs does not freeze on a slow form, and they answer with JSON instead
of buffer text.

| Tool | What it does |
|---|---|
| `lisp_eval` | Evaluate forms in a package (default: the REPL's), in a fresh worker thread, so the REPL and its history are left alone. Returns the printed values and the captured output. If Lisp signals, it returns the condition, the restarts and the top frames, and SLDB opens for you as usual. A form slower than `timeout_seconds` keeps running as a job the agent can collect or interrupt later. |
| `lisp_compile` | `C-c C-k` on a file, `C-c C-c` on the toplevel form at a line, or `asdf:load-system`. Every compiler note comes back with its severity, message, file, line and column, and notes are highlighted in open buffers as usual. |
| `lisp_debugger` | The SLDB you are looking at: the condition, restarts and backtrace, a frame's locals and source, evaluating in a frame, invoking a restart, or interrupting a running job into the debugger. |
| `lisp_xref` | Who calls, calls who, who references, binds, sets or macroexpands, who specializes. |
| `lisp_describe`, `lisp_macroexpand` | Describe, documentation, arglist, apropos and definitions (`M-.`). Macroexpand once, fully, or every subform. |
| `lisp_status` | Connected or not, which Lisp, the REPL's package, open debuggers and recent jobs. |

SLIME is not loaded by emacs-os-mcp. If it is not running, the tools tell
the agent to start it with `M-x slime`. Debugger entries and exits, and
compilations you start yourself, show up as `lisp` events.
`emacs-os-mcp-slime-tools` turns the tools on (`t`), off (`nil`) or on
when SLIME is installed (`auto`, the default).

## How it works

| File | Role |
|---|---|
| `emacs-os-mcp-http.el` | HTTP/1.1 on `make-network-process`. Origin, Host, path, method and token are checked as soon as the headers arrive, before any body is read. A missing or wrong token gets 401, an `Origin` header 403, GET and DELETE 405. Parsing is strict and bounded (header, body and connection limits, idle connections dropped), and the process filter never signals. Requests run one at a time from a timer, outside the process filter, so `C-g` works; every request gets exactly one reply. |
| `emacs-os-mcp-registry.el` | Several Emacsen behind one front door: instance names, the registry files, forwarding calls to the Emacs named by `emacs`, and taking over the front-door port when it frees. |
| `emacs-os-mcp-protocol.el` | JSON-RPC: `initialize` (negotiates 2025-11-25, 2025-06-18 or 2025-03-26), `ping`, `tools/list` and `tools/call`. It adds the `emacs` argument to every tool and hands calls for another Emacs to the registry. Tool input schemas come from each handler's `MCP Parameters:` docstring section. JSON goes through Emacs's native `json-parse-string` and `json-serialize`. It is a hard fork of [mcp-server-lib.el](https://github.com/laurynas-biveinis/mcp-server-lib.el) by Laurynas Biveinis (GPLv3). |
| `emacs-os-mcp-events.el` | The event journal. It watches window and frame changes, `command-error-function`, `set-message-functions`, minibuffer setup and exit, and EMMS. |
| `emacs-os-mcp-tools.el` | The tools. Commands, answers and keys are queued as input events, and a private event bound in `global-map` runs closures inside the command loop. |
| `emacs-os-mcp-slime.el` | The optional Common Lisp tools. Each request to Lisp is an asynchronous job sent with `slime-dispatch-event`; a hook on `slime-event-hooks` notices when a job enters the debugger. |

## License

GPLv3 or later.
