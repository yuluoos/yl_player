"""Read the clear 25 fps PQ caption fixture on the 1440 x 3120 Pixel.

PixelCopy of the decoder's SurfaceView can return a buffer whose contents
were reused before presentation. Take the marker and text from the same
display composition, including on the first read. Never save pixel data.
"""
import struct
import subprocess

APP = 'dev.ylplayer.acceptance.hdrload'
WIDTH, HEIGHT = 1440, 3120
STRIDE = WIDTH * 4
MARKER_Y, TEXT_TOP, TEXT_ROWS = 1560, 1803, 150
# Keep only one row of the marker and the 150 subtitle rows on the USB link.
COMMAND = f"""
focused() {{
  dumpsys window | grep -F mCurrentFocus= | grep -Fq ' {APP}/'
}}
focused || exit 1
date +%s%N
screencap 2>/dev/null | (
  dd bs=4 count=4 2>/dev/null
  tail -c +{MARKER_Y * STRIDE + 1} | head -c {(TEXT_TOP + TEXT_ROWS - MARKER_Y) * STRIDE} | (
    dd bs=4 count={WIDTH} 2>/dev/null
    tail -c {TEXT_ROWS * STRIDE}
  )
)
date +%s%N
focused && printf FOCUSED
"""


def decode(data):
    """Return device capture interval, frame ID, pixel count and text bounds."""
    if (len(data) != 20 + 16 + STRIDE * (TEXT_ROWS + 1) + 20 + 7 or
            not data.endswith(b'FOCUSED') or
            struct.unpack_from('<III', data, 20) != (WIDTH, HEIGHT, 1)):
        raise ValueError('unexpected screen size, format or focus')
    before, after = int(data[:19]), int(data[-27:-8])
    if before > after:
        raise ValueError('invalid capture interval')
    stripe = [data[36 + 4 * (22 + i * 45) + 1] for i in range(32)]
    pairs = list(zip(stripe, stripe[16:]))
    code = sum((a > b) << (15 - i) for i, (a, b) in enumerate(pairs))
    if min(abs(a - b) for a, b in pairs) < 22 or code >> 12 != 10:
        raise ValueError('invalid marker')
    left, right, count = WIDTH, -1, 0
    for y in range(TEXT_ROWS):
        start = 36 + STRIDE * (1 + y) + 4 * 330 + 2
        lit = [x for x, v in enumerate(data[start:start + 4 * 780:4], 330) if v > 140]
        if lit:
            left = min(left, lit[0])
            right = max(right, lit[-1])
            count += len(lit)
    return [before // 1000000, after // 1000000, code & 4095, count, left, right]


def sample():
    return decode(subprocess.check_output(['adb', 'exec-out', COMMAND], timeout=6))


def classify(rows):
    """Count matches and mismatches by frame within each contiguous 240 ms cue."""
    bins = [[0, 0] for _ in range(6)]
    previous = None
    for start, end, frame, count, left, right in rows:
        if end < start or not 0 <= frame < 500:
            raise ValueError('invalid capture')
        if previous is not None and frame < previous:
            raise ValueError(f'frame regression {previous} -> {frame}')
        previous = frame
        # Captions run from frame 20 inclusive through 476 exclusive.
        if 20 <= frame < 476:
            cue, phase = divmod(frame - 20, 6)
            correct = count > 0 and (right - left > 160) == (cue % 2 == 0)
            bins[phase][int(not correct)] += 1
    return bins
