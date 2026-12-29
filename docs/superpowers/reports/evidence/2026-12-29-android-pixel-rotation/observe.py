"""Pixel DRM failure probe. No raw logs, request bodies or license responses are saved."""
import json
import os
import re
import sys
import threading
import time
from contextlib import ExitStack
from http.server import BaseHTTPRequestHandler
from pathlib import Path

mode, label = sys.argv[1:]
assert mode in ('rotate', 'local', 'entitlement')
sys.argv = sys.argv[:1]
sys.path[:0] = [os.environ['new'], os.environ['e'], os.environ['ef']]
from probe import inspect, adb, check, shell, installed, pkg, media
from license_relay import Local, Forward, PORT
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


class Denial(BaseHTTPRequestHandler):
    def log_message(self,*args):
        pass

    def do_POST(self):
        self.server.marked = (self.path == '/YLROTlicense?token=YLROTprivate' and
                              self.headers.get('Authorization') == 'Bearer YLROTlicauth')
        amount=int(self.headers.get('Content-Length','0'))
        assert self.server.marked and 0 < amount <= 1024*1024
        while amount:
            data=self.rfile.read(min(amount,4096))
            if not data:
                return
            amount-=len(data)
        self.server.denials+=1
        body=b'YLROTresponse'
        self.send_response(403,'YLROTstatus')
        self.send_header('X-Trace','YLROTserver')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Relay(Forward):
    def handle(self):
        # Only the original Media3 stream ever contacts Google. The second
        # handshake stays local without reading the client data.
        with self.server.gate:
            initial = mode == 'rotate' and not self.server.started
            self.server.started=True
            if not initial:
                self.server.blocked+=1
        if initial:
            super().handle()
        else:
            time.sleep(15)


def run():
    path=root/(label+'.json')
    assert not path.exists()
    check()
    assert installed() == 'package:' + pkg
    with ExitStack() as stack:
        server=stack.enter_context(Local(('127.0.0.1',PORT),Denial if mode=='local' else Relay))
        server.gate=threading.Lock()
        server.marked=server.started=False
        server.blocked=server.denials=0
        peer=stack.enter_context(media.serve(Path(os.environ['b'])/'public'))
        stats=prepare(peer,root,mode)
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
        result=dict(records=rows,diagnostics=diagnostics,logs=audit(pid),media=stats,upstream=server.count,
                    blocked=server.blocked,markedLicense=server.marked,denials=server.denials)
        assert not any('YLROT' in str(x) or '://' in str(x) for x in rows)
        path.write_text(json.dumps(result,indent=2)+'\n')
        print(label,{k:v for k,v in result.items() if k!='records'},flush=True)
        print([r for r in rows if 'event' in r or 'command' in r or r.get('step') in ('playing','end','failed')],flush=True)
        assert rows[-1]['passed']


if __name__=='__main__':
    run()
