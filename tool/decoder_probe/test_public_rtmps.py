import contextlib
import http.client
import io
from http.server import HTTPServer
import threading
import unittest

from android_budget.tv_composition import Capture, read_source


class PublicRtmpsTest(unittest.TestCase):
    def test_only_bare_dns_playback_urls(self):
        good = b'rtmps://media.example.org:443/live/test'
        self.assertEqual(read_source(io.BytesIO(good + b'\r\n')), good)
        for source in (b'rtmp://media.example.org/live/test',
                       b'rtmps://127.0.0.1/live/test',
                       b'rtmps://user:secret@media.example.org/live/test',
                       b'rtmps://media.example.org/live',
                       good + b'?token=secret', good + b'#fragment', good + b'\n' + good,
                       good.replace(b'443', b'65536'), good + b'x' * 2048):
            with self.assertRaises(ValueError) as failure:
                read_source(io.BytesIO(source))
            self.assertNotIn('secret', str(failure.exception))

    def test_one_time_handoff_never_captures_or_logs_address(self):
        log = io.StringIO()
        with HTTPServer(('127.0.0.1', 0), Capture) as server, \
                contextlib.redirect_stderr(log), contextlib.redirect_stdout(log):
            server.token = 'opaque'
            source = b'rtmps://media.example.org/live/once'
            server.source = source
            server.remaining = 1
            worker = threading.Thread(target=server.serve_forever, daemon=True)
            worker.start()
            try:
                for key, status in [('wrong', 404), ('opaque', 200), ('opaque', 404)]:
                    with contextlib.closing(http.client.HTTPConnection(
                            *server.server_address, timeout=3)) as conn:
                        conn.request('GET', '/' + key + '/source')
                        response = conn.getresponse()
                        self.assertEqual(response.status, status)
                        if status == 200:
                            self.assertEqual(response.getheader('Cache-Control'), 'no-store')
                            self.assertEqual(response.read(), source)
                        else:
                            self.assertNotIn(source, response.read())
            finally:
                server.shutdown()
                worker.join()
            self.assertIsNone(server.source)
            self.assertEqual(server.remaining, 1)
        self.assertEqual(log.getvalue(), '')
