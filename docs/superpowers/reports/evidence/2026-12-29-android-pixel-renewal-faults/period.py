from copy import deepcopy
from xml.etree import ElementTree as ET
from hashlib import sha256
import media

def split(peer, boundary=12):
    ns=media.NS
    root=ET.fromstring(peer.media['/cenc.mpd'])
    first,=root.findall(ns+'Period')
    second=deepcopy(first)
    first.set('start','PT0S')
    assert boundary in (12,24)
    first.set('duration',f'PT{boundary}S')
    second.set('id','1')
    second.set('start',f'PT{boundary}S')
    second.set('duration','PT734S')
    base=second.find('.//'+ns+'BaseURL')
    peer.media['/next.mp4']=peer.media['/'+base.text]
    base.text='next.mp4'
    root.append(second)
    root.set('mediaPresentationDuration',f'PT{boundary+734}S')
    blob=ET.tostring(root,encoding='utf-8',xml_declaration=True)
    peer.media['/cenc.mpd']=blob
    class Observe(media.Video):
        def do_GET(self):
            if self.path=='/next.mp4':
                peer.later.append(self.headers.get('Range'))
            super().do_GET()
    peer.later=[]
    peer.RequestHandlerClass=Observe
    return sha256(blob).hexdigest()
