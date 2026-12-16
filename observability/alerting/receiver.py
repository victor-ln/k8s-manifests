import json
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MAX_BODY_BYTES = 1024 * 1024


class AlertReceiver(BaseHTTPRequestHandler):
    timeout = 10

    def do_POST(self):
        try:
            size = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reject(400)
        if size < 0:
            return self.reject(400)
        if size > MAX_BODY_BYTES:
            return self.reject(413)
        body = self.rfile.read(size)
        try:
            payload = json.loads(body)
        except ValueError:
            payload = {"raw": body.decode("utf-8", "replace")}
        if not isinstance(payload, dict):
            payload = {"raw": payload}
        alerts = payload.get("alerts") or []
        record = {
            "ts": datetime.now(timezone.utc).isoformat(),
            "receiver": self.path.strip("/") or "root",
            "status": payload.get("status"),
            "alert_count": len(alerts),
            "alertnames": sorted({alert.get("labels", {}).get("alertname", "") for alert in alerts}),
            "payload": payload,
        }
        print(json.dumps(record, ensure_ascii=False), flush=True)
        self.send_response(200)
        self.end_headers()

    def reject(self, code):
        record = {
            "ts": datetime.now(timezone.utc).isoformat(),
            "receiver": self.path.strip("/") or "root",
            "rejected": code,
            "content_length": (self.headers.get("Content-Length") or "")[:32],
        }
        print(json.dumps(record, ensure_ascii=False), flush=True)
        self.send_response(code)
        self.send_header("Connection", "close")
        self.end_headers()
        self.close_connection = True

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"ok\n")

    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("", 8080), AlertReceiver).serve_forever()
