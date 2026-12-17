"""Read expanded Flutter test output and run one Android focus peer per marker."""

import argparse
import re
import subprocess
import sys


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--device", required=True)
    parser.add_argument("--package", default="dev.ylplayer.yl_player_android.test")
    parser.add_argument("--count", type=int, default=5)
    args = parser.parse_args()
    if not re.fullmatch(r"[\w.]+", args.package) or args.count < 1:
        parser.error("Expected an Android package and a positive peer count")
    completed = 0
    for line in sys.stdin:
        if "YL_AUDIO_FOCUS_PEER" not in line:
            print(line, end="", flush=True)
            continue
        match = re.fullmatch(r"YL_AUDIO_FOCUS_PEER port=(\d{1,5}) token=([0-9a-f]{32})", line.strip())
        if not match or not 0 < int(match[1]) < 65536 or completed >= args.count:
            sys.exit("Invalid or unexpected focus peer marker")
        # Consume the one-time token without echoing it to the test log.
        try:
            peer = subprocess.run([
                "adb", "-s", args.device, "shell", "am", "instrument", "-w",
                "-e", "focusPort", match[1], "-e", "focusToken", match[2],
                "-e", "class", "dev.ylplayer.yl_player_android.YlAudioFocusPeerInstrumentedTest",
                f"{args.package}/androidx.test.runner.AndroidJUnitRunner",
            ], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT, text=True, timeout=90)
        except subprocess.TimeoutExpired:
            sys.exit("Focus instrumentation timed out")
        if peer.returncode or "OK (1 test)" not in peer.stdout:
            print(peer.stdout.replace(match[2], "[redacted]"), file=sys.stderr)
            sys.exit("Focus instrumentation failed")
        completed += 1
        print(f"YL_FOCUS_PEER_PASSED={completed}", flush=True)
    if completed != args.count:
        sys.exit(f"Expected {args.count} focus peers, completed {completed}")


if __name__ == "__main__":
    main()
