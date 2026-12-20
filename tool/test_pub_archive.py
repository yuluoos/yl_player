import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
from tempfile import TemporaryDirectory
import unittest
from zipfile import ZipFile

from packages.yl_player_media_core.tool.apple_ffmpeg import swiftpm_archive
from tool.verify_pub_archive import ROOT, FRAMEWORK, MAC_BRIDGE, archive_files, required_files, verify


class PubArchiveTest(unittest.TestCase):
    listing = """Resolving dependencies...
Publishing yl_player 0.3.0-dev.8 to https://pub.dev:
├── LICENSE (1 KB)
├── example
│   ├── README.md (<1 KB)
│   └── lib
│       └── main.dart (6 KB)
├── lib
│   └── yl_player.dart (2 KB)
└── pubspec.yaml (<1 KB)

Total compressed archive size: 137 KB.
Package has 0 warnings.
"""

    def test_release_requires_direct_runtime_constraints_before_packaging(self):
        with TemporaryDirectory() as directory:
            tree = Path(directory)
            subprocess.run(["git", "init", "-q"], cwd=tree, check=True)
            (tree / "tool").mkdir()
            shutil.copy(ROOT / "tool/check_publication.sh", tree / "tool")
            for manifest in (ROOT / "packages").glob("yl_player*/pubspec.yaml"):
                dest = tree / "packages" / manifest.parent.name
                dest.mkdir(parents=True)
                for file in ("pubspec.yaml", "LICENSE", "CHANGELOG.md", "README.md"):
                    shutil.copy(manifest.parent / file, dest)
                if (manifest.parent / "example/pubspec.yaml").exists():
                    (dest / "example").mkdir()
                    shutil.copy(manifest.parent / "example/pubspec.yaml", dest / "example")
            for package, dep, change in (
                ("yl_player_apple", "yl_player_media_core", "old"),
                ("yl_player_media_delivery", "yl_player_media_core", "old"),
                ("yl_player_media_delivery", "yl_player_platform_interface", "dev"),
                ("yl_player_cast_player_adapter", "yl_player", "old"),
                ("yl_player_cast_player_adapter", "yl_player_cast", "dev"),
                ("yl_player", "yl_player_android", "dev"),
            ):
                with self.subTest(package=package, dependency=dep):
                    path = tree / "packages" / package / "pubspec.yaml"
                    original = path.read_text()
                    line = next(s for s in original.splitlines() if s.startswith(f"  {dep}:"))
                    changed = original.replace(line, f"  {dep}: ^0.0.1" if change == "old" else "")
                    if change == "dev":
                        changed = changed.replace("dev_dependencies:", f"dev_dependencies:\n{line}")
                    path.write_text(changed)
                    result = subprocess.run(["sh", "tool/check_publication.sh", "--archives-only"],
                                            cwd=tree, capture_output=True, text=True, timeout=15)
                    path.write_text(original)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(f"{package} must constrain {dep} ", result.stderr)

    def test_example_is_available_without_workspace(self):
        files = archive_files("yl_player", self.listing)
        self.assertEqual(len(files), 5)
        self.assertIn("example/lib/main.dart", files)
        self.assertIn("example/README.md", files)
        files = required_files("yl_player")
        verify("yl_player", files)
        for path in ("example/lib/main.dart", "example/README.md"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, path):
                verify("yl_player", files - {path})

    def test_rejects_test_hosts_and_fixtures(self):
        files = archive_files("yl_player", self.listing)
        for path in ("test/fixtures/drm_tls/server.key", "example/pubspec.yaml",
                     "example/integration_test/playback.dart", "test/network_test.dart"):
            with self.subTest(path=path), self.assertRaisesRegex(ValueError, "unexpected"):
                verify("yl_player", files | {path})

    def test_key_check_applies_to_other_packages(self):
        with self.assertRaisesRegex(ValueError, "unexpected"):
            verify("yl_player_cast", {"pubspec.yaml", "LICENSE", "nested/server.KEY"})

    def test_rejects_wrong_package_truncation_and_invalid_indentation(self):
        for output in (self.listing.replace("Publishing yl_player ", "Publishing yl_player_ios "),
                       self.listing.split("Total compressed")[0],
                       self.listing.replace("├── example", "        ├── example")):
            with self.subTest(output=output), self.assertRaises(ValueError):
                archive_files("yl_player", output)

    def test_pub_must_not_expand_mac_framework_versions(self):
        name = "yl_player_media_core"
        files = required_files(name)
        verify(name, files)
        for version in ("Current", "A"):
            extra = f"{MAC_BRIDGE}/Versions/{version}/YlFFmpegBridge"
            with self.subTest(version=version), self.assertRaisesRegex(ValueError, "unexpected"):
                verify(name, files | {extra})

    def test_swiftpm_rejects_flattened_links_and_changed_bytes(self):
        files = json.loads((swiftpm_archive.HERE / "bridge-artifact.lock").read_text())["files"]
        expected = list(swiftpm_archive.entries(swiftpm_archive.FRAMEWORK, files))
        swiftpm_archive.verify(swiftpm_archive.ARCHIVE, expected)
        with TemporaryDirectory() as directory:
            archive = Path(directory) / "broken.zip"
            info, data = next(pair for pair in expected if pair[0].filename.endswith("/Versions/Current"))
            with ZipFile(archive, "w") as bundle:
                bundle.writestr(info.filename, data)  # Regular file with the link's text.
            with self.assertRaisesRegex(ValueError, "mismatch"):
                swiftpm_archive.verify(archive, [(info, data)])
            info, data = expected[0]
            with ZipFile(archive, "w") as bundle:
                bundle.writestr(info, bytes(len(data)))
            with self.assertRaisesRegex(ValueError, "mismatch"):
                swiftpm_archive.verify(archive, [(info, data)])

    def test_cocoapods_restores_versioned_framework_on_repeated_builds(self):
        core = swiftpm_archive.HERE.parents[1]
        spec = (core / "darwin/yl_player_media_core.podspec").read_text()
        script = spec.split("<<-'SCRIPT'\n", 1)[1].split("\nSCRIPT\n", 1)[0]
        source = core / MAC_BRIDGE
        with TemporaryDirectory() as directory:
            staged = Path(directory) / "yl_player_media_core" / source.name
            shutil.copytree(source, staged, ignore=shutil.ignore_patterns("Versions"))
            self.assertFalse((staged / "YlFFmpegBridge").is_symlink())
            for _ in range(2):
                subprocess.run(["sh", "-c", script], check=True,
                               env={**os.environ, "PODS_XCFRAMEWORKS_BUILD_DIR": directory})
                for entry in source.rglob("*"):
                    target = staged / entry.relative_to(source)
                    if entry.is_symlink():
                        self.assertEqual(os.readlink(entry), os.readlink(target))
                    elif entry.is_file():
                        self.assertEqual(entry.read_bytes(), target.read_bytes())
            if sys.platform == "darwin":
                subprocess.run(["codesign", "--force", "--sign", "-", "--timestamp=none", staged],
                               check=True)
                subprocess.run(["codesign", "--verify", "--strict", "--deep", staged], check=True)

    def test_native_requirements_cannot_be_satisfied_by_another_directory(self):
        for package, paths in {
            "yl_player": ("lib/src/subtitles/text_subtitle_runtime.dart",),
            "yl_player_platform_interface": ("lib/testing.dart", "lib/src/model/failure.dart"),
            "yl_player_cast": (
                "android/build.gradle.kts", "android/src/main/AndroidManifest.xml",
                "android/src/main/kotlin/dev/ylplayer/cast/YlPlayerCastPlugin.kt",
            ),
            "yl_player_cast_player_adapter": ("lib/yl_player_cast_player_adapter.dart",),
            "yl_player_apple": (
                "darwin/yl_player_apple.podspec", "darwin/yl_player_apple/Package.swift",
                "darwin/yl_player_apple/Sources/yl_player_apple/YlPlayerApplePlugin.swift",
                "THIRD_PARTY_NOTICES.md", "LICENSES/Opus-BSD.txt",
            ),
            "yl_player_media_delivery": (
                "darwin/yl_player_media_delivery.podspec", "darwin/yl_player_media_delivery/Package.swift",
                "darwin/yl_player_media_delivery/Sources/yl_player_media_delivery/YlMediaDeliveryEngine.swift",
            ),
            "yl_player_source_resolver": (
                "hook/build.dart", "lib/src/native_runtime.dart",
                "src/yl_script_runtime.c", "src/yl_script_runtime.h",
                "src/cryptojs/crypto_js.inc", "src/cryptojs/LICENSE",
                "src/quickjs/quickjs.c", "src/quickjs/libunicode-table.h",
                "src/quickjs/LICENSE",
            ),
            "yl_player_android": (
                "android/src/main/kotlin/dev/ylplayer/yl_player_android/YlPlayerAndroidPlugin.kt",
                "android/src/main/java/androidx/media3/exoplayer/dash/manifest/YlSegmentClockAccess.java",
                "android/src/main/jniLibs/x86_64/libyl_player_ffmpeg.so",
                "android/src/main/cpp/yl_player_ffmpeg.cpp",
                "android/consumer-rules.pro", "LICENSES/FFmpeg-NOTICE.txt",
            ),
            "yl_player_media_core": (
                "darwin/yl_player_media_core/Sources/yl_player_media_core/RTMP/YlRtmpProtocol.swift",
                "LICENSES/dav1d-BSD.txt",
                f"{FRAMEWORK}.zip", f"{MAC_BRIDGE}/YlFFmpegBridge",
                f"{MAC_BRIDGE}/Resources/Info.plist", f"{MAC_BRIDGE}/Modules/module.modulemap",
                "darwin/yl_player_media_core/Frameworks/YlFFmpegBridge.xcframework/"
                "ios-arm64_x86_64-simulator/YlFFmpegBridge.framework/YlFFmpegBridge",
            ),
        }.items():
            files = required_files(package)
            for path in (*paths, f"lib/{package}.dart", "README.md", "CHANGELOG.md"):
                moved = (files - {path}) | {"other/" + path.split("/")[-1]}
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, "missing"):
                    verify(package, moved)
