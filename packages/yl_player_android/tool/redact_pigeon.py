"""Protect Android wire objects from incidental interpolation in logs and errors."""
from pathlib import Path
import re

SENSITIVE = (
    'AndroidHttpRequestMessage',
    'AndroidSourceMessage',
    'AndroidDrmExchangeId',
    'AndroidDrmLicenseRequest',
    'AndroidDrmLicenseReply',
)


def redact(path):
    source = path.read_text()
    # Pigeon 28 emits one return statement per toString. Match the quoted
    # display text only, never constructors, accessors or codec methods.
    for name in SENSITIVE:
        pattern = rf'''(?m)^(    return (['"]){name}\()[^\n]*(\)\2;?)$'''
        source, count = re.subn(pattern, r'\1<redacted>\3', source)
        if count != 1:
            raise ValueError(f'Check generated {name}.toString in {path.name}')
    return source


if __name__ == '__main__':
    root = Path(__file__).resolve().parents[1]
    files = (
        root / 'lib/src/pigeon/yl_player_android.g.dart',
        root / 'android/src/main/kotlin/dev/ylplayer/yl_player_android/pigeon/YlPlayerAndroid.g.kt',
    )
    for path, content in [(path, redact(path)) for path in files]:
        path.write_text(content)
