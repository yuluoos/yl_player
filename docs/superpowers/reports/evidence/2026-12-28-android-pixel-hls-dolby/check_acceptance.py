"""Check the Android CAP-ABR receipt against its own source and the repository requirements."""
import json
from pathlib import Path
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.path.insert(0, str(ROOT))
from tool.release_readiness import check
from verify import replay


def main():
    if replay() != json.loads((HERE / 'results.json').read_bytes()):
        raise ValueError('Playback observation mismatch')
    manifest = check.read_json(ROOT, 'tool/release_readiness/inventory.json')
    requirements = manifest['requirements']
    check.reference(ROOT, requirements)
    snapshot = json.loads((HERE / 'source.json').read_bytes())
    digest = check.sha(check.canonical(snapshot['files']))
    if digest != snapshot['sha256'] or not all(check.source_path(n) and check.SHA.fullmatch(h)
                                               for n, h in snapshot['files'].items()):
        raise ValueError('Bad source snapshot')
    capture = json.loads((HERE / 'capture.json').read_bytes())
    for name, value in capture['sourceSha256'].items():
        if check.source_path(name) and snapshot['files'].get(name) != value:
            raise ValueError('Captured source differs from snapshot')
    row, = [r for r in manifest['rows'] if (r['platform'], r['requirement']) == ('android', 'CAP-ABR')]
    path = (HERE / 'android-cap-abr.json').relative_to(ROOT).as_posix()
    key, = [k for k in row['evidence'] if manifest['evidence'][k]['path'] == path]
    entry = manifest['evidence'][key]
    check.reference(ROOT, {k: entry[k] for k in ('path', 'sha256')})
    check.acceptance(ROOT, manifest['evidence'], key, row, digest, requirements['sha256'])
    print('Verified Android CAP-ABR on', digest, 'matches release freeze:', digest == manifest['source']['sha256'])


if __name__ == '__main__':
    main()
