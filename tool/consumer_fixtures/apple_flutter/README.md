# Independent Apple Flutter consumers

These templates generate four separate applications using the installed Flutter
SDK. Their only plugin is the active checkout's `yl_player_apple`, with a direct
path override for `yl_player_platform_interface`. Native plugin code and the
FFmpeg artifact are consumed through Flutter's generated dependency graph.

Run from the active checkout:

```sh
export YL_REPO_ROOT=$(git rev-parse --show-toplevel)
export YL_FLUTTER=/path/to/flutter/bin/flutter
export YL_APPLE_CONSUMERS=/private/tmp/my-apple-consumers
export YL_IOS_SIMULATOR=available-iphone-simulator-uuid
sh tool/bootstrap_apple_consumers.sh
sh tool/check_apple_consumer.sh --platform macos --manager swiftpm --unit-only
sh tool/check_apple_consumer.sh --platform ios --manager swiftpm --unit-only
sh tool/check_apple_consumer.sh --platform ios --manager cocoapods --unit-only
sh tool/check_apple_consumer.sh --platform macos --manager cocoapods --unit-only
sh tool/check_apple_consumer.sh --platform ios --manager swiftpm --link
sh tool/check_apple_consumer.sh --platform ios --manager cocoapods --link
```

Capture `YL_REPO_ROOT` before leaving the checkout. Both entry points accept it
from a caller in another directory and reject a root that does not match their
own checkout. Generated apps, pub caches, Xcode derived data, package caches and
result bundles stay outside the repository. `YL_APPLE_LOG_DIR` optionally sets
the evidence directory; its default is the temporary consumer root's `logs`.
Every subprocess receives the root, and every command records its directory,
output and exit code. Native operations run serially. No global Flutter feature
settings are changed: each generated pubspec selects its package manager.

`--unit-only` compiles and runs the native characterization suites in a real
Flutter application. It also verifies the built app/test deployment floors,
engine/bridge linkage, embedding and runtime search paths.

`--link` builds a universal macOS Release app or two iOS apps, a Debug simulator
build and an unsigned Release build for generic iOS devices. The iOS Release
check compares the embedded bridge with the `ios-arm64` slice, verifies the
arm64 architecture and iOS platform of the host and every embedded framework,
and rejects Debug payloads. Each build has a separate result bundle. The iOS
checks require an available simulator but no connected phone or signing identity.
They do not exercise on-device playback, signing or App Store submission.

`--platform` and `--manager` can limit bootstrap to one host.
An interrupted bootstrap can resume only when its ownership marker identifies
the same checkout. Choose a new consumer root after changing fixture templates.

The engine matrices contain 216 iOS cases and 166 macOS cases. They exercise
all migrated shared engine algorithms and platform compatibility branches,
including the original 81 neutral cases. `tests-manifest.json` records those
neutral suites; `engine-tests-manifest.json` maps the remaining original suites,
method identities, fixture hashes and narrowly transferred host cases.
`new-tests-manifest.json` records boundary regressions and constructor-only native
fixture glue. The nine media resources retain their original bytes and provenance
in `resources-manifest.json`. Production code is built through the plugin; tests
never embed copied playback implementations or a substitute Flutter framework.

Only the three original iOS hardware skips plus the separately named Hardening R19 bounded-H264 Simulator skip in `allowed-hardware-skips.json`
are allowed. The gate checks every native class/method identity and skip name,
in addition to counts. Exactly 20 legacy host methods (11 iOS, 9 macOS) require
the Task 7 typed player host; `task7-host-cases.json` preserves each original
body and maps its assertions to the required typed-host counterpart. The inherited
comments-only iOS `testExample` is explicitly retired under Ruling13, with source/body hashes and reason in `engine-tests-manifest.json`; it
has no behavior assertions and is not a Task7 transfer. No other methods from
mixed suites are deferred. These are complete engine matrices;
complete player parity additionally requires those host cases and four complete
consumer matrices before endorsement.

The endorsed main example currently declares 546 iOS and 462 macOS cases.
The Apple DASH compiler adds 27 shared current cases; these declarations do not
claim execution of a new full platform matrix.
The post-R42 inventory was 252/214; this phase correction adds one shared HLS
intent case. The 251 iOS / 213 macOS counts describe the pre-R42 full execution
checkpoint, not the current inventory or a newly executed full matrix. `main_example_tests.py` checks the current example files and
resources byte-for-byte. The original main-example paths in the migration
manifests remain historical provenance and are verified from pre-endorsement
commit `ce368c55ad291b163b02157b487dbbf798a69892`; their hashes are not relabeled
as current fixture hashes. This check never fetches history. A shallow checkout
must first run:

```sh
git fetch --no-tags --depth=1 origin ce368c55ad291b163b02157b487dbbf798a69892
```

Platform services own SDK bindings. The player host owns texture registration
and final disposal; engines borrow the output across sessions. Boundary tests
cover Stop cache clearing, retired backend output authority, lifecycle observer
removal and weak macOS display-view binding. Platform policy tests preserve the
existing scheduler, audio, recovery and VideoToolbox differences.

The project requires Python 3.9+, Ruby with `xcodeproj`, CocoaPods, Flutter and
Xcode for native gates. Normal Dart tests do not invoke these Apple tools. The
source-parity negative tests are portable:

```sh
python3 -B -m unittest discover -s tool/consumer_fixtures/apple_flutter -p 'test_*.py'
```


The main example and independent consumer gates now share `verify_result_bundle`.
They compare actual XCTest case identities after resolving platform compilation
conditions, reject duplicate/nonpassing/omitted cases, reconcile summary counts,
and check exact skip reasons and runtime devices. R19 additionally exports and
validates the real inspected-H264 capability attachment. Main example checks bind
the actual RunnerTests PBX Sources phase and file references to canonical fixtures.
A full gate never uses `--selected-case`; that option creates explicitly focused
implementation receipts. Source declarations are inventory, not execution proof.
Native scripts retain unique XCResults and JSON receipts under example
`build/apple-evidence`; CI uploads them even after failure. Full current runtime
matrix remains final-acceptance work under R15.

### Isolated multi-architecture lipo compatibility

On the measured macOS 27.0.1 / Xcode 27 installation, native `lipo -verify_arch
arm64 x86_64` rejects two operands even when `lipo -archs` reports both; each
single-architecture check succeeds. `lipo_verify_compat.py` is an **opt-in** build
adapter: copy it as `lipo` into an owned temporary directory and prepend that
directory only inside the generated consumer's Flutter shell phases and its
SwiftPM Scheme prepare action. It checks
each architecture with `/usr/bin/lipo`, propagates any failure, and delegates
all other operations unchanged. Never replace the SDK or system binary. The
normal consumer gate still verifies final host/plugin/bridge architectures,
minimum OS versions, linkage and concrete symbols. This adapter does not change
the gate's required architectures or claim Intel runtime coverage.

Run the adapter tests before using it:

```sh
python3 -B -m unittest discover -s tool/consumer_fixtures/apple_flutter -p test_lipo_verify_compat.py
```

The P01 final-validation evidence
records the native failure, a real negative architecture check, and the exact
isolated consumer invocation used for this environment.

The reusable command now supports `--lipo-compat` for macOS. It installs the
adapter only in the selected owned host, patches the two Flutter shell phases
and SwiftPM prepare action, and records its SHA-256 in `lipo-compat.json`. Reusing
that host without the explicit flag is rejected; choose a fresh output directory
to test unmodified native defaults. Non-macOS use is rejected.

The combined five-consumer gate also accepts `YL_MACOS_LIPO_COMPAT=1`
(`YL_FLUTTER=/path/to/flutter sh tool/check_consumers.sh`). The default is 0;
only the two generated macOS hosts receive the adapter. iOS, Android, final
architecture inspection and deployment-floor checks keep their normal commands.
