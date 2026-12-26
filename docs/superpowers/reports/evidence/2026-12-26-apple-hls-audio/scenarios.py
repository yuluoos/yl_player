"""Add a fault isolated to a shared alternate audio rendition."""
import threading
import time

from profiles import profile_for, interrupt_high


def setup(net, make, root, default, mode, *args, **kwargs):
    if mode != 'audio':
        server = make(root, profile_for(net, default, mode), *args, **kwargs)
        if mode == 'high':
            interrupt_high(net, server)
        return server
    profile = net.Profile({'id': 'audio-v1', 'steps': [
        {'atMs': 0, 'bytesPerSecond': 500000, 'latencyMs': 40}]})
    server = make(root, profile, *args, **kwargs)
    state = threading.local()
    lock = threading.Lock()
    until = None

    class Handler(net.Handler):
        def serve(self, head):
            nonlocal until
            state.remaining = None
            if not head and self.path == '/network-period-5/chunk-2-00002.m4s':
                with lock:
                    if until is None:
                        until = time.monotonic() + 1.2
                    if time.monotonic() < until:
                        state.remaining = 4096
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
    return server
