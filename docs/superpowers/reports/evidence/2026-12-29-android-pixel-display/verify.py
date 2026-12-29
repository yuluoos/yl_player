"""Offline validation for the recorded negative display test, from the repository root."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent
receipt = json.loads((HERE / 'receipt.json').read_text())


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


for name, expected in receipt['observations'].items():
    assert digest(HERE / name) == expected, name
for name, hashes in receipt['changed'].items():
    assert digest(Path(name)) == hashes['after'], name
jvm = receipt['jvm']
assert digest(Path(jvm['path'])) == jvm['sha256']
assert len(set(jvm['passed'])) == 5


def routes(version):
    second, primary, end = (HERE / (version + '.txt')).read_text().splitlines()
    assert end == 'DONE'
    rows = [dict(field.split('=', 1) for field in line.split()) for line in (second, primary)]
    for i, row in enumerate(rows):
        assert row['case'] == str(i + 1) and row['failures'] == '0'
        assert row['internal'] == row['secure'] == row['buffers'] == ('true' if i else 'false')
        assert row['attaches'] == row['detaches']
    assert rows[1]['result'] == 'ack' and rows[1]['attaches'] == '1'
    return rows[0]


before, after = routes('before'), routes('after')
assert before['result'] == 'ack' and before['attaches'] == '1'
assert after['result'] == 'rejected' and after['attaches'] == '0'
assert int(after['elapsed']) >= 5000
print('Virtual display rejected, zero attaches, subsequent internal attachment confirmed.')
