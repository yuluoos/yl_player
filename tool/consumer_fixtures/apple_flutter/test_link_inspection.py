import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[3]
os.environ.setdefault("YL_REPO_ROOT", str(ROOT))
os.environ.setdefault("YL_FLUTTER", "unused-for-unit-tests")
sys.path.insert(0, str(Path(__file__).resolve().parent))

import consumers
from consumers import (ios_release_frameworks, require_architectures, require_ios_device,
                       require_minimum_os, require_symbols)


class LinkInspectionTests(unittest.TestCase):
    def test_ios_links_simulator_and_device_for_both_managers(self):
        devices = '{"devices":{"runtime":[{"name":"iPhone","udid":"test","isAvailable":true}]}}'
        with tempfile.TemporaryDirectory() as tmp, patch.object(consumers, "LOGS", Path(tmp)), \
                patch.object(consumers, "bootstrap", return_value=Path(tmp)), \
                patch.object(consumers, "run", return_value=devices) as run, \
                patch.object(consumers, "verify_graph"), patch.object(consumers, "verify_product") as verify, \
                patch.dict(os.environ, {"YL_IOS_SIMULATOR": "test"}):
            os.environ.pop("YL_APPLE_TEST_DIAGNOSTICS", None)
            for manager in ("swiftpm", "cocoapods"):
                run.reset_mock()
                verify.reset_mock()
                consumers.check("ios", manager, link=True)
                commands = [call.args[0] for call in run.call_args_list if "build" in call.args[0]]
                self.assertEqual(len(commands), 2)
                self.assertIn("platform=iOS Simulator,id=test", commands[0])
                self.assertIn("generic/platform=iOS", commands[1])
                self.assertIn("CODE_SIGNING_ALLOWED=NO", commands[1])
                self.assertEqual([cmd[cmd.index("-configuration") + 1] for cmd in commands],
                                 ["Debug", "Release"])
                self.assertEqual([call.kwargs["configuration"] for call in verify.call_args_list],
                                 ["Debug", "Release"])

    def test_arm64_is_not_sufficient_for_device_release(self):
        for platform in ("2", "IOS"):
            require_ios_device("arm64", f"  platform {platform}\n", "App")
        for arches, loads in [("arm64", "platform 7"), ("arm64", "platform IOSSIMULATOR"),
                              ("arm64", ""), ("arm64", "platform 2\nplatform 7"),
                              ("arm64 x86_64", "platform 2")]:
            with self.subTest(arches=arches, loads=loads), self.assertRaises(RuntimeError):
                require_ios_device(arches, loads, "App")

    def test_device_checks_include_flutter_and_generated_frameworks(self):
        info = {"CFBundleSupportedPlatforms": ["iPhoneOS"], "MinimumOSVersion": "15.0"}
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp)
            binaries = []
            for name in ("App", "Flutter", "Generated_PackageProduct"):
                binary = app / "Frameworks" / f"{name}.framework" / name
                binary.parent.mkdir(parents=True)
                binary.touch()
                binaries.append(binary)
            self.assertEqual(ios_release_frameworks(app, info), binaries)
            with self.assertRaisesRegex(RuntimeError, "device application"):
                ios_release_frameworks(app, dict(info, CFBundleSupportedPlatforms=["iPhoneSimulator"]))
            for artifact in (app / "Runner.debug.dylib", binaries[0].parent / "flutter_assets/kernel_blob.bin"):
                artifact.parent.mkdir(exist_ok=True)
                artifact.touch()
                with self.assertRaisesRegex(RuntimeError, "Debug artifacts"):
                    ios_release_frameworks(app, info)
                artifact.unlink()
            binaries[0].unlink()
            with self.assertRaisesRegex(RuntimeError, "application binary"):
                ios_release_frameworks(app, info)

    def test_requires_every_requested_architecture(self):
        require_architectures("arm64 x86_64\n", {"arm64", "x86_64"}, "consumer")

        with self.assertRaisesRegex(RuntimeError, "consumer is missing architectures: x86_64"):
            require_architectures("arm64\n", {"arm64", "x86_64"}, "consumer")

    def test_requires_public_plugin_and_concrete_bridge_symbols(self):
        symbols = """000 T type metadata accessor for yl_player_apple.YlPlayerApplePlugin
000 T _ylf_build_configuration
"""
        require_symbols(symbols, "consumer")

        with self.assertRaisesRegex(RuntimeError, "YlPlayerApplePlugin"):
            require_symbols("000 T _ylf_build_configuration\n", "consumer")
        with self.assertRaisesRegex(RuntimeError, "_ylf_build_configuration"):
            require_symbols("000 T type metadata accessor for yl_player_apple.YlPlayerApplePlugin\n", "consumer")

    def test_requires_every_minos_record_to_match_the_floor(self):
        load_commands = """Load command 8
      cmd LC_BUILD_VERSION
 platform MACOS
    minos 12.0
      sdk 26.5
Load command 8
      cmd LC_BUILD_VERSION
 platform MACOS
    minos 12.0
      sdk 26.5
"""
        require_minimum_os(load_commands, "12.0", "consumer")

        with self.assertRaisesRegex(RuntimeError, "minimum OS values"):
            require_minimum_os(load_commands.replace("12.0", "13.0", 1), "12.0", "consumer")


if __name__ == "__main__":
    unittest.main(verbosity=2)
