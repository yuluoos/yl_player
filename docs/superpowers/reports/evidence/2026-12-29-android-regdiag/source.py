"""Rebuild from the previous accepted source plus the four reviewed Android paths."""
from pathlib import Path
import importlib.util
import json
import subprocess

HERE = Path(__file__).resolve().parent
previous = HERE.parent / '2026-12-29-android-err07-unified' / 'source.py'
spec = importlib.util.spec_from_file_location('err07_source', previous)
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
ROOT, gate, MANIFEST = prior.ROOT, prior.gate, prior.MANIFEST
BASE = 'a523b40a4ce3f333c4ad52a2f1902dbbe5b0aff1'
PLUGIN = 'packages/yl_player_android/'
NATIVE = PLUGIN + 'android/src/main/kotlin/dev/ylplayer/yl_player_android/'
CHANGES = [PLUGIN + 'README.md'] + [NATIVE + 'YlMedia3' + name + '.kt'
                                    for name in ('Core', 'Diagnostics', 'Engine')]


def baseline_manifest():
    return subprocess.check_output(['git', 'show', BASE + ':' + MANIFEST], cwd=ROOT)


def candidate(directory=None):
    baseline = json.loads(baseline_manifest())['source']
    gate.require(prior.candidate(directory) == baseline)
    files = baseline['files']
    for name in CHANGES:
        data = gate.read_file(ROOT, name)
        gate.require(gate.source_path(name) and files.get(name) != gate.sha(data))
        files[name] = gate.sha(data)
        if directory:
            (directory / name).write_bytes(data)
    gate.require(len(files) == 660)
    return dict(files=files, sha256=gate.sha(gate.canonical(files)))
