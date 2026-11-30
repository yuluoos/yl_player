# Qualifying the iOS DVD MPEG-2 decoder

The iOS player tries VideoToolbox first. A publisher can enable the budgeted FFmpeg decoder for an exact device model, OS build, pair of signed decoder images and video configuration. The original DVD in the example contains MPEG-2 Main at 352 × 240, 30000/1001 fps, and AC-3. The signed application resource is named `yl-player-qualified-mpeg2.json`.

## Capture

Use a separate checkout of the example for measurement. Copy `qualification.dart.template` into its `integration_test` directory as `dvd_qualification_test.dart` and use `CaptureAppDelegate.swift` as the measurement host's AppDelegate. Build a signed Release app targeting that Dart file with Xcode's `ENABLE_TESTABILITY=YES` so the host can use the internal decoder measurement interface. Preserve the signed app for both runs.

Build the measurement host from the example directory. Use the same Release configuration for the later public builds so their decoder code and resources match.

```sh
flutter build ios --release -t integration_test/dvd_qualification_test.dart
ditto build/ios/iphoneos/Runner.app "$CAPTURE_APP"
xcrun devicectl device install app --device "$DEVICE" "$CAPTURE_APP"
xcrun devicectl device process launch --device "$DEVICE" --console --terminate-existing \
  --environment-variables '{"DVD_PHASE":"baseline"}' "$BUNDLE_ID" > baseline.log 2>&1
```

`CAPTURE_APP` is a fresh path ending in `.app` outside the build output. `PROBE_DIR` points to the repository’s `tool/decoder_probe/ios_dvd` directory. `DEVICE` selects the physical iPhone and `BUNDLE_ID` is the signed example's bundle identifier. Each capture runs the existing local and authenticated HTTP Range tests, then repeatedly plays and seeks on the original DVD for at least 20 minutes. It records process CPU, owned bytes, retained frames, maximum compressed-packet size, decode wall time, thermal state, power mode and the player's reported drops. The thresholds and fixture digest are in [protocol.json](protocol.json).

Print the frozen limits from a completed baseline using:

```sh
python3 "$PROBE_DIR/ios_dvd_profile.py" "$CAPTURE_APP" baseline.log > limits.json
```

Launch a fresh process from the same installed app. Pass the frozen limits as a string in the launch environment. After the process finishes successfully, issue the record.

```sh
launch_env=$(python3 -c 'import json; print(json.dumps({"DVD_PHASE":"verification","DVD_LIMITS":open("limits.json").read()}))')
xcrun devicectl device process launch --device "$DEVICE" --console --terminate-existing \
  --environment-variables "$launch_env" "$BUNDLE_ID" > verification.log 2>&1
python3 "$PROBE_DIR/ios_dvd_profile.py" "$CAPTURE_APP" baseline.log verification.log > yl-player-qualified-mpeg2.json
```

## Package and verify

Build the ordinary app with the public plugin registration. To reproduce the on-device acceptance run, build another copy targeting `public_receipt.dart.template` in the example's `integration_test` directory. That target runs the original DVD tests, checks the displayed session's decoder identity and requests hardware-required playback on the same iPhone.

Package each public app using its own application signing identity:

```sh
python3 "$PROBE_DIR/package.py" Public/Runner.app "$CAPTURE_APP" yl-player-qualified-mpeg2.json \
  Qualified/Runner.app --sign "$SIGNING_IDENTITY"
```

The packager verifies both apps and the full SHA-256 CodeDirectory and signing team of each decoder framework. Xcode can sign the same executable pages with a new timestamp. The packager retains the exact measured signed decoder images, seals the record into the outer app, and verifies the final image hashes. Changed decoder code requires fresh measurements. Install the resulting app on the measured device and launch it to collect the public receipt. Treat signing certificates, provisioning profiles and raw device archives as local build outputs.

For a physical screen receipt, build the public test target with the additional
Flutter option `--dart-define=YL_DVD_SCREEN_RECEIPT=true`. Package and install
that build in the same way. The test pauses on the green first cell, the blue
second cell, and the green first cell after seeking back. Run the following
command on the connected Mac with FFmpeg installed.

```sh
python3 "$PROBE_DIR/screen_receipt.py" "$DEVICE" "$BUNDLE_ID" > screen.log 2>&1
```

The host captures the iPhone display with Xcode at all six markers. It checks
the center RGB of each screenshot and records the color and public timeline
position for each input. The screenshot files are temporary.
