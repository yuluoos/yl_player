"""Add only monotonic times and enumerated Media3 state changes to the prior probe."""
import json, os, re, sys
from pathlib import Path

root = Path(__file__).resolve().parent
label, = sys.argv[1:]
assert re.fullmatch('ahead[0-9]*', label)
sys.path[:0] = [os.environ['new'], os.environ['e'], os.environ['ef']]
import probe
probe.root = root
inspect = probe.inspect
trace = root / (label + '-clock.json')
assert not trace.exists()
def capture(pid):
    output = probe.adb('logcat', '-d', '--pid='+pid, '-v', 'raw', '-s', 'YlSwitch:I')
    lines = [line.split() for line in output.splitlines() if re.fullmatch(
        r'(?:(?:clock|state) [0-9]+ -?[0-9]+|claim [0-4]|play (?:true|false) -?[0-9]+|usable (?:true|false)|prepare) [0-9]+', line)]
    trace.write_text(json.dumps(lines, separators=(',', ':')) + '\n')
    return inspect(pid)
probe.inspect = capture
probe.run('cross', label)
import correlate
correlate.root = root
correlate.collect(label+'-cross')
