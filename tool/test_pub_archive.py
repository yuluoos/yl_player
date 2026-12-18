import unittest

from tool.verify_pub_archive import archive_files, required_files, verify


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

    def test_example_is_available_without_workspace(self):
        files = archive_files("yl_player", self.listing)
        verify("yl_player", files)
        self.assertEqual(len(files), 5)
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

    def test_native_requirements_cannot_be_satisfied_by_another_directory(self):
        for package, paths in {
            "yl_player_android": (
                "android/src/main/jniLibs/x86_64/libyl_player_ffmpeg.so",
                "android/src/main/cpp/yl_player_ffmpeg.cpp",
                "android/consumer-rules.pro", "LICENSES/FFmpeg-NOTICE.txt",
            ),
            "yl_player_media_core": (
                "LICENSES/dav1d-BSD.txt",
                "darwin/yl_player_media_core/Frameworks/YlFFmpegBridge.xcframework/"
                "ios-arm64_x86_64-simulator/YlFFmpegBridge.framework/YlFFmpegBridge",
            ),
        }.items():
            files = required_files(package)
            for path in paths:
                moved = (files - {path}) | {"other/" + path.split("/")[-1]}
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, "missing"):
                    verify(package, moved)
