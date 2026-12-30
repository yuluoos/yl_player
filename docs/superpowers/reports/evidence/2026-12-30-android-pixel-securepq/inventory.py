"""Offline source, evidence and inventory verification. No phone or network."""
import copy
import json
import subprocess
import tempfile
from collections import Counter
from pathlib import Path

from source import BASE, HERE, MANIFEST, ROOT, baseline, candidate, gate
from verify import verify


def ref(path):
    name = path.relative_to(ROOT).as_posix()
    return dict(path=name, sha256=gate.sha(gate.read_file(ROOT, name)))


def validate(manifest):
    verify()
    before = baseline()
    review = json.loads((HERE / 'source-review.json').read_bytes())
    assert review['base'] == BASE and review['previousSource'] == before['source']['sha256']
    assert review['source'] == manifest['source']['sha256']
    assert review['source'] == json.loads((HERE / 'builds.json').read_bytes())['candidate']
    assert manifest['baselineCommit'] == subprocess.check_output(
        ['git', 'rev-parse', BASE], cwd=ROOT, text=True).strip()
    assert before['requirements'] == manifest['requirements']
    old, new = before['source']['files'], manifest['source']['files']
    assert review['files'] == [
        dict(path=f, previous=old.get(f), current=new.get(f))
        for f in sorted(set(old) | set(new)) if old.get(f) != new.get(f)]
    assert len(review['files']) == 28
    index = copy.deepcopy(before['evidence'])
    indirect = index.pop('android-tvs-subscription-1220-acceptance')
    retained = False
    reviewed = iter(review['reviewed'])
    counts = Counter()
    extra = dict(id='unified-source-review-' + ref(HERE / 'source-review.json')['sha256'],
                 outcome='passed')
    assert len(before['rows']) == len(manifest['rows'])
    for row, updated in zip(before['rows'], manifest['rows']):
        previous, key = row['acceptance'], updated['acceptance']
        if not key:
            assert row == updated
            continue
        item = manifest['evidence'][key]
        value = gate.read_json(ROOT, item['path'])
        assert key not in before['evidence'] and key not in index
        index[key] = item
        counts[row['platform']] += 1
        if previous:
            prior = next(reviewed)
            assert prior['requirement'] == row['requirement'] and prior['platform'] == row['platform']
            assert prior['previous'] == previous and prior['impact']
            assert prior['receipt'] == index.pop(previous)
            gate.acceptance(ROOT, before['evidence'], previous, row,
                            review['previousSource'], before['requirements']['sha256'])
            record = gate.read_json(ROOT, prior['receipt']['path'])
            retained |= {k: indirect[k] for k in ('path', 'sha256')} in record['artifacts']
            record['sourceHash'] = review['source']
            record['checks'].append(extra)
            assert record == value
            row['evidence'] = [key if n == previous else n for n in row['evidence']]
        else:
            assert (row['platform'], row['requirement']) == ('android', 'CAP-SUB')
            assert extra in value['checks']
            artifacts = value['artifacts']
            for name in row['evidence']:
                assert {k: index[name][k] for k in ('path', 'sha256')} in artifacts
            assert all(ref(f) in artifacts for f in HERE.iterdir() if f.is_file())
            row.update(implementation='implemented', verification='passed',
                       nextAction='retain-source-bound-acceptance')
            row['evidence'].append(key)
        row['acceptance'] = key
        assert row == updated
    assert retained and index == manifest['evidence'] and next(reviewed, None) is None
    assert counts == Counter(android=28, ios=17, macos=16)
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        assert candidate(root) == manifest['source']
        subprocess.run(['git', 'init', '-q'], cwd=root, check=True)
        subprocess.run(['git', 'add', '-f', '--', 'packages', 'pubspec.yaml', 'pubspec.lock'],
                       cwd=root, check=True)
        refs = [manifest['requirements'], *index.values()]
        for row in manifest['rows']:
            if row['acceptance']:
                refs.extend(gate.read_json(ROOT, index[row['acceptance']]['path'])['artifacts'])
        for name in {r['path'] for r in refs}:
            target = root / gate.relative_path(name)
            if target.exists():
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(gate.read_file(ROOT, name))
        result = gate.check(root, manifest)
        assert result['sourceMatches'] and result['currentPasses'] == 61
        assert not result['releaseReady'] and result['blockerCounts'] == {
            'external_missing': 25, 'not_run': 16}
        print('Isolated candidate', result['currentPasses'], result['blockerCounts'], counts)


if __name__ == '__main__':
    validate(gate.read_json(ROOT, MANIFEST))
