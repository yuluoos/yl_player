"""Run from the checkout root with a built Release probe and an unused output path."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import threading

from interrupt import interrupt

tool = Path('tool/playback_network').resolve()
sys.path.insert(0, str(tool))
import network_profile as net
import prepare_fixture


def run(args):
    output = args.output
    output.mkdir()
    prepare_fixture.create(output / 'media', direct_hls_control=True, single_hls_control=True)
    name = {'h': 'direct-master.m3u8', 's': 'direct-single.m3u8',
            'd': 'manifest.mpd', 'm': 'manifest.mpd'}[args.kind]
    partial = args.mode in ('post', 'silent')
    profile = net.load_profiles(tool / 'android_recovery_profiles.json')['weak-repeat-disconnect-v1']
    if partial:
        profile = net.Profile({'id': 'fragment-control-v1', 'steps': [
            {'atMs': 0, 'bytesPerSecond': 500000, 'latencyMs': 40}]})
    with (output / 'requests.jsonl').open('w') as log, (output / 'app.log').open('w') as app:
        server = net.make_server(output / 'media', profile, log, start_on_first_get=True,
                                 strong_etag=partial or args.mode == 'tag')
        if partial:
            interrupt(net, server, args.mode)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, VOD_URL=f'http://127.0.0.1:{server.server_port}/{name}',
                       SPEED='1' if args.mode == 'cold' else '1.25',
                       NET='managed' if args.kind == 'm' else 'direct',
                       LIMIT='6000' if partial else '450' if args.mode == 'cold' else '65000',
                       BUF='auto', YL_METER='1' if args.meter else '0')
            with subprocess.Popen([args.binary.resolve()], env=env, stdout=app,
                                  stderr=subprocess.STDOUT) as player:
                meter = None
                try:
                    if args.meter:
                        with (output / 'meter.log').open('w') as pixels:
                            meter = subprocess.Popen([args.meter.resolve(), str(player.pid)],
                                                     stdout=pixels, stderr=subprocess.STDOUT)
                    player.wait(timeout=94)
                finally:
                    if player.poll() is None:
                        player.terminate()
                    if meter:
                        try:
                            meter.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            meter.terminate()
                            meter.wait()
        finally:
            server.shutdown()
            server.server_close()
            worker.join()
    rows = [json.loads(line) for line in (output / 'app.log').read_text().splitlines()
            if line.startswith('{"event"')]
    print(next(row for row in rows if row['event'] == 'first'), rows[-1])
    if player.returncode or (not partial and args.mode != 'cold' and rows[-1]['s'] != 'completed'):
        raise RuntimeError('Playback failed or timed out')
    if args.meter:
        frames = [int(line.split()[3]) for line in (output / 'meter.log').read_text().splitlines()
                  if line.startswith('FRAME ')]
        picture = [i for i, n in enumerate(frames) if n < 1300]
        if not picture:
            raise RuntimeError('No visible video captured')
        active = frames[picture[0]:picture[-1] + 1]
        print('samples', len(active), 'black', sum(n >= 1331 for n in active))


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('kind', choices=['h', 's', 'd', 'm'])
    parser.add_argument('mode', choices=['cold', 'weak', 'tag', 'post', 'silent'])
    parser.add_argument('--meter', type=Path, help='Show the probe and sample only its own window')
    run(parser.parse_args())
