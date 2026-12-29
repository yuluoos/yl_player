"""Serve just the official encrypted video track and a video-only MPD on loopback."""
from hashlib import sha256
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
import json
import re
import sys
from xml.etree import ElementTree as ET

NS = '{urn:mpeg:dash:schema:mpd:2011}'
ET.register_namespace('', NS[1:-1])
ET.register_namespace('cenc', 'urn:mpeg:cenc:2013')


def inputs(folder):
    media = {}
    for profile, filename, expected in (
        ('cenc', 'tears.mpd', '72ce42d22bc784953154e3b994836d25c63719d0206d124df9650d6e62b75122'),
        ('cbcs', 'tears_aes_cbcs.mpd', 'd74e3957b72cf3fade0e7614ac363d6d44b7a6bae03e73fb3decdffc395439a1'),
    ):
        root = ET.parse(folder / filename).getroot()
        period, = root.findall(NS+'Period')
        audio, video = period.findall(NS+'AdaptationSet')
        assert audio.get('contentType') == 'audio' and video.get('contentType') == 'video'
        period.remove(audio)
        rep, *others = video.findall(NS+'Representation')
        for extra in others:
            video.remove(extra)
        name = rep.findtext(NS+'BaseURL')
        assert name == 'tears_h264_baseline_240p_800' + ('_aes_cbcs' if profile == 'cbcs' else '') + '.mp4'
        blob = (folder / name).read_bytes()
        assert sha256(blob).hexdigest() == expected
        media['/'+name] = blob
        media['/'+profile+'.mpd'] = ET.tostring(root, encoding='utf-8', xml_declaration=True)
    return media


class Video(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        blob = self.server.media.get(self.path)
        if not blob:
            return self.send_error(404)
        limit = len(blob)
        status, begin, end = 200, 0, limit-1
        if 'Range' in self.headers:
            match = re.fullmatch(r'bytes=(\d+)-(\d*)', self.headers['Range'])
            if not match:
                return self.send_error(416)
            status, begin = 206, int(match[1])
            if match[2]:
                end = min(end, int(match[2]))
            if end < begin:
                return self.send_error(416)
        self.send_response(status)
        if status == 206:
            self.send_header('Content-Range', f'bytes {begin}-{end}/{limit}')
        self.send_header('Content-Type', 'video/mp4' if self.path.endswith('.mp4') else 'application/dash+xml')
        self.send_header('Content-Length', str(end-begin+1))
        self.send_header('Accept-Ranges', 'bytes')
        self.end_headers()
        self.server.requests.append([self.path.split('.')[-1], status, begin, end])
        try:
            self.wfile.write(memoryview(blob)[begin:end+1])
        except (BrokenPipeError, ConnectionResetError):
            pass


def serve(folder):
    blobs = inputs(folder)
    peer = ThreadingHTTPServer(('127.0.0.1', 48932), Video)
    peer.media, peer.requests = blobs, []
    return peer


if __name__ == '__main__':
    directory = Path(sys.argv[1])
    sources = {p.name: p.read_bytes() for p in directory.glob('*.mpd')}
    sources.update(inputs(directory))
    print(json.dumps({n: dict(bytes=len(data), sha256=sha256(data).hexdigest())
                      for n, data in sorted(sources.items())}, indent=2))
