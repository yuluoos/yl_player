#!/usr/bin/env python3
"""Verify a reviewed Android delta without changing the cross-platform release gate."""
import argparse
import json
from pathlib import Path
import subprocess
import sys

if __package__:
    from . import check as gate
else:
    import check as gate

ROOT = Path(__file__).resolve().parents[2]
MANIFEST = 'tool/release_readiness/inventory.json'
EVIDENCE = 'docs/superpowers/reports/evidence/2026-12-31-android-candidate/'
REVIEW = 'e4742040eec795ce697b5239a425ca7cf96e03843599bf5d5d634d52c339ad91'
ANDROID = 'packages/yl_player_android/'
EXTERNAL = {'CAP-DRM', 'CAP-DV-MAP', 'CAP-DV-OUT', 'REG-OS'}


def require(ok, detail):
    if not ok:
        raise ValueError(detail)


def verified_json(root, name, expected):
    raw = gate.read_file(root, name)
    require(gate.sha(raw) == expected, 'Changed evidence: ' + name)
    return json.loads(raw)


def check_delta(previous, review, increments):
    expected = dict(previous)
    android = {k: v for k, v in previous.items() if k.startswith(ANDROID)}
    for path, value in review['delta'].items():
        gate.require(gate.source_path(path))
        require(previous.get(path) != value, 'Redundant source delta: ' + path)
        if value is None:
            del expected[path]
        else:
            expected[path] = value
    # Apply the receipts in commit order. Some Kotlin sources changed more than once.
    for item in increments:
        changes = item.get('androidDelta') or item.get('changedAndroidSources') or item['sourceSha256']
        for path, change in changes.items():
            if not gate.source_path(path):  # JVM and Flutter tests have a separate digest.
                continue
            require(path.startswith(ANDROID), 'Unexpected plugin path: ' + path)
            if isinstance(change, dict):
                require(android.get(path) == change['before'], 'Wrong starting file: ' + path)
                change = change['after']
            android[path] = change
    require(android == {k: v for k, v in expected.items() if k.startswith(ANDROID)},
            'Unreviewed Android plugin change')
    require(gate.sha(gate.canonical(expected)) == review['sourceHash'], 'Candidate digest mismatch')
    return expected


def review_groups(manifest, groups):
    rows = {r['requirement']: r for r in manifest['rows'] if r['platform'] == 'android'}
    require(rows.keys() == groups.keys() and len(rows) == 33, 'Incomplete Android review')
    for name, row in rows.items():
        decision = groups[name]
        require(decision['review'].strip() and decision['acceptance'] == row['acceptance'],
                'Wrong prior receipt: ' + name)
        expected = 'external_missing' if name in EXTERNAL else 'passed'
        require(row['verification'] == expected, 'Review required: ' + name)
    return sorted(rows.keys() - EXTERNAL)


def verify(root, aar=None):
    review = verified_json(root, EVIDENCE + 'source-review.json', REVIEW)
    manifest = verified_json(root, MANIFEST, review['inventorySha256'])
    # Includes the original acceptance checks, requirements and artifact hashes.
    global_result = gate.check(root, manifest)
    require(global_result['sourceHash'] == review['previousSource'], 'Wrong baseline')
    increments = [verified_json(root, p, digest) for p, digest in review['incremental'].items()]
    expected = check_delta(manifest['source']['files'], review, increments)
    require(global_result['currentSourceHash'] == review['sourceHash'],
            'Working source changed since the candidate review')
    reviewed = review_groups(manifest, review['groups'])
    run = verified_json(root, EVIDENCE + 'regression.json', review['regressionSha256'])
    require(run['sourceHash'] == review['sourceHash'], 'Regression run used another candidate')
    for path, digest in run['testSources'].items():
        require(gate.sha(gate.read_file(root, path)) == digest, 'Changed test: ' + path)
    cases = [(suite, name) for batch in run['jvmPassed'].values()
             for suite, tests in batch.items() for name in tests]
    require(len(cases) == len(set(cases)) == 56 and len(set(run['flutterPassed'])) == 4,
            'Missing or duplicated regression cases')
    release = run['release']
    require(release['minSdk'] == 24 and not release['instrumentationPackaged'] and
            release['lintErrors'] == 0 and release['aarSha256'] == increments[-1]['release']['aarSha256'],
            'Release artifact mismatch')
    if aar:
        require(gate.sha(aar.read_bytes()) == release['aarSha256'], 'Different local AAR')
    return dict(candidate=review['sourceHash'], sourceFiles=len(expected), reviewedPriorPasses=reviewed,
                externalMissing=sorted(EXTERNAL), jvm=len(cases), flutter=len(run['flutterPassed']),
                localAarVerified=aar is not None, releaseReady=global_result['releaseReady'])


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument('--aar', type=Path, help='Also verify a locally built release AAR')
    args = cli.parse_args()
    try:
        print(json.dumps(verify(ROOT, args.aar), indent=2))
    except (OSError, ValueError, TypeError, KeyError, subprocess.SubprocessError) as exc:
        print('Android candidate verification failed:', exc, file=sys.stderr)
        return 2
    return 0


if __name__ == '__main__':
    sys.exit(main())
