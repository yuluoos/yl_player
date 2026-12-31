#!/bin/bash
# With no arguments, only run synthetic source reconstruction tests. The
# optional argument points to local p5.mp4, p81.mp4 and p84.mp4 fixtures.
set -euo pipefail
script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/yl-dv-reconstruction.XXXXXX")
trap 'rm -rf "$work"' EXIT
flags=(-std=c++17 -Wall -Wextra -Werror)
"${CXX:-c++}" "${flags[@]}" -O1 -fsanitize=address,undefined -fno-sanitize-recover=all \
  -fno-omit-frame-pointer "$script_dir/test_dolby_reconstruction.cpp" $(pkg-config --cflags --libs libavutil) \
  -o "$work/unit"
"$work/unit"
echo 'Synthetic Dolby reconstruction checks passed'
if [[ $# -eq 0 ]]; then exit 0; fi
if [[ $# -ne 1 ]]; then echo 'Expected one sample directory' >&2; exit 2; fi
samples=$(CDPATH= cd -- "$1" && pwd)
manifest=$script_dir/../../../../docs/superpowers/reports/evidence/2026-12-30-android-dv-reference/sources.json
python3 - "$samples" "$manifest" <<'PY'
import hashlib, json, sys
from pathlib import Path

sources = json.loads(Path(sys.argv[2]).read_text())['files']
for name in ('p5.mp4', 'p81.mp4', 'p84.mp4'):
    digest = hashlib.sha256()
    with (Path(sys.argv[1]) / name).open('rb') as stream:
        for chunk in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(chunk)
    if digest.hexdigest() != sources[name]['sha256']:
        sys.exit('unexpected input hash for ' + name)
PY
"${CXX:-c++}" "${flags[@]}" -O2 "$script_dir/probe_dolby_reconstruction.cpp" \
  $(pkg-config --cflags --libs libavformat libavcodec libavutil) -o "$work/probe"
for profile in p5 p81 p84; do
  video=$samples/$profile.mp4
  "$work/probe" "$video" > "$work/$profile.txt"
  ffprobe -v error -threads 3 -select_streams v:0 -show_frames -read_intervals '%+#1080' \
    -of json "$video" > "$work/$profile.json"
  ffmpeg -v error -nostdin -threads 3 -i "$video" -map 0:v:0 \
    -vf 'select=eq(n\,718)+eq(n\,719)+eq(n\,1069)+eq(n\,1070)' -frames:v 4 \
    -fps_mode passthrough -pix_fmt yuv420p10le -f rawvideo - | \
    python3 -c '
from pathlib import Path
import sys
for n in (718, 719, 1069, 1070):
    frame = sys.stdin.buffer.read(1920 * 1080 * 3)
    if len(frame) != 1920 * 1080 * 3:
        sys.exit("missing reference frame")
    (Path(sys.argv[1]) / f"{sys.argv[2]}-{n}.raw").write_bytes(frame)
' "$work" "$profile"
done
python3 -B "$script_dir/check_dolby_reconstruction.py" "$work" "$work"
