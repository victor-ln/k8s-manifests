import json
from datetime import datetime, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


class AlertReceiver(BaseHTTPRequestHandler):
    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length") or 0))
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

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.end_headers()
        self.wfile.write(b"ok\n")

    def log_message(self, format, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("", 8080), AlertReceiver).serve_forever()
