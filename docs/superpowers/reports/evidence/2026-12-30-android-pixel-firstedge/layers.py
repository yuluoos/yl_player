"""Timing probe for the foreground HDR test host with release.diff applied."""
import re
import shlex
import subprocess
import time

APP = 'dev.ylplayer.acceptance.hdrload'


def shell(command):
    return subprocess.check_output(
        ['adb', 'shell', command], text=True, timeout=8).strip()


def collect(start):
    """Pass time.monotonic() just after am start -W. Return numeric samples."""
    pid = shell('pidof ' + APP)
    assert pid.isdigit()
    time.sleep(1.05)
    listing = shell('dumpsys SurfaceFlinger --list | grep -F ' + APP)
    names = [n for n in re.findall(r'RequestedLayerState\{([^}]*?#\d+)', listing)
             if APP in n and 'MainActivity' in n and ('(BLAST)' in n or n.startswith(APP))]
    assert len(names) == 3
    samples = {n: [] for n in names}
    for i in range(1, 21):
        time.sleep(max(0, start + i * 0.95 - time.monotonic()))
        for name in names:
            data = shell('dumpsys SurfaceFlinger --latency ' + shlex.quote(name)).splitlines()
            pts = [list(map(int, r.split())) for r in data[1:]
                   if r.strip() and r.split()[1] not in ('0', '9223372036854775807')]
            samples[name].append([int(data[0]), pts])
    time.sleep(max(0, start + 20 - time.monotonic()))
    log = shell('logcat -d --pid=' + pid + ' -v raw YL_RELEASE:I "*:S"')
    sent = [[int(v) for v in line.split(',')] for line in log.splitlines()
            if line.count(',') == 2]
    return sent, {'window' if n.startswith(APP) else 'surface' + str(i): batches
                  for i, (n, batches) in enumerate(samples.items())}
