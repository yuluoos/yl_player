"""Package the locked XCFramework with its macOS symlinks intact for SwiftPM."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import stat
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo


HERE = Path(__file__).resolve().parent
FRAMEWORK = HERE.parents[1] / 'darwin/yl_player_media_core/Frameworks/YlFFmpegBridge.xcframework'
ARCHIVE = FRAMEWORK.with_suffix('.xcframework.zip')


def entries(framework, files):
    for name, metadata in sorted(files.items()):
        path = framework / name
        info = ZipInfo(f'{framework.name}/{name}')  # Fixed timestamp across checkouts.
        info.create_system = 3  # Unix
        if 'symlink' in metadata:
            data = os.readlink(path).encode()
            if data != metadata['symlink'].encode():
                raise ValueError(f'unexpected link: {name}')
            mode = stat.S_IFLNK | 0o777
            info.compress_type = ZIP_STORED
        else:
            data = path.read_bytes()
            if path.is_symlink() or hashlib.sha256(data).hexdigest() != metadata['sha256']:
                raise ValueError(f'unexpected file: {name}')
            mode = stat.S_IFREG | (0o755 if path.name == 'YlFFmpegBridge' else 0o644)
            info.compress_type = ZIP_DEFLATED
        info.external_attr = mode << 16
        yield info, data


def verify(archive, expected):
    # Compare entries, not compressed bytes, across zlib versions.
    with ZipFile(archive) as bundle:
        if len(bundle.infolist()) != len(expected):
            raise ValueError('incorrect number of SwiftPM archive entries')
        for info, data in expected:
            actual = bundle.getinfo(info.filename)
            if (actual.create_system != 3 or actual.external_attr != info.external_attr
                    or actual.file_size != len(data) or bundle.read(actual) != data):
                raise ValueError(f'SwiftPM archive mismatch: {info.filename}')


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--write', action='store_true', help='regenerate from the canonical framework')
    files = json.loads((HERE / 'bridge-artifact.lock').read_text())['files']
    expected = list(entries(FRAMEWORK, files))
    if parser.parse_args().write:
        with ZipFile(ARCHIVE, 'w') as bundle:
            for info, data in expected:
                bundle.writestr(info, data)
    verify(ARCHIVE, expected)
    print(f'Verified {len(expected)} locked SwiftPM files and symlinks.')
