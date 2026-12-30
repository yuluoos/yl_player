"""Build the Android candidate without importing unrelated Apple revisions."""
import json
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.path.insert(0, str(ROOT))
from tool.release_readiness import check as gate

BASE = '8b50d220'
REVIEWED = {
    'packages/yl_player/lib/src/subtitles/text_subtitle_runtime.dart',
    'packages/yl_player/lib/src/player_controller.dart',
    'packages/yl_player_android/lib/src/android_player.dart',
    'packages/yl_player_platform_interface/lib/src/platform/platform_player.dart',
}
APPLE = '8a8a5b61'
MANIFEST = 'tool/release_readiness/inventory.json'


def baseline():
    return json.loads(subprocess.check_output(['git', 'show', BASE + ':' + MANIFEST], cwd=ROOT))


def candidate(directory):
    old = baseline()['source']['files']
    files = {}
    for revision in (BASE, APPLE):
        output = subprocess.check_output(['git', 'ls-tree', '-rz', revision, '--',
                                          'packages', 'pubspec.yaml', 'pubspec.lock'], cwd=ROOT)
        with subprocess.Popen(['git', 'cat-file', '--batch'], cwd=ROOT, stdin=subprocess.PIPE,
                              stdout=subprocess.PIPE) as proc:
            for line in output.split(b'\0'):
                if not line:
                    continue
                attrs, name = line.decode().split('\t', 1)
                apple = name.startswith('packages/yl_player_apple/')
                if apple != (revision == APPLE) or not gate.source_path(name):
                    continue
                mode, kind, blob = attrs.split()
                gate.require(kind == 'blob' and mode in ('100644', '100755', '120000'))
                proc.stdin.write((blob + '\n').encode())
                proc.stdin.flush()
                sha, kind, length = proc.stdout.readline().decode().split()
                gate.require(sha == blob and kind == 'blob')
                data = proc.stdout.read(int(length))
                gate.require(proc.stdout.read(1) == b'\n')
                if name in REVIEWED:
                    data = gate.read_file(ROOT, name)
                path = directory / name
                path.parent.mkdir(parents=True, exist_ok=True)
                if mode == '120000':
                    path.symlink_to(data.decode())
                    data = gate.canonical({'symlink': data.decode()})
                else:
                    path.write_bytes(data)
                files[name] = gate.sha(data)
                if apple:
                    gate.require(files[name] == old[name])
    return dict(files=files, sha256=gate.sha(gate.canonical(files)))
