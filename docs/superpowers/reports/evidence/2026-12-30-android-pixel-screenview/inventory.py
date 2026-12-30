"""Check the REG-VIEW-only ledger delta and the unchanged source candidate offline."""
import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile

from verify import verify, HERE

spec = importlib.util.spec_from_file_location('subtitle_source', HERE.parent/'2026-12-30-android-pixel-securepq'/'source.py')
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)
ROOT, gate, MANIFEST = prior.ROOT, prior.gate, prior.MANIFEST
BASE = '2b00365911fdb2808b7fa290c42cc251d5e56aed'
KEY = 'android-reg-view-pixel-1230'
REMOVED = 'android-err-04-hls-cycle-1221'
REPORT = HERE.parent.parent / '2026-12-30-android-pixel-screenview.md'
RECEIPT = HERE / 'acceptance' / 'android-reg-view.json'


def ref(path):
    name = path.relative_to(ROOT).as_posix()
    return dict(path=name, sha256=gate.sha(gate.read_file(ROOT, name)))


def original():
    return json.loads(subprocess.check_output(['git','show',BASE+':'+MANIFEST],cwd=ROOT))


def isolated(manifest):
    # The previous reviewed Android and Dart files now live in BASE.
    prior.BASE = BASE
    prior.REVIEWED = set()
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        gate.require(prior.candidate(root) == manifest['source'])
        subprocess.run(['git','init','-q'],cwd=root,check=True)
        subprocess.run(['git','add','-f','--','packages','pubspec.yaml','pubspec.lock'],cwd=root,check=True)
        refs = [manifest['requirements'], *manifest['evidence'].values()]
        for row in manifest['rows']:
            if row['acceptance']:
                item = manifest['evidence'][row['acceptance']]
                refs.extend(gate.read_json(ROOT, item['path'])['artifacts'])
        for name in {item['path'] for item in refs}:
            target = root / gate.relative_path(name)
            if not target.exists():
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(gate.read_file(ROOT, name))
        result = gate.check(root, manifest)
        gate.require(result['sourceMatches'] and result['currentPasses']==62 and not result['releaseReady'])
        gate.require(result['blockerCounts']==dict(external_missing=24,not_run=16))
        print('Isolated candidate:',result['currentPasses'],result['blockerCounts'])


def check():
    verify()
    before = original()
    manifest = gate.read_json(ROOT,MANIFEST)
    result = gate.check(ROOT,manifest)
    gate.require(json.loads((HERE/'builds.json').read_bytes())['sourceHash']
                 == manifest['source']['sha256'])
    index = before['evidence']
    old = index.pop(REMOVED)
    kept = {k: old[k] for k in ('path','sha256')}
    gate.require(all(REMOVED not in row['evidence'] for row in before['rows']))
    gate.require(any(kept in gate.read_json(ROOT,index[row['acceptance']]['path'])['artifacts']
                     for row in before['rows'] if row['acceptance']))
    index[KEY] = dict(**ref(RECEIPT),kind='acceptance')
    row, = [r for r in before['rows'] if (r['platform'],r['requirement'])==('android','REG-VIEW')]
    refs = gate.read_json(ROOT,index[KEY]['path'])['artifacts']
    gate.require(all({k:index[name][k] for k in ('path','sha256')} in refs for name in row['evidence']))
    gate.require(all(ref(path) in refs for path in [REPORT,*(p for p in HERE.iterdir() if p.is_file())]))
    gate.require(row['evidence'].pop(0)=='p02')
    row['evidence'].append(KEY)
    row.update(implementation='implemented',acceptance=KEY,verification='passed',nextAction='retain-source-bound-acceptance')
    gate.require(before==manifest)
    android=[r for r in manifest['rows'] if r['platform']=='android']
    gate.require(len(android)==33 and sum(r['verification']=='passed' for r in android)==29)
    print('Android 29/33, working source matches:',result['sourceMatches'])
    if '--isolated' in sys.argv:
        isolated(manifest)


if __name__=='__main__':
    check()
