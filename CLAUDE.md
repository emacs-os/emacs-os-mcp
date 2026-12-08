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

Total control is the point. There are no allowlists or confirmation prompts. Safety comes from the edges: the server binds `127.0.0.1`, requires a bearer token, and refuses `Origin` headers; an Emacs in a sandbox serves on a unix socket instead, with no port at all. Do not add per-tool restrictions unless asked.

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

- **emacs-os-mcp.el** is the entry point. It holds the `defcustom`s, `emacs-os-mcp-mode` (a global minor mode that starts and stops everything), the token file, solo serving (`emacs-os-mcp-socket`), `emacs-os-mcp-register-tools-hook` (run at each start after the package's tools are registered, each function guarded so a failing one is left out with a warning; profile inits add their own tools there), `emacs-os-mcp-instructions` (sent to clients; keep it under 4096 chars together with `emacs-os-mcp-slime-instructions`), `emacs-os-mcp-status`, `emacs-os-mcp-rename-instance` and the client setup commands.
- **emacs-os-mcp-http.el** is HTTP/1.1 on `make-network-process` (`:coding 'binary`, so lengths are bytes).
  - Anything local can connect, so the filter is hostile-input code. It never signals (`condition-case` around everything, errors become 400), parses strictly (Content-Length digits only, chunk sizes hex only), and caps the head (64 KB), body (16 MB), live connections (32) and time to send a request (10 s). A connection counts toward the cap only until its answer is sent (`:closed`), not until the client closes it: a client at the cap opens its next connection the moment an answer arrives, before its close of the old one reaches us. Every listener's backlog is the cap too (`:server` 32; Emacs's default is 5), so a burst of connects made while Emacs is busy waits instead of being refused with EAGAIN.
  - `emacs-os-mcp-http--check` runs Origin, Host, path, token, method and protocol-version checks as soon as the head is parsed, before any body is read.
  - Body bytes are collected in a list and joined once; never re-concatenate per chunk.
  - Requests run from a timer (`emacs-os-mcp-http--run-one`), wrapped in `with-local-quit`. Normally one at a time, but `emacs-os-mcp-http--running` is a stack of recursion depths: a request may start while another is blocked in a nested command loop (a sync eval waiting in a prompt), so the prompt can still be answered.
  - Every request gets exactly one reply: the `unwind-protect` in `--run-one` sends an isError result when a tool exits non-locally (`top-level`, a `throw`, a quit). The protocol returns `deferred` for tools that answer later; nil means nothing was sent.
  - `notifications/cancelled` is handled in the filter path and drops the queued request it names. Requests from clients that hung up are skipped.
  - There can be several listeners (`emacs-os-mcp-http--servers`): every instance listens on its own free port and its own socket (`PID.sock` in the registry directory, token asked), and the front door also on the front-door port and on `door.sock` there. With `emacs-os-mcp-tcp` nil there are no TCP ports to answer on: the front-door port is still bound, as the lock (`emacs-os-mcp-http-listen` with HOLD closes every connection unread), and clients come through `tools/emacs-os-mcp-bridge`. Client connections are recognized by the `:emacs-os-mcp-client` process property set in `--accept`, never by process name (a second listener gets a uniquified name). All checks and limits apply to every listener; the 32-connection cap is shared.
  - `emacs-os-mcp-http-listen-local` listens on a unix socket (`:family 'local`) with the same filter, so every check and limit applies there too, except the token unless TOKEN is passed: a client accepted by a token-free local listener carries the `:emacs-os-mcp-local` property (set in `--accept` from the listener's own) and `--check` asks it for none. The socket's file is the `:emacs-os-mcp-file` property. TAKE replaces a live socket: the front door holds the port, which makes `door.sock` its own. The file permissions are the check instead: the socket is mode 600, its directory must be the user's and mode 700 (created so, refused otherwise). A stale socket (nothing answers) is replaced; a live one or a non-socket is an error. The name is capped at 100 bytes (the kernel's limit is 108). The file is removed on unlisten and from `kill-emacs-hook`.
  - `emacs-os-mcp-http-post` takes a port or a socket file name (and a nil token for a socket). A connect to a unix socket nobody listens on fails at once with process status `failed` and no sentinel call, so that is checked right after `make-network-process`.
  - `emacs-os-mcp-http-post` is the client used for forwarding: async (`:nowait`), callback called exactly once with (STATUS BODY), (nil `refused`), (nil `timeout`) or (nil STRING). It must not half-close after sending: the server takes an EOF for a client that hung up and skips the request.
  - Responses: JSON or 202. GET and DELETE get 405. A request with an `Origin` header gets 403. A bad token gets 401. Never send a 5xx: Claude Code's protocol probe treats a 5xx as a connection failure.
- **emacs-os-mcp-protocol.el** is a hard fork of mcp-server-lib.el 0.5.0 (GPLv3, credited in the header).
  - Tool schemas come from the handler's `MCP Parameters:` docstring block, plus `:param-schemas`.
  - It handles `initialize` (version negotiation), `ping`, `tools/list` and `tools/call`.
  - Tool failures, including arguments that fail the schema, come back as results with `isError: true`. JSON-RPC errors are only for unknown tools and malformed requests.
  - It does not bind `debug-on-error`: a plain `condition-case` already keeps the debugger out, and binding it would swallow an agent's `(setq debug-on-error ...)`.
  - Deferred results go through `emacs-os-mcp-protocol-defer`.
  - When `emacs-os-mcp-protocol-route-function` is set, every tool's schema gets an optional `emacs` string (added in `--tools-list`, not per tool) and `--tools-call` strips `emacs` from the arguments before anything else. A name other than this instance goes to the route function, which forwards and returns `deferred` (or an isError response); the tool never sees `emacs`. Routing happens before the tool lookup, so a tool only the target has still works and a tool the target lacks returns the target's own error.
  - JSON goes through the native `json-parse-string` and `json-serialize`, never `json.el`. Build objects as alists with symbol keys (or a hash table for `{}`), arrays as vectors, nil for null and `:json-false` for false. A list is never an array. Invalid Unicode in strings is replaced with U+FFFD, not an error.
- **emacs-os-mcp-events.el** is the event journal: window and frame changes, `command-error-function`, `set-message-functions`, minibuffer open and close, and EMMS. `emacs-os-mcp--append-events` adds the new events to every tool result.
- **emacs-os-mcp-tools.el** holds the tools and `emacs-os-mcp-tools-register`.
- **emacs-os-mcp-registry.el** is "one door, many Emacsen": instance names, the registry files, forwarding, failover, `emacs_list` (`emacs-os-mcp-emacs-list`) and the status line. See "Several Emacsen" below.
- **emacs-os-mcp-profile.el** is the way from the user's Emacs to the launcher of sandboxed Emacsen: the setting `emacs-os-mcp-profiles` and the commands that turn an entry into the launcher's arguments (`emacs-os-mcp-profile-start`, `-show`, `-peek`, `-stop`, `-restart`, `-status`, `-command`). A start opens no window unless asked (prefix argument or `emacs-os-mcp-profile-show-on-start`). `-peek` shows the launcher's `capture` (tmux capture-pane without -e) in a private, read-only buffer after `emacs-os-mcp-profile--plain` drops control characters and bidi marks; keep both of those if it changes. It decides nothing about safety: every refusal is in the script.
- **tools/emacs-os-mcp-profile** (bash) is the launcher: bwrap around `emacs -nw` on Linux, `sandbox-exec` (Seatbelt) on macOS, inside a tmux of its own (`tools/profile-tmux.conf`), serving solo on a socket. It reads no setting, creates no directory it is asked to bind, and refuses by name whatever breaks the rules listed in the README. `supervise` is its own inner mode: it runs in the tmux pane as the sandbox's parent, writes `descriptor.json` once the socket answers, the server is solo and the sandbox's network namespace is not the host's, and removes it when the Emacs ends. A directory holding `.emacs-os-mcp-no-bind` is never bound (nor a place inside it, nor a directory holding it up to 4 levels down): EaaLM's send-review screen marks its holding directory so, and the file's name is a contract with it. Several profiles may be up at once; the one pair refused (unless `--mixed`, which `emacs-os-mcp-profile-mixed` passes) is a profile holding data beside one with an open network, either way round. A start writes what it is (`kind`: network and whether it holds data) beside the descriptor, never in `s/`, which holds the socket alone (Workbench's lane refuses an `s/` with anything else in it); a profile whose tmux session exists counts as up while it is still starting. For `--network open` the bwrap line is run by pasta, held down (IPv4 only, a documentation-network address, `--no-map-gw`, `-t/-u/-T/-U none`: pasta's default `-T auto` forwards the host's loopback ports into the namespace) and with blackhole routes for every private range set before bwrap runs; a route that cannot be set aborts the start. Never loosen one of these without re-running the reach test in the ERT suite. The same holds for `tools/profile-tmux.conf`: a test attaches a terminal to the launcher's tmux and asserts that text a sandboxed program writes arrives while a clipboard set or read (OSC 52), a hyperlink (OSC 8) and a title of its choosing do not. A background job's stdin is /dev/null in a script, so the sandbox is handed the pane's terminal on fd 3. `--frame graphical` (Linux on Wayland only): `supervise` starts a rootful Xwayland outside the sandbox, listening only on `NAME/x/X0` (a socket python makes and passes with `-listenfd`; `-nolisten` tcp, local and unix; MIT-SHM, GLX and XTEST off), binds it at `/tmp/.X11-unix/X0` with `DISPLAY=:0` and `GDK_BACKEND=x11`, sizes the frame to the X screen (no window manager there honours fullscreen), writes `"frame": "graphical"` in the descriptor and stops the X server when the Emacs ends. Rootful Xwayland shares no clipboard with the desktop (only the compositor bridges selections, for the Xwayland it runs itself); re-check that both ways before changing how the X server is started. Emacs on a terminal makes C-g the interrupt character, so every C-g sends SIGINT to the pane's whole foreground group, `supervise` included: it ignores INT and QUIT, or one C-g would end it and the sandbox with it (a test presses C-g at the pane; a tmux target for that is `=NAME:`, since `=NAME` alone names no pane and the press silently goes nowhere). **macOS (Seatbelt):** the rules are printed by `seatbelt_profile` from `(deny default)`, every path a real path (Seatbelt matches resolved paths; a rule through a link never matches), with the pane's terminal left as `@TTY@` for `supervise` to fill in; the home is a real directory `NAME/home` made empty at each start and removed when the Emacs ends, binds are links in it with the rules on their targets; the outside check asks `sandbox_check(pid)` instead of the network namespace; an open network and an overlay are refused (no way to keep the LAN out, no copy-on-write layer); without `XDG_RUNTIME_DIR` the base is `getconf DARWIN_USER_TEMP_DIR`, resolved. The script runs under macOS's bash 3.2: no `mapfile`, no `declare -A`, and an empty array only as `"${a[@]+"${a[@]}"}"`. `EMACS_OS_MCP_PROFILE_PLATFORM=Darwin` (or `Linux`) makes it pretend to be the other system for tests: a start then only checks and prints. The rules are tested on Linux that way (an ERT test reads them); `test/macos-profile-check.py`, run by `.github/workflows/macos.yml` on a real Mac, starts a profile and checks that nothing gets through. Whatever that job has not shown on macOS is refused there, never run looser. On both systems the outside check also asks the Emacs to read the `kind` file beside its socket and requires that it cannot. On Linux the sandbox needs an `/etc/passwd` entry (Emacs ignores `--init-directory` when it cannot look its user up) and `EMACSNATIVELOADPATH` in its tmpfs home (the init directory is read-only). The layout under `$XDG_RUNTIME_DIR/emacs-os-mcp-profiles/NAME/` and the descriptor's keys are a contract with other programs: do not change them without saying so.
- **tools/emacs-os-mcp-bridge** (python3) speaks MCP on stdin/stdout for stdio clients and POSTs each message to a socket with the token read from the file for that message, one thread per message; an answer is one line, a notification gets none. `emacs-os-mcp-claude-code-setup` and `-opencode-setup` write entries for it with a prefix argument or when `emacs-os-mcp-tcp` is nil; `emacs-os-mcp--checkout` finds tools/ through a package build's links.
- **tools/solo-emacs** starts a headless throwaway `emacs -Q` serving solo on a socket, for tests here and for clients' tests. **tools/emacs-os-mcp-verify** is the one command that says whether the setup is whole (token, server, Claude Code's entry); it never prints the token. Other programs run it and read its lines (EaaLM's `eaalm-connect` does): keep it at `tools/emacs-os-mcp-verify`, executable, with its options (`--port`, `--name`, `--claude-config`, `--token-file`), its exit status and the shape of its lines (`NAME: ok...` or `NAME: MISSING: ...`), and say so before any of that changes.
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
- **The private mark.** `emacs-os-mcp-private` (buffer-local, permanent-local, defined in emacs-os-mcp-events.el) keeps `state`, `buffer_read` and `screenshot` from reading a buffer out, and the journal from quoting a message made in it (and `state` the echo area while it is selected). It is a guard against accident that other packages rely on by its name and by `(default-boundp 'emacs-os-mcp-private)`; it is not a boundary and is the only per-tool restriction here, asked for by the owner. The instructions sent by the user's own Emacs say never to read such a buffer another way.
- **Secrets stay hidden.** Password prompts (`emacs-os-mcp-events-secret-minibuffer-p`) are never answered automatically, and their input never reaches the journal or the state snapshot.
- **Read-only tools** (state, buffer_read, help) run directly in the request timer.
- **Bound every output.** Use `emacs-os-mcp--clip`, `emacs-os-mcp--print` (with `print-length` / `print-level` / `print-circle`) and `emacs-os-mcp--redact` (Jellyfin `api_key`).
- **Timeouts:** Claude Code waits 60 s for the first byte by default, so waits are capped at 55 s.
- **Errors:** the user's config has `debug-on-error t`. Bind `debug-on-error nil` inside injected closures and timer bodies that nothing catches, or a `*Backtrace*` recursive edit will catch the error. Code under the protocol's `condition-case` needs no binding.
- **Window positions can be stale** until the next redisplay (`window-end` of a buffer just switched in). Clamp them to the buffer before using them.

## Several Emacsen (one door, many Emacsen)

Clients have one entry, the front-door URL (`emacs-os-mcp-port`, 8731). Decisions:

- **Every instance has its own free port** (`:service 0`) and its own socket (`PID.sock`), recorded in its registry file (`port`, null without `emacs-os-mcp-tcp`, and `socket`), and the front door listens on the front-door port and `door.sock` *in addition*. Forwarding targets the instance's own socket when it has one, else its own port, so an instance's address never changes when it becomes the front door. A socket that cannot be made (a registry path too long) is a warning while there is a port, an error without one. A stale entry's socket goes with its file when nothing answers on it.
- **Registry:** one JSON file per instance, `NAME.json`, in `$XDG_RUNTIME_DIR/emacs-os-mcp/<door-port>/` (else `emacs-os-mcp-instances/<door-port>/` in `user-emacs-directory`; `emacs-os-mcp-registry-directory` overrides the base). The per-port subdirectory keeps a test cluster on 18731 apart from the real one on 8731. Directories 0700, files 0600. Fields: name, pid, port, socket, door, front, started (float time), emacs_version, directory, project, buffer, frame.
- **Names are claimed atomically** with a hard link from a temp file (`add-name-to-file` fails if the name exists; `write-region` with `excl` where hard links do not work). Updates go through a temp file and `rename-file`, so readers never see half a file. nil `emacs-os-mcp-instance-name` means "main", then "emacs2", "emacs3"; a taken explicit name gets a number ("mail2"). An entry with our own pid is ours (one instance per Emacs) and is reclaimed.
- **Stale:** a pid with no process, or a pid whose process started after the entry's `started` (pid reuse, checked with `process-attributes`), or a port that refuses a forwarded call. Whoever notices deletes the file (re-reading it first). Garbage that does not parse is deleted after 10 s. Each instance rewrites its own file on the heartbeat when it is missing or its content changed; if another live Emacs took its name meanwhile it picks a new name and says so.
- **Heartbeat** (`emacs-os-mcp-failover-seconds`, default 1): follow `emacs-os-mcp-instance-name` (so `emacs --eval '(setq emacs-os-mcp-instance-name "mail")'` renames even when the server started before `--eval` ran), try to bind the front-door port when not the front door (a failed bind costs a syscall and leaves no process object), and refresh the file. The kernel arbitrates races: only one bind succeeds. Role changes are logged with `message`. If the port stays taken and no registered Emacs claims to be the front door, warn once (something else holds it).
- **Context** (directory, project, buffer, frame) comes from the selected window (or the window the minibuffer was entered from). `project-current` runs only when the directory changed and never on remote directories.
- **Forwarding** happens in the protocol layer through `emacs-os-mcp-protocol-route-function`, not through `emacs-os-mcp-protocol-defer`: the target's JSON-RPC response bytes are relayed verbatim with `respond` (same id), so the front door's result filter does not run and the agent sees only the target's events. Errors made by the front door itself (unknown instance, gone, timeout, HTTP error) use `emacs-os-mcp-protocol-error-response`, which also skips the filter. The forward timeout is 57 s (`emacs-os-mcp-registry-forward-timeout`): tools cap waits at 55 s and Claude Code waits 60 s.
- **Solo is the opposite of all this.** With `emacs-os-mcp-socket` set, `emacs-os-mcp-start` never calls `emacs-os-mcp-registry-start` or `emacs-os-mcp-registry-register`: one unix socket, no TCP listener, no token (none is created or read), no registry file, no route function (so no `emacs` argument), no `emacs_list`, and the "Several Emacsen" paragraph (`emacs-os-mcp--instructions-emacsen`) is left out of the instructions. A sandboxed Emacs must not be able to join the main cluster even by misconfiguration, so keep it that the joining code is not started, rather than started and restricted.
- **The token** is created once, exclusively (hard link from a temp file, as names are claimed), so Emacsen starting together agree on the first one's. Its default place is `$XDG_RUNTIME_DIR/emacs-os-mcp/token`: new at each login, which is why client entries must read the file at connect (`headersHelper` for Claude Code, `{file:}` for OpenCode) and never hold a copy. An empty token file is an error, not a token.
- **The target needs nothing special:** the protocol layer is stateless (no session id, no initialize required before tools/call) and `MCP-Protocol-Version` is optional, so the forwarded request carries only the bearer token. All instances share the token file; after `emacs-os-mcp-rotate-token` every Emacs must restart the mode.
- **Default instance:** a call without `emacs` runs in whichever instance received it, which for clients is the front door. Event headers name the instance (`events in Emacs "mail"`).
- **Known limits:** while the front door is blocked (a long synchronous eval), forwarding waits too, because timers do not run. Between the front door exiting and the takeover (up to `emacs-os-mcp-failover-seconds`) the port refuses connections. Calls in flight through a front door that exits are lost.

## Development Notes

- Emacs 30.1+ is required. Screenshots (`x-export-frames`) need a cairo build and a graphical frame.
- The user loads the package with Elpaca straight from a checkout (`:ensure (:repo ...)` in `~/.emacs.d/modules/init-ai.el`), but Elpaca's build directory holds byte-compiled copies and a symlink per file made at build time: after a change, and always after adding a file, run `M-x elpaca-rebuild` `emacs-os-mcp` in that Emacs, or a restart loads the old code. To land a change without a restart, load the changed `.el` files from the checkout and turn `emacs-os-mcp-mode` off and on from a timer.
- **Never test against the user's running Emacs, and never use `emacsclient`.** Start a disposable `emacs -Q -nw` in tmux with the server on a spare port and a token file in a temp dir:

  ```sh
  cat > /tmp/eomcp-boot.el <<'EOF'
  ;; -*- lexical-binding: t -*-
  (add-to-list 'load-path "~/repos/emacs-os-mcp")
  (require 'emacs-os-mcp)
  (setq emacs-os-mcp-port 18731 emacs-os-mcp-token-file "/tmp/eomcp-token"
        emacs-os-mcp-registry-directory "/tmp/eomcp-registry")
  (setq debug-on-error t)          ; like the user's config
  (emacs-os-mcp-mode 1)
  EOF
  tmux new-session -d -s eomcp -x 200 -y 50 "emacs -Q -nw -l /tmp/eomcp-boot.el"
  python3 tools/mcp-test.py 18731 /tmp/eomcp-token call state
  python3 tools/mcp-test.py 18731 /tmp/eomcp-token call run_command '{"command":"find-file","answers":["/tmp/x"]}'
  ```

  For a solo Emacs, set `emacs-os-mcp-socket` in the boot file instead of the port (a short path: a socket's name is capped at 100 bytes) and talk to it with `python3 tools/mcp-test.py unix:/tmp/eomcp-s/mcp.sock - call state`.

  For several instances, start more sessions with the same boot file (`emacs -Q -nw -l /tmp/eomcp-boot.el --eval '(setq emacs-os-mcp-instance-name "two")'`) and pass `"emacs":"two"` in the tool arguments. Record each Emacs's pid (`tmux display -p -t SESSION '#{pane_pid}'`) and stop only those pids. Never kill by name or pattern, never `pkill`/`killall`, never a process group or `kill(-1)`.

  For a real client: `claude -p --mcp-config <json> --strict-mcp-config --allowedTools "mcp__emacs__state,..." -- "prompt" < /dev/null`, or `opencode run` from a directory with an `opencode.json` that uses the OpenCode 2.x format (`"mcp": {"servers": {...}}`).

## Git Policy

Never stage, commit, or push unless explicitly told to do so. Any such instruction is a one-time approval for that specific action only — never treat it as recurring authorization for future operations.

## Validation

After modifying code, always run `make test` before finishing. It runs `make checkparens` (balanced parens), `make bytecompile` (byte-compiles every file with no warnings) and `make ert` (the ERT tests in `test/emacs-os-mcp-test.el`).

ERT tests state contracts and decisions (a taken name is never reused, a stale file is deleted, a forwarded answer comes back unchanged), not getters. They use a temporary registry directory, a temporary token file, a temporary socket and a free port, never 8731, the real registry or the real token. The only processes they start are their own `sleep`/`true` children, one shell that runs the client entry's header command (`echo` and `cat` on the temporary token), the launcher (which, in one test, starts one sandboxed `emacs -nw` in a tmux server of its own, with a made-up home and runtime directory, and stops it by the pid it recorded; one test attaches a `script` terminal of its own to that tmux to see what it is sent; one runs it pretending to be macOS, where it only prints), the bridge (`python3`, talking to the test's own door socket), the verify script (`python3`, on a temporary Claude config), two `python3` clients of a test socket (a burst of connects while Emacs is busy, and a client at the cap) and local network processes; a "live other Emacs" is a `sleep` child, a "dead" one a `true` child that already exited, and nothing else is ever signalled. Do not consider the task complete if any check fails. For behavior changes, also exercise the change in a disposable Emacs as described above.

## Emacs Lisp Standards

All Elisp follows the GNU Coding Standards and the Emacs Lisp Tips and Conventions (https://www.gnu.org/software/emacs/manual/html_node/elisp/Tips.html).

- **Prefixes:** `emacs-os-mcp-` (public) and `emacs-os-mcp--` (private). Per-file prefixes are `emacs-os-mcp-http-`, `emacs-os-mcp-protocol-`, `emacs-os-mcp-registry-` and `emacs-os-mcp-events-`.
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
- **README.md "Several Emacsen":** keep it in step with the registry (names, directory, failover, `emacs_list`, the `emacs` argument).
- **README.md client snippets:** they must match `emacs-os-mcp-claude-code-setup` and `emacs-os-mcp-opencode-setup` exactly.
- **README.md "Setup in steps":** keep the steps runnable as written and in step with `tools/emacs-os-mcp-verify`.
- **README.md "Sandboxed Emacsen: profiles":** keep it in step with the launcher (its refusals, the layout, the descriptor's keys) and with `emacs-os-mcp-profiles`.
- **README.md "Private buffers":** keep it in step with the mark.
- **README.md "An Emacs on its own":** keep it in step with solo serving and the socket's rules (permissions, stale sockets, the wire a bridge must speak).
- **`emacs-os-mcp-instructions`:** it is what the agent reads first. Keep tool names in it accurate.
