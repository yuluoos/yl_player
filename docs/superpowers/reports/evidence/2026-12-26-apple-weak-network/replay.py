"""Run from the checkout root with a built macOS probe executable and new output directory."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import threading

tool = Path('tool/playback_network').resolve()
sys.path.insert(0, str(tool))
import network_profile as net
import prepare_fixture


def interrupt_fragment(server):
    """Interrupt the same video fragment twice, after 8192 more bytes each time."""
    target = '/network-period-0/chunk-1-00002.m4s'
    state = threading.local()
    lock = threading.Lock()
    attempts = 0

    class Handler(net.Handler):
        def serve(self, head):
            nonlocal attempts
            state.remaining = None
            if not head and self.path == target:
                with lock:
                    attempts += 1
                    if attempts <= 2:
                        state.remaining = 8192
            super().serve(head)

    original = server.shaper.consume

    def consume(count, deadline, timing):
        if state.remaining is not None:
            if state.remaining == 0:
                raise net.Disconnected()
            state.remaining -= count
        original(count, deadline, timing)

    server.RequestHandlerClass = Handler
    server.shaper.consume = consume


def run(binary, output, kind, speed, scenario):
    name = {'hls': 'direct-master.m3u8', 'dash': 'manifest.mpd',
            'managed': 'manifest.mpd', 'single': 'direct-single.m3u8'}[kind]
    profile = net.load_profiles(tool / 'android_recovery_profiles.json')['weak-repeat-disconnect-v1']
    if scenario == 'fragment':
        profile = net.Profile({'id': 'fragment-control-v1', 'steps': [
            {'atMs': 0, 'bytesPerSecond': 500000, 'latencyMs': 40}]})
    with (output / 'requests.jsonl').open('w') as log, (output / 'app.log').open('w') as app:
        server = net.make_server(output / 'media', profile, log, start_on_first_get=True,
                                 strong_etag=scenario in ('fragment', 'etag'))
        if scenario == 'fragment':
            interrupt_fragment(server)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, VOD_URL=f'http://127.0.0.1:{server.server_port}/{name}',
                       SPEED=speed, NET='managed' if kind == 'managed' else 'direct',
                       LIMIT='6000' if scenario in ('fragment', 'startup') else '65000', BUF='auto')
            subprocess.run([binary], env=env, stdout=app, stderr=subprocess.STDOUT,
                           timeout=100, check=True)
        finally:
            server.shutdown()
            server.server_close()
            worker.join()
    rows = [json.loads(line) for line in (output / 'app.log').read_text().splitlines()
            if line.startswith('{"event"')]
    end = rows[-1]
    if end['event'] != 'end' or end['error'] or end['p'] < 4000:
        raise RuntimeError('Missing playback progress')
    if scenario not in ('fragment', 'startup') and end['s'] != 'completed':
        raise RuntimeError('Playback did not complete')
    if scenario == 'fragment':
        requests = [json.loads(line) for line in (output / 'requests.jsonl').read_text().splitlines()]
        print([(r['rangeStart'], r['bodyBytesWritten'], r['outcome']) for r in requests
               if r['asset'] == 'network-period-0/chunk-1-00002.m4s'])
    print(end)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('kind', choices=['hls', 'dash', 'single', 'managed'])
    parser.add_argument('speed', choices=['1', '1.25'])
    parser.add_argument('scenario', choices=['double', 'etag', 'startup', 'fragment'])
    args = parser.parse_args()
    if args.scenario in ('fragment', 'etag') and args.kind != 'managed':
        parser.error('ETag scenarios require managed DASH')
    args.output.mkdir(parents=True, exist_ok=False)
    prepare_fixture.create(args.output / 'media', direct_hls_control=True, single_hls_control=True)
    run(args.binary, args.output, args.kind, args.speed, args.scenario)
