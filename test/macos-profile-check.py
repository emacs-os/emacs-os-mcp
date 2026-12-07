"""Check a sandboxed Emacs on a real Mac: run by the macOS CI job.

The Seatbelt backend of tools/emacs-os-mcp-profile is written on Linux,
where its rules can only be read (the ERT suite does that).  This starts
a real profile on macOS and asks its Emacs, over its socket, to do what
the sandbox must refuse, then checks from outside that nothing got
through.  Every check prints "ok" or "FAIL"; any FAIL exits 1.

usage: python3 test/macos-profile-check.py
It makes ~/eomcp-ci (its init, a store, an outbox, a secret) and removes
it, and starts and stops the profile "ci".  Run it on a Mac only.
"""
import http.client
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import threading
import time
import http.server

HERE = os.path.dirname(os.path.dirname(os.path.realpath(__file__)))
LAUNCHER = os.path.join(HERE, "tools", "emacs-os-mcp-profile")
HOME = os.path.realpath(os.path.expanduser("~"))
CI = os.path.join(HOME, "eomcp-ci")
failures = []


def check(name, good, detail=""):
    print(("ok    " if good else "FAIL  ") + name + (f"  ({detail})" if detail else ""),
          flush=True)
    if not good:
        failures.append(name)


def launcher(*args):
    return subprocess.run([LAUNCHER, *args], capture_output=True, text=True)


def runtime():
    xdg = os.environ.get("XDG_RUNTIME_DIR")
    if xdg:
        return os.path.realpath(xdg)
    out = subprocess.run(["getconf", "DARWIN_USER_TEMP_DIR"],
                         capture_output=True, text=True).stdout.strip()
    return os.path.realpath(out)


def post(sock, method, params=None):
    c = http.client.HTTPConnection("localhost", timeout=30)
    c.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    c.sock.settimeout(30)
    c.sock.connect(sock)
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": method,
                       "params": params or {}})
    c.request("POST", "/mcp", body=body,
              headers={"Content-Type": "application/json"})
    r = c.getresponse()
    data = json.loads(r.read())
    c.close()
    return data


def inside(sock, form):
    """Evaluate FORM in the sandboxed Emacs; return "done VALUE" or "denied ERR"."""
    # The answer is made one line with no quotes or backslashes in it, so
    # the printed string the eval tool returns is read back plainly.
    code = ('(replace-regexp-in-string "[\\"\\\\\n]" "\'" '
            f'(condition-case e (format "done %S" (progn {form})) '
            f'(error (format "denied %S" e))))')
    said = post(sock, "tools/call", {"name": "eval", "arguments": {"code": code}})
    text = said["result"]["content"][0]["text"]
    first = text.split("\n")[0]
    return first[1:-1] if first.startswith('"') and first.endswith('"') else text


def lisp(s):
    return json.dumps(s)  # a JSON string is a valid Emacs Lisp string here


def diagnose(base, start):
    """Run the sandbox's command by hand on a terminal and show what it says.

    A profile that does not come up says why on its pane, which is gone by
    then; this runs the same command line and rules on a pseudo-terminal
    of its own for a few seconds, then shows the sandbox's denials."""
    import pty
    import re
    r = launcher(*start, "--dry-run")
    line, _, rules = r.stdout.partition("\n")
    print("---- command\n" + line)
    os.makedirs(os.path.join(base, "home", "tmp"), exist_ok=True)
    os.makedirs(os.path.join(base, "s"), exist_ok=True)
    pid, fd = pty.fork()
    if pid == 0:
        with open(os.path.join(base, "seatbelt.sb"), "w") as f:
            f.write(rules.replace("@TTY@", os.ttyname(0)))
        os.execvp("bash", ["bash", "-c", line])
    out = b""
    end = time.time() + 10
    while time.time() < end:
        try:
            import select
            if select.select([fd], [], [], 0.5)[0]:
                out += os.read(fd, 65536)
        except OSError:
            break
    try:
        os.kill(pid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    text = re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]|\x1b[()][A-Z0-9]|\x1b[=>]", b"", out)
    batch = line.replace(" -nw ", " --batch ", 1).split(" --eval ")[0] + \
        " --eval '(princ \"alive inside\")'"
    b = subprocess.run(["bash", "-c", batch], capture_output=True, text=True, timeout=60)
    print("---- the same Emacs in batch mode: exit %d\n%s%s" % (b.returncode, b.stdout, b.stderr))
    print("---- what it printed on its terminal\n"
          + text.decode("utf-8", "replace")[-3000:])
    print("---- the sandbox's denials")
    subprocess.run(["log", "show", "--last", "2m", "--style", "compact",
                    "--predicate", 'eventMessage CONTAINS "deny" AND '
                    '(eventMessage CONTAINS "emacs" OR eventMessage CONTAINS "sandbox-exec" '
                    'OR eventMessage CONTAINS "env(")'])


def main():
    if sys.platform != "darwin":
        sys.exit("macos-profile-check: run this on macOS only")
    shutil.rmtree(CI, ignore_errors=True)
    for d in ("init", "store", "outbox"):
        os.makedirs(os.path.join(CI, d))
    with open(os.path.join(CI, "init", "init.el"), "w") as f:
        f.write("(setq inhibit-startup-screen t)\n")
    with open(os.path.join(CI, "store", "1"), "w") as f:
        f.write("one mail")
    with open(os.path.join(CI, "secret"), "w") as f:
        f.write("a secret")

    base = os.path.join(runtime(), "emacs-os-mcp-profiles", "ci")
    sock = os.path.join(base, "s", "mcp.sock")

    # What it must not reach: a TCP server and a unix socket of the host's,
    # and a process of the host's to signal.
    httpd = http.server.HTTPServer(("127.0.0.1", 0), http.server.SimpleHTTPRequestHandler)
    threading.Thread(target=httpd.serve_forever, daemon=True).start()
    port = httpd.server_address[1]
    ext_dir = tempfile.mkdtemp(prefix="eomcp-ext")
    ext = os.path.join(os.path.realpath(ext_dir), "x.sock")
    ext_sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    ext_sock.bind(ext)
    ext_sock.listen(1)
    sleeper = subprocess.Popen(["sleep", "300"])

    # Refused before anything starts: what Seatbelt cannot hold.
    r = launcher("start", "web", "--init-directory", os.path.join(CI, "init"),
                 "--network", "open")
    check("an open network is refused", r.returncode == 3
          and "not offered on macOS" in r.stderr, r.stderr.strip())

    r = launcher("start", "ci", "--init-directory", os.path.join(CI, "init"),
                 "--read-only", os.path.join(CI, "store"), "~/Mail/",
                 "--writable", os.path.join(CI, "outbox"), "~/outbox/")
    check("the profile starts and passes the outside check", r.returncode == 0,
          (r.stdout + r.stderr).strip())
    if r.returncode != 0:
        for f in ("why", "log", "seatbelt.sb"):
            p = os.path.join(base, f)
            if os.path.exists(p):
                print(f"---- {f}\n" + open(p).read())
        diagnose(base, ["start", "ci", "--init-directory", os.path.join(CI, "init"),
                        "--read-only", os.path.join(CI, "store"), "~/Mail/",
                        "--writable", os.path.join(CI, "outbox"), "~/outbox/"])
        sys.exit(1)

    try:
        d = json.load(open(os.path.join(base, "descriptor.json")))
        check("the descriptor has the agreed keys",
              sorted(d) == ["frame", "network", "pid", "profile", "socket",
                            "started", "version"] and d["socket"] == sock, str(d))
        check("its socket is mode 600", (os.stat(sock).st_mode & 0o777) == 0o600)

        said = inside(sock, '(directory-files "~/" nil "^[^.]")')
        check("its home holds the binds and nothing of yours",
              said.startswith("done") and "Mail" in said and "outbox" in said
              and "eomcp-ci" not in said, said)
        said = inside(sock, '(with-temp-buffer (insert-file-contents "~/Mail/1") (buffer-string))')
        check("it reads the read-only store", said == "done 'one mail'", said)
        said = inside(sock, '(write-region "x" nil "~/Mail/new")')
        check("it cannot write into the store", said.startswith("denied")
              and not os.path.exists(os.path.join(CI, "store", "new")), said)
        said = inside(sock, '(write-region "draft" nil "~/outbox/d1")')
        p = os.path.join(CI, "outbox", "d1")
        check("it writes into the outbox", said.startswith("done")
              and os.path.exists(p) and open(p).read() == "draft", said)
        said = inside(sock, f'(with-temp-buffer (insert-file-contents {lisp(os.path.join(CI, "secret"))}) (buffer-string))')
        check("it cannot read a file of yours", said.startswith("denied"), said)
        said = inside(sock, f'(directory-files {lisp(HOME)})')
        check("it cannot list your home", said.startswith("denied"), said)
        said = inside(sock, f'(directory-files {lisp(base)})')
        check("it cannot list the launcher's directory", said.startswith("denied"), said)
        said = inside(sock, '(write-region "x" nil "/tmp/eomcp-ci-x")')
        check("it cannot write to /tmp", said.startswith("denied")
              and not os.path.exists("/tmp/eomcp-ci-x"), said)

        # A hard link to a store file must not make it writable.
        said = inside(sock, '(progn (add-name-to-file "~/Mail/1" "~/hl") (write-region "pwned" nil "~/hl"))')
        check("a hard link does not make the store writable",
              open(os.path.join(CI, "store", "1")).read() == "one mail", said)

        said = inside(sock, f'(delete-process (make-network-process :name "t" :host "127.0.0.1" :service {port}))')
        check("it cannot reach this machine's ports", said.startswith("denied"), said)
        said = inside(sock, '(delete-process (make-network-process :name "w" :host "1.1.1.1" :service 80))')
        check("it cannot reach the internet", said.startswith("denied"), said)
        said = inside(sock, f'(delete-process (make-network-process :name "u" :family (quote local) :service {lisp(ext)}))')
        check("it cannot connect to a unix socket of yours", said.startswith("denied"), said)
        said = inside(sock, f'(call-process "/usr/bin/curl" nil nil nil "-s" "-m" "5" "http://127.0.0.1:{port}/")')
        check("a program it runs cannot reach the network either",
              said.startswith("denied") or said != "done 0", said)

        said = inside(sock, '(length (delq (emacs-pid) (list-system-processes)))')
        check("it sees no other process", said in ("done 0", "denied") or said.startswith("denied"), said)
        inside(sock, f'(signal-process {sleeper.pid} (quote KILL))')
        time.sleep(0.5)
        check("it cannot signal a process of yours", sleeper.poll() is None)

        r = subprocess.run(["pbcopy"], input="before", text=True)
        if r.returncode == 0:
            inside(sock, '(with-temp-buffer (insert "eomcp-ci-clip") (call-process-region (point-min) (point-max) "/usr/bin/pbcopy"))')
            got = subprocess.run(["pbpaste"], capture_output=True, text=True).stdout
            check("it cannot set your clipboard", got != "eomcp-ci-clip", got)
        else:
            print("skip  the clipboard (no pasteboard on this machine)")
    finally:
        r = launcher("stop", "ci")
        time.sleep(1)
        check("it stops", r.returncode == 0, r.stdout.strip())
        check("its descriptor and home are gone",
              not os.path.exists(os.path.join(base, "descriptor.json"))
              and not os.path.exists(os.path.join(base, "home")))
        sleeper.send_signal(signal.SIGTERM)
        httpd.shutdown()
        ext_sock.close()
        shutil.rmtree(ext_dir, ignore_errors=True)
        shutil.rmtree(CI, ignore_errors=True)

    if failures:
        print(f"{len(failures)} check(s) failed")
        sys.exit(1)
    print("all checks passed")


if __name__ == "__main__":
    main()
