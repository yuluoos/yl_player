"""Run an isolated APK on the specified Pixel. Store measurements outside the ledger."""
import hashlib
import json
from pathlib import Path
import subprocess
import sys
import time

PACKAGE = 'dev.ylplayer.acceptance.screenview'


def adb(*args):
    return subprocess.check_output(['adb', '-s', sys.argv[1], *args], text=True, timeout=75).strip()


def absent():
    return not adb('shell', 'pm', 'list', 'packages', PACKAGE)


def run(apk, dest):
    if (adb('shell', 'getprop', 'ro.product.device') != 'raven' or
            'showing=false' not in adb('shell', 'dumpsys', 'window', 'policy') or not absent()):
        raise RuntimeError('Expected an unlocked Pixel 6 Pro without the probe installed')
    data = dict(device=adb('shell', 'getprop', 'ro.product.model'),
                api=adb('shell', 'getprop', 'ro.build.version.sdk'),
                sha256=hashlib.sha256(apk.read_bytes()).hexdigest())
    if 'Success' not in adb('install', '-t', str(apk)):
        raise RuntimeError('Probe installation failed')
    try:
        adb('shell', 'am', 'start', '-W', '-n', PACKAGE + '/.MainActivity')
        pid = adb('shell', 'pidof', PACKAGE)
        for _ in range(55):
            lines = adb('logcat', '-d', '-v', 'raw', '--pid=' + pid, 'YlScreen:I', '*:S').splitlines()
            if any('done' in line or 'error' in line or 'ERROR' in line for line in lines):
                break
            time.sleep(1)
        data['output'] = [line for line in lines if line.startswith('OUTPUT ')]
        data['rows'] = [json.loads(line) for line in lines if line.startswith('{') and line.endswith('}')]
    finally:
        data['removed'] = 'Success' in adb('uninstall', PACKAGE) and absent()
        dest.write(json.dumps(data, indent=2) + '\n')
    if not data['removed'] or not data['rows'] or data['rows'][-1] != {'done': True}:
        raise RuntimeError('Incomplete probe or cleanup')


if __name__ == '__main__':
    with Path(sys.argv[3]).open('x') as stream:
        run(Path(sys.argv[2]), stream)
