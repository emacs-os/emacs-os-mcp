"""Tiny MCP Streamable-HTTP client for testing emacs-os-mcp by hand.

usage: mcp.py PORT TOKENFILE METHOD [JSON-PARAMS]
       mcp.py PORT TOKENFILE call TOOL [JSON-ARGS]
       mcp.py PORT TOKENFILE raw HTTP-METHOD [BODY] [EXTRA-HEADER...]
"""
import json
import sys
import urllib.request
import urllib.error

port, tokfile, method = sys.argv[1], sys.argv[2], sys.argv[3]
token = open(tokfile).read().strip()
url = f"http://127.0.0.1:{port}/mcp"


def post(body, headers=None, http_method="POST"):
    h = {"Content-Type": "application/json",
         "Accept": "application/json, text/event-stream",
         "Authorization": f"Bearer {token}"}
    h.update(headers or {})
    data = body.encode() if isinstance(body, str) else body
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
