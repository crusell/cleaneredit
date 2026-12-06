#!/usr/bin/env python3
"""Loopback HTTP server that counts requests, for the Markdown preview's "remote image is not fetched" test.

GET /count returns {"count": n, "paths": [...]} for every other request seen; GET /reset clears them. Any other
GET is counted and answered with a 1x1 PNG. Usage: fetch_probe.py PORT
"""
import base64, json, sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PNG = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFBQIAX8jx0gAAAABJRU5ErkJggg==")
seen = []

class Handler(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path == "/count":
            body, kind = json.dumps({"count": len(seen), "paths": seen}).encode(), "application/json"
        elif self.path == "/reset":
            seen.clear()
            body, kind = b"{}", "application/json"
        else:
            seen.append(self.path)
            body, kind = PNG, "image/png"
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, *args):
        pass

ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
