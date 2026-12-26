"""Reproduce a second outage inside the last low-rate fragment of period 6."""
import threading


def targeted(net, make, root, default, *args, **kwargs):
    # Keep the standard 11 s interruption but replace the 19 s interruption
    # with a 1.2 s loss after the server writes 26 KiB of the selected GET.
    profile = net.Profile(dict(id="second-video-v1", steps=[
        step for step in default.steps if step["atMs"] not in (19000, 20200)
    ]))
    server = make(root, profile, *args, **kwargs)
    shaper = server.shaper
    state, consume = shaper.state, shaper.consume
    local = threading.local()
    lock = threading.Lock()
    until = None

    class Handler(net.Handler):
        def serve(self, head):
            target = "/network-period-6/chunk-0-00004.m4s"
            local.remaining = 26624 if not head and self.path == target else None
            super().serve(head)

    def checked(deadline):
        elapsed, step, boundary = state(deadline)
        with lock:
            if until is not None and elapsed < until:
                raise net.Disconnected()
        return elapsed, step, boundary

    def shaped(count, deadline, timing=None):
        nonlocal until
        if local.remaining is not None:
            with lock:
                if until is None and local.remaining <= 0:
                    until = shaper.elapsed() + 1.2
                    raise net.Disconnected()
            local.remaining -= count
        consume(count, deadline, timing)

    server.RequestHandlerClass = Handler
    shaper.state = checked
    shaper.consume = shaped
    return server


if __name__ == "__main__":
    import sys
    from pathlib import Path

    fixture = Path(__file__).resolve().parent.with_name("2026-12-26-apple-hls-resume")
    sys.path.insert(0, str(fixture))
    import replay

    def setup(net, make, root, default, mode, *args, **kwargs):
        return targeted(net, make, root, default, *args, **kwargs)

    replay.setup = setup
    replay.run(Path(sys.argv[1]), Path(sys.argv[2]), "target", False)
