"""Tiny MCP Streamable-HTTP client for testing emacs-os-mcp by hand.

usage: mcp.py PORT TOKENFILE METHOD [JSON-PARAMS]
       mcp.py PORT TOKENFILE call TOOL [JSON-ARGS]
       mcp.py PORT TOKENFILE raw HTTP-METHOD [BODY] [EXTRA-HEADER...]

For an Emacs that serves solo on a unix socket, PORT is unix:SOCKETFILE
and TOKENFILE is - (a socket asks for no token):
       mcp.py unix:/run/user/1000/x/mcp.sock - call state

This is also the reference for the wire a stdio bridge must speak: one
connection per JSON-RPC message, POST /mcp with a Content-Length, read
the one answer (200 with a JSON body, or 202 with none), and never
half-close the connection after sending.
"""
import http.client
import json
import socket
import sys
import urllib.request
import urllib.error

port, tokfile, method = sys.argv[1], sys.argv[2], sys.argv[3]
token = None if tokfile == "-" else open(tokfile).read().strip()
sockfile = port[5:] if port.startswith("unix:") else None
url = f"http://127.0.0.1:{port}/mcp"


class UnixConnection(http.client.HTTPConnection):
    """HTTP over the unix socket SOCKFILE."""

    def __init__(self, path, timeout):
        super().__init__("localhost", timeout=timeout)
        self.path = path

    def connect(self):
        self.sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.sock.settimeout(self.timeout)
        self.sock.connect(self.path)


def post(body, headers=None, http_method="POST"):
    h = {"Content-Type": "application/json",
         "Accept": "application/json, text/event-stream"}
    if token is not None:
        h["Authorization"] = f"Bearer {token}"
    h.update(headers or {})
    data = body.encode() if isinstance(body, str) else body
    if sockfile:
        conn = UnixConnection(sockfile, 70)
        try:
            conn.request(http_method, "/mcp", body=data, headers=h)
            r = conn.getresponse()
            return r.status, r.read().decode()
        finally:
            conn.close()
    req = urllib.request.Request(url, data=data, headers=h, method=http_method)
    try:
        with urllib.request.urlopen(req, timeout=70) as r:
            return r.status, r.read().decode()
    except urllib.error.HTTPError as e:
        return e.code, e.read().decode()


if method == "raw":
    hm = sys.argv[4]
    body = sys.argv[5] if len(sys.argv) > 5 else None
    extra = dict(a.split(": ", 1) for a in sys.argv[6:])
    if extra.get("Authorization") == "none":
        extra["Authorization"] = ""
    print(*post(body, extra, hm))
elif method == "call":
    args = json.loads(sys.argv[5]) if len(sys.argv) > 5 else {}
    st, out = post(json.dumps({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
                               "params": {"name": sys.argv[4], "arguments": args}}))
    print("HTTP", st)
    try:
        res = json.loads(out)
    except ValueError:
        print(out)
        sys.exit()
    if "error" in res:
        print("RPC ERROR", res["error"])
    else:
        r = res["result"]
        print("isError:", r.get("isError"))
        for c in r["content"]:
            if c["type"] == "text":
                print(c["text"])
            else:
                print(f"[{c['type']} {c.get('mimeType')} {len(c.get('data', ''))} b64 chars]")
else:
    params = json.loads(sys.argv[4]) if len(sys.argv) > 4 else {}
    st, out = post(json.dumps({"jsonrpc": "2.0", "id": 1, "method": method, "params": params}))
    print("HTTP", st)
    print(out[:3000])
