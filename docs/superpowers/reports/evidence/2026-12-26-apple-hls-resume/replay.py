"""Run a macOS Release VOD probe on the same dual- or single-variant fixture."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import threading

from verify import measure, read_run
from scenarios import setup

tool = Path('tool/playback_network').resolve()
sys.path.insert(0, str(tool))
import network_profile as net
import prepare_fixture


def run(binary, output, mode, single):
    output.mkdir()
    media = output / 'media'
    prepare_fixture.create(media, direct_hls_control=True, single_hls_control=True)
    default = net.load_profiles(tool / 'android_recovery_profiles.json')['weak-repeat-disconnect-v1']
    master = 'direct-single.m3u8' if single else 'direct-master.m3u8'
    with (output / 'requests.jsonl').open('w') as log, (output / 'app.log').open('w') as app:
        server = setup(net, net.make_server, media, default, mode, log, start_on_first_get=True,
                       strong_etag=False)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, VOD_URL=f'http://127.0.0.1:{server.server_port}/{master}',
                       SPEED='1.25', NET='direct', LIMIT='65000', BUF='auto', YL_METER='0')
            subprocess.run([binary.resolve()], env=env, stdout=app, stderr=subprocess.STDOUT,
                           check=True, timeout=94)
        finally:
            server.shutdown()
            server.server_close()
            worker.join()
    result = measure(read_run(output))
    print(result)
    if result['state'] != 'completed':
        raise RuntimeError('Playback failed or timed out')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('mode', choices=['weak', 'shift', 'dated', 'raw', 'clean'])
    parser.add_argument('--single', action='store_true')
    args = parser.parse_args()
    run(args.binary, args.output, args.mode, args.single)
