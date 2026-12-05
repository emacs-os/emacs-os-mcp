# emacs-os-mcp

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
`127.0.0.1` only and requires a bearer token. If the port is already
taken when Emacs starts, the server does not start and Emacs warns you:
a client set up for that port would send its token to whatever holds it.

> **This gives the agent total control of Emacs, and through it of your
> user account.** There are no allowlists by design. Only connect agents
> you trust.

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

## Tools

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

Actions that go through the command loop run one at a time and wait
until Emacs settles, meaning it is idle with no queued input, and then
report the screen. That way a prompt that opened, a buffer that popped
up or an error is in the result.

Password prompts (`read-passwd`) are never answered for the agent, and
what you type into them is hidden from it.

## How it works

| File | Role |
|---|---|
| `emacs-os-mcp-http.el` | HTTP/1.1 on `make-network-process`. Origin, Host, path, method and token are checked as soon as the headers arrive, before any body is read. A missing or wrong token gets 401, an `Origin` header 403, GET and DELETE 405. Parsing is strict and bounded (header, body and connection limits, idle connections dropped), and the process filter never signals. Requests run one at a time from a timer, outside the process filter, so `C-g` works; every request gets exactly one reply. |
| `emacs-os-mcp-protocol.el` | JSON-RPC: `initialize` (negotiates 2025-11-25, 2025-06-18 or 2025-03-26), `ping`, `tools/list` and `tools/call`. Tool input schemas come from each handler's `MCP Parameters:` docstring section. It is a hard fork of [mcp-server-lib.el](https://github.com/laurynas-biveinis/mcp-server-lib.el) by Laurynas Biveinis (GPLv3). |
| `emacs-os-mcp-events.el` | The event journal. It watches window and frame changes, `command-error-function`, `set-message-functions`, minibuffer setup and exit, and EMMS. |
| `emacs-os-mcp-tools.el` | The tools. Commands, answers and keys are queued as input events, and a private event bound in `global-map` runs closures inside the command loop. |

## License

GPLv3 or later.
