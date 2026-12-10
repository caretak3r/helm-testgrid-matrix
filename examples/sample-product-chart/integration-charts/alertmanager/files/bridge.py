"""Minimal Alertmanager webhook receiver for the incident-bridge product."""
import json
import os
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_PAYLOADS = int(os.environ.get("BRIDGE_MAX_PAYLOADS", "50"))
PORT = int(os.environ.get("BRIDGE_PORT", "8080"))
_lock = threading.Lock()
_payloads = []


class Handler(BaseHTTPRequestHandler):
    def _send(self, code, body, ctype="application/json"):
        data = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        if self.path == "/healthz":
            self._send(200, "ok\n", "text/plain")
        elif self.path == "/received":
            with _lock:
                self._send(200, json.dumps(_payloads))
        else:
            self._send(404, "not found\n", "text/plain")

    def do_POST(self):
        if self.path != "/alerts":
            self._send(404, "not found\n", "text/plain")
            return
        length = int(self.headers.get("Content-Length", "0"))
        try:
            payload = json.loads(self.rfile.read(length) or b"{}")
        except ValueError:
            self._send(400, "invalid json\n", "text/plain")
            return
        with _lock:
            _payloads.append(payload)
            del _payloads[:-MAX_PAYLOADS]
        names = sorted({a.get("labels", {}).get("alertname", "") for a in payload.get("alerts", [])})
        print(
            "webhook receiver=%s status=%s alerts=%s"
            % (payload.get("receiver", ""), payload.get("status", ""), ",".join(names)),
            flush=True,
        )
        self._send(200, "{}")

    def log_message(self, fmt, *args):
        sys.stderr.write("%s %s\n" % (self.address_string(), fmt % args))


if __name__ == "__main__":
    ThreadingHTTPServer(("", PORT), Handler).serve_forever()
