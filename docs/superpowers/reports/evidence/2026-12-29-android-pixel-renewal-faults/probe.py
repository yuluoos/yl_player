"""Run one authorized Pixel workload. Collect only test observations and sanitized counters."""
from pathlib import Path
import os, sys, json, re, time, threading, subprocess
from contextlib import ExitStack
sys.path[:0]=[os.environ['e'], os.environ['ef']]
from license_relay import Local, Forward, PORT
args=sys.argv[1:]
sys.argv=sys.argv[:1]
from prun import records, adb, shell, pkg, check, installed
import media
root=Path(__file__).resolve().parent
def inspect(pid):
    logs=adb('logcat','-d','--pid='+pid,'-v','raw','-s','flutter:I','YlPlayer:V','ExoPlayerImplInternal:E')
    rows=records(logs)
    safe=re.findall(r'diagnosticId=([a-f0-9-]{36}) type=[A-Za-z0-9_$]+ httpStatus=(?:none|\d+) code=([a-z0-9._]+) ',logs)
    findings={kind:len(re.findall(pattern,logs,re.I)) for kind,pattern in {
        'uri':r'https?://|proxy\.uat|127\.0\.0\.1|video_id=|tears_h264',
        'credential':r'authorization:|bearer |license-sentinel|signedRequest|cookie:',
        'payload':r'\b[a-z0-9+/=_-]{96,}\b',
    }.items()}
    return rows, safe, findings

def run(mode,label):
    check()
    assert mode in ('stall','home','cross','late','stop','shaka')
    assert installed()=='package:'+pkg
    f=root/(label+'-'+mode+'.json')
    assert not f.exists()
    class Relay(Forward):
        def handle(self):
            if (mode=='stall' and self.server.count) or (mode=='stop' and self.server.count>=9):
                self.server.blocked+=1
                time.sleep(16)
                return
            if mode=='shaka':
                from shaka import once
                return once(self)
            super().handle()
    with ExitStack() as stack:
        server=Local(('127.0.0.1',PORT),Relay)
        server.blocked=0
        peer=media.serve(Path(os.environ['b'])/'public')
        manifest=None
        if mode=='shaka':
            from shaka import setup
            manifest=setup(peer,root,Path(os.environ['b'])/'public')
        if mode in ('cross','late'):
            from period import split
            manifest=split(peer,24 if mode=='late' else 12)
        for listener in [server,peer]:
            stack.enter_context(listener)
            threading.Thread(target=listener.serve_forever,daemon=True).start()
            stack.callback(listener.shutdown)
            key='tcp:'+str(listener.server_address[1])
            adb('reverse','--no-rebind',key,key)
            stack.callback(adb,'reverse','--remove',key)
        stack.callback(shell,'am','force-stop',pkg)
        assert 'Status: ok' in shell('am','start','-W','-S','-n',pkg+'/.MainActivity','--es','profile','shaka' if mode=='shaka' else 'renew')
        pid=shell('pidof',pkg)
        assert pid.isdigit()
        end=time.monotonic()+75
        prev=0
        background=[]
        while time.monotonic()<end:
            time.sleep(.6)
            rows, safe, findings=inspect(pid)
            for row in rows[prev:]:
                if 'timing' not in row and row.get('step')!='observe':print(row,flush=True)
            prev=len(rows)
            f.write_text(json.dumps(dict(records=rows,manifest=manifest,later=getattr(peer,'later',[]),diagnostics=safe,findings=findings,upstream=server.count,blocked=server.blocked,background=background),indent=2)+'\n')
            if rows and 'passed' in rows[-1]:break
            if not shell('pidof '+pkg+' || true'):break
            if mode=='home' and not background and any(r.get('step')=='playing' for r in rows):
                shell('input','keyevent','KEYCODE_HOME')
                time.sleep(3)
                stopped='mState=STOPPED' in shell('dumpsys activity activities | grep -A 66 "Hist.*'+pkg+'" |head -67 |grep mState= |head -1 || true')
                res=shell('am','start','-W','-n',pkg+'/.MainActivity','--es','profile','shaka' if mode=='shaka' else 'renew')
                background.append(dict(at=rows[-1]['ms'],stopped=stopped,resumed='Status: ok' in res,sameProcess=shell('pidof',pkg)==pid))
                print(background,flush=True)
        print('diagnostics',safe,'findings',findings,'upstream',server.count,'blocked',server.blocked,flush=True)
if __name__=='__main__':run(*args)
