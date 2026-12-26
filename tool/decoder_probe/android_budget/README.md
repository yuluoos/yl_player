# Android decoder qualification

The original `prepare.py DEST` flow injects test limits. The separate
`--profiles` flow below uses the plugin's production admission table and CPU
monitor. It only overrides hardware discovery for the forced H.264 probe.
Use a fresh destination, a USB test device, Flutter, and FFmpeg with libsvtav1
and libopus. Run from the repository root.

```sh
set -e
python3 -B tool/decoder_probe/android_budget/prepare.py --profiles build/profile-retest
# Reuse the example's local Gradle wrapper when working offline.
if test -f packages/yl_player/example/android/gradle/wrapper/gradle-wrapper.jar; then
  cp packages/yl_player/example/android/gradle/wrapper/gradle-wrapper.jar build/profile-retest/host/android/gradle/wrapper/
  cp packages/yl_player/example/android/gradlew build/profile-retest/host/android/
fi
cd build/profile-retest/host
flutter pub get --offline
python3 - <<'PY'
import json
from pathlib import Path
from urllib.parse import urljoin
config = Path('.dart_tool/package_config.json').resolve()
entry = next(p for p in json.loads(config.read_bytes())['packages'] if p['name'] == 'yl_player_android')
assert urljoin(config.as_uri(), entry['rootUri']).rstrip('/') == Path('../plugin').resolve().as_uri()
PY
flutter build apk --release --no-pub --target-platform android-arm64 --target lib/profiles.dart
python3 - <<'PY'
import hashlib, json, zipfile
from pathlib import Path
libs = Path('../plugin/android/src/main/jniLibs')
name = 'arm64-v8a/libyl_player_ffmpeg.so'
digest = hashlib.sha256((libs / name).read_bytes()).hexdigest()
assert digest == json.loads((libs / 'bridge-artifact.json').read_bytes())['libraries']['arm64-v8a']['sha256']
with zipfile.ZipFile('build/app/outputs/flutter-apk/app-release.apk') as apk:
    assert apk.read('lib/' + name) == (libs / name).read_bytes()
print('Expected probe sha=' + digest)
PY
shasum -a 256 build/app/outputs/flutter-apk/app-release.apk
shasum -a 256 assets/test_media/format_matrix/{ps-avc-*.mpg,av1-*.mkv}
adb install build/app/outputs/flutter-apk/app-release.apk
```

Use the dedicated package on a device where it is absent. Set
`ANDROID_SERIAL` if multiple devices are connected. Start each case in a
fresh process and collect its own PID's logs without clearing the device log.

```sh
pkg=dev.ylplayer.acceptance.decoderprofiles
adb shell am start -S -W -n "$pkg/.MainActivity" --es profile public-720p30
adb logcat --pid="$(adb shell pidof "$pkg" | tr -d '\r')" -v raw -s flutter:I YlBudgetProbe:I YlPlayer:E
```

Stop collection after the final `YL_PROFILE` line with `passed`. Preserve
failures and timeouts too. After all cases, uninstall only the test package
installed for the run with `adb uninstall "$pkg"`.

| Case | Observation |
| --- | --- |
| `control` | MPEG-PS H.264 with hardware available |
| `software` | Same asset with hardware discovery returning no decoder |
| `controlslow`, `controlspeed`, `controlpause` | Direct AVC hardware path at 0.5×, 2× or with a one-second pause |
| `public-controlslow`, `public-controlspeed`, `public-controlpause` | Same operations through the regular playback entry |
| `softwareslow`, `softwarespeed`, `softwarepause` | Same operations with hardware discovery disabled for this AVC fixture |
| `360p24bt709`, `480p24bt709`, `360p30bt601`, `480p30bt601`, `720`, `720p25`, `720p30`, `720p23976`, `720p2997`, `1080`, `1080p25`, `1080p30`, `1080p23976`, `1080p2997` | AV1 with native frame, decoded PCM and AudioTrack head observers |
| `public-360p24bt709`, `public-480p24bt709`, `public-360p30bt601`, `public-480p30bt601`, `public-control`, `public-720`, `public-720p25`, `public-720p30`, `public-720p23976`, `public-720p2997`, `public-1080`, `public-1080p25`, `public-1080p30`, `public-1080p23976`, `public-1080p2997` | Standard Media3 session routing and public fallback, without decoder overrides |
| `http-360p24bt709`, `http-480p24bt709`, `http-360p30bt601`, `http-480p30bt601`, `http-720`, `http-720p25`, `http-720p30`, `http-720p23976`, `http-720p2997`, `http-1080`, `http-1080p25`, `http-1080p30`, `http-1080p23976`, `http-1080p2997` | Loopback HTTP, range response, hardware-required rejection and a seek to 8 seconds on the original AV1 session |
| `capped-360p24bt709`, `capped-480p24bt709`, `capped-360p30bt601`, `capped-480p30bt601`, `capped-720p2997`, `capped-1080p2997` | Same HTTP seek with each range response limited to 512 KiB |
| `managedcap-360p24bt709`, `managedcap-480p24bt709`, `managedcap-360p30bt601`, `managedcap-480p30bt601`, `managedcap-720p2997`, `managedcap-1080p2997` | Same response limit with the managed network policy |
| `rebind-360p24bt709`, `rebind-480p24bt709` | Invoke the plugin configuration callback after red and check the newly rendered Surface generation |
| `managedcap-360p24bt709-soak`, `managedcap-480p24bt709-soak`, `managedcap-360p30bt601-soak`, `managedcap-480p30bt601-soak`, `managedcap-720p2997-soak`, `managedcap-1080p2997-soak`, `capped-1080p2997-soak` | Ten-minute target for repeated seeks and video marker checks with a capped HTTP source |
| `controltail`, `public-controltail`, `softwaretail` | MPEG-PS with 12 s of AVC and one 4.032 s MP3 pass, using direct hardware, normal routing or forced software |
| `public-controltailpause`, `public-controltailspeed`, `public-controltailrewind` | At 7 s pause for 1 s, switch to 2× or rewind to 2 s. Use `softwaretail` with the same suffixes for FFmpeg. |
| `controldelay`, `controllate` | MPEG-PS with first MP3 at 6 s or 11.688 s |
| `controlgap`, `controlshortgap` | MPEG-PS with the first MP3 after an interruption at 7.080 s or 4.488 s |
| `softwaredelay`, `softwarelate`, `softwaregap`, `softwareshortgap` | Same inputs with hardware discovery disabled in the test host |
| `public-controldelay`, `public-controllate`, `public-controlgap`, `public-controlshortgap` | Same inputs through normal selection |
| `tail`, `public-tail` | 12 s of AV1 video with only the first 5 s of Opus, observed through native and regular playback respectively |
| `public-tailpause`, `public-tailspeed`, `public-tailrewind` | At 7 s pause for 1 s, switch to 2×, or seek to 2 s and play through the tail again |
| `http-tail` | Seek from the audio portion to 8 s, beyond the final audio packet, after rejecting a hardware-only load |
| `silent`, `public-silent`, `http-silent` | 720p30 video with the audio stream removed, including an HTTP seek to 8 s |
| `public-silentpause`, `public-silentspeed`, `public-silentrewind` | Repeat the pause, 2× and backward seek checks without an audio clock |
| `delay`, `public-delay`, `http-delay` | Keep the first six seconds free of audio packets. In the HTTP case seek into the audio portion. |
| `public-delaypause`, `public-delayspeed`, `public-delayrewind` | Pause or switch to 2× at 5 s, or seek from 7 s back to 2 s. |
| `gap`, `shortgap`, `public-gap` | AV1 with 3 s or 400 ms of Opus packets missing after 4 s. Video timestamps remain continuous. |
| `public-gappause`, `public-gapspeed`, `public-gaprewind` | Pause or change speed inside the gap, or seek back across it. |
| `http-gap` | Seek to 5 s inside the audio gap after a hardware-only load fails. |

The AVC control cases use the four-second MPEG-PS clip. Trigger the
operation at the first position sample at or beyond 1.5 seconds. Check
the same session, decoder and color sequence through natural completion.
Reject a position regression over 100 ms, paused drift over 50 ms or a
remaining duration error over 750 ms. For direct hardware control cases,
also reject a missing audio head or a video timestamp more than 150 ms
away from the consumed PCM position. Check the `sync` records for 96
increasing frame timestamps. These local regression checks measure
software timing. See the [Bluetooth device results](../../../docs/superpowers/reports/2026-12-22-android-avc-clock.md).

The AVC tail fixture repeats only the video from the four-second sample.
Check the first four colors and use PixelCopy again for green and blue
at or after 9.35 and 10.35 s. For uninterrupted direct runs, verify 288
increasing output timestamps ending near 11.958 s while the consumed PCM
position stays at 4.032 s. Apply the short tail timeline checks below.
See the [device comparison](../../../docs/superpowers/reports/2026-12-22-android-avc-tail.md).

For the four AVC delayed or interrupted audio cases, confirm the installed
library digest in the probe log matches the arm64 entry of the candidate
`bridge-artifact.json`. Compare a cleanly prepared test host with the APK if
the build directory has moved. The test host must reference its own plugin.

These 12 s MPEG-PS inputs use the same video as the tail case. Check all
288 video timestamps on uninterrupted direct runs. The probe checks the
initial RGBW sequence and two more green/blue pairs at or after 5.35, 6.35,
9.35 and 10.35 s. The public position may regress at most 100 ms without
seeking, lead by at most 500 ms and lag by at most 750 ms. Uninterrupted
runs must finish within 300 ms of the expected elapsed time. In the
direct hardware and software cases, compare video PTS with the consumed
AudioTrack position from 8 s onwards (11.875 s for `late`). A missing head
or an absolute difference over 150 ms fails the run. Use the `pause`,
`speed` or `rewind` suffix for separate interactive checks. See the
[device results](../../../docs/superpowers/reports/2026-12-23-android-avc-gap.md).

On the qualified CPH2065 firmware and swcodec module, use `1080p30` for
frame and PCM observations, `http-1080p30` for hardware-required rejection
and seeking, and `public-1080p30-soak` for sustained playback.
The [device report](../../../docs/superpowers/reports/2026-12-22-android-av1-rate.md)
records the original CPU limit failure and both ten-minute runs.

For [paused AV1 seeking](../../../docs/superpowers/reports/2026-12-24-android-av1-paused-seek.md),
copy `paused_av1.dart.template` to `host/lib/paused_av1.dart` after
preparing the profiles project. Build with `--target lib/paused_av1.dart`
and use each of these values as the `profile` extra in a new process.

- `public-640x360-30`, `public-854x480-24`, `public-640x360-bt601-30`,
  `public-1280x720-silent`, `public-1920x1080-2997` use local files.
- `http-1280x720-30` and `http-854x480-30` use managed loopback ranges
  capped at 512 KiB. Require HTTP 206 responses.
- `ready-640x360-30` seeks before first play. `eof-854x480-30` seeks
  after completion.
- `854x480-30` and `640x360-24` include the native frame observer.

Require blue at 2381 ms, green at 1357 ms, then white at 7363 ms after
rapid seeks through 4466 and 6555 ms. Allow at most 24 per channel.
Check again after 400 ms with paused position within 50 ms of the target.
For native output, remount the view while holding blue. Check the
observed presentation timestamps against the first frame at or after
each target. No additional picture should appear during a hold.
Resume manually and check red and green as playback advances.

For [the final AV1 picture](../../../docs/superpowers/reports/2026-12-24-android-av1-last-frame.md),
use the same paused probe with the `last-` prefix. The first target is
11999 ms, after the last picture timestamp but within each sample.
Require white while paused, including after a further two seconds and,
on native output, after a view remount. Play to completion, seek back to
green, perform the rapid seeks and resume as above.

- `last-640x360-24`, `last-854x480-30`, `last-1920x1080-2997` must show
  the exact final video PTS reported by ffprobe. Do not accept an earlier
  white picture as proof of last-frame selection.
- Repeat with `last-public-640x360-30`, `last-public-854x480-24`,
  `last-public-640x360-bt601-30`, `last-public-1280x720-silent`,
  `last-public-1280x720-tail`, `last-ready-640x360-30`,
  `last-http-854x480-30` and `last-http-1280x720-30`.

For [seeking during AV1 playback](../../../docs/superpowers/reports/2026-12-24-android-av1-playing-seek.md),
replace `last-` with `playing-` in the cases above, except for the
before-first-play case `last-ready-640x360-30`. Start on red and seek to
11999 ms **without pausing**. Wait for completion and require white on
the same layer, including after remount where applicable. Compare the
reported position at completion and after the hold with the duration
from ffprobe. It must stay between 11999 ms and the end of the file.
In particular, the silent file ends at 12000 ms. Verify the three
observed last timestamps against the final decoded pictures. Seek back
from completion, then repeat the rapid seeks and manual resume checks.

For [seeking to the AV1 seek bar endpoint](../../../docs/superpowers/reports/2026-12-24-android-av1-seek-end.md),
use the duration reported by the loaded session. Compare it with ffprobe's
container duration. The 360p24 sample ends at 12008 ms even though its
last picture starts at 11958 ms. Require the final white picture after
completion and after the hold, then repeat the backward and rapid seeks.

- Replace `playing-` with `end-` for all ten cases above. Seek to the
  exact duration while playing. The reported position must equal it.
- Repeat at duration minus 1 ms with `near-854x480-30`,
  `near-public-1280x720-30`, `near-640x360-24`, `near-http-854x480-30`
  and `near-1920x1080-2997`.
- For `pausedend-public-640x360-30`, `pausedend-640x360-24`,
  `pausedend-http-1280x720-30` and `pausedend-854x480-30`, seek to the
  duration while paused. Require the paused state until manual play.
- For each observed 360p24, 480p30 and 1080p29.97 case verify the last
  picture timestamp against ffprobe, including after a view remount
  where supported. Require no further frame submissions during the hold.

For [360p and 480p AV1](../../../docs/superpowers/reports/2026-12-24-android-av1-sd.md),
run `360p30bt601` and `480p30bt601` on the same device build. Check for 640×360
and 854×480 respectively, both 30/1 with limited-range SMPTE 170M (BT.601). Compare
all 360 timestamps against the fixture as described below. Require each
offset from the audio head to stay within ±70 ms and check the decoded
tone. Repeat with `public-`, `http-`, `capped-` and `managedcap-`.
Then run `managedcap-360p30bt601-soak` and `managedcap-480p30bt601-soak` in
fresh processes for ten minutes each, checking the range and progress
criteria below.

For [SD BT.709 output](../../../docs/superpowers/reports/2026-12-24-android-av1-bt709.md),
run the same short and sustained cases with `360p24bt709` and `480p24bt709`.
Use the native 24/1 fps fixtures. Require 288 frames over 11.958 seconds
with the same timestamp, sync, audio, seek and progress checks.
For [SD BT.709 at 30 fps](../../../docs/superpowers/reports/2026-12-24-android-av1-sd30.md),
repeat the short and sustained cases with `360p30bt709` and `480p30bt709`.
Use the 30/1 fps fixtures unchanged. Check 360 frames over 11.967 seconds.
Only these two profiles should select native output. Use PixelCopy on
the video holder for them and the Flutter surface for texture cases.
Run `rebind-360p30bt709` and `rebind-480p30bt709` too. These pause after
the first marker, remove and remount the player view and require the
same RGB value before resuming and invoking the configuration callback.

For replacement coverage, copy `switch_av1.dart.template` to
`host/lib/switch_av1.dart` in the prepared profiles project, build with
`--target lib/switch_av1.dart` and launch with `--es profile switch-av1`.
Require seven distinct sessions on a single player, including native
360p to 480p and back, texture-backed 24 fps BT.709 and 30 fps BT.601,
and a final return to native output. Check red and green after each load.

For admitted BT.709 inputs, require the four center colors to match the BT.709 reference within 24 per
channel. Green is particularly diagnostic. Its reference channel value is 215,
whereas direct SD Surface conversion on this device returned 254.
Keep the BT.601 and HD controls. Also run `rebind-360p24bt709` and
`rebind-480p24bt709`. Require `configurationChangedMs` after the first
marker, two increasing `presented generation=` values in the native log
and green, blue and white on the replacement output. These callbacks
do not rotate the phone or change system settings.

For either matrix, check the four center markers
independently by setting `matrix` to `bt601` or `bt709` and `file` to
the corresponding generated fixture.

```sh
ffmpeg -v error -i "$file" \
  -vf "fps=1,crop=32:32,scale=1:1:in_color_matrix=$matrix,format=rgb24" \
  -frames:v 4 -f rawvideo - | od -An -tx1
```

For [AV1 at 25 fps](../../../docs/superpowers/reports/2026-12-23-android-av1-25.md),
use `720p25` and `1080p25` on the same firmware and module. Check for
`fps=25/1`, 300 increasing video timestamps spanning 11.960 s and
a consumed audio head within 100 ms of 12 s. Compare each frame against
the head within ±70 ms and check the tone below. Repeat each case with
the `public-` and `http-` prefixes, then use `public-720p25-soak` and
`public-1080p25-soak` for separate ten-minute runs.

For [fractional-rate AV1](../../../docs/superpowers/reports/2026-12-23-android-av1-fps.md),
run `1080p23976`, `public-1080p23976`, `http-1080p23976` and
`public-1080p23976-soak`. Check that the direct probe reports
`video=1920x1080 fps=24000/1001` and 288 increasing timestamps. The first
and last video timestamps should be about 11.970 s apart, compared with
11.958 s for the 24/1 control. Check the decoded audio and A/V offsets
below and repeat the integer frame rate controls. Preserve the exact ratio
when regenerating the fixture. The exact decimal 23.976 equals 2997/125.

For [720p fractional-rate AV1](../../../docs/superpowers/reports/2026-12-23-android-av1-720-fractional.md),
run `720p23976` and `720p2997` on the same CPH2065 firmware and module.
Require 1280×720 with `24000/1001` and `30000/1001` respectively. Check
288 and 360 increasing timestamps spanning 11.970 s and 11.979 s, each
within ±70 ms of the audio head. Check the final head within 100 ms of
12 s and the decoded tone below. Repeat with `public-` and `http-`, then
run `public-720p23976-soak` and `public-720p2997-soak` for ten minutes each.

For each uninterrupted native case, compare the full `sync` PTS sequence
against the decoded frame timestamps, in microseconds relative to the first
frame on each side. From the host directory, run the following command.

```sh
for rate in 23976 2997; do
  ffprobe -v error -select_streams v:0 -show_entries frame=pts_time \
    -of csv=p=0 "assets/test_media/format_matrix/av1-1280x720-$rate.mkv"
done
```

For [1080p at 30000/1001 fps](../../../docs/superpowers/reports/2026-12-23-android-av1-cpu.md),
use `1080p2997` on the qualified CPH2065. Verify the exact demuxer ratio,
360 increasing timestamps spanning 11.979 s, each within ±70 ms of the
audio head, and the 997 Hz tone. Repeat with `public-1080p2997` and
`http-1080p2997`. Only the separate hardware-required request in the HTTP
case should return `decoder.unavailable`. Run `public-1080p2997-soak` and
`public-1080p30-soak` for ten minutes each. Check sustained progress,
thermal status and repeated color markers as described below. A CPU
budget failure still fails the run, even if average CPU looks acceptable.

To reproduce [capped HTTP responses](../../../docs/superpowers/reports/2026-12-23-android-av1-http.md),
compare `http-1080p2997` with `capped-1080p2997` and `managedcap-1080p2997`.
Each capped 206 has a complete body for its advertised span, a strong ETag
and the full file size in Content-Range. Check for at least one 206 with
the matching If-Range request header. Both short cases must show all four
colors, reject the hardware-only request, advance after the 8 s seek and
finish at or beyond 11.5 s. Repeat with the 720p profiles. For each
soak, check repeated color sequences and sustained progress on one session.
Record `resource.exhausted` as a failure even if the short case passed.
Run `YlHttpRangeByteSourceTest` separately for truncated bodies, changed
validators, redirection, cancellation and exhausted retries.

For the [1080p AV1 network CPU regression](../../../docs/superpowers/reports/2026-12-24-android-av1-network-cpu.md),
run `managedcap-1080p2997-soak` and `capped-1080p2997-soak` for ten
minutes each in fresh processes on CPH2065. Use the production CPU
monitor. The previous failure occurred near the third seek, even with
normal thermal status. Check the full run for sustained speed, video
markers and validated range continuations. The process CPU limit remains
3 s per rolling 5 s. The five-second probe samples cannot establish the
peak of that rolling window. Compare the short local `1080p2997` and
the network `managedcap-720p2997` and `managedcap-1080p30` cases too.

For the native `gap` and `shortgap` cases, check that `pcmGap` reports
3,994,000 µs followed by 7,014,000 or 4,414,000 µs respectively. Require
360 video submissions and a final audio head within 100 ms of 12 s even
if the video finished normally. From 8 s onward both tracks should be
active. Count frames where video PTS and audio head differ by at most 70 ms.
The test checks for a regression over 100 ms without a seek, a lead over
500 ms, or lag over 750 ms during uninterrupted local playback.

For delayed audio, compare the first decoded PCM timestamp with the first
non-null head in the native frame log. Decode may happen early. The player
must keep advancing on video time until the audio is due. The test checks
the largest observed lead over elapsed time since first frame, adjusting
for pauses, rate and seeks. A lead over 500 ms fails this regression check.
Use packet PTS to verify the delay, as the container may report a zero
stream start time even with a delayed first packet.

The tail, silent, delay and gap cases are short runs only. Require a public timeline sample between
8.5 and 11.5 s and completion within 200 ms of the video duration. Check that
the pause holds to within 50 ms, the pause and rate tests finish within 750 ms
of the expected remaining time, and the rewind reaches a playing position
in [2.35, 4) s within 4 s. For `tail`, the raw audio head should stop near 5 s while
video PTS and the playback position continue to the last video frame. Exclude
the silent interval from audio sync comparisons.

The app sets its own volume to zero. Append `-soak` to other local cases for
600 seconds of repeated seeks. For AV1, compare position deltas with
elapsed time between the five-second checks. Skip startup and any pair
spanning a seek. Three successive eligible intervals below 90% speed
fail the test. Require at least 60 seconds of eligible samples with
overall progress within 5% of wall time. These are local regression
checks for sustained slowdown, independent of CPU and thermal limits.
The H.264 loop normally seeks at 3 seconds before the last white marker.
The AV1 loop seeks at 11 seconds. Check all four markers on the first pass
and green, blue and white after each seek to 200 ms. The final pass may be
cut short by the timer. Short runs require natural completion. Each run checks session
continuity, decoder, audio selection, composited center pixels and thermal
status. Silent cases require an empty audio track list. PixelCopy reads the Flutter surface. The per-channel tolerance is 24.
For the generated 720p and 1080p AV1 fixtures, use the BT.709 matrix.
For SD, select the matrix as described in the 360p and 480p section.

```sh
ffmpeg -v error -i assets/test_media/format_matrix/av1-1280x720.mkv \
  -vf 'fps=1,crop=32:32,scale=1:1:in_color_matrix=bt709,format=rgb24' \
  -frames:v 4 -f rawvideo - | od -An -tx1
```

Separately inspect `YlBudgetProbe` for the native AV1 cases. A complete
12-second fixture yields 288 frames at 24 or 24000/1001 fps, 300 at 25 fps
and 360 at 30 or 30000/1001 fps. When audio is present, look for
increasing AudioTrack head times in microseconds and
a 997 Hz tone. Estimate frequency from `48000 * up / audio`
where `up` counts positive crossings on channel one and `audio` counts PCM
sample frames. Check sustained CPU from differences in `cpuMs` over `ms`
between samples. PSS is in KiB. None of these signals measure speaker
output or CPU and memory inside Android's media service.

Native AV1 runs log `sync` for up to 360 frames. For `silent`, verify 360
increasing video timestamps, zero decoded PCM frames and `head=null`.
Compare successive `t` values, including the final frames, to check pacing.
For an uninterrupted run with audio, compare `pts - head` in microseconds
and successive `t` values in elapsed milliseconds. The head comes from the
scheduling pass before interpolation. The callback records submission to
the surface. Neither timestamp identifies when a viewer sees or hears a
frame. Keep seeks and different routes separate. The `public-` and `http-`
cases use the regular session factory path without native frame observers.

On a device where ADB permits it, sample the shared service separately.
Record the PID, boot clock, user and system CPU ticks, and TOTAL PSS
before launch, every ten seconds and after stopping the host.

```sh
adb shell 'getconf CLK_TCK'
adb shell 'p=$(pidof media.swcodec) && echo "$p" && cut -d" " -f1 /proc/uptime && cut -d" " -f14-15 /proc/$p/stat && dumpsys meminfo "$p" | grep "TOTAL PSS"'
```

Use samples with a single unchanged PID. Divide the change in summed ticks
by ticks per second and elapsed uptime to get core equivalents. Other
clients can also use the service. Keep these measurements separate from
the app's CPU budget.

## Continuous playback and release scenarios

Use an isolated `--profiles` host for continuous decoder measurement and
a separate `--release-scenarios` host for playback tests. In the first,
build `lib/continuous.dart` with the Release command above. The observer
records at most 19,000 frames for `continuous-*` inputs. This covers the
18,000 video packets of each fixture, with no seek or reload between passes.
Reuse the two existing AV1/Opus fixtures, remuxing without transcoding.

```sh
# From the host directory
mkdir -p continuous-media
for variant in 1280x720-30 1920x1080-2997; do
  filename="av1-$variant.mkv"
  ffmpeg -v error -nostdin -n -stream_loop 49 \
    -i "assets/test_media/format_matrix/$filename" -c copy -fflags +bitexact \
    "continuous-media/$filename"
done
```

Serve each file over loopback HTTP with byte ranges, a stable ETag and
Content-Length at `/continuous-720.mkv` and `/continuous-1080.mkv`. Forward
the chosen host port via ADB reverse. Start each case in a fresh process
and capture raw logs filtered to that PID with the `flutter` and
`YlBudgetProbe` tags. Use `continuous-720-PORT-soak` and
`continuous-1080-PORT-soak` for the `profile` intent extra. Substitute
the decimal port. For example, with one authorized device and a free port,
use the following commands from the repository root.

```sh
adb shell am start -S -W -n dev.ylplayer.acceptance.decoderprofiles/.MainActivity \
  --es profile continuous-720-8211-soak
# After capturing the final YL_PROFILE result
python3 -B tool/decoder_probe/android_budget/verify_continuous.py \
  build/profile-retest/host/continuous-media/av1-1280x720-30.mkv 720.log --check-joins
python3 -B tool/decoder_probe/android_budget/verify_continuous.py \
  build/profile-retest/host/continuous-media/av1-1920x1080-2997.mkv 1080.log --check-joins
```

The verifier compares submitted PTS to every packet and checks completion,
progress, mean app CPU, thermal status and pixel variation. The production
five-second CPU guard still runs. Inspect the reported skew and interval
tails separately. These timestamps describe Surface submission. Physical
display timing requires a separate measurement.

For these two repeated fixtures, `--check-joins` locates all 49 boundaries
from audio packet gaps over 10 ms. It requires observation of both sides
of each boundary and rejects any interval over 150 ms between successive
video submissions that intersects the ±300 ms window in media time.
`longJoinIntervals` counts these intervals. The separate `over150ms`
field counts frames whose PTS differs from the sampled audio head by more
than 150 ms over the entire file.

For the other cases use the **second** isolated host. This mode keeps the
production plugin and its engine selection intact. It includes the test
Activity, the HTTP fixture helper and the AV1 diagnostic fixture. Follow
the same Gradle wrapper and offline dependency checks as above.

```sh
# From the repository root, with a fresh destination
python3 -B tool/decoder_probe/android_budget/prepare.py --release-scenarios build/scenario-retest
src=android/src/main/kotlin/dev/ylplayer/yl_player_android
dst=build/scenario-retest/plugin/$src
diff -qr "packages/yl_player_android/$src" "$dst"
cd build/scenario-retest/host
flutter pub get --offline
# Use android-arm for the 32-bit Mi TV, android-arm64 for arm64 phones.
flutter build apk --release --no-pub --target-platform android-arm --target lib/release_scenarios.dart
```

Run one label per launch. Require a final `YL_PROFILE` record with
`passed=true`. Remove only the forwards and test package created for the run.

| Label | Fixture and check |
| --- | --- |
| `file-ID`, `http-ID` | Each required, valid case ID in `format_matrix/cases.json`. Check RGBW, seeks to 2000, 1250 and 0 ms, selected audio and natural completion. |
| `file-ID-paused`, `http-ID-paused` | Seek after RGBW and remain paused through the 2000, 1250 and 0 ms checks. Require blue, green and red respectively, paused state and ±300 ms at each marker, then resume to completion. For `avi-avc-mp3`, verify green at 2000 ms and add blue at 2100 ms before returning to 1250 and 0 ms. Its first blue frame occurs at 49/24 s. |
| `file-ID-brief`, `http-ID-brief` | Repeat the same checks after requesting play for 130 ms and pausing again at each target. The delay measures command spacing, not frame time. |
| `diagnostics` | HTTP 403, unsupported buffer policy before any candidate I/O, hardware-only AV1 on a software-only device, and truncated MP4. Check redaction, distinct diagnostic IDs and retained playback. |
| `abr-PROTOCOL-PORT-normal`, `abr-PROTOCOL-PORT-fast` | Use `tool/playback_network/prepare_fixture.py` with 40 s and direct HLS control. Serve with `network_profile.py`, strong ETag and start on first GET. Protocol is `hls` or `dash`. Use `normal` for `down-and-recover-v1` and `fast` for `weak-repeat-disconnect-v1` at 1.25×. Require the exact width sequence 640 → 320 → 640 and zero rebuffers. |
| `abr-dash-PORT-cross` | On the same 40 s fixture, run `weak-period-dip-v1` with strong ETags and start on first GET. Save the low video track ID before 16 s, select that ID after the Period changes, and check that it stays fixed through the next boundary. |
| `abr-PROTOCOL-PORT-caps`, `abr-PROTOCOL-PORT-pin` | Same 40 s fixture with `--direct-hls-control --declare-hls-frame-rate`. Run each at 1× with a fresh `weak-repeat-disconnect-v1` server from `android_recovery_profiles.json`. The fixed selection needs a known frame rate on constrained devices. |
| `live-PORT-auto`, `live-PORT-explicit` | Run `tool/playback_network/live_fixture.py --protocol hls` with a fresh output and run ID. Check both modes after the first segment passes the old last segment by more than five. On switching from smooth to low latency, require the running playhead to be inside the published window at the three-second check, before the next pause. |
| `rtmp-short`, `rtmp-stall`, `rtmp-soak` | Use `tool/rtmp_acceptance/run.py` and ports 19351 and 19352. Check a short hold and two drops over 60 or 660 s. The 60 s stall case instead waits for the first retry during a hold and then injects one drop. Verify the peer receipt and zero active readers after stop. |
| `rtmps` | Mi TV public H.264/AAC live input. Use the address handoff below. Check advancing video and playback for at least 60 s without retries or rebuffering, then stop and verify idle. |

### Public RTMPS on Mi TV

Use a temporary, authorized, credential-free test stream with moving video,
public DNS and a trusted certificate. Require access to the origin's reader
counts. Do not substitute a publishing URL. Start the composition helper
from the repository root with the URL supplied as one line on standard input.

```sh
python3 -B tool/decoder_probe/android_budget/tv_composition.py \
  --device "$device" --rtmps-stdin < "$private_source_file"
```

Use the first output line as the ephemeral `composition` extra as in the
Mi TV composition procedure. Use `rtmps` as the `profile` extra. Reverse
only the helper port 19353. The helper serves the address once and collects
screen signatures. Media must connect directly from the TV using system DNS
and TLS. Keep the URL, token and raw logcat out of reports.

Require one reader for the whole session and verify it disconnected
**before** shutting down the origin. Check the final app result, progress,
distinct pictures, selected audio, dropped frames and underruns. An app-only
pass cannot establish public routing or reader cleanup. Remove the temporary
package and mapping and retire the source after the run.

For MiTV-MTTP0 paused HLS VOD seeks, use a new directory for the
eight-second RGBW fixture. Run from the repository root.

```sh
python3 -B tool/playback_network/prepare_hls_seek.py --output "$media"
python3 -B tool/playback_network/network_profile.py --root "$media" \
  --profiles tool/playback_network/android_startup_profiles.json \
  --profile cold-wide-v1 --start-on-first-get --strong-etag \
  --run-id seek-avc-auto --port 0 --log "$requests"
```

Start a fresh server per launch. Reverse its loopback port and use the
focused TV composition helper on port 19353. Run `seek-PORT-CODEC-MODE`
with `avc` and `hevc`, each with `auto`, `low` and `smooth`. Retain the
application PID log and the helper's JSON lines after the handshake token.
Stop the server and remove each temporary mapping after the case.

Append `Resume` to the mode (for example `seek-PORT-hevc-autoResume`) to
load at 2250 ms inside segment 2. Check blue at 2250 ms (±300 ms), then
white in the next second. Use the same four paused seeks and completion
checks as for the zero start. Verify the playlist, initialization file
and segments 2 and 3 each transferred once before seeking.

```sh
python3 -B tool/decoder_probe/android_budget/verify_hls_seek.py "$log" "$captures" --requests "$requests"
```

Check the red opening and green pause, then blue, green, white and red
at 6200, 1250, 3300 and 0 ms while still paused. Resume to natural EOF.
Keep the first pause's cumulative buffering cost. Additional buffering,
any reconnect, a black sample or a stale final marker fails this check.
Sampling times include the ADB capture round trip and do not measure
physical panel latency. With `--requests`, require exactly one full GET each
for the playlist, initialization file and the first two requested segments
(0 and 1 for a zero start, 2 and 3 for a resume) in the opening
window. Measure from the server's first GET for the duration between
`started` and `beforeSeeks`. This conservative window ends before deliberate
seeks and may exclude requests late in the initial pause. Omit the option
for a picture-only comparison with earlier probes.

For HLS VOD cold starts, generate the 40-second fixture with
`--direct-hls-control --single-hls-control`. Use a fresh `down-and-recover-v1`
server with `--start-on-first-get --strong-etag` per launch. Run
`vod-PORT-single` and `vod-PORT-multi` for managed HTTP with automatic buffering.
Append `Low` for low-latency buffering or `Platform` for default platform
HTTP with automatic buffering. Use `Smooth` and `SmoothPlatform` for
smooth playback with managed and platform HTTP respectively.
Each case must cross the first discontinuity
with audio and the 640-wide picture and no rebuffer. Platform HTTP can report
a null reconnect count. Check retry events, request completion and repeated
media bytes separately. From the repository root run

```sh
python3 -B -m tool.decoder_probe.android_budget.verify_vod_startup "$log" "$requests"
```

For the MiTV-MTTP0 low-latency startup regression, prepare a separate
40-second ladder with FFmpeg and libx264. The high video is encoded at
3.4 Mbps. Low video and separate audio stay byte-identical to the control.

```sh
python3 -B tool/playback_network/prepare_hls_startup.py --output "$wide"
```

Use `--profiles tool/playback_network/android_startup_profiles.json` and
a fresh server per case with the same ETag and first-GET flags. Run the
verifier above with each launch log and its own requests.

| Fixture | Profile | Probe | Required picture at six seconds |
| --- | --- | --- | --- |
| Wide | `cold-wide-v1` | `vod-PORT-multiLow` | 320 first, then 640 by the first discontinuity |
| Wide | `cold-wide-slow-v1` | `vod-PORT-multiLimited` | 320 only, no high video payload |
| Original | `cold-latency-v1` | `vod-PORT-multiLow` | 640 after 180 ms initial request latency |

Inspect `crossRenditionSegments` separately from repeated payload of the
same asset. The wide control permits both qualities for the first second
of period 1 when switching without independent segments. A return to low
video after that boundary fails the fast-link control.

Run `live-PORT-autoPlatform` and `live-PORT-explicitPlatform` to repeat
the live cases with default platform HTTP. Keep the reported reconnect
count even if it is null. In this case require explicit retry event counts
at startup and after each resume, and inspect the fixture for duplicate
media. The managed cases still require a non-null reconnect count.

For HEVC live startup, add `--hls-hevc` to the HLS fixture command.
Run `live-PORT-auto` and `live-PORT-explicitPlatform` on separate fixtures.
The publisher copies the pinned HEVC/AAC tracks into MPEG-TS. Verify that
the receipt records the SHA-256 of `packages/yl_player/example/assets/test_media/hevc_aac.flv`.
Omit the flag for the AVC control. Use the same startup, picture change
and expired-window resume checks for both codecs.

For each live input, use a fresh fixture. Three seconds after playback
starts the probe requests a playlist to mark the end of cold startup.
Require zero reconnects, rebuffers and repeated TS bytes up to this request.
After stopping the fixture, run the following check on the matching log
and receipt. Also require the final `passed=true` for the full scenario.

```sh
python3 -B tool/decoder_probe/android_budget/verify_live_startup.py "$log" "$output/receipt.json"
```

For an extended pause, append `Long` to the scenario (for example
`live-PORT-autoLong`). This holds the second pause for at least 60 seconds.
Allow at least 155 seconds for the case. Both pauses still require window
expiry and a paused session throughout.

Time the low-latency switch from the command, including the wait for mode
confirmation. Compare `switchReady.beforeCount` and `beforeMs` with the
12 `lowLatencySwitch` samples. Report how soon a playing sample enters the
published window separately from accumulated buffering. Allow at most one
loading interval up to that sample and none afterwards. A moving window
without programme timestamps cannot measure end-to-end latency.

For both live inputs, compare the paused counters with the `resumed` record
and the final sample. Low-latency resume allows one loading interval before
playback starts, zero reconnects throughout and no further buffering in the
18 samples. Keep that initial interval in the session totals. `playWaitMs`
ends when the controller reports playing. Compare the paused picture with
the first capture and subsequent samples to bound visible change. Include
capture time in this bound. It cannot measure optical latency.

#### Mi TV composition

On MiTV-MTTP0 (API 28), PixelCopy can read a uniform black layer while
the composed screen shows moving video. For clear, owned test streams
only, start the following helper from the repository root. It requires
an explicit ADB device, foreground test Activity and 1920×1080 RGBA layout.
The first line contains a single-run token. Keep it out of evidence.

```sh
python3 -B tool/decoder_probe/android_budget/tv_composition.py --device "$device"
```

For local or HTTP format cases forward only the helper port. For HLS live
cases also forward the fixture port. Sample the player clock once per
second, including composition capture time in that interval. Keep the
1.5 s cutoff for clock jumps. Use the two request IDs in each mode to
count distinct nonempty segments newer than the resume playlist. In the RTMP
runner forward it in addition to 19351 and 19352. Set `token` to the first line and `label` to the test name.

```sh
adb -s "$device" reverse --no-rebind tcp:19353 tcp:19353
adb -s "$device" shell am start -S -W -n dev.ylplayer.acceptance.decoderprofiles/.MainActivity \
  --es profile "$label" --es composition "$token"
```

Keep the helper running until the final result. Then stop it and remove
the owned mapping with `adb -s "$device" reverse --remove tcp:19353`.
Without the extra the app uses PixelCopy. The helper checks focus before
and after capture. Only the two center rows cross ADB. The app receives
the center RGB value and a fingerprint of the inner half of a scanline.
Match these values against the sample log. A capture failure fails the
case. Include the capture time when interpreting the sampling rate.
This measures composed output and cannot establish optical latency.
For the Mi TV double-disconnect runs, use the 40 s fixture with
`--direct-hls-control --declare-hls-frame-rate` and serve each launch with
a fresh profile clock. Run the ABR cases without concurrent screen capture.
Check both disconnects in the request log. Keep any failed runs alongside
the repeats. The paused cases supplement the moving seek check, which can
move beyond its position tolerance during a wireless ADB capture.
API 28 resource reports carry a null thermal value. They cannot qualify
a software decoder that requires observed nominal thermal status.

In `caps`, set a 320×180 ceiling, attempt 160×90 and 100 kbps separately,
then try to pin the excluded 640-wide track. All three invalid commands must
return `policy.unsupported` while playback continues. Pin the allowed 320-wide
track, return to automatic and clear the ceiling. In `pin`, fix the 640-wide
track, reject the conflicting 320×180 ceiling, return to automatic, apply
the ceiling and clear it. Each phase requires at least three distinct
PixelCopy samples with matching geometry, selection and mode. Both cases
must recover high quality in the last eight seconds and finish in the
original session. Report rebuffer durations separately for manual changes.

Use `abr-PROTOCOL-PORT-refill` for the same commands and fixture as `caps`.
Run each protocol with both the regular repeated-disconnect profile and
`--profiles tool/playback_network/android_refill_profiles.json --profile weak-repeat-refill-v1`.
The latter limits the weak link to 34 kB/s with 165 ms latency and disconnects
at 11 and 19 seconds for 1.2 seconds each. Keep `--start-on-first-get --strong-etag`.
Require a non-null, unchanged rebuffer count from the first sample at or after
4 seconds of media to the sample just before clearing the cap at 22 seconds.
This interval includes pinning the same low track. Report whole-session counts
and server timing separately, including stalls on entry and exit.

For earlier bandwidth loss, repeat the same `refill` command sequence with
`--profiles tool/playback_network/android_refill_diagnostics.json`. The
`weak-dip-refill-v1`, `weak-early-refill-v1` and `weak-drain-refill-v1`
profiles introduce a 65 kB/s, 120 ms stage at 4.5, 3.5 and 3 seconds
respectively. The last profile leaves less time to refill after the track
switch. All keep the 34 kB/s stage from 7 seconds and both disconnects.
Run the original profile separately. Compare the first switch delay, stalls
between 4 and 22 seconds, and total rebuffer time to catch delays shifted
into the initial switch. Interleave builds and report bytes sent before
7 seconds and server sleep overshoot. Equal configured rates alone do not
imply equal data delivery before the disconnects.

To test a second dip after recovery, repeat the same 40 s `refill` run
with `weak-recovery-dip-v1`. It follows `weak-early-refill-v1` until
32 s, limits the shared link to 145 kB/s for 6 s, then restores 500 kB/s.
The server starts its clock at the first GET. The picture checks use
media time. Keep both the app log and the matching server request log.

```sh
python3 -B tool/decoder_probe/android_budget/verify_refill.py app.log requests.jsonl
```

The additional recovery check requires three distinct high pictures in
the last eight seconds and no return to 320 after reaching 640 once the
cap is cleared. Only automatic, playing samples with matching width and
selection and a captured picture count. A failed original entry still
fails. The report separates mid-playback stalls, wait after cap removal
and total wait. Repeated media bytes are overlapping written ranges of
the same chunk path, including partial transfers. Nonoverlapping resumes,
other renditions and initialization files do not count as duplicates.

On the frozen 40 s fixture, `repeatedAudioBytes` and
`repeatedLowVideoBytes` isolate overlaps for tracks 2 and 0. The
`repeatedAudioBeforeRecoveryBytes` field counts overlaps written before
the bandwidth recovery at 24 s. Compare `uniqueLowVideoBefore7Bytes`,
`uniqueLowVideoBefore11Bytes`, `uniqueLowVideoBefore19Bytes` and
`uniqueLowVideoBefore24Bytes` across matched runs. Each counts the union
of low video byte ranges within each asset, split at the server phase
boundaries even when a request spans a rate change. Between 7 and 24 s,
`uniqueMediaDuringWeakBytes` counts newly delivered media across tracks.
`repeatedMediaDuringWeakBytes` includes overlapping writes even when the
first copy arrived before 7 s. These fields measure server writes.
Check picture samples separately for decoded frames. Legacy logs without phase sizes
omit the time-specific fields. The pass criteria are unchanged.

Use `weak-period-dip-v1` to exercise the DASH transition into the last
Period. It starts the second 145 kB/s dip at 29 s instead of 32 s so the
bandwidth sample can change before the next Period is requested. Run the
same HLS control. Compare like-for-like first GET timing and bytes written
before 7 s. Keep runs where the first downgrade happens with a thin queue
separate from those where it happens during buffered lookahead.

The verifier now reports `waitUntil4Ms`, `stallMs` and `recoveryWaitMs`.
Their sum must equal `totalWaitMs`. The boundaries are the first samples
at or beyond 4 s and 22 s in phases 1 and 4. `lastPeriodVideo` lists
payload-bearing video requests for the final four seconds, in server
request order. Compare these with `visibleChanges` in media time. A
prefetched video request alone does not establish what the user saw.

For a separate DASH control, `weak-buffered-period-v1` keeps the original
7 s initial window, both disconnections and the 24 s recovery. It adds
a dip at 26.5–38 s, targeting prefetch of the final Period after a full
refill. Report this run separately from the early-throttling comparisons.

For an HLS control with a shorter recovery window, use
`weak-tail-dip-v1`. It follows `weak-period-dip-v1` but starts the
145 kB/s dip at 25.5 s. This leaves only 1.5 s of full bandwidth after
the second outage and weak phase. Record which rendition is fetched
when the cap clears. The verifier lists unique low video assets under
`lowestAfterHigh` when a full high segment (HTTP 200) started at or after
24 s and completed before the matching low request began. Matching uses
both Period and segment number. This diagnostic does not change the gate.
Compare with visible changes after the first high picture. A low start
followed by an upgrade is not a second downgrade.

For the DASH `cross` probe, use the same cap, rejections, picture checks
and return to automatic playback as in `caps`. The probe saves the
advertised low ID at 14–16 s and issues the command at or after 16.2 s.
The MPD changes the native Representation ID and order every four seconds.
Require `sameLow`, a successful `fixLow`, and `fixedLowMs` at or after
22 s. The log records the comparison and media positions without printing
track handles. This checks command handling and visible output. Keep
running `refill` separately for the zero-stall gate.

For the separate `abr-dash-PORT-missing` case, prepare a fresh fixture:

```sh
python3 -B tool/playback_network/prepare_fixture.py --output "$media" --missing-high-after 2
python3 -B tool/playback_network/network_profile.py --root "$media" \
  --profiles tool/playback_network/profiles.json --profile down-and-recover-v1 \
  --start-on-first-get --strong-etag --run-id dash-missing --port 0 --log "$requests"
```

Reverse the port, run the Release case and retain the app PID log. Start
with the in-app PixelCopy samples. The center scanline can remain static
while other parts of this video change. Keep failed captures in the report.
Stop the server and remove the temporary mapping before verifying.

```sh
python3 -B tool/decoder_probe/android_budget/verify_missing_high.py "$log" "$requests"
```

Require the high track to survive a rejected cap and a change in native
track IDs and order at 4 s. At 8 s the high track disappears. Require
automatic selection with reason `trackUnavailable`, then apply the low cap
and seek to 1 s together. Confirm automatic mode, low requests and output
through the next Period. Check at least two different pictures per phase.
This is a selection check. Report buffering separately, including command
costs. A loopback bandwidth change cannot verify a physical network handoff.

For a DASH recovery comparison, repeat `weak-period-dip-v1` and
`weak-tail-dip-v1` with `abr-dash-PORT-refill`. Compare the video requests
within each Period with the first visible downgrade. Record total waiting
and mid-playback stalls even if a later picture check fails.
