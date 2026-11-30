"""Seal an issued iOS DVD profile into a copy of the publisher's signed app."""
import argparse
import json
import re
import shutil
import subprocess
import tempfile
from pathlib import Path

from ios_dvd_profile import decoder_build, require


def signature(binary):
    info = subprocess.check_output(['codesign', '-d', '--verbose=4', str(binary)],
                                   stderr=subprocess.STDOUT, text=True)
    # The CodeDirectory seals the executable pages, metadata and resource envelope.
    cd = re.search(r'^CandidateCDHashFull sha256=([a-f0-9]{64})$', info, re.M)
    team = re.search(r'^TeamIdentifier=(\w+)$', info, re.M)
    require(cd and team, 'a signed developer framework with a SHA-256 CodeDirectory is required')
    return cd[1], team[1]


def package(app, measured, profile, output, identity):
    record = json.loads(profile.read_bytes())
    build = record['key']['decoderBuild']
    require(decoder_build(measured) == build, 'the record requires the measured decoder images')
    require(not output.exists(), 'choose a new output directory')
    decoder_build(app)
    # Xcode may sign identical code again when packaging a different Dart target.
    # Preserve the exact measured images instead of rewriting the issued key.
    names = ('yl-player-apple', 'YlFFmpegBridge')
    for name in names:
        fw = Path('Frameworks') / (name + '.framework') / name
        require(signature(measured / fw) == signature(app / fw),
                'changed executable, resources or signing team: ' + name)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=output.parent) as temporary:
        dest = Path(temporary) / 'Runner.app'
        shutil.copytree(app, dest, symlinks=True)
        for name in names:
            fw = Path('Frameworks') / (name + '.framework') / name
            shutil.copy2(measured / fw, dest / fw)
        shutil.copy2(profile, dest / 'yl-player-qualified-mpeg2.json')
        subprocess.run(['codesign', '--force', '--sign', identity,
                        '--preserve-metadata=identifier,entitlements,requirements,flags',
                        '--generate-entitlement-der', str(dest)], check=True)
        require(decoder_build(dest) == build, 'decoder identity changed during packaging')
        dest.rename(output)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ('app', 'measured', 'profile', 'output'):
        parser.add_argument(argument, type=Path)
    parser.add_argument('--sign', required=True, help='application signing identity')
    args = parser.parse_args()
    package(args.app, args.measured, args.profile, args.output, args.sign)
