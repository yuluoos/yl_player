"""Check archived Pixel observations. Does not access a device or replay media."""
import hashlib
import json
from pathlib import Path

HERE = Path(__file__).resolve().parent


def require(ok, message):
    if not ok:
        raise ValueError(message)


def read(name):
    return json.loads((HERE / name).read_bytes())


def check_pixels(rows, gate):
    for row in rows:
        ref = gate['rgbw'][row['marker'] % 4]
        require(all(abs(((row['rgb'] >> s) & 255) - ((ref >> s) & 255)) <= gate['channelTolerance']
                    for s in (0, 8, 16)), 'marker color mismatch')


def check_sources(builds):
    def digest(data):
        return hashlib.sha256(data).hexdigest()

    for name, sha in builds['probeSources'].items():
        require(digest((HERE / name).read_bytes()) == sha, name)
    probe = (HERE / 'PixelProbe.kt.template').read_text()
    dart = (HERE / 'pixel.dart').read_text()
    av1 = (HERE / 'av1.dart').read_text()
    initial = {
        'first-probe.kt': probe[:probe.index('    // The managed retry')] + probe[probe.index('    createEngine = {'):],
        'first.dart': dart.replace('} on Object catch (e) {', '} catch (e) {'),
        'av1-initial.dart': av1.replace('0xff1800, 0x00d700, 0x000fff', '0xff0000, 0x00ff00, 0x0000ff'),
    }
    require({k: digest(v.encode()) for k, v in initial.items()} == builds['initialSources'], 'initial sources')
    require(builds['apk']['first']['binary']['lib/arm64-v8a/libapp.so'] ==
            builds['apk']['both']['binary']['lib/arm64-v8a/libapp.so'], 'fault test AOT mismatch')
    for apk in builds['apk'].values():
        require(apk['binary']['lib/arm64-v8a/libyl_player_ffmpeg.so'] ==
                '5b8e095c8cfa5b563885767acbdfc1af1f6059f57ed4ee5de70586b0da43fb2a', 'decoder library')


def verify():
    gate = read('gate.json')
    av1 = read('av1-gate.json')
    capture = read('observations.json')
    references = read('colors.json')
    for item in av1['inputs']:
        ref = references[item['file'][:-4]]
        require(ref['color_space'] == 'bt709' and ref['color_range'] == 'tv'
                and [int(v, 16) for v in ref['rgb']] == av1['rgbw'] * 3, 'reference')
    original = read('av1-initial-gate.json')
    require(dict(original, rgbw=av1['rgbw']) == av1, 'AV1 thresholds changed')
    builds = read('builds.json')
    check_sources(builds)
    before, after = (builds['apk'][k]['binary'] for k in ('av1', 'bt709'))
    require(before.keys() == after.keys() and
            [k for k in before if before[k] != after[k]] == ['lib/arm64-v8a/libapp.so'], 'AV1 plugin changed')
    summary = {}
    for key, observation in capture['runs'].items():
        version, name = key.split('-', 1)
        rows = observation['records']
        case, = [r for r in rows if 'case' in r]
        require(case['case'] == name, key)
        pixels = [r for r in rows if 'rgb' in r]
        samples = [r for r in rows if 'decoder' in r]
        checks = [r['probe'] for r in rows if 'probe' in r]
        failures = [r for r in rows if 'code' in r]
        if name != 'av1':
            require(checks[0] == 'identity=matched case=' + name, key)
        preliminary = version == 'first' and name in ('absent', 'broken', 'unlisted')
        wrong_reference = key == 'av1-av1'
        candidate_miss = False
        if name == 'soak':
            parts = capture['soakCapture']
            first = rows[:parts['firstCount']]
            last = rows[-parts['lastCount']:]
            def digest(values):
                return hashlib.sha256(json.dumps(values, sort_keys=True, separators=(',', ':')).encode()).hexdigest()
            require(digest(first) == parts['firstSha256'] and digest(last) == parts['lastSha256'], 'capture digest')
            require(len(first) + len(last) - len(rows) == parts['overlap'] > 100 and
                    first[-parts['overlap']:] == last[:parts['overlap']], 'log overlap')
            limits = gate['candidateOnly']
            end = rows[-2]
            require(end['endMs'] >= limits['soakMs'] and end['thermal'] == limits['thermal'], key)
            candidate_miss = end['seeks'] < limits['minSeeks']
        require(rows[-1] == {'passed': not (preliminary or wrong_reference or candidate_miss)}, key)
        if name in gate['production'] or preliminary:
            require(case['policy'] == gate['production'].get(name, 'hardwarePreferred' if name == 'unlisted'
                                                           else 'hardwareRequired'), key)
            require(samples and all(r['mode'] == 'hardware' and r['decoder'] == 'c2.exynos.h264.decoder'
                                    for r in samples), key)
            require([r['marker'] for r in pixels] == list(range(4)), key)
            require((rows[-2].get('reason') == 'completion' if preliminary else
                     0 < rows[-2]['endMs'] < 12000 and rows[-2]['seeks'] == 0) and not failures, key)
        elif name in gate['requiredFailures']:
            require(not samples and not pixels and len(failures) == 1, key)
            error = failures[0]
            require(error['code'] == gate['requiredFailures'][name] and error['identified']
                    and not error['retryable'] and error['scope'] == ('session' if name == 'packet' else 'command'), key)
            require('broken=' + str(name == 'broken').lower() in checks, key)
            if name == 'hot':
                require('nominal=false' in checks and case['baseline']['thermal'] > 0, key)
            elif name == 'packet':
                require('nominal=true' in checks, key)
            else:
                require(case['policy'] == ('hardwarePreferred' if name == 'unlisted' else 'hardwareRequired')
                        and 'second=' + name in capture['retryTrace'], key)
        elif name in ('fallback', 'soak'):
            require('nominal=true' in checks and 'nominal=false' not in checks, key)
            require('broken=' + str(name == 'fallback').lower() in checks, key)
            require(not failures and samples and all(r['mode'] == 'software' and r['thermal'] == 0
                    and r['decoder'] == gate['candidateOnly']['codec'] for r in samples), key)
            if name == 'fallback':
                require(0 < rows[-2]['endMs'] < 12000 and rows[-2]['seeks'] == 0, key)
                require([r['marker'] for r in pixels] == [0, 1, 2, 3], key)
            else:
                require(len(samples) == 120 and samples[0]['ms'] < 1000, key)
                require(all(0 < b['ms'] - a['ms'] < 6000 and a['cpuMs'] <= b['cpuMs']
                            for a, b in zip(samples, samples[1:])), key)
                for seek in range(end['seeks']):
                    require([r['marker'] for r in pixels if r['seeks'] == seek] ==
                            ([1, 2, 3] if seek else [0, 1, 2, 3]), key)
        elif wrong_reference:
            require([r['marker'] for r in pixels] == [0, 1] and rows[-2].get('reason') == 'pixel', key)
            require(abs(((pixels[1]['rgb'] >> 8) & 255) - 255) > original['channelTolerance'], key)
        elif name == 'av1':
            require(case['policy'] == av1['policy'] and not failures, key)
            require([r['completed'] for r in rows if 'completed' in r] ==
                    [it['completed'] for it in av1['inputs']], key)
            require(len({r['session'] for r in pixels}) == 2, key)
            for item in av1['inputs']:
                group = [r for r in pixels if r['input'] == item['file']]
                require([r['marker'] for r in group] == item['markers'], key)
                require(len({r['session'] for r in group}) == len({r['decoder'] for r in group}) == 1
                        and all(r['mode'] == 'hardware' and r['decoder'] for r in group), key)
        else:
            raise ValueError(key)
        check_pixels(pixels, av1 if name == 'av1' else gate)
        summary[key] = dict(outcome='incomplete fault injection' if preliminary else
                            'incorrect RGB reference' if wrong_reference else
                            'candidate rejected: seek count' if candidate_miss else 'passed',
                            markers=len(pixels), decoders=sorted({r['decoder'] for r in samples}),
                            errors=[r['code'] for r in failures])
        if name == 'soak':
            initial = samples[0]
            cpu = 100 * (end['cpuMs'] - initial['cpuMs']) / (end['endMs'] - initial['ms'])
            summary[key].update(elapsedMs=end['endMs'], seeks=end['seeks'], cpuPercent=round(cpu, 2),
                                peakSamplePssKiB=max(r['pssKiB'] for r in samples + [end]),
                                thermalMax=max(r['thermal'] for r in samples))
    expected = {'first-' + case for case in (*gate['production'], 'absent', 'broken', 'unlisted', 'hot')}
    expected.update(('both-absent', 'both-broken', 'both-unlisted', 'both-packet', 'both-fallback',
                     'both-soak', 'av1-av1', 'bt709-av1'))
    require(set(summary) == expected, 'missing or unexpected case')
    return summary


if __name__ == '__main__':
    results = verify()
    require(results == read('results.json'), 'result mismatch')
    print('Verified', len(results), 'archived attempts.', results['both-soak'])
