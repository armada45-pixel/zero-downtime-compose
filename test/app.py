"""Test app: records every POST it runs, finishes its requests on SIGTERM. MODE=bad never gets healthy, MODE=dies exits
a few seconds after it became healthy."""
import base64, hashlib, os, signal, threading, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

MODE = os.environ["MODE"]


class H(BaseHTTPRequestHandler):
    def answer(self, code, body=b""):
        self.send_response(code)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def websocket(self):  # answers every small text frame with VERSION; leaves when the server stops
        key = self.headers["Sec-WebSocket-Key"] + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"
        self.wfile.write(b"HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: "
                         + base64.b64encode(hashlib.sha1(key.encode()).digest()) + b"\r\n\r\n")
        self.connection.settimeout(1)
        self.close_connection = True
        while not stopping.is_set():
            try:
                h = self.connection.recv(2)
            except TimeoutError:
                continue
            if len(h) < 2 or h[0] & 15 == 8:
                return
            self.rfile.read(4 + (h[1] & 127))  # mask + payload
            v = os.environ["VERSION"].encode()
            self.wfile.write(bytes([0x81, len(v)]) + v)
        self.wfile.write(b"\x88\x02\x03\xe9")  # close 1001: going away

    def do_GET(self):
        if self.headers.get("Upgrade") == "websocket":
            return self.websocket()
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


stopping = threading.Event()
s = S(("", 8000), H)
signal.signal(signal.SIGTERM, lambda *a: (stopping.set(), threading.Thread(target=s.shutdown).start()))
if MODE == "dies":
    threading.Timer(4, lambda: os._exit(1)).start()
s.serve_forever()
s.server_close()
