"""Compare two independent macOS clients reading a retried audio body."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import subprocess
import sys
import threading
import time


def run(binary):
    lock = threading.Lock()
    requests = []
    released = False

    class Origin(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            nonlocal released
            with lock:
                kind = "fresh" if released else "retry" if requests else "truncated"
                requests.append(dict(kind=kind, start=time.monotonic(), size=0,
                                     range=self.headers.get("Range"), ifRange=self.headers.get("If-Range")))
                row = requests[-1]
            self.send_response(200)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", "16384")
            self.send_header("Content-Type", "audio/mp4")
            self.send_header("Accept-Ranges", "bytes")
            self.end_headers()
            block = bytes([dict(truncated=0x11, retry=0x22, fresh=0x33)[kind]]) * 8192
            self.wfile.write(block)
            row["size"] = len(block)
            if kind == "truncated":
                time.sleep(0.1)
            else:
                if kind == "retry":
                    time.sleep(0.5)
                    with lock:
                        released = True
                self.wfile.write(block)
                row["size"] += len(block)
            row["end"] = time.monotonic()

    with ThreadingHTTPServer(("127.0.0.1", 0), Origin) as server:
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            result = subprocess.run([binary, f"http://127.0.0.1:{server.server_port}/track.m4s"],
                                    timeout=15, stdout=subprocess.PIPE, text=True, check=True)
        finally:
            server.shutdown()
            thread.join()
    assert all(not r["range"] and not r["ifRange"] for r in requests)
    assert int(result.stdout.strip()) == sum(r["size"] for r in requests)
    start = requests[0]["start"]
    for r in requests:
        for key in ("start", "end"):
            r[key] = round((r[key] - start) * 1000, 2)
    return requests


if __name__ == "__main__":
    print(json.dumps({v: [run(Path(binary).resolve()) for _ in range(3)]
                      for v, binary in zip(("base", "final"), sys.argv[1:])}, indent=2))
