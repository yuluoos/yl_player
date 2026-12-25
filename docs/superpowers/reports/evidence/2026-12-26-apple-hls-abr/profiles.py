"""Network controls for the 40 s two-variant VOD fixture."""
import threading
import time


def profile_for(net, default, mode):
    if mode == 'weak':
        return default
    steps = [{'atMs': 0, 'bytesPerSecond': 500000, 'latencyMs': 40}]
    if mode in ('switch', 'shift'):
        steps.append({'atMs': 7000, 'bytesPerSecond': 46000, 'latencyMs': 120})
        if mode == 'shift':
            for start in (9500, 17250):
                steps.append({'atMs': start, 'bytesPerSecond': 0, 'latencyMs': 0, 'disconnect': True})
                steps.append({'atMs': start + 1200, 'bytesPerSecond': 46000, 'latencyMs': 120})
        steps.append({'atMs': 24000, 'bytesPerSecond': 500000, 'latencyMs': 40})
    elif mode != 'high':
        raise ValueError(mode)
    return net.Profile({'id': mode + '-v1', 'steps': steps})


def interrupt_high(net, server):
    """Drop the high rendition after 8 KiB per request for a 1.2 s incident."""
    state = threading.local()
    lock = threading.Lock()
    until = None

    class Handler(net.Handler):
        def serve(self, head):
            nonlocal until
            state.remaining = None
            if not head and '/chunk-1-' in self.path:
                with lock:
                    if until is None and self.path == '/network-period-5/chunk-1-00002.m4s':
                        until = time.monotonic() + 1.2
                    if until is not None and time.monotonic() < until:
                        state.remaining = 8192
            super().serve(head)

    consume = server.shaper.consume

    def consume_body(count, deadline, timing):
        if state.remaining is not None:
            if state.remaining <= 0:
                raise net.Disconnected()
            state.remaining -= count
        consume(count, deadline, timing)

    server.RequestHandlerClass = Handler
    server.shaper.consume = consume_body
