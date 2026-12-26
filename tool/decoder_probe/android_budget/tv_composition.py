"""Measure the center of a clear Release test video on the API 28 Mi TV."""
import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import json
import re
import secrets
import struct
import subprocess
import sys
import time
from urllib.parse import urlsplit

# Read only a narrow strip around the center from the device. Android 9
# screencap emits a 16-byte header then native RGBA rows. Never request a
# screenshot when another activity or a system dialog owns focus.
PACKAGE = 'dev.ylplayer.acceptance.decoderprofiles'
WIDTH, HEIGHT = 1920, 1080
STRIDE = WIDTH * 4
COMMAND = f"""
focused() {{
  dumpsys window windows | grep -F mCurrentFocus= | grep -Fq ' {PACKAGE}/'
}}
focused || exit 1
screencap | (
  dd bs=4 count=4 2>/dev/null
  head -c {(HEIGHT // 2 + 1) * STRIDE} | tail -c {STRIDE * 2}
)
focused && printf FOCUSED
"""


def measure(data):
    if (len(data) != 16 + STRIDE * 2 + 7 or not data.endswith(b'FOCUSED')
            or struct.unpack_from('<III', data) != (WIDTH, HEIGHT, 1)):
        raise ValueError('unexpected display layout or focus')
    middle = 16 + STRIDE + STRIDE // 2
    # The moving fixture has a static center. Sample the inner half of
    # the scanline, avoiding the edges and any system status indicators.
    strip = data[middle - STRIDE // 4:middle + STRIDE // 4]
    return dict(pixel=int.from_bytes(data[middle:middle + 3], 'big'),
                picture=int.from_bytes(hashlib.sha256(strip).digest()[:6], 'big'))


def read_source(stream):
    """Accept a single credential-free RTMPS test URL without logging it."""
    raw = stream.read(2051).removesuffix(b'\n').removesuffix(b'\r')
    if len(raw) <= 2048 and re.fullmatch(
            rb'rtmps://(?:[A-Za-z0-9-]+\.)+[A-Za-z]{2,}(?::[0-9]{1,5})?/'
            rb'[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)*', raw):
        try:
            if urlsplit(raw).port != 0:
                return raw
        except ValueError:
            pass
    raise ValueError('expected one RTMPS test URL with a DNS host, app and playpath')


class Capture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass  # Never print the per-run token.

    def do_GET(self):
        server = self.server
        if self.path == '/' + server.token + '/source' and server.source:
            body, server.source = server.source, None
            self.send_response(200)
            self.send_header('Content-Type', 'text/plain')
            self.send_header('Cache-Control', 'no-store')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path != '/' + server.token or server.remaining <= 0:
            self.send_error(404)
            return
        server.remaining -= 1
        start = time.monotonic()
        try:
            data = subprocess.check_output(
                ['adb', '-s', server.device, 'exec-out', COMMAND], timeout=4)
            row = measure(data)
        except (ValueError, subprocess.SubprocessError) as exc:
            print(type(exc).__name__, flush=True)
            self.send_error(503)
            return
        row['elapsedMs'] = round((time.monotonic() - start) * 1000)
        body = json.dumps(row).encode()
        print(body.decode(), flush=True)
        self.send_response(200)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--rtmps-stdin', action='store_true',
                        help='read one authorized RTMPS URL from stdin for the rtmps case')
    args = parser.parse_args()
    with HTTPServer(('127.0.0.1', 19353), Capture) as httpd:
        httpd.source = read_source(sys.stdin.buffer) if args.rtmps_stdin else None
        httpd.device = args.device
        httpd.remaining = 1500
        httpd.token = secrets.token_hex(16)
        print(httpd.token, flush=True)
        httpd.serve_forever()
