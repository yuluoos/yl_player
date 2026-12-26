"""Force a single interruption in video segment 22. Never send an ETag."""
import json
import threading

MODIFIED = 'Mon, 15 Jun 2026 12:00:00 GMT'


def setup(net, make, root, default, mode, *args, **kwargs):
    if mode in ('weak', 'shift'):
        from profiles import profile_for
        return make(root, profile_for(net, default, mode), *args, **kwargs)
    assert mode in ('dated', 'clean', 'raw')
    profile = net.Profile({'id': mode + '-v1', 'steps': [
        {'atMs': 0, 'bytesPerSecond': 500000, 'latencyMs': 40}]})
    server = make(root, profile, *args, **kwargs)
    state = threading.local()
    lock = threading.Lock()
    dropped = False
    log = server.log

    class RequestLog:
        def write(self, line):
            row = json.loads(line)
            row['ifRange'] = state.condition
            log.write(json.dumps(row) + '\n')

        def flush(self):
            log.flush()

    class Handler(net.Handler):
        def serve(self, head):
            nonlocal dropped
            state.condition = self.headers.get('If-Range')
            if state.condition is not None and (mode != 'dated' or state.condition != MODIFIED):
                del self.headers['Range']
            state.remaining = None
            if not head and mode != 'clean' and self.path in (
                    '/network-period-5/chunk-1-00002.m4s', '/network-period-5/chunk-0-00002.m4s'):
                with lock:
                    if not dropped:
                        dropped = True
                        state.remaining = 16384
            super().serve(head)

        def end_headers(self):
            if mode == 'dated':
                self.send_header('Last-Modified', MODIFIED)
            super().end_headers()

    consume = server.shaper.consume

    def consume_body(count, deadline, timing):
        if state.remaining is not None:
            if state.remaining <= 0:
                raise net.Disconnected()
            state.remaining -= count
        consume(count, deadline, timing)

    server.log = RequestLog()
    server.RequestHandlerClass = Handler
    server.shaper.consume = consume_body
    return server
