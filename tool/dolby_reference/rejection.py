"""Check one offline ERR-09 probe run, independent of mapping/output gates."""
import argparse
import json
from pathlib import Path
import re


def validate(platform, log):
    if platform not in ('android', 'ios', 'macos'):
        raise ValueError('unexpected platform')
    lines = [line.split('YL_DV_', 1)[1].strip()
             for line in log.splitlines() if 'YL_DV_' in line]
    names = ['mp4-avc-aac', 'p81', 'p84', 'truncated', 'mp4-avc-aac']
    if platform == 'android':
        names.insert(1, 'p5')
    if len(lines) != len(names) + 1 or lines[-1] != 'COMPLETE':
        raise ValueError('incomplete or mixed runs')
    ids = set()
    cases = []
    for name, line in zip(names, lines):
        if not line.startswith('CASE '):
            raise ValueError('missing observation')
        case = json.loads(line[5:])
        if not isinstance(case, dict):
            raise ValueError('invalid observation')
        healthy = name == 'mp4-avc-aac'
        expected = dict(input=name, frames=int(healthy), presented=healthy,
                        consistent=True, redacted=True, retries=0)
        if healthy:
            expected.update(stage='advance', code=None, scope=None, category=None,
                            retryable=None, id=None, guidance=None)
            position = case.get('positionMs')
            if type(position) is not int or position < 500:
                raise ValueError('control did not advance')
        else:
            identifier = case.get('id')
            if (not isinstance(identifier, str) or identifier in ids or
                    not re.fullmatch(r'[a-zA-Z0-9_-]{1,128}', identifier)):
                raise ValueError('invalid or reused diagnostic ID')
            ids.add(identifier)
            expected.update(positionMs=0, retryable=False, stage='load', scope='command')
            if name != 'truncated':
                expected.update(code='decoder.dolby_vision_unsupported',
                                category='decoder', guidance=True)
            elif platform == 'android':
                expected.update(code='container.unsupported', category='container',
                                guidance=False)
            else:
                expected.update(stage='ready', scope='session', code='avplayer.-11829',
                                category='source', guidance=False)
        for key, value in expected.items():
            if key not in case or type(case[key]) is not type(value) or case[key] != value:
                raise ValueError(f'{name} failed check for {key}')
        if set(case) != set(expected) | {'positionMs', 'id'}:
            raise ValueError('unexpected output fields')
        cases.append(case)
    return cases


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=['android', 'ios', 'macos'])
    parser.add_argument('log', type=Path)
    args = parser.parse_args()
    try:
        print(json.dumps(validate(args.platform, args.log.read_text()), indent=2))
    except (ValueError, OSError) as error:
        parser.error(str(error))
