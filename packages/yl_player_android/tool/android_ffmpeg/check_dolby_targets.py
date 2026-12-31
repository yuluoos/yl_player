"""Run only the L10 checks, with a local HEVC clip and synthetic CM4 RPUs."""
from fractions import Fraction
import gzip
import json
from pathlib import Path
import shlex
import tempfile

from check_dolby_trims import CM4, HERE, SANITIZE, run, synthetic, verify

# Change the gamut at successive full records, retaining the same target ID
# and luminance. The compressed records deliberately carry no target.
CUSTOM = (20000, 10000, 9000, 18000, 4000, 2000, 10248, 10747)
PRIMARIES = {0: 0, 4: 255, 8: 2}


def encode_rpu(bits):
    bits += '0' * (-len(bits) % 8)
    data = int(bits, 2).to_bytes(len(bits) // 8, 'big')
    crc = 0xffffffff
    for byte in data:
        crc ^= byte << 24
        for _ in range(8):
            crc = ((crc << 1) ^ (0x04c11db7 if crc >> 31 else 0)) & 0xffffffff
    result = bytearray(b'\x7c\x01\x19')
    for byte in data + crc.to_bytes(4, 'big') + b'\x80':
        if result[-2:] == b'\0\0' and byte <= 3:
            result.append(3)
        result.append(byte)
    return bytes(result)


def change_gamuts(records):
    # Fixture-specific offsets in the hash-pinned, generated RPU only. Check
    # the original 5-byte field and the three final alignment bits first.
    output = bytearray()
    for packet in range(12):
        size = int.from_bytes(records[:4], 'big')
        nal, records = records[4:4 + size], records[4 + size:]
        if packet in PRIMARIES:
            data = nal[3:].replace(b'\0\0\3', b'\0\0')[:-5]
            bits = ''.join(f'{byte:08b}' for byte in data)
            original = '00110' + f'{10:08b}{3:08b}{3079:012b}{7:012b}{0:08b}'
            if (len(bits) != 1168 or bits[1040:1093] != original or bits[-3:] != '000'
                    or encode_rpu(bits) != nal):
                raise ValueError('unexpected fixture layout')
            index = PRIMARIES[packet]
            replacement = original[:-8] + f'{index:08b}'
            if index == 255:
                replacement = '000010110' + replacement[5:]  # ue(21)
                replacement += ''.join(f'{v:016b}' for v in CUSTOM)
            nal = encode_rpu(bits[:1040] + replacement + bits[1093:-3])
        output.extend(len(nal).to_bytes(4, 'big') + nal)
    if records:
        raise ValueError('unexpected trailing fixture data')
    return bytes(output)


def expected_xy(index):
    if index == 255:
        return CUSTOM
    rgb = {0: '0.68 0.32 0.265 0.69 0.15 0.06', 2: '0.708 0.292 0.170 0.797 0.131 0.046'}
    return tuple(round(Fraction(x) * 32767) for x in (rgb[index] + ' 0.3127 0.329').split())


def compare(output):
    path = CM4 / 'decoded-trace.jsonl.gz'
    verify(path, json.loads((CM4 / 'manifest.json').read_text())[path.name])
    lines = output.splitlines()
    if len(lines) != 12:
        raise ValueError('expected 12 frames')
    # Use the existing decode-order provenance for static inheritance. Only
    # the generated primary index and xy differ from the archived recording.
    with gzip.open(path) as f:
        rows = [json.loads(record) for record in f]
        if len(rows) != len(lines):
            raise ValueError('incomplete target trace')
        for line, row in zip(lines, rows):
            blocks = row['dm_block_state']['blocks']
            targets = [b for b in blocks if b['level'] == 10]
            expected = [row['pts']]
            if not targets:
                expected.append('absent')
            else:
                target, = targets
                source = target['source_packet_index']
                primary = PRIMARIES[source]
                expected += [3, 7, 3079, primary, int(row['packet_index'] != source),
                             *expected_xy(primary)]
                trims = [b for b in blocks if b['level'] == 8 and b['target'] == target['target']]
                expected.append(trims[0]['payload']['clip_trim'] if trims else 'none')
            if line != ' '.join(map(str, expected)):
                raise ValueError((line, expected))


def main(work):
    flags = shlex.split(run('pkg-config', '--cflags', '--libs', 'libavformat', 'libavcodec', 'libavutil'))
    for name in ('test', 'probe'):
        run('c++', '-std=c++17', '-O1', '-Wall', '-Wextra', '-Werror', *SANITIZE,
            HERE / f'{name}_dolby_trims.cpp', *flags, '-o', work / name)
    print(run(work / 'test', '--targets').strip())
    run(work / 'test', '--inherited-targets')
    video = synthetic(work, flags, change_gamuts)
    data = run(work / 'probe', video, '--targets')
    compare(data)
    print(data, end='')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as directory:
        main(Path(directory))
