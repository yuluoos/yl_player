"""Keep encrypted media unchanged. Persist no PSSH contents or key IDs."""
import os
import uuid
from hashlib import sha256
from pathlib import Path
from xml.etree import ElementTree as ET
from urllib.parse import urlsplit
import media
import shaka

NS = media.NS
ENTRY = '/YLROTpath.mpd'
WV = uuid.UUID('edef8ba9-79d6-4ace-a3c8-27dcd51d21ed').bytes


def prepare(peer, directory, mode):
    public = Path(os.environ['b']) / 'public'
    stats = {'marked': 0, 'query': 0, 'second': 0}
    if mode == 'entitlement':
        root = ET.parse(directory/'llama.mpd').getroot()
        root.remove(root.find(NS+'BaseURL'))
        period, = root.findall(NS+'Period')
        for track in period.findall(NS+'AdaptationSet'):
            if track.get('contentType') != 'video':
                period.remove(track)
        root.set('mediaPresentationDuration', 'PT21S')
        root.find('.//'+NS+'S').set('r','6')
        paths = ['video/init.mp4'] + [f'video/llama_h264_baseline_240p_800-{i}.m4s' for i in range(1,8)]
        files = {'/'+name:(directory/name).read_bytes() for name in paths}
        for name in paths[1:]:
            fragment = files['/'+name]
            assert fragment.count(b'pssh') == 3 and fragment.count(WV) == 2
            boxes = set()
            for position in (fragment.index(WV), fragment.rindex(WV)):
                start = position - 12
                assert fragment[start+4:start+8] == b'pssh'
                size = int.from_bytes(fragment[start:start+4], 'big')
                assert 32 <= size <= len(fragment) - start
                boxes.add(fragment[start:start+size])
            assert len(boxes) == 2
        stats['distinctWidevineDescriptions'] = True
        stats['sampleGroups'] = sum(b'sgpd' in blob and b'seig' in blob for blob in files.values())
    else:
        root = ET.fromstring(peer.media['/cenc.mpd'])
        current, = root.findall(NS+'Period')
        first = current.find('.//'+NS+'BaseURL').text
        files = {'/'+first:peer.media['/'+first]}
        if mode == 'rotate':
            shaka.setup(peer, Path(os.environ['q']), public)
            second, = ET.fromstring(peer.media['/cenc.mpd']).findall(NS+'Period')
            files['/'+shaka.VIDEO] = peer.media['/'+shaka.VIDEO]
            kids = set()
            for period in (current, second):
                video, = period.findall(NS+'AdaptationSet')
                rep, = video.findall(NS+'Representation')
                assert rep.get('mimeType') == 'video/mp4'
                name = rep.findtext(NS+'BaseURL')
                kid = uuid.UUID(video.find(NS+'ContentProtection').get('{urn:mpeg:cenc:2013}default_KID')).bytes
                header = files['/'+name][:4096]
                i = header.index(b'tenc')
                assert kid == header[i+12:i+28]
                kids.add(kid)
            assert len(kids) == 2
            stats['distinctVerifiedKids'] = len(kids)
            current.attrib.update(id='0',start='PT0S',duration='PT12S')
            second.attrib.update(id='1',start='PT12S',duration='PT888.053S')
            root.append(second)
            root.set('mediaPresentationDuration','PT900.053S')
    files[ENTRY] = ET.tostring(root,encoding='utf-8',xml_declaration=True)
    peer.media = files
    stats['manifest'] = sha256(files[ENTRY]).hexdigest()

    class Observe(media.Video):
        def do_GET(self):
            url = urlsplit(self.path)
            if url.path == ENTRY and url.query == 'ticket=YLROTquery':
                stats['query'] += 1
            if (self.headers.get('Authorization') == 'Bearer YLROTauth' and
                    self.headers.get('Cookie') == 'probe=YLROTcookie' and
                    self.headers.get('X-Trace') == 'YLROTheader'):
                stats['marked'] += 1
            if url.path == '/'+shaka.VIDEO:
                stats['second'] += 1
            self.path = url.path
            super().do_GET()
    peer.RequestHandlerClass = Observe
    return stats
