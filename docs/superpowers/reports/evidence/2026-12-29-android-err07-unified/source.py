"""Reconstruct the reviewed product snapshot, excluding unrelated working edits."""
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.path.insert(0, str(ROOT))
from tool.release_readiness import check as gate

BASE = '8a8a5b618727a383ba50b0ade742555a1ce18cd5'
MANIFEST = 'tool/release_readiness/inventory.json'
TEXT = 'packages/yl_player_platform_interface/lib/src/diagnostics/safe_diagnostics.dart'


def baseline_manifest():
    return subprocess.check_output(['git', 'show', BASE + ':' + MANIFEST], cwd=ROOT)


def candidate(directory=None):
    """Read committed blobs, allowing exactly one reviewed public message change."""
    listing = subprocess.check_output(
        ['git', 'ls-tree', '-rz', BASE, '--', 'packages', 'pubspec.yaml', 'pubspec.lock'], cwd=ROOT)
    tree = {}
    for record in listing.split(b'\0'):
        if not record:
            continue
        head, name = record.decode().split('\t', 1)
        if gate.source_path(name):
            mode, kind, blob = head.split()
            gate.require(kind == 'blob' and mode in ('100644', '100755', '120000'))
            tree[name] = (mode, blob)
    files = {}
    with subprocess.Popen(['git', 'cat-file', '--batch'], cwd=ROOT, stdin=subprocess.PIPE,
                          stdout=subprocess.PIPE) as reader:
        for name, (mode, blob) in tree.items():
            reader.stdin.write((blob + '\n').encode())
            reader.stdin.flush()
            got, kind, size = reader.stdout.readline().decode().split()
            gate.require(got == blob and kind == 'blob')
            data = reader.stdout.read(int(size))
            gate.require(reader.stdout.read(1) == b'\n')
            if name == TEXT:
                old = b'The license request exceeded its deadline.'
                gate.require(data.count(old) == 1)
                data = data.replace(old, old + b' Check the connection and license service.')
            if directory:
                target = directory / name
                target.parent.mkdir(parents=True, exist_ok=True)
                if mode == '120000':
                    target.symlink_to(data.decode())
                else:
                    target.write_bytes(data)
            if mode == '120000':
                data = gate.canonical({'symlink': data.decode()})
            files[name] = gate.sha(data)
        reader.stdin.close()
        gate.require(reader.wait() == 0)
    gate.require(len(files) == 659 and files[TEXT] == gate.sha(gate.read_file(ROOT, TEXT)))
    return dict(files=files, sha256=gate.sha(gate.canonical(files)))
