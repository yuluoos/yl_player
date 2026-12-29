"""Sample only the test app's center crop on the 1440x3120 Pixel in portrait."""
import subprocess


def shot(label):
    app = 'dev.ylplayer.acceptance.pqsub'
    # Skip the 16-byte header and first 1080 RGBA rows. Retain no images.
    command = (
        f'if dumpsys window | grep mCurrentFocus | grep -qF {app}; then '
        'screencap 2>/dev/null | tail -c +6220817 | head -c 5529600; fi'
    )
    buf = subprocess.check_output(['adb', 'exec-out', command], timeout=6)
    if len(buf) != 5529600:
        return {'phase': label, 'error': 'crop'}
    width = 936 if label in ('shrink', 'seekSmall') else 1440
    left = (1440 - width) // 2

    def green(x, y):
        return buf[(1440 * y + x) * 4 + 1]

    def code(y):
        stripes = [green(left + int((i + 0.5) * width / 32), y) for i in range(32)]
        pairs = list(zip(stripes, stripes[16:]))
        if min(abs(a - b) for a, b in pairs) < 18:
            return -1
        word = sum((a > b) << (15 - i) for i, (a, b) in enumerate(pairs))
        return word & 4095 if word >> 12 == 10 else -2

    pixels = [(x, y + 1080) for y in range(634, 934, 2)
              for x in range(240, 1200, 2) if green(x, y) > 140]
    box = None
    if pixels:
        xs, ys = zip(*pixels)
        box = [min(xs), min(ys), max(xs), max(ys)]
    control = peak = 0
    for y in range(380, 603, 3):
        for x in range(40, 496, 3):
            offset = (1440 * y + x) * 4
            delta = green(x, y) - max(buf[offset], buf[offset + 2])
            peak = max(peak, delta)
            if delta > 32:
                control += 1
    return dict(phase=label, mark=code(420), caption=len(pixels),
                bbox=box, control=control, greenPeak=peak)
