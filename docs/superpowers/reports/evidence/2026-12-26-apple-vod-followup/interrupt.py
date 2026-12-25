"""Local fixture controls for HLS after playback starts."""
import threading
import time


def interrupt(net, server, scenario):
    state = threading.local()
    lock = threading.Lock()
    attempts = 0
    until = None
    target = ('/network-period-1/chunk-1-00002.m4s' if scenario == 'post'
              else '/network-period-1/chunk-2-00003.m4s')

    class Handler(net.Handler):
        def serve(self, head):
            nonlocal attempts, until
            state.remaining = None
            state.unanswered = False
            if not head and self.path == target:
                with lock:
                    attempts += 1
                    if scenario == 'post' and attempts <= 2:
                        state.remaining = 8192
                    if scenario == 'silent':
                        if until is None:
                            until = time.monotonic() + 1.2
                        state.unanswered = time.monotonic() < until
            super().serve(head)

    begin = server.shaper.begin
    consume = server.shaper.consume

    def begin_request(deadline):
        if state.unanswered:
            raise net.Disconnected()
        begin(deadline)

    def consume_body(count, deadline, timing):
        if state.remaining is not None:
            if state.remaining == 0:
                raise net.Disconnected()
            state.remaining -= count
        consume(count, deadline, timing)

    server.RequestHandlerClass = Handler
    server.shaper.begin = begin_request
    server.shaper.consume = consume_body
