# Android TV automatic bitrate reversals

Use the [two pulse profiles](android_abr_oscillation.json) with the 40-second,
ten-Period fixture matching the [media hashes](../../docs/superpowers/reports/evidence/2026-12-26-android-mitv-abr-oscillation/media.sha256).
The [device gate](../../docs/superpowers/reports/evidence/2026-12-26-android-mitv-abr-oscillation/gate.json)
fixes the run order, required traffic exposure, bitrate ladders and the one
expected downshift and recovery. This is a functional check for the named TV.
Keep the cross-device performance thresholds separate.

Use the [Android profile host](../decoder_probe/android_budget/README.md) with
the [Dart entry](../../docs/superpowers/reports/evidence/2026-12-26-android-mitv-abr-oscillation/oscillation.dart.template)
as the Release target. Start a fresh network_profile.py process for each case
with --start-on-first-get, --strong-etag, --profile abr-brief-PATTERN-v1 and
--run-id mitv-abr-PROTOCOL-PATTERN. Reverse the allocated port on the test
device and start the activity with profile set to abr-PROTOCOL-PORT-PATTERN.
Capture YL_PROFILE records from that process, including the initial selection,
and retain the HTTP JSONL. Remove the reverse mapping after each capture.

[measure](android_abr_oscillation.py) checks requested and selected tiers
independently. Tier events are changes in the public playing state, including
the rendered track bitrate. They can reveal transitions between periodic
samples. They cannot establish the timestamp of a native selection decision.
Use the [offline replay](../../docs/superpowers/reports/evidence/2026-12-26-android-mitv-abr-oscillation/verify.py)
to inspect all attempts, including failures. Run only unresolved cases on a new
build and record which build supplied each result.
