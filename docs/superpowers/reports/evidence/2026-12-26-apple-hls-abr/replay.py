"""Run from the checkout root using a Release build of the VOD probe."""
import argparse
import os
from pathlib import Path
import subprocess
import sys
import threading

from profiles import profile_for, interrupt_high
from verify import read_run, measure

tool = Path('tool/playback_network').resolve()
sys.path.insert(0, str(tool))
import network_profile as net
import prepare_fixture


def run(binary, output, mode, meter):
    output.mkdir()
    media = output / 'media'
    prepare_fixture.create(media, direct_hls_control=True, single_hls_control=True)
    default = net.load_profiles(tool / 'android_recovery_profiles.json')['weak-repeat-disconnect-v1']
    profile = profile_for(net, default, mode)
    with (output / 'requests.jsonl').open('w') as log, (output / 'app.log').open('w') as app:
        server = net.make_server(media, profile, log, start_on_first_get=True, strong_etag=False)
        if mode == 'high':
            interrupt_high(net, server)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        try:
            env = dict(os.environ, VOD_URL=f'http://127.0.0.1:{server.server_port}/direct-master.m3u8',
                       SPEED='1.25', NET='direct', LIMIT='65000', BUF='auto', YL_METER='1' if meter else '0')
            with subprocess.Popen([binary.resolve()], env=env, stdout=app, stderr=subprocess.STDOUT) as player:
                try:
                    if meter:
                        with (output / 'meter.log').open('w') as samples:
                            with subprocess.Popen([meter.resolve(), str(player.pid)], stdout=samples,
                                                  stderr=subprocess.STDOUT) as observer:
                                try:
                                    player.wait(timeout=94)
                                    observer.wait(timeout=5)
                                finally:
                                    if observer.poll() is None:
                                        observer.terminate()
                    else:
                        player.wait(timeout=94)
                finally:
                    if player.poll() is None:
                        player.terminate()
        finally:
            server.shutdown()
            server.server_close()
            worker.join()
    result = measure(read_run(output))
    print(result)
    if meter and not result['display']:
        raise RuntimeError('No window samples')
    if player.returncode or result['state'] != 'completed':
        raise RuntimeError('Playback failed or timed out')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('binary', type=Path)
    parser.add_argument('output', type=Path)
    parser.add_argument('mode', choices=['weak', 'shift', 'switch', 'high'])
    parser.add_argument('--meter', type=Path)
    args = parser.parse_args()
    run(args.binary, args.output, args.mode, args.meter)
