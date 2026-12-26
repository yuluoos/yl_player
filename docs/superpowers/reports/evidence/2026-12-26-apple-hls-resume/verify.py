"""Recompute results from per-run player events and origin byte counts."""
import gzip
import importlib.util
import json
from pathlib import Path
import re
from statistics import median

folder = Path(__file__).resolve().parent
previous = folder.with_name('2026-12-26-apple-hls-requests')
spec = importlib.util.spec_from_file_location('requests_report', previous / 'verify.py')
prior = importlib.util.module_from_spec(spec)
spec.loader.exec_module(prior)


def read_run(directory):
    run = prior.read_run(directory)
    requests = (directory / 'requests.jsonl').read_text().splitlines()
    assert len(run['requests']) == len(requests)
    for row, line in zip(run['requests'], requests):
        sample = json.loads(line)
        for field in ('ifRange', 'profile'):
            if field in sample:
                row[field] = sample[field]
    return run


def measure(run):
    r = prior.measure(run)
    videos = sorted((x for x in run['requests'] if x['bodyBytesWritten'] and
                     re.search(r'/chunk-[01]-', x['asset'])), key=lambda x: x['startMs'])
    first = int(videos[0]['asset'].split('chunk-')[1][0])
    upgraded = first == 0 and any('/chunk-1-' in x['asset'] for x in videos)
    resumes = [x for x in videos if x.get('ifRange')]
    return dict(r, lowStart=int(first == 0), upgraded=int(upgraded), suffixes=len(resumes),
                suffixBytes=sum(x['bodyBytesWritten'] for x in resumes))


def verify():
    records = json.loads(gzip.decompress((folder / 'observations.json.gz').read_bytes()))
    expected = json.loads((folder / 'results.json').read_text())
    assert len(records) == 66 and set(expected) == set(records)
    groups = {}
    for name, run in records.items():
        build, kind, mode, index = name.split('-')
        result = measure(run)
        assert json.loads(json.dumps(result)) == expected[name], name
        assert result['event'] == 'end' and result['state'] == 'completed', name
        versions = ('base', 'trial', 'final') if kind == 'i' else (
            ('base', 'trial') if int(index) < 210 else ('base', 'final'))
        assert build in versions
        for version in versions:
            assert f'{version}-{kind}-{mode}-{index}' in records
        req = run['requests']
        assert not any(x.get('strongETag') for x in req)
        if kind == 'i':
            assert all(x['profile'] == mode for x in req)
        if mode in ('raw', 'dated'):
            failed = [x for x in req if x['outcome'] == 'disconnected']
            assert len(failed) == 1 and failed[0]['bodyBytesWritten'] == 16384, name
            assert failed[0]['rangeStart'] == 0
            assert re.fullmatch(r'network-period-5/chunk-[01]-00002\.m4s', failed[0]['asset'])
        for row in req:
            if row.get('ifRange'):
                assert mode == 'dated' and build != 'base', name
                assert row['ifRange'] == 'Mon, 15 Jun 2026 12:00:00 GMT'
                assert row['asset'] == failed[0]['asset'] and row['status'] == 206
                assert row['rangeStart'] == 16384 and row['outcome'] == 'complete'
        if mode == 'dated' and build != 'base':
            assert result['suffixes'] == 1 and result['suffixBytes'] == 29082, name
        label = 'earlyBase' if build == 'base' and kind != 'i' and int(index) < 210 else build
        for key in [mode, 'all'] + (['both'] if mode in ('weak', 'shift') else []):
            groups.setdefault((kind, key, label), []).append(result)
    keys = ['total', 'repeated', 'audio', 'video', 'lowStart', 'upgraded', 'firstCross', 'cross',
            'highMs', 'suffixes', 'suffixBytes', 'n', 'ms']
    print(len(records), 'verified')
    print('kind profile build runs', *keys, 'medianFirst')
    for (kind, mode, build), rows in sorted(groups.items()):
        print(kind, mode, build, len(rows), *[sum(r[key] for r in rows) for key in keys],
              median(r['first'] for r in rows))


if __name__ == '__main__':
    verify()
