"""Controlled parallel read test, independent of AVPlayer rendition choice."""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
from pathlib import Path
import subprocess
import sys
import threading
import time


def run(binary, segment, track, outage):
    data = segment.read_bytes()
    starts = []
    written = []
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_GET(self):
            with lock:
                starts.append(time.monotonic())
                elapsed = starts[-1] - starts[0]
            if outage and elapsed < 1.2:
                self.close_connection = True
                return
            time.sleep(0.12)
            self.send_response(200)
            self.send_header('Content-Length', str(len(data)))
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Content-Type', 'video/mp4')
            self.end_headers()
            for offset in range(0, len(data), 1024):
                chunk = data[offset:offset + 1024]
                time.sleep(len(chunk) / 23000)
                self.wfile.write(chunk)
                written.append(len(chunk))

    delay = 1900 if outage else 50
    with ThreadingHTTPServer(('127.0.0.1', 0), Handler) as server:
        worker = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        worker.start()
        try:
            subprocess.run([binary, f'http://127.0.0.1:{server.server_port}/{segment.name}',
                            track, str(delay), str(len(data))], check=True, timeout=15)
        finally:
            server.shutdown()
            worker.join()
    return dict(track=track, secondReaderMs=delay, outage=outage, bytesPerReader=len(data),
                bodyBytes=sum(written), startsMs=[round(1000 * (s - starts[0])) for s in starts])


if __name__ == '__main__':
    root, before, after = map(Path, sys.argv[1:])
    samples = {'audio': 'network-period-6/chunk-2-00001.m4s', 'video': 'network-period-7/chunk-0-00002.m4s'}
    rows = [dict(version=version, **run(binary, root / samples[track], track, outage))
            for outage in (False, True) for track in samples
            for version, binary in [('l', before), ('o', after)]]
    print(json.dumps(rows, indent=2))
