"""Read timestamps and numeric diagnostics only from the test app, never its pixels."""
import os, re, sys, json, shlex, subprocess, time, threading
from pathlib import Path
from contextlib import ExitStack
from http.server import ThreadingHTTPServer
sys.path[:0] = [os.environ['provision'], os.environ['media']]
from license_relay import Local, Forward, PORT
from media import Video
root = Path(__file__).resolve().parent
pkg = 'dev.ylplayer.acceptance.pixelwv'
def adb(*args):
    return subprocess.check_output(['adb',*map(str,args)],timeout=55).decode().strip()
def shell(cmd): return adb('shell',cmd)
def app(): return shell('pm list packages '+pkg)
def rows(pid, tag):
    return adb('logcat','-d','--pid='+pid,'-v','raw',tag+':I','*:S').splitlines()
def events(pid):
    result=[]
    for line in rows(pid,'flutter'):
        if 'YL_WVT=' not in line: continue
        line=line.split('YL_WVT=',1)[1]
        if '://' in line or len(line)>1500: continue
        result.append(json.loads(line))
    return result
def collect(mode, peer, relay):
    assert 'Status: ok' in shell('am start -W -n '+pkg+'/.MainActivity --es profile '+mode)
    pid=shell('pidof '+pkg)
    assert pid.isdigit()
    script = r"""
pkg=dev.ylplayer.acceptance.pixelwv
sleep 0.5
i=0
done_count=0
while [ "$i" -lt 135 ]; do
    dumpsys SurfaceFlinger --list | grep -F "$pkg" | grep 'MainActivity' | sed -n 's/.*RequestedLayerState{\([^}]*#[0-9]*\).*/\1/p' | while IFS= read -r n; do
        case "$n" in
            "$pkg"*|*"(BLAST)"*) echo "LAYER $n"; dumpsys SurfaceFlinger --latency "$n";;
        esac
    done
    if [ "$i" = 17 ] || [ "$i" = 25 ]; then
        echo SIGNAL
        dumpsys SurfaceFlinger | grep -F -A 14 "$pkg" | grep -iE 'BT2020|BT.2020|ST2084|BT.2020|0x09c60000' | grep -Eio '(BT\.?2020[_a-z0-9-]*|ST2084|0x09c60000)' | sort -u
    fi
    if logcat --pid=PID -d -v raw flutter:I '*:S' | grep 'YL_WVT=' | grep -qE '"passed":|"command":'; then done_count=$((done_count+1)); [ "$done_count" -gt 8 ] && break; fi
    i=$((i+1))
    sleep 0.12
done
"""
    lines=subprocess.check_output(['adb','shell','sh','-s'],input=script.replace('PID',pid).encode(),timeout=75).decode().splitlines()
    layers={}
    signal=set()
    name=None
    for line in lines:
        if line.startswith('LAYER '):
            name=line[6:]
            layers.setdefault(name,[]).append([])
        elif line=='SIGNAL': name=None
        elif name is None:
            if re.fullmatch(r'(?i)BT\.?2020[_a-z0-9-]*|ST2084|0x09c60000',line):
                signal.add(line)
        elif re.fullmatch(r'\s*\d+\s+\d+\s+\d+\s*',line) and line.split()[1] not in ('0','9223372036854775807'):
            layers[name][-1].append(list(map(int,line.split())))
    def samples(tag):
        return [list(map(int,s.split(','))) for s in rows(pid,tag) if re.fullmatch(r'-?\d+(,-?\d+){2,4}',s)]
    data={}
    for i,(n,batches) in enumerate(layers.items()):
        key=('window' if n.startswith(pkg) else 'surface')+str(i)
        data[key]=sorted({tuple(r) for batch in batches for r in batch},key=lambda r:r[1])
    return dict(case=mode,events=events(pid),ticks=samples('YL_TICK'),output=samples('YL_RELEASE'),
                layers=data,signal=sorted(signal),connections=relay.count,requests=peer.requests)
def run():
    name,mode,label=sys.argv[1:]
    assert mode in ('sync','watch')
    path=root/(label+'.json')
    assert not path.exists()
    assert shell('getprop ro.product.device')=='raven' and not app()
    assert 'showing=false' in shell('dumpsys window policy'), 'locked'
    with ExitStack() as stack:
        server=stack.enter_context(Local(('127.0.0.1',PORT),Forward))
        peer=stack.enter_context(ThreadingHTTPServer(('127.0.0.1',48932),Video))
        peer.media={'/'+f:(root/f).read_bytes() for f in ('pq.mpd','pq.mp4')}
        peer.requests=[]
        for listener in (server,peer):
            threading.Thread(target=listener.serve_forever,daemon=True).start()
            stack.callback(listener.shutdown)
            key='tcp:'+str(listener.server_address[1])
            adb('reverse','--no-rebind',key,key)
            stack.callback(adb,'reverse','--remove',key)
        assert 'Success' in adb('install','-t',root/(name+'.apk'))
        stack.callback(adb,'uninstall',pkg)
        result=collect(mode,peer,server)
        path.write_text(json.dumps(result,separators=(',',':')))
        print(label,[(r.get('step'),r.get('pos'),r.get('decoder'),r.get('error')) for r in result['events'] if 'step' in r],result['connections'],len(result['requests']))
        print({k:len(v) for k,v in result['layers'].items()},len(result['output']),len(result['ticks']),result['signal'])
    assert not app() and not any('tcp:'+str(port) in adb('reverse','--list') for port in (PORT,48932))
    print('Package and relays removed')
if __name__=='__main__': run()
