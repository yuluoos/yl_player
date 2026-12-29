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

mode = sys.argv[1]
assert mode in ('local','budget','invalid')
label = mode
status = {'local':502, 'budget':504, 'invalid':200}[mode]
sys.argv = sys.argv[:1]
sys.path[:0] = [os.environ['new'], os.environ['e'], os.environ['ef']]
from probe import inspect, adb, check, shell, installed, pkg, media
from license_relay import Local, PORT
sys.path.insert(0,os.environ['out'])
from fixtures import prepare
root = Path(__file__).resolve().parent


def audit(pid):
    text = adb('logcat','-b','all','-d','--pid='+pid,'-v','tag','*:V')
    patterns = {
        'markers':r'YLROT',
        'credentials':r'authorization\s*[:=]|bearer\s+|cookie\s*[:=]|signedRequest|video_id=',
        'origin':r'127\.0\.0\.1|proxy\.uat|widevine-test-content|storage\.googleapis|tears_h264|llama_h264|v-0144p',
        'buffer':r'(?:\b[0-9a-z+/=_-]{96,}\b|(?:-?\d{1,3},\s*){24})',
        'wire':r'AndroidDrmLicense(Request|Reply)\((?!<redacted>)|AndroidSourceMessage\((?!<redacted>)',
        'exception':r'\b[\w$.]+(?:Exception|Throwable)(?::|\b)',
        'stack':r'\bat [\w.$]+\([\w.]+:\d+\)|caused by:',
    }
    lines=text.splitlines()
    own=[s for s in lines if re.match(r'^[A-Z]/(YlPlayer|flutter)\s*:',s)]
    def stats(rows):
        return dict(lines=len(rows),**{name:sum(bool(re.search(exp,s,re.I)) for s in rows) for name,exp in patterns.items()})
    exo=[s for s in lines if re.match(r'^[A-Z]/ExoPlayerImplInternal\s*:',s)]
    bridge=[s.split(':',1)[1].strip() for s in lines if re.match(r'^[A-Z]/YlMedia3\s*:',s)]
    safe={'Decoder diagnostic','Playback engine diagnostic','Media3 diagnostic'}
    return dict(bridge=len(bridge),playback=bridge.count('Playback engine diagnostic'),unknown=sum(line not in safe for line in bridge),all=stats(lines),player=stats(own),exo=stats(exo),start='YL_WVT=' in text and '"case"' in text,
                end='"passed":true' in text,diagnosticLines=text.count('diagnosticId='))


class Failure(BaseHTTPRequestHandler):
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
        self.server.posts+=1
        body=b'YLROTresponse'
        self.send_response(status,'YLROTstatus')
        self.send_header('X-Trace','YLROTserver')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)



def hls(peer):
    from hashlib import sha256
    sample = (root/'first.ts').read_bytes()
    stats = dict(marked=0,query=0,segments=0,errors=[],ts=sha256(sample).hexdigest())
    playlist = (b'#EXTM3U\n#EXT-X-TARGETDURATION:8\n#EXT-X-PLAYLIST-TYPE:VOD\n'
                b'#EXTINF:8,\nYLROTfirst.ts\n#EXTINF:8,\nYLROTfail.ts?token=YLROTsecond\n#EXT-X-ENDLIST\n')
    class Segments(BaseHTTPRequestHandler):
        def log_message(self,*args):
            pass

        def do_GET(self):
            if (self.headers.get('Authorization') == 'Bearer YLROTauth' and
                self.headers.get('Cookie') == 'probe=YLROTcookie' and
                self.headers.get('X-Trace') == 'YLROTheader'):
                stats['marked'] += 1
            if self.path == '/YLROTplay.m3u8?ticket=YLROTquery':
                stats['query'] += 1
                body = playlist if mode=='budget' else b'#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=YLROTbadvalue\nYLROTfile.m3u8\n'
                return self.reply(200,'application/vnd.apple.mpegurl',body)
            if self.path == '/YLROTfirst.ts':
                stats['segments'] += 1
                return self.reply(200,'video/mp2t',sample)
            if self.path == '/YLROTfail.ts?token=YLROTsecond':
                if not stats['errors']:
                    time.sleep(3)
                stats['errors'].append(round(time.monotonic()*1000))
                return self.reply(504,'text/plain',b'YLROTerrorbody')
            self.reply(404,'text/plain',b'YLROTmissing')

        def reply(self, code, typ, body):
            self.send_response(code,'YLROTstatus')
            self.send_header('Content-Type',typ)
            self.send_header('Content-Length',str(len(body)))
            self.send_header('X-Trace','YLROTresponse')
            self.end_headers()
            self.wfile.write(body)
    peer.RequestHandlerClass = Segments
    return stats


def run():
    path=root/(label+'.json')
    assert not path.exists()
    check()
    assert installed() == 'package:' + pkg
    with ExitStack() as stack:
        server=stack.enter_context(Local(('127.0.0.1',PORT),Failure))
        server.marked=False
        server.posts=0
        peer=stack.enter_context(media.serve(Path(os.environ['b'])/'public'))
        stats=prepare(peer,root,mode) if mode=='local' else hls(peer)
        for listener in ((server,peer) if mode=='local' else (peer,)):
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
        result=dict(records=rows,diagnostics=diagnostics,logs=audit(pid),media=stats,status=status,
                    markedLicense=server.marked,posts=server.posts)
        assert not any('YLROT' in str(x) or '://' in str(x) for x in rows)
        assert rows and 'passed' in rows[-1]
        path.write_text(json.dumps(result,indent=2)+'\n')
        print(label,{k:v for k,v in result.items() if k!='records'},flush=True)
        print([r for r in rows if 'retry' in r or 'event' in r or 'command' in r or r.get('step') in ('ready','terminal','failed')],flush=True)
        assert rows[-1]['passed']


if __name__=='__main__':
    run()
