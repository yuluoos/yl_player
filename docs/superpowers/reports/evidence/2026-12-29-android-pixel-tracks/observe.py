"""Pixel DRM protected track and caption probe. No raw logs, request bodies or license responses are saved."""
import json
import os
import re
import sys
import threading
import time
from contextlib import ExitStack
from pathlib import Path

mode, label = sys.argv[1:]
assert mode in ('matrix','watch','tracks','captions')
sys.argv = sys.argv[:1]
sys.path[:0] = [os.environ['new'], os.environ['e'], os.environ['ef']]
from probe import inspect, adb, check, shell, installed, pkg, media
from license_relay import Local, Forward, PORT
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


def prepare(peer):
    from hashlib import sha256
    import struct
    import uuid
    from urllib.parse import urlsplit
    from xml.etree import ElementTree as ET
    ns = media.NS
    source = Path(os.environ['b'])/'public'
    tree = ET.parse(source/'tears.mpd').getroot()
    period, = tree.findall(ns+'Period')
    audio, video = period.findall(ns+'AdaptationSet')
    period.remove(audio)
    low, high, *rest = video.findall(ns+'Representation')
    for unused in rest:
        video.remove(unused)
    video.attrib.update(maxWidth='854',maxHeight='380')
    tree.set('mediaPresentationDuration','PT60S')
    large = (root/'480.part').read_bytes()
    assert sha256(large).hexdigest() == '7b788c0ce47f50fada0cd419cbb2452c4f041e7f0cd555a4c276af9532d92b30'
    kid = uuid.UUID(video.find(ns+'ContentProtection').get('{urn:mpeg:cenc:2013}default_KID')).bytes
    files = {}
    stats = {'marked':0,'query':0,'get320':0,'get854':0,'verifiedTracks':0}
    widths = {}
    kids = set()
    for rep in (low, high):
        width = rep.get('width')
        name = '/'+rep.findtext(ns+'BaseURL')
        blob = large if rep == high else peer.media[name]
        header = blob[:2048]
        i = header.index(b'tenc')
        assert header[i+10] == 1 and header[i+11] == 8
        kids.add(header[i+12:i+28])
        stats['matchesDefault'+width] = header[i+12:i+28] == kid
        j = header.index(b'sidx')
        end = int(rep.find(ns+'SegmentBase').get('indexRange').split('-')[1])+1
        assert header[j+4] == 0
        assert struct.unpack_from('>I', header, j+12)[0] == 12288
        assert struct.unpack_from('>I', header, j+20)[0] == 0
        for n in range(5):
            size, ticks = struct.unpack_from('>II', header, j+28+12*n)
            assert ticks == 12*12288
            end += size
        assert end <= len(blob)
        files[name] = blob[:end]
        widths[name]=width
        stats['verifiedTracks'] += 1
    stats["distinctKids"] = len(kids)
    manifest = ET.tostring(tree,encoding='utf-8',xml_declaration=True)
    files['/YLROTpath.mpd'] = manifest
    peer.media = files
    stats['hashes']={widths.get(name,'mpd'):sha256(data).hexdigest() for name,data in files.items()}

    class Observe(media.Video):
        def do_GET(self):
            url=urlsplit(self.path)
            if url.path == '/YLROTpath.mpd' and url.query == 'ticket=YLROTquery':
                stats['query'] += 1
            if (self.headers.get('Authorization') == 'Bearer YLROTauth' and
                    self.headers.get('Cookie') == 'probe=YLROTcookie' and
                    self.headers.get('X-Trace') == 'YLROTheader'):
                stats['marked'] += 1
            if url.path in widths:
                stats['get'+widths[url.path]] += 1
            self.path=url.path
            super().do_GET()
    peer.RequestHandlerClass = Observe
    return stats


def run():
    path=root/(label+'.json')
    assert not path.exists()
    check()
    assert installed() == 'package:' + pkg
    with ExitStack() as stack:
        server=stack.enter_context(Local(('127.0.0.1',PORT),Forward))
        peer=stack.enter_context(media.serve(Path(os.environ['b'])/'public'))
        stats=prepare(peer)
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
        trace = adb('logcat','-d','--pid='+pid,'-v','raw','-s','YlTrack:I')
        counters = [line for line in trace.splitlines()
                    if re.fullmatch(r'frame(?: [0-9]+){5}', line)]
        result=dict(records=rows,diagnostics=diagnostics,logs=audit(pid),media=stats,upstream=server.count,
                    gets=len(peer.requests),counters=counters)
        assert not any('YLROT' in str(x) or '://' in str(x) for x in rows)
        path.write_text(json.dumps(result,indent=2)+'\n')
        print(label,{k:v for k,v in result.items() if k not in ('records','counters')},flush=True)
        print([r for r in rows if 'event' in r or 'command' in r or r.get('step') in ('playing','end','failed')],flush=True)
        assert rows[-1]['passed']


if __name__=='__main__':
    run()
