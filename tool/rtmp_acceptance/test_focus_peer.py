"""Exercise the focus marker protocol without a connected device."""

import io
import subprocess
import sys
import unittest
from unittest import mock

import focus_peer


class FocusPeerTests(unittest.TestCase):
    token = "ad" * 16
    marker = f"YL_AUDIO_FOCUS_PEER port=12345 token={token}\n"

    def setUp(self):
        self.output = io.StringIO()
        for patch in (
            mock.patch.object(sys, "argv", ["focus_peer", "--device", "test-device", "--count", "2"]),
            mock.patch.object(sys, "stdout", self.output),
            mock.patch.object(sys, "stderr", self.output),
        ):
            patch.start()
            self.addCleanup(patch.stop)
        runner = mock.patch.object(subprocess, "run")
        self.run_peer = runner.start()
        self.addCleanup(runner.stop)
        self.run_peer.return_value = subprocess.CompletedProcess([], 0, "OK (1 test)")

    def feed(self, lines):
        with mock.patch.object(sys, "stdin", io.StringIO(lines)):
            focus_peer.main()

    def test_each_marker_runs_a_peer_without_logging_the_token(self):
        self.feed(self.marker + "playback\n" + self.marker)
        self.assertEqual(self.run_peer.call_count, 2)
        self.assertIn("test-device", self.run_peer.call_args.args[0])
        self.assertEqual(self.run_peer.call_args.kwargs["stdin"], subprocess.DEVNULL)
        self.assertIn("playback", self.output.getvalue())
        self.assertNotIn(self.token, self.output.getvalue())

    def test_missing_extra_and_invalid_markers_fail(self):
        for text in [self.marker, self.marker * 3, self.marker.replace("12345", "65536")]:
            with self.subTest(text_length=len(text)), self.assertRaises(SystemExit):
                self.feed(text)
        self.assertEqual(self.run_peer.call_count, 3)
        self.assertNotIn(self.token, self.output.getvalue())

    def test_instrumentation_failure_with_zero_exit_is_still_a_failure(self):
        self.run_peer.return_value = subprocess.CompletedProcess([], 0, "FAILURES " + self.token)
        with self.assertRaises(SystemExit):
            self.feed(self.marker)
        self.assertNotIn(self.token, self.output.getvalue())
