"""Pixel DRM entitlement probe. No raw logs, request bodies or license responses are saved."""
import json
import os
import re
import sys
import threading
import time
from contextlib import ExitStack
from pathlib import Path

mode, label = sys.argv[1:]
assert mode == 'entitlement'
sys.argv = sys.argv[:1]
sys.path[:0] = [os.environ['new'], os.environ['e'], os.environ['ef']]
from probe import inspect, adb, check, shell, installed, pkg, media
from license_relay import Local, Forward, PORT
sys.path.insert(0, os.environ['z'])
from fixtures import prepare
root = Path(__file__).resolve().parent


def audit(pid):
    text = adb('logcat','-b','all','-d','--pid='+pid,'-v','tag','*:V')
    patterns = {
        'markers':r'YLROT',
        'credentials':r'authorization\s*[:=]|bearer\s+|cookie\s*[:=]|signedRequest|video_id=',
        'origin':r'127\.0\.0\.1:4893|proxy\.uat|widevine-test-content|storage\.googleapis|tears_h264|llama_h264|v-0144p',
        'buffer':r'(?:\b[0-9a-z+/=_-]{96,}\b|(?:-?\d{1,3},\s*){24})',
        'wire':r'AndroidDrmLicense(Request|Reply)\((?!<redacted>)|AndroidSourceMessage\((?!<redacted>)',
        'stack':r'\bat [\w.$]+\([\w.]+:\d+\)|caused by:',
    }
    lines=text.splitlines()
    own=[s for s in lines if re.match(r'^[A-Z]/(YlPlayer|flutter)\s*:',s)]
    def stats(rows):
        return dict(lines=len(rows),**{name:sum(bool(re.search(exp,s,re.I)) for s in rows) for name,exp in patterns.items()})
    exo=[s for s in lines if re.match(r'^[A-Z]/ExoPlayerImplInternal\s*:',s)]
    return dict(all=stats(lines),player=stats(own),exo=stats(exo),start='YL_WVT=' in text and '"case"' in text,
                end='"passed":true' in text,diagnosticLines=text.count('diagnosticId='))


def groups(files):
    # Check only public CENC grouping metadata. Persist counts, never IDs.
    init = files['/video/init.mp4']
    assert init.count(b'tenc') == 1
    start = init.index(b'tenc')
    assert init[start+10] == 1
    identifiers = [init[start+12:start+28]]
    samples = []
    for n in range(1, 8):
        part = files[f'/video/llama_h264_baseline_240p_800-{n}.m4s']
        if n <= 2:
            assert b'sgpd' not in part and b'sbgp' not in part
            continue
        assert part.count(b'sgpd') == part.count(b'sbgp') == 1
        i = part.index(b'sgpd')
        j = part.index(b'sbgp')
        assert part[i+4] == 1 and part[j+4] == 0
        assert part[i+8:i+12] == part[j+8:j+12] == b'seig'
        assert int.from_bytes(part[i-4:i], 'big') == 44
        assert int.from_bytes(part[i+12:i+16], 'big') == 20 and part[i+22] == 1
        assert int.from_bytes(part[i+16:i+20], 'big') == int.from_bytes(part[j+12:j+16], 'big') == 1
        assert int.from_bytes(part[j+20:j+24], 'big') == 65537
        samples.append(int.from_bytes(part[j+16:j+20], 'big'))
        identifiers.append(part[i+24:i+40])
    assert len(set(identifiers)) == 6 and samples == [72] * 5
    return dict(distinctKids=len(set(identifiers)), rotatedSamples=samples)


def run():
    path=root/(label+'.json')
    assert not path.exists()
    check()
    assert installed() == 'package:' + pkg
    with ExitStack() as stack:
        server=stack.enter_context(Local(('127.0.0.1',PORT),Forward))
        peer=stack.enter_context(media.serve(Path(os.environ['b'])/'public'))
        stats=prepare(peer,Path(os.environ['z']),mode)
        stats.update(groups(peer.media))
        for listener in (server,peer):
            threading.Thread(target=listener.serve_forever,daemon=True).start()
            stack.callback(listener.shutdown)
            key='tcp:'+str(listener.server_address[1])
            adb('reverse','--no-rebind',key,key)
            stack.callback(adb,'reverse','--remove',key)
        stack.callback(shell,'am','force-stop',pkg)
        assert 'Status: ok' in shell('am','start','-W','-S','-n',pkg+'/.MainActivity','--es','profile',mode)
        pid=shell('pidof',pkg)
        assert pid.isdigit()
        deadline=time.monotonic()+65
        while time.monotonic()<deadline:
            time.sleep(.8)
            rows,_,_=inspect(pid)
            if rows and 'passed' in rows[-1]:
                break
        time.sleep(1)
        rows,diagnostics,_=inspect(pid)
        trace = adb('logcat','-d','--pid='+pid,'-v','raw','-s','YlEnt:I')
        counters = [line for line in trace.splitlines()
                    if re.fullmatch(r'(?:clock|keys|request)(?: [0-9]+){2,3}', line)]
        result=dict(records=rows,diagnostics=diagnostics,logs=audit(pid),media=stats,upstream=server.count,
                    gets=len(peer.requests),counters=counters)
        assert not any('YLROT' in str(x) or '://' in str(x) for x in rows)
        path.write_text(json.dumps(result,indent=2)+'\n')
        print(label,{k:v for k,v in result.items() if k not in ('records','counters')},flush=True)
        print([r for r in rows if 'event' in r or 'command' in r or r.get('step') in ('playing','end','failed')],flush=True)
        assert rows[-1]['passed']


if __name__=='__main__':
    run()
