# Android decoder qualification

The original `prepare.py DEST` flow injects test limits. The separate
`--profiles` flow below uses the plugin's production admission table and CPU
monitor. It only overrides hardware discovery for the forced H.264 probe.
Use a fresh destination, a USB test device, Flutter, and FFmpeg with libsvtav1
and libopus. Run from the repository root.

```sh
python3 -B tool/decoder_probe/android_budget/prepare.py --profiles build/profile-retest
cd build/profile-retest/host
flutter pub get --offline
flutter build apk --release --no-pub --target-platform android-arm64 --target lib/profiles.dart
shasum -a 256 build/app/outputs/flutter-apk/app-release.apk
shasum -a 256 assets/test_media/format_matrix/{ps-avc-mp3.mpg,av1-1280x720.mkv,av1-1920x1080.mkv}
adb install build/app/outputs/flutter-apk/app-release.apk
```

Use the dedicated package on a device where it is absent. Set
`ANDROID_SERIAL` if multiple devices are connected. Start each case in a
fresh process and collect its own PID's logs without clearing the device log.

```sh
pkg=dev.ylplayer.acceptance.decoderprofiles
adb shell am start -S -W -n "$pkg/.MainActivity" --es profile public-720
adb logcat --pid="$(adb shell pidof "$pkg" | tr -d '\r')" -v raw -s flutter:I YlBudgetProbe:I YlPlayer:E
```

Stop collection after the final `YL_PROFILE` line with `passed`. Preserve
failures and timeouts too. After all cases, uninstall only the test package
installed for the run with `adb uninstall "$pkg"`.

| Case | Observation |
| --- | --- |
| `control` | MPEG-PS H.264 with hardware available |
| `software` | Same asset with hardware discovery returning no decoder |
| `720`, `1080` | AV1 with native frame, decoded PCM and AudioTrack head observers |
| `public-control`, `public-720`, `public-1080` | Standard Media3 session routing and public fallback, without decoder overrides |

Append `-soak` for 600 seconds of repeated seeks. The H.264 loop normally
seeks at 3 seconds before the last white marker. The AV1 loop seeks at 11
seconds. Short runs require natural completion. Each run checks session
continuity, decoder, audio selection, composited center pixels and thermal
status. PixelCopy reads the Flutter surface. The per-channel tolerance is 24.
For the generated AV1 fixture, check reference RGB using the BT.709 matrix.

```sh
ffmpeg -v error -i assets/test_media/format_matrix/av1-1280x720.mkv \
  -vf 'fps=1,crop=32:32,scale=1:1:in_color_matrix=bt709,format=rgb24' \
  -frames:v 4 -f rawvideo - | od -An -tx1
```

Separately inspect `YlBudgetProbe` for the native AV1 cases. A complete
12-second fixture yields 288 frames, increasing AudioTrack head times in
microseconds and a 997 Hz tone. Estimate frequency from `48000 * up / audio`
where `up` counts positive crossings on channel one and `audio` counts PCM
sample frames. Check sustained CPU from differences in `cpuMs` over `ms`
between samples. PSS is in KiB. None of these signals measure speaker
output or CPU and memory inside Android's media service.
