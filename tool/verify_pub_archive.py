"""Check paths in the file tree emitted by dart pub publish --dry-run."""

import json
from pathlib import Path
import re
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
JNI = "android/src/main/jniLibs"
FRAMEWORK = "darwin/yl_player_media_core/Frameworks/YlFFmpegBridge.xcframework"
MAC_BRIDGE = f"{FRAMEWORK}/macos-arm64_x86_64/YlFFmpegBridge.framework"
EXAMPLE = {"example/lib/main.dart", "example/README.md"}
ANDROID_PLUGINS = {
    "yl_player_android": "dev/ylplayer/yl_player_android/YlPlayerAndroidPlugin.kt",
    "yl_player_cast": "dev/ylplayer/cast/YlPlayerCastPlugin.kt",
}
APPLE_PLUGINS = {
    "yl_player_apple": "YlPlayerApplePlugin.swift",
    "yl_player_media_core": "YlPlayerMediaCorePlugin.swift",
    "yl_player_media_delivery": "YlPlayerMediaDeliveryPlugin.swift",
}


def archive_files(package, output):
    # Directory names alone cannot distinguish the three identically named
    # libraries. Reconstruct paths using pub's four-column tree indentation.
    lines = iter(output.splitlines())
    if not any(line.startswith(f"Publishing {package} ") for line in lines):
        raise ValueError("missing package listing")
    parents = []
    files = set()
    for line in lines:
        if line.startswith("Total compressed archive size:") and files:
            return files
        if not line:
            continue
        entry = re.fullmatch(r"((?:[│ ]   )*)[├└]── ([^/]+?)( \([^)]+\))?", line)
        if not entry or len(entry[1]) // 4 > len(parents):
            raise ValueError(f"unrecognized archive entry: {line}")
        parents = parents[:len(entry[1]) // 4]
        if entry[3] is None:
            parents.append(entry[2])
        else:
            files.add("/".join([*parents, entry[2]]))
    raise ValueError("incomplete package listing")


def required_files(package):
    required = {"LICENSE", "pubspec.yaml", "README.md", "CHANGELOG.md", f"lib/{package}.dart"}
    # Pub filters the checkout through ignore rules. Compare its listing to
    # tracked runtime inputs, independently of those rules and local builds.
    roots = ["lib/", "LICENSES/", "THIRD_PARTY_NOTICES.md"]
    if package in ANDROID_PLUGINS:
        roots.append("android/src/main/")
        required.update({
            "android/build.gradle.kts", "android/src/main/AndroidManifest.xml",
            f"android/src/main/kotlin/{ANDROID_PLUGINS[package]}",
        })
    if package in APPLE_PLUGINS:
        sources = f"darwin/{package}/Sources/{package}"
        roots.append(f"{sources}/")
        required.update({
            f"darwin/{package}.podspec", f"darwin/{package}/Package.swift",
            f"{sources}/{APPLE_PLUGINS[package]}",
        })
    tracked = subprocess.run(
        ["git", "ls-files", "-z", "--", *roots],
        cwd=ROOT / "packages" / package, capture_output=True, check=True,
    ).stdout.decode("utf-8")
    required.update(path for path in tracked.split("\0") if path)
    if package == "yl_player":
        required.update(EXAMPLE)
    elif package == "yl_player_source_resolver":
        # The consumer compiles this runtime from the published source files.
        required.update({
            "hook/build.dart", "lib/yl_player_source_resolver.dart", "lib/src/native_runtime.dart",
            "src/yl_script_runtime.c", "src/yl_script_runtime.h",
            "src/cryptojs/crypto_js.inc", "src/cryptojs/crypto-js.js", "src/cryptojs/LICENSE",
            "src/quickjs/SHA256SUMS",
        })
        checksums = ROOT / "packages" / package / "src/quickjs/SHA256SUMS"
        for line in checksums.read_text().splitlines():
            _, filename = line.split()
            required.add(f"src/quickjs/{filename}")
    elif package == "yl_player_android":
        manifest = f"{JNI}/bridge-artifact.json"
        inputs = json.loads((ROOT / "packages" / package / manifest).read_text())["inputs"]
        required.update(inputs)
        required.update({
            manifest, f"{JNI}/configure-contract.txt",
            "LICENSES/FFmpeg-LGPL-2.1-or-later.txt", "LICENSES/FFmpeg-NOTICE.txt",
            "android/consumer-rules.pro",
            "android/src/main/kotlin/dev/ylplayer/yl_player_android/YlFfmpegBridge.kt",
            "tool/android_ffmpeg/FFMPEG_RELEASE_KEY.asc",
            "tool/android_ffmpeg/verify_artifact.py",
        })
        for abi in ("arm64-v8a", "armeabi-v7a", "x86_64"):
            required.add(f"{JNI}/{abi}/libyl_player_ffmpeg.so")
    elif package == "yl_player_media_core":
        required.update({
            "LICENSES/FFmpeg-LGPL-2.1-or-later.txt", "LICENSES/Opus-BSD.txt",
            "LICENSES/dav1d-BSD.txt", "THIRD_PARTY_NOTICES.md", f"{FRAMEWORK}/Info.plist",
            "darwin/yl_player_media_core.podspec", "darwin/yl_player_media_core/Package.swift",
            f"{FRAMEWORK}.zip", f"{MAC_BRIDGE}/Resources/Info.plist",
        })
        for platform in ("ios-arm64", "ios-arm64_x86_64-simulator", "macos-arm64_x86_64"):
            prefix = f"{FRAMEWORK}/{platform}/YlFFmpegBridge.framework"
            required.update({f"{prefix}/YlFFmpegBridge", f"{prefix}/Headers/YlFFmpegBridge.h",
                             f"{prefix}/Modules/module.modulemap"})
            if prefix != MAC_BRIDGE:
                required.add(f"{prefix}/Info.plist")
    return required


def verify(package, files):
    forbidden = {path for path in files if path.lower().endswith((".key", ".p12", ".jks", ".keystore"))}
    if package == "yl_player":
        forbidden.update(path for path in files
                         if path.startswith(("test/", "example/")) and path not in EXAMPLE)
    if package == "yl_player_media_core":
        # Pub turns the macOS framework links into duplicate files that fail codesign.
        forbidden.update(path for path in files if path.startswith(f"{MAC_BRIDGE}/Versions/"))
    if forbidden:
        raise ValueError(f"unexpected files: {sorted(forbidden)[:5]}")
    missing = required_files(package) - files
    if missing:
        raise ValueError(f"missing files: {sorted(missing)}")


if __name__ == "__main__":
    name, log = sys.argv[1:]
    try:
        verify(name, archive_files(name, Path(log).read_text(encoding="utf-8")))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"{name} archive validation failed: {error}")
