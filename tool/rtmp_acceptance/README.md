# Owned RTMP application acceptance

`run.py` starts the previously verified MediaMTX **1.21.1** release from
`/private/tmp/yl-rtmp-foundation` or the directory in `YL_RTMP_PEER`. It never downloads binaries. It verifies both
the pinned release archive and extracted executable, and the repository-owned
H.264/AAC fixture. See the phase report for provenance/checksums.

## Fresh setup on the supported runner host

This runner is pinned to **macOS on Apple Silicon (`Darwin arm64`)**. Python 3.11+
is required. Its publisher prerequisite is an installed FFmpeg executable at
`/opt/homebrew/bin/ffmpeg` (the acceptance used FFmpeg 8.0.1). The runner does not
install FFmpeg; provide that Homebrew location before running it. Stream-copy
requires FLV/H.264/AAC and RTMP support. Application acceptance additionally needs
your Flutter SDK and the corresponding platform SDK/device; use its absolute
Flutter path in the commands below. No server tooling becomes a product dependency.

The exact peer asset is
[`mediamtx_v1.21.1_darwin_arm64.tar.gz`](https://github.com/bluenviron/mediamtx/releases/download/v1.21.1/mediamtx_v1.21.1_darwin_arm64.tar.gz).
Archive SHA256: `25e20ed41611f1f3103b8359585210b29b11b69fa0d9e11bd11b92f7bbcb42ef`.
These fresh-bootstrap commands **download, verify and extract only**; they do not
execute MediaMTX. The subshell stops if architecture or checksum verification fails.
The downloaded asset is stored under the shorter filename expected by the runner.

```sh
(
  set -eu
  test "$(uname -sm)" = "Darwin arm64"
  test -x /opt/homebrew/bin/ffmpeg
  mkdir -p /private/tmp/yl-rtmp-foundation
  cd /private/tmp/yl-rtmp-foundation
  curl --fail --location --output mediamtx.tar.gz https://github.com/bluenviron/mediamtx/releases/download/v1.21.1/mediamtx_v1.21.1_darwin_arm64.tar.gz
  printf '%s  %s\n' 25e20ed41611f1f3103b8359585210b29b11b69fa0d9e11bd11b92f7bbcb42ef mediamtx.tar.gz | shasum -a 256 -c -
  tar -xzf mediamtx.tar.gz mediamtx
  python3 - <<'VERIFY'
import hashlib
from pathlib import Path
import tarfile
with tarfile.open('mediamtx.tar.gz') as archive:
    expected = hashlib.sha256(archive.extractfile('mediamtx').read()).digest()
assert hashlib.sha256(Path('mediamtx').read_bytes()).digest() == expected
print('Extracted executable matches the verified archive; not executed.')
VERIFY
)
```

For an existing verified tool directory, skip downloading/extracting again. The
runner independently checks the archive SHA, extracted executable identity and
owned fixture SHA before execution. To inspect the installed FFmpeg prerequisite,
run `/opt/homebrew/bin/ffmpeg -version`; no new installation is needed on the
recorded acceptance host. The following run command is the separate action that
starts the verified server, publishers and your selected test command.

## Execute acceptance

From `packages/yl_player/example`:

```sh
python3 ../../../tool/rtmp_acceptance/run.py -- python3 ../../../tool/run_with_display_awake.py /absolute/flutter/bin/flutter test integration_test/rtmp_playback_test.dart -d macos --no-pub --reporter expanded
```

For iOS use the selected Simulator ID in place of `macos` (no display-awake
wrapper needed). For a coldboot Android Emulator use its device ID and
`--dart-define=YL_RTMP_HOST=10.0.2.2`. Builds must remain serialized.
For the optional resolver use its example directory and target
`integration_test/rtmp_handoff_test.dart`. No resolver dependency is added to core.

The independent server binds only `127.0.0.1:19350`; all other protocols and
management endpoints are disabled. Installed FFmpeg loops the owned fixture
with stream-copy to `live/owned`, and with `-an` to `live/video`. It is test
fixture tooling, not a shipped dependency.

The test proxy binds `127.0.0.1:19351`, forwards raw RTMP to MediaMTX without
parsing/changing protocol messages, and caps readers at eight. Its loopback
HTTP control endpoint `:19352` caps concurrent controls at four and headers at
8 KiB. `/silent` affects newly accepted clients (consumes/discards their setup
bytes); `/hold` retains downstream bytes while still draining MediaMTX;
`/release` delivers them; `/drop` closes reader sockets; `/normal` clears fault
modes; `/stats` reports bounded counters/history. Held output is limited to
8 MiB per reader; overflow is a visible fixture failure and connection close.
Stream reads/writes use 64 KiB chunks and writer backpressure. No recordings
or unbounded client/history lists are retained.

Each run creates a unique log directory under the tool root with server and
publisher logs, exact configuration, and a final `proxy.json` receipt even on
nonzero command exit, timeout or cancellation. `outcome.kind` distinguishes
`success`, `nonzero_exit`, `timeout`, `cancelled` and `error`;
`outcome.commandExitCode` is set only when the command completed. The separately
reported `observedCommandReturnCode` can reflect termination during cleanup.
`cleanup.complete`, its proxy task/read/control counts, and per-group TERM/KILL,
remaining-group and leader-exit fields distinguish a fully drained snapshot from
incomplete cleanup. Receipt persistence errors are explicitly printed to stderr;
they never replace the original command exit or exception.

The command deadline is 20 minutes. Pass `--dart-define=YL_RTMP_EXTENDED_SOAK=true`
to the sustained playback test for a 30-minute run with a 40-minute host deadline.
Proxy task cleanup is bounded to 2 seconds;
each recorded process group gets up to 5 seconds after TERM, then KILL with a
2-second group wait and a bounded 2-second leader join if needed. Group cleanup
continues even if its launcher has already exited, and repeated cancellation
cannot interrupt the bounded cleanup/receipt path. Normal/nonzero command exits
retain their exit code; timeouts and cancellation propagate as before. Exit,
SIGTERM and cancellation clean only recorded child process groups. Port collisions fail setup; the harness never kills processes by port.
The caller owns any device boot and entrypoint-config restoration.

The test's `firstFrame` evidence is the mounted public view and matching session.
Recovery uses Apple accepted-presentation counting; Android additionally uses
the existing debug-source-set read-only AnalyticsListener/surface observer.
The one-shot public firstFrame future is never reused as recovered-frame proof.
Missing-stream candidate survival proves **public session preservation**; it
does not directly observe lease transfer or prove post-lease rollback. Native
canonical AVIO/coordinator tests supply separately labeled restoration evidence.

## Android RTMP recovery during backoff

Use the isolated Android debug example and the USB setup below, with
`integration_test/android_rtmp_recovery_test.dart` as the target and no clock
duration flag. Keep the app foregrounded. This test mutes the controller and
uses only the owned stream. It holds delivery until the transport times out,
then verifies fresh video frames and AudioTrack progress. The second failure
is a dropped connection. Pausing for two seconds during its one-second retry
delay must keep the peer disconnected and the session paused. Resuming must
use that reservation. During the last delay, switching to low latency must
keep the retry count at three. Stop must prevent a late connection.

## Android RTMP clock regression

From `packages/yl_player/example`, use the disposable debug example on a
foreground, awake Android device. Forward the two loopback ports with
`adb reverse` on USB, or pass `--dart-define=YL_RTMP_HOST=10.0.2.2` on an
emulator. For USB, select a test device and use unoccupied ports.

```sh
(
  set -eu
  : "${ANDROID_SERIAL:?select a test device}"
  adb reverse --no-rebind tcp:19351 tcp:19351
  trap 'adb reverse --remove tcp:19351' EXIT
  adb reverse --no-rebind tcp:19352 tcp:19352
  trap 'adb reverse --remove tcp:19352; adb reverse --remove tcp:19351' EXIT
  python3 ../../../tool/rtmp_acceptance/run.py -- flutter test \
    integration_test/android_rtmp_clock_test.dart -d "$ANDROID_SERIAL" \
    --no-pub --reporter expanded --dart-define=YL_RTMP_CLOCK_SECONDS=660
)
```

The default and minimum duration is 360 seconds. The 660-second run covers
two previously observed interruptions on CPH2065. For 30 minutes pass both
`--dart-define=YL_RTMP_CLOCK_SECONDS=1800` and
`--dart-define=YL_RTMP_EXTENDED_SOAK=true` so the host allows 40 minutes.

The clock test mutes its controller. To verify an existing output route as
well, add `--dart-define=YL_RTMP_CLOCK_ROUTE=speaker` or use `a2dp` with a
connected Bluetooth headset. The observer checks the active route, advancing
audio head, zero underruns and zero dropped frames at each checkpoint. It
does not change the system route. The speaker check expects no connected
A2DP device.

The first video frame can arrive before Bluetooth audio starts. The observer
checks every 50 ms for at least 100 ms of media progress and a new frame
within 1500 ms. Startup still rejects forward jumps above 250 ms and drift
of one second or more. `YL_RTMP_START` reports this interval separately.
The full requested duration then runs with paired position and monotonic
clock samples about every 250 ms. The test requires one connection, continuing
video output, zero rebuffers, at most 250 ms of step error and less than one
second of cumulative drift. `YL_RTMP_CLOCK` records include buffer extrema and
dropped frames. Use the owned real-time publisher at normal speed.

The Android clock and subscription tests enable Flutter's `fullyLive` frame policy. The player
switches from a black placeholder to a texture or platform view after the
first pump. Each five-second progress check must find the active surface
under `YlPlayerView` with a nonempty size. Native rendered-frame counts alone
cannot establish that the view was painted. Check the displayed image on
the device separately, including after a channel switch.

For a Bluetooth run, verify the active music route before and throughout
playback. On CPH2065, the `Devices` line for `STREAM_MUSIC` in
`adb shell dumpsys audio` should report `bt_a2dp`. Pairing alone does not
establish the route. Record route changes separately from player failures.
Avoid archiving raw device dumps, which can contain personal identifiers.

## Android RTMP audio route changes

Use a phone with active Bluetooth A2DP. The test mutes the player before
loading the live source. Keep the headset connected. Use
the USB procedure above with this command inside the port cleanup traps.

```sh
python3 ../../../tool/rtmp_acceptance/run.py -- flutter test \
  integration_test/android_rtmp_audio_route_test.dart -d "$ANDROID_SERIAL" \
  --no-pub --reporter expanded
```

The debug example requests the built-in speaker on the current ExoPlayer
only, then clears that preference in a `finally` block. Each timed phase
starts when the playing AudioTrack reports the expected routed device.
Allow 8 seconds on A2DP, 40 on speaker to exercise drift compensation,
and 15 back on A2DP. Inspect `YL_ROUTE` lines for the observed rate and
route. The track probe depends on the debug app's Media3 1.11.0 fields.

For a short repeat, append `--dart-define=YL_RTMP_REPEAT_ROUTE=true`.
After the first return to A2DP, wait 15 s and repeat the speaker and
return phases. This takes about two minutes.

Append `--dart-define=YL_RTMP_EXTENDED_SOAK=true` to the Flutter command
to exercise two round trips in the same session. Allow 310 s on A2DP,
40 s on speaker, 275 s on A2DP, 40 s on speaker and 15 s back on A2DP.
The two speaker windows cover the historical stalls near 320 and 646 s.
Check the actual phase times in the log since audio routing is asynchronous.
Every five seconds the test checks the mounted video, rendered frame
progress and more than four seconds of position advance. After startup
the test rejects consecutive polls with no new rendered frame spanning
500 ms or more. Cumulative position
drift from the first advancing sample on A2DP must stay below one second
in absolute value, including transitions. The test does not reset that
reference when changing output. A successful run also requires the peer
to observe a single connection and its closure.

The test checks one session and one peer connection, audio and video
progress, mounted video, no new dropped frames, no underruns or rebuffers,
and at most 250 ms of forward position error per sample. Independently
check the displayed image and the test process's active audio output.
This test does not disconnect Bluetooth or change system routing settings.

### Headset disconnect and reconnect in system settings

For a real connection change, run `android_rtmp_bluetooth_test.dart` in the
same USB harness. Use a test phone with one paired, connected A2DP headset.
Get permission for a temporary disconnect and about 40 seconds of speaker
output. Start with the test activity visible and follow the expanded log.

1. At `YL_RTMP_BLUETOOTH=disconnect`, open system Bluetooth settings.
   Disconnect the headset without unpairing it. Wait for A2DP to disappear
   from the available media outputs and return to the same activity.
2. At `YL_RTMP_BLUETOOTH=reconnect`, reconnect that headset in settings.
   Wait for A2DP to return and bring the same activity to the foreground.
   Restore the original connection even if the test fails.

Each visit must pause playback and release the live connection before the
activity returns. Allow up to 45 seconds per lifecycle transition. With
app-managed audio, the same public session must resume without a play command.
The peer must record exactly three opens and three closes across the run.
The test checks the available A2DP output and the actual playing track in
`YL_RTMP_OUTPUT`. Compare them with the test process's active system audio
route. The 8, 40 and 15 second clock checks exclude time in settings.

### Headset disconnect with the player in the foreground

Use `android_rtmp_headset_test.dart` with the same publisher and USB port
mappings. Keep the phone unlocked and the test activity visible throughout.
Start with a connected headset that can reconnect without opening settings.
This case uses plugin-managed media audio and sets the controller volume to
zero before loading. Do not change the device volume. Check active output
routes independently, since silence alone cannot establish a pause.

1. At `YL_HEADSET=disconnect`, disconnect from the headset itself. For
   earbuds, put both in the charging case and close it.
2. At `YL_HEADSET=reconnect`, take the earbuds out and let them reconnect.
   Keep the player visible and leave playback controls alone.

The test allows four minutes for each action. Once paused, it checks the
session, position and absence of a playing AudioTrack about every 250 ms.
It verifies that A2DP disappeared for at least three seconds and that
playback stays paused for two seconds after A2DP comes back. Only then does
the test explicitly request playback. The same RTMP connection must survive
the pause. Inspect system audio policy independently for speaker output.

### Competing audio focus

Use an API 26+ phone with A2DP active. Build the separate instrumentation
APK with `:yl_player_android:assembleDebugAndroidTest` from the example's
Android project. Install it under an unused test package ID. Keep the
instrumentation APK separate from the disposable Flutter example.

From the example directory inside the USB port cleanup traps, set
`peer_package` to the installed instrumentation package. Run this in Bash.
The helper consumes each one-time marker and launches the instrumentation
test on the selected phone. Each RTMP interruption gets a fresh peer while
the Flutter example and live session stay open.

```sh
export ANDROID_SERIAL peer_package
python3 ../../../tool/rtmp_acceptance/run.py -- bash -o pipefail -c '
  flutter test --no-pub -d "$ANDROID_SERIAL" --reporter expanded \
    integration_test/android_rtmp_audio_focus_test.dart 2>&1 |
    python3 ../../../tool/rtmp_acceptance/focus_peer.py \
      --device "$ANDROID_SERIAL" --package "$peer_package"
'
```

For the six local audio cases, use `android_audio_focus_peer_test.dart`
in the same pipeline with `--count 1` on the helper. That suite shares one
peer and can run without the RTMP harness or port mappings. Remove only
the disposable test packages when finished.

Require both suites to pass and omit tokens from archived logs. The peer
uses a distinct process and UID and never opens an activity. For RTMP,
short transient loss and duck requests pause and resume automatically.
The 4.1 second transient loss exceeds the three-second grace period and
must release the first connection. Permanent loss and an explicit user
pause require a play command even after focus returns. The RTMP proxy must record
two connections in total, both closed at shutdown.

## Focused runner regressions

With the verified peer and FFmpeg prerequisites already present, from the
repository root:

```sh
python3 -B -m unittest discover -s tool/rtmp_acceptance -p 'test_run.py' -v
```

These seven bounded tests use only owned local peers/process groups. They cover
success, nonzero exit, shortened test-only command timeout, cancellation,
exited launcher descendants and a descendant that ignores TERM after its launcher
exits, plus a mocked read-only permission/retirement probe. The default
acceptance deadline remains 20 minutes. They do not boot any device or rerun
Flutter/native playback suites.

## P05 business subscription fixture

`business.py` wraps the same pinned peer with a bounded loopback HTTP server
(port 19353), a deterministic two-channel M3U, and a JS resolver script. From
TVS, run:

```sh
python3 /path/to/yl_player/tool/rtmp_acceptance/business.py -- \
  flutter test integration_test/live_subscription_playback_test.dart -d macos --no-pub
```

It supplies the run identity, exact subscription SHA-256 and RTMP fault-control
origin as `P05_*` defines. Conflicting P05 defines (including split and short forms) and define files are rejected. The
channels exercise direct RTMP and JS-to-RTMP; they do not replace the nine frozen
private-script contracts. The TVS entry verifies three native recoveries, a
fourth terminal drop without extra business retries, explicit recovery, refresh
preservation, late-result isolation and awaited provider disposal. The tool
emits separate fixture and process cleanup receipts; TVS emits safe
`P05_RECEIPT` JSON. No claim of physical audio/video or latency follows from them.

For Android, arrange and later remove owned reverse forwards for 19351, 19352
and 19353 on the explicitly assigned emulator. This runner does not configure
devices. Busy ports fail without terminating existing listeners.

Run all runner and fixture tests from the player root:

```sh
python3 -B -m unittest discover -s tool/rtmp_acceptance -p 'test_*.py' -v
```
 The fixture-only
`test_business.py` tests need no MediaMTX/FFmpeg. `test_run.py` uses the pinned
peer and now covers an exited command whose descendant keeps a silent reader
open: listeners close before bounded reader cancellation, and listener draining
happens afterward. The cleanup receipt includes `listenersClosed`. Test-only
short command deadlines start after fixture readiness (bounded to five seconds),
so interpreter startup is not confused with termination behavior.

## Android RTMPS

Use a disposable copy of the example with its loopback security config and
the pinned peer from above. Reverse TCP ports 19351 through 19355 over adb.
Run `python3 tool/rtmp_acceptance/secure.py DISPOSABLE_EXAMPLE -- COMMAND ...`
where COMMAND runs the Android debug integration test
`android_rtmps_playback_test.dart` in that copy. Use OpenSSL with `req` and `x509` support for `-not_before`
(tested with 4.1.0). One-day certificates are generated in a temporary
directory with a five-minute allowance for clock skew. Only the debug APK trusts the test
CA for 127.0.0.1. The runner refuses to overwrite existing debug resources,
removes its temporary resources on exit and rejects any accepted handshake
on either invalid endpoint. The trusted endpoint permits the initial open
and at most one restoration per rejected source replacement. Remove the test APK and reverse mappings afterwards.

### Android RTMPS interruptions

Run `android_rtmps_recovery_test.dart` separately in the disposable debug
example under the same `secure.py` command. Reverse TCP 19351, 19352 and
19353. Run Flutter with the expanded reporter and the selected device.
The test mutes only the player. Keep the app visible throughout.

The silent proxy on 19351 counts connections starting with the TLS handshake
record type (0x16) in `tlsStarts`. The test waits for this byte before
cancelling one load and letting the next hit its setup deadline. Neither
connection should create a session. The remaining three connections pass
through TLS on 19353. A short hold must reach buffering and resume on the
same connection. A sustained hold and a dropped connection each require one
fresh TLS handshake. All four playback windows check the mounted Flutter
surface, decoded video, AudioTrack head and position on the original session.
Stop during the final backoff and check for no reopen after the deadline.

Expect two passing tests, three authenticated handshakes on 19353, none on
19354 or 19355, and a final proxy receipt with two TLS starts on silent
sockets, five accepted and closed connections, no errors and no active reader.
The test uses a debug-only loopback CA. Run system trust coverage separately.

### Android system trust on a physical device

Build `:yl_player_android:assembleDebugAndroidTest` from the example Android
project. Install the library test APK on an unlocked device using a free test
package ID. Set `DEVICE`, `TEST_PACKAGE` and `HOST` to the serial, installed
test package ID and lowercase DNS name covered by a test certificate. Use a
dedicated server certificate trusted by the device, with its intermediate
certificates in leaf-first order. Export `YL_RTMPS_FULLCHAIN` and
`YL_RTMPS_KEY` as absolute paths to local PEM files outside the repository.
Keep the key on the host. The runner never downloads credentials or installs
a trust anchor in this mode.

Reverse only TCP 19353, 19354 and 19355 to the same ports with
`adb -s "$DEVICE" reverse --no-rebind tcp:PORT tcp:PORT`. Use the pinned
peer and OpenSSL prerequisites above. Run the following in Bash.

```bash
python3 -B tool/rtmp_acceptance/secure.py --system "$HOST" -- \
  bash -eo pipefail -c '
    adb -s "$1" shell am instrument -w -e rtmpsHost "$2" \
      -e class dev.ylplayer.yl_player_android.YlRtmpsSystemTrustInstrumentedTest \
      "$3/androidx.test.runner.AndroidJUnitRunner" |
      awk "{ print; samples += /YL_RTMPS Sample/; ok += /OK [(]1 test[)]/ }
           END { exit !(samples == 7 && ok == 1) }"
  ' bash "$DEVICE" "$HOST" "$TEST_PACKAGE"
```

Only the instrumentation test resolves names to loopback. It checks a wrong
DNS name against the supplied chain and the right name against an unknown CA,
then plays the owned H.264/AAC stream muted for 60 seconds. The runner checks
each SNI and requires exactly one authenticated session, on port 19353.
The sample and JUnit checks catch failures even when adb exits successfully.
Remove the three owned reverse mappings and the disposable APK on exit.

## Android live regression tests

Use one debug app at a time on the assigned device. For the following tests
run the normal peer and reverse TCP ports 19351 and 19352 as above.

- `android_rtmp_lifecycle_test.dart` emits `YL_RTMP_PHASE=background` once the
  stream advances. Send HOME while the test activity is foreground. Bring the
  existing launcher activity back with single-top at `YL_RTMP_PHASE=foreground`.
  The same playback session must pause and then advance again.
- `android_live_release_test.dart` alternates the two controlled publishers.
  It requires 101 first frames on one controller followed by ten separate
  controller lifetimes. The example's debug observer records process memory,
  file descriptors, threads and weak references. The probe requests garbage
  collection only at baseline and after disposal. Each cycle checks that the
  peer and native registry have released their resources.
- Run `android_rtmp_subscription_test.dart` separately. Expose a reviewed
  subset of two to five authorized public RTMP channels as a bounded M3U
  response with Content-Length on an owned loopback server at `/playlist`.
  Reverse device TCP 28782 to that server. The device contacts the channels
  directly. Use only credential-free URLs without queries. Keep the source
  list and unfiltered logs out of version control. Remove the mappings and
  disposable APK after each run.
- To follow the channel switches with an uninterrupted run on the first
  reviewed channel, pass `--dart-define=YL_RTMP_PUBLIC_CLOCK_SECONDS=1800`
  to the subscription test. Set the duration to at least 360 seconds and
  put an audio/video channel first. This opt-in test applies the same clock
  and buffer checks and checks for reported reconnects. A failure on an
  external feed requires investigation of the network and source as well as
  the player. Only the controlled test has an independent connection count.
