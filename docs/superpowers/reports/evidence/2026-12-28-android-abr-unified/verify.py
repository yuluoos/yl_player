"""Offline provenance check for the 2026-12-28 Android CAP-ABR review.

Needs local history at the reviewed commit. The release checker remains
authoritative for whether the *working tree* matches the frozen source.
"""
import json
from pathlib import Path
import subprocess
import sys

HERE = Path(__file__).resolve().parent
ROOT = HERE.parents[4]
sys.path.insert(0, str(ROOT))
from tool.release_readiness import check

INVENTORY = 'tool/release_readiness/inventory.json'
REVIEW = (HERE / 'source-review.json').relative_to(ROOT).as_posix()
CANDIDATE = 'android-cap-abr-pixel-dolby-1228'


def verify():
    review = check.read_json(ROOT, REVIEW)
    current = check.read_json(ROOT, INVENTORY)
    result = check.check(ROOT, current)
    commit = current['baselineCommit']
    check.require(commit == review['commit'])
    data = subprocess.check_output(['git', 'show', commit + ':' + INVENTORY], cwd=ROOT)
    check.require(check.sha(data) == review['previousInventory'])
    old = json.loads(data)
    check.require(old['requirements'] == current['requirements'] == review['requirements'])
    check.require(old['source']['sha256'] == review['previousSource'])
    check.require(current['source']['sha256'] == review['source'])
    before, after = old['source']['files'], current['source']['files']
    changes = [dict(path=k, previous=before.get(k), current=after.get(k))
               for k in sorted(before.keys() | after.keys()) if before.get(k) != after.get(k)]
    check.require(changes == review['files'])
    candidate = Path(old['evidence'][CANDIDATE]['path'])
    check.require(check.read_json(ROOT, str(candidate.with_name('source.json'))) == current['source'])

    evidence = old['evidence'].copy()
    reviewed = iter(review['reviewed'])
    review_hash = check.sha(check.read_file(ROOT, REVIEW))
    extra = dict(id='unified-source-review-' + review_hash, outcome='passed')
    (alias, archived), = review['retainedThroughArtifact'].items()
    check.require(evidence[alias] == archived)
    for previous, row in zip(old['rows'], current['rows']):
        abr = (previous['platform'], previous['requirement']) == ('android', 'CAP-ABR')
        if not abr and not previous['acceptance']:
            check.require(previous == row)
            continue
        item = next(reviewed)
        origin = CANDIDATE if abr else previous['acceptance']
        receipt = old['evidence'][origin]
        check.require(item['previous'] == origin and item['receipt'] == receipt and item['impact'])
        check.require((item['requirement'], item['platform']) == (row['requirement'], row['platform']))
        original = check.reference(ROOT, {k: receipt[k] for k in ('path', 'sha256')})
        check.acceptance(ROOT, old['evidence'], origin, previous,
                         review['source'] if abr else review['previousSource'],
                         review['requirements']['sha256'])
        prior = json.loads(original)
        key = row['acceptance']
        entry = current['evidence'][key]
        declaration = check.read_json(ROOT, entry['path'])
        check.require(declaration['checks'] == prior['checks'] + [extra])
        artifacts = declaration['artifacts']
        replaced = alias if abr else origin
        expected = previous.copy()
        expected['evidence'] = [key if k == replaced else k for k in previous['evidence']]
        expected['acceptance'] = key
        if abr:
            expected.update(verification='passed', nextAction='retain-source-bound-acceptance')
            check.require(artifacts[:len(prior['artifacts'])] == prior['artifacts'])
            check.require({k: archived[k] for k in ('path', 'sha256')} in prior['artifacts'])
            check.require(dict(path=REVIEW, sha256=review_hash) in artifacts)
            check.require(all(ref in artifacts for ref in review['additionalReports']))
        else:
            check.require(artifacts == prior['artifacts'])
        check.require(row == expected)
        del evidence[replaced]
        evidence[key] = entry

    check.require(next(reviewed, None) is None and evidence == current['evidence'])
    check.require(result['verificationCounts']['passed'] == 55 and not result['releaseReady'])
    print('Verified 54 retained declarations and Android CAP-ABR on', review['source'])
    print('Working tree matches freeze:', result['sourceMatches'], 'currentPasses:', result['currentPasses'])


if __name__ == '__main__':
    verify()
