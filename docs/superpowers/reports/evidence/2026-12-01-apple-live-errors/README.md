# Replaying the Apple live-source checks

The [results](results.json) identify the player and TVS revisions, source hashes, device runs and receipt hashes. The phone used an isolated development-signed app. Its Release build ran the consumer checks. Its Profile build ran the RTMP suite.

## TVS and Release entrypoints

Use the pinned TVS Dart sources and the local player packages in a Flutter host with iOS and macOS runners. The test host used the production TVS libraries and a temporary documents directory. For macOS, the sandbox needs client and server network access to use the loopback fixtures.

- Run `live_attempts_test.dart` under `integration_test/` on macOS or an iOS simulator. The 13 companion cases are in the TVS checkout at `test/modules/live/features/live_attempt_diagnostics_test.dart`.
- Build `release_consumer.dart` as a Release application entrypoint. Place the player's `example/integration_test/support/authenticated_hls_server.dart` beside it under `support/` and bundle its `assets/test_media/hls_key.bin` and `assets/test_media/hls_encrypted_segment0.ts`. The app checks Release mode and writes the three completed groups to standard output. On iOS it also writes `Documents/acceptance.json`.
- Build `dash_dns_probe.dart` with the example's `assets/test_media/dash_variants/manifest.mpd`. Read `Documents/dns-probe.json` from the app container. An address returned for the reserved test name ends the probe before a media request. A negative system lookup enables the two public DASH checks.

## RTMP on iPhone

The source of the seven cases is `packages/yl_player/example/integration_test/rtmp_playback_test.dart`. Copy it and its two support files, `apple_strict_support.dart` and `android_frame_observation.dart`, into the same layout in the isolated host. Place `physical_rtmp_test.dart` next to the test. Build and install that entrypoint in Profile mode with `--dart-define=writeFixtureReceipt=true`.

Start the repository's pinned MediaMTX fixture using `tool/rtmp_acceptance/run.py`. Pass the archived `usb_rtmp_fixture.py` as its command with `--device`, `--flutter-sdk` and `--bundle` for the installed test app. The phone and Mac each listen on loopback. Flutter's bundled iproxy pairs the fixed media and control ports over USB.

Copy `Documents/rtmp-physical.json` from the app container before uninstalling. Verify all seven case names and their success values together with the host proxy receipt. The independent server and FFmpeg fixture are described in the [RTMP acceptance guide](../../../../../tool/rtmp_acceptance/README.md).
