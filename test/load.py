"""Sends POSTs with unique ids through the router until /data/stop exists; one line per failed request in /data/failed."""
import os, threading, urllib.request, uuid

sent = []
ports = os.environ.get("PORTS", "8080").split(",")


def worker(path):
    while not os.path.exists("/data/stop"):
        rid = uuid.uuid4().hex
        sent.append(rid)
        try:
            urllib.request.urlopen(urllib.request.Request(f"http://router:{ports[len(sent) % len(ports)]}{path}", data=rid.encode()), timeout=30).read()
        except Exception as e:
            with open("/data/failed", "a") as f:
                f.write(f"{path} {e}\n")


ts = [threading.Thread(target=worker, args=(p,)) for p in ["/"] * 6 + ["/slow"] * 2]
[t.start() for t in ts]
[t.join() for t in ts]
print(len(sent))
