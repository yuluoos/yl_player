"""Capture the physical iPhone screen at each paused DVD marker."""
import argparse
import re
import subprocess
import tempfile
from pathlib import Path


def check_screen(device, destination, color):
    subprocess.run(['xcrun', 'devicectl', 'device', 'capture', 'screenshot', '--device', device,
                    '--timeout', '5', '--destination', str(destination)],
                   check=True, stdout=subprocess.DEVNULL)
    # The fixture fills the video aperture with a solid color. Read the center
    # of the actual screen, away from the status bar and letterbox.
    rgb = subprocess.check_output([
        'ffmpeg', '-v', 'error', '-i', str(destination), '-vf',
        'crop=1:1:iw/2:ih/2,format=rgb24', '-frames:v', '1', '-f', 'rawvideo', '-'])
    red, green, blue = rgb
    matches = green > max(red, blue) + 60 if color == 'green' else blue > max(red, green) + 100
    if not matches:
        raise ValueError(f'expected {color} on screen, got {list(rgb)}')
    return list(rgb)


def run(device, bundle):
    observed = []
    expected = [(source, color) for source in ('file', 'http') for color in ('green', 'blue', 'green')]
    command = ['xcrun', 'devicectl', 'device', 'process', 'launch', '--device', device,
               '--terminate-existing', '--console', bundle]
    with tempfile.TemporaryDirectory() as tmp, subprocess.Popen(
            command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True) as process:
        try:
            for line in process.stdout:
                print(line.rstrip(), flush=True)
                marker = re.search(r'DVD_SCREEN (file|http) (green|blue) (\d+)\s*$', line)
                if not marker:
                    continue
                source, color, ms = marker.groups()
                if len(observed) >= len(expected) or (source, color) != expected[len(observed)]:
                    raise ValueError('unexpected screen marker')
                screen = Path(tmp) / f'{len(observed)}.png'
                rgb = check_screen(device, screen, color)
                print(f'DVD_PIXEL {source} {color} {rgb} {ms}', flush=True)
                observed.append((source, color))
        except BaseException:
            # Leave the device app available for the next controlled launch.
            # An abandoned console pipe can otherwise keep devicectl waiting.
            process.kill()
            raise
        if process.wait() or observed != expected:
            raise ValueError('incomplete physical screen receipt')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('device')
    parser.add_argument('bundle_id')
    args = parser.parse_args()
    run(args.device, args.bundle_id)
