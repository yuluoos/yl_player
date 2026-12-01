"""Correlate TVS Release state with the native diagnostic log from one app PID."""
import argparse
import json
import re
from pathlib import Path


def verify(lines):
    rows = [json.loads(line.split('YL_UNKNOWN_ROW=', 1)[1])
            for line in lines.splitlines() if 'YL_UNKNOWN_ROW=' in line]
    assert lines.count('YL_UNKNOWN_END=completed') == 1
    assert [r['stage'] for r in rows] == ['opening', 'playback', 'reconnecting', 'reconnecting', 'opening']
    assert [r['scenario'] for r in rows] == ['opening', 'playback', 'playback', 'playback', 'dart']
    assert 'owned-private-' not in lines
    native = re.findall(r'E/YlPlayer\s*\(\s*\d+\): (diagnosticId=(\S+) type=(\S+) httpStatus=none code=(\S+) reason=[^\n]+)', lines)
    refs = set()
    for row in rows[:-1]:
        reference = row['reference']
        assert re.fullmatch('[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}', reference)
        assert reference not in refs
        refs.add(reference)
        assert row['outcome'] == 'passed' and reference in row['diagnostics'] and reference in row['message']
        matches = [line for line, ident, _, code in native if ident == reference and code == row['code']]
        assert len(matches) == 1, f"native log mismatch at {row['stage']}"
        row['nativeLog'] = matches[0]
    control = rows[-1]
    assert control['upstreamReference'] is None and 'stage=opening' in control['diagnostics']
    assert (control['outcome'] == 'passed') == control['referenceMatchesDiagnostics']
    return rows


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('log', type=Path)
    print(json.dumps(verify(parser.parse_args().log.read_text()), ensure_ascii=False, indent=2))
