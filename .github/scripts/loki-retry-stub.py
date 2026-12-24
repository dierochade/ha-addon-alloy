#!/usr/bin/env python3
"""A Loki that fails, for counting how often Grafana Alloy sends one batch.

Answers the first <failures> attempts at each batch with <status>, later ones
with 204. A retry resends the same bytes, so attempts are counted per body:
the runner's journal is never quiet, and other batches arrive in between.

Usage: loki-retry-stub.py <port> <status> <failures>
Logs "attempt <n> of batch <id> -> <status>" to stderr for every push.
"""
import hashlib
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer

PORT, STATUS, FAILURES = (int(a) for a in sys.argv[1:4])
seen = {}


class Handler(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
        batch = hashlib.sha256(body).hexdigest()[:12]
        seen[batch] = seen.get(batch, 0) + 1
        status = STATUS if seen[batch] <= FAILURES else 204
        self.send_response(status)
        self.send_header("Content-Length", "0")
        self.end_headers()
        sys.stderr.write(f"stub: attempt {seen[batch]} of batch {batch} -> {status}\n")

    def log_message(self, *_):
        pass


HTTPServer(("0.0.0.0", PORT), Handler).serve_forever()
