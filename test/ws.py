"""Keeps one WebSocket open through the router: a message every 0.1 s, a new connection when the server says goodbye.
Prints: messages answered, clean closes, broken connections, versions seen. Stops when /data/stop exists."""
import base64, os, socket, time

answered = closed = broken = 0
seen = []
while not os.path.exists("/data/stop"):
    try:
        c = socket.create_connection(("router", 8080), 5)
        c.sendall(b"GET /ws HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Version: 13\r\n"
                  b"Sec-WebSocket-Key: " + base64.b64encode(os.urandom(16)) + b"\r\n\r\n")
        f = c.makefile("rb")
        assert b" 101 " in f.readline(), "no upgrade"
        while f.readline().strip():
            pass
        while not os.path.exists("/data/stop"):
            c.sendall(b"\x81\x82\0\0\0\0hi")
            h = f.read(2)
            body = f.read(h[1])
            if h[0] & 15 == 8:
                closed += 1
                break
            answered += 1
            if body.decode() not in seen:
                seen.append(body.decode())
            time.sleep(0.1)
        c.close()
    except Exception:
        broken += 1
        time.sleep(0.1)
print(answered, closed, broken, "".join(seen))
