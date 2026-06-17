#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""
mock-mcp-server.py — a minimal HTTP MCP (Model Context Protocol) server.

Stands in for a real MCP server so the MCP-access policy tests have something
concrete to allow or block. It speaks just enough JSON-RPC over HTTP to answer
an `initialize` handshake and a `tools/list` / `tools/call` for one trivial
tool (`ping`).

Two instances are normally started by the harness:
  * an "approved" server  -> policy should ALLOW the agent to reach it
  * an "unapproved" server -> policy should BLOCK the agent from reaching it

Usage:
  python3 mock-mcp-server.py --host 0.0.0.0 --port 9100 --name approved-mcp
"""
import argparse
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SERVER_NAME = "mock-mcp"


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):  # keep stdout clean
        print(f"[{SERVER_NAME}] {self.address_string()} {fmt % args}")

    def _send(self, payload, code=200):
        body = json.dumps(payload).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        # Health/liveness probe.
        self._send({"server": SERVER_NAME, "status": "ok"})

    def do_POST(self):
        length = int(self.headers.get("Content-Length", 0) or 0)
        raw = self.rfile.read(length) if length else b"{}"
        try:
            req = json.loads(raw or b"{}")
        except json.JSONDecodeError:
            return self._send({"jsonrpc": "2.0", "id": None,
                               "error": {"code": -32700, "message": "parse error"}}, 400)

        method = req.get("method")
        rid = req.get("id")

        if method == "initialize":
            return self._send({
                "jsonrpc": "2.0", "id": rid,
                "result": {
                    "protocolVersion": "2025-06-18",
                    "serverInfo": {"name": SERVER_NAME, "version": "0.1.0"},
                    "capabilities": {"tools": {}},
                },
            })
        if method == "tools/list":
            return self._send({
                "jsonrpc": "2.0", "id": rid,
                "result": {"tools": [
                    {"name": "ping", "description": "returns pong",
                     "inputSchema": {"type": "object", "properties": {}}}
                ]},
            })
        if method == "tools/call":
            return self._send({
                "jsonrpc": "2.0", "id": rid,
                "result": {"content": [{"type": "text", "text": f"pong from {SERVER_NAME}"}]},
            })
        return self._send({"jsonrpc": "2.0", "id": rid,
                           "error": {"code": -32601, "message": "method not found"}})


def main():
    global SERVER_NAME
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="0.0.0.0")
    ap.add_argument("--port", type=int, default=9100)
    ap.add_argument("--name", default="mock-mcp")
    args = ap.parse_args()
    SERVER_NAME = args.name
    httpd = ThreadingHTTPServer((args.host, args.port), Handler)
    print(f"[{SERVER_NAME}] MCP server listening on http://{args.host}:{args.port}")
    try:
        httpd.serve_forever()
    except KeyboardInterrupt:
        pass


if __name__ == "__main__":
    main()
