"""Check the REG-DIAG evidence and the change to the existing release inventory."""
from collections import Counter
import json
import subprocess
import sys
import tempfile
from pathlib import Path

import diagnostics
from source import BASE, HERE, MANIFEST, ROOT, baseline_manifest, candidate, gate


def isolated(manifest):
    # Exercise the unmodified release checker with the exact committed source
    # and wording patch, without stashing or staging the user's work in progress.
    with tempfile.TemporaryDirectory() as directory:
        root = Path(directory)
        gate.require(candidate(root) == manifest['source'])
        subprocess.run(['git', 'init', '-q'], cwd=root, check=True)
        subprocess.run(['git', 'add', '-f', '--', 'packages', 'pubspec.yaml', 'pubspec.lock'],
                       cwd=root, check=True)
        refs = [manifest['requirements'], *manifest['evidence'].values()]
        for row in manifest['rows']:
            if row['acceptance']:
                item = manifest['evidence'][row['acceptance']]
                refs.extend(gate.read_json(ROOT, item['path'])['artifacts'])
        for name in {r['path'] for r in refs}:
            target = root / gate.relative_path(name)
            if target.exists():
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(gate.read_file(ROOT, name))
        result = gate.check(root, manifest)
        gate.require(result['sourceMatches'] and result['currentPasses'] == 59)
        gate.require(not result['releaseReady'] and result['blockerCounts'] == {'external_missing': 26, 'not_run': 17})
        print('Isolated candidate:', result['currentPasses'], 'passed,', result['blockerCounts'])


def verify():
    manifest = gate.read_json(ROOT, MANIFEST)
    result = gate.check(ROOT, manifest)
    review = json.loads((HERE / 'source-review.json').read_bytes())
    raw = baseline_manifest()
    previous = json.loads(raw)
    gate.require(review['commit'] == BASE == manifest['baselineCommit'])
    gate.require(gate.sha(raw) == review['previousInventory'])
    gate.require(previous['requirements'] == manifest['requirements'] == review['requirements'])
    gate.require(previous['source']['sha256'] == review['previousSource'])
    gate.require(manifest['source'] == candidate())
    gate.require(manifest['source']['sha256'] == review['source'])
    before, after = [m['source']['files'] for m in (previous, manifest)]
    delta = [dict(path=n, previous=before.get(n), current=after.get(n))
             for n in sorted(before.keys() | after.keys()) if before.get(n) != after.get(n)]
    gate.require(delta == review['files'] and len(delta) == 4)
    receipts = previous['evidence'].copy()
    (removed, record), = review['retainedThroughArtifact'].items()
    gate.require(receipts.pop(removed) == record)
    retained = {k: record[k] for k in ('path', 'sha256')}
    referenced = False
    extra = dict(id='unified-source-review-' + gate.sha((HERE / 'source-review.json').read_bytes()),
                 outcome='passed')
    prior = iter(review['reviewed'])
    count = Counter()
    for old, row in zip(previous['rows'], manifest['rows']):
        key = row['acceptance']
        previous_key = old['acceptance']
        expected = old.copy()
        if not key:
            gate.require(old == row)
            continue
        count[row['platform']] += 1
        receipt = manifest['evidence'][key]
        value = gate.read_json(ROOT, receipt['path'])
        gate.require(key not in previous['evidence'])
        receipts[key] = receipt
        if previous_key:
            reviewed = next(prior)
            gate.require(reviewed['impact'] and reviewed['requirement'] == row['requirement']
                         and reviewed['platform'] == row['platform'] and reviewed['previous'] == previous_key)
            previous_receipt = receipts.pop(previous_key)
            gate.require(previous_receipt == reviewed['receipt'])
            gate.acceptance(ROOT, previous['evidence'], previous_key, old, review['previousSource'],
                            previous['requirements']['sha256'])
            original = json.loads(gate.reference(ROOT, {k: previous_receipt[k] for k in ('path', 'sha256')}))
            referenced |= retained in original['artifacts']
            original['checks'].append(extra)
            original['sourceHash'] = review['source']
            gate.require(original == value)
            expected['evidence'] = [key if name == previous_key else name for name in old['evidence']]
        else:
            gate.require((row['platform'], row['requirement']) == ('android', 'REG-DIAG'))
            gate.require(extra in value['checks'] and len(value['checks']) == 10)
            gate.require(any(a['path'] == (HERE / 'source-review.json').relative_to(ROOT).as_posix()
                             and a['sha256'] == extra['id'][-64:] for a in value['artifacts']))
            # The row was already at the 20-reference limit. Keep the original
            # plan directly bound to the declaration and still in the index.
            gate.require(old['evidence'][0] == 'p01')
            gate.require({k: receipts['p01'][k] for k in ('path','sha256')} in value['artifacts'])
            expected.update(verification='passed', nextAction='retain-source-bound-acceptance',
                            evidence=old['evidence'][1:] + [key])
        expected['acceptance'] = key
        gate.require(expected == row)
    gate.require(referenced and receipts == manifest['evidence'] and next(prior, None) is None)
    gate.require(count == {'android': 26, 'ios': 17, 'macos': 16})
    old_errors = [previous['evidence'][r['acceptance']] for r in previous['rows']
                  if r['platform'] == 'android' and r['requirement'].startswith('ERR-')]
    current = gate.read_json(ROOT, manifest['evidence'][next(
        r['acceptance'] for r in manifest['rows'] if r['platform'] == 'android'
        and r['requirement'] == 'REG-DIAG')]['path'])
    gate.require(len(old_errors) == 12 and all(
        {k: ref[k] for k in ('path', 'sha256')} in current['artifacts'] for ref in old_errors))
    diagnostics.verify()
    print('Frozen passes:', dict(count), 'working tree matches:', result['sourceMatches'])
    if '--isolated' in sys.argv[1:]:
        isolated(manifest)


if __name__ == '__main__':
    verify()
