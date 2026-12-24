"""Test app: records every POST it runs, finishes its requests on SIGTERM. MODE=bad never gets healthy, MODE=dies exits
a few seconds after it became healthy."""
import os, signal, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = os.environ["MODE"]


class H(BaseHTTPRequestHandler):
    def answer(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        self.answer(500 if MODE == "bad" else 200, os.environ["VERSION"].encode())

    def do_POST(self):
        rid = self.rfile.read(int(self.headers["Content-Length"])).decode()
        with open("/data/served", "a") as f:
            f.write(rid + "\n")
        time.sleep(6 if self.path == "/slow" else 0.02)
        self.answer(200)

    def log_message(self, *a):
        pass


class S(ThreadingHTTPServer):
    daemon_threads = False  # server_close() waits for the requests in flight
    request_queue_size = 128


s = S(("", 8000), H)
signal.signal(signal.SIGTERM, lambda *a: threading.Thread(target=s.shutdown).start())
if MODE == "dies":
    threading.Timer(4, lambda: os._exit(1)).start()
s.serve_forever()
s.server_close()
