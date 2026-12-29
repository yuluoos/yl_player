"""Stop immediately after playback begins and keep the view alive through one Flutter frame."""
import json
import os
import re
import sys
import threading
import time
from contextlib import ExitStack
from pathlib import Path

label, = sys.argv[1:]
assert label in ('before', 'fixed')
sys.argv = sys.argv[:1]
sys.path[:0] = [os.environ['new'], os.environ['e'], os.environ['ef']]
from probe import inspect, adb, check, shell, installed, pkg, media
from license_relay import Local, Forward, PORT


def timeline(pid):
    logs = adb('logcat', '-d', '--pid=' + pid, '-v', 'raw', '-s', 'YlStop:I', 'flutter:I', 'YlPlayer:V')
    events = []
    for line in logs.splitlines():
        if line in ('retired', 'detach-present', 'detach-absent', 'detached'):
            events.append(line)
        elif re.fullmatch('YL_STOP=unmount-(empty|bound)', line):
            events.append(line.split('=')[1])
        elif 'YL_WVT=' in line:
            row = json.loads(line.split('YL_WVT=')[1])
            if 'step' in row:
                events.append(row['step'])
            if 'passed' in row:
                events.append('finished')
        elif 'diagnosticId=' in line and ' code=session.stale ' in line:
            events.append('session.stale')
    return events


def run():
    path = Path(__file__).with_name(label + '.json')
    assert not path.exists()
    check()
    assert installed() == 'package:' + pkg
    with ExitStack() as stack:
        server = stack.enter_context(Local(('127.0.0.1', PORT), Forward))
        peer = stack.enter_context(media.serve(Path(os.environ['b']) / 'public'))
        for listener in (server, peer):
            threading.Thread(target=listener.serve_forever, daemon=True).start()
            stack.callback(listener.shutdown)
            key = 'tcp:' + str(listener.server_address[1])
            adb('reverse', '--no-rebind', key, key)
            stack.callback(adb, 'reverse', '--remove', key)
        stack.callback(shell, 'am', 'force-stop', pkg)
        result = shell('am', 'start', '-W', '-S', '-n', pkg + '/.MainActivity', '--es', 'profile', 'renew')
        assert 'Status: ok' in result
        pid = shell('pidof', pkg)
        assert pid.isdigit()
        deadline = time.monotonic() + 50
        while time.monotonic() < deadline:
            time.sleep(.6)
            rows, _, _ = inspect(pid)
            if rows and 'passed' in rows[-1]:
                break
        time.sleep(1)
        rows, diagnostics, findings = inspect(pid)
        order = timeline(pid)
        result = dict(records=rows, order=order, diagnostics=diagnostics,
                      findings=findings, upstream=server.count, media=peer.requests)
        path.write_text(json.dumps(result, indent=2) + '\n')
        print(label, order, diagnostics, findings, server.count, flush=True)
        assert rows[-1]['passed']


if __name__ == '__main__':
    run()
