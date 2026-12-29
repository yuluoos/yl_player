"""Official tutorial negative test, single TLS connection. Only the AVC video representation."""
import socket
import selectors
from hashlib import sha256
from xml.etree import ElementTree as ET
import media

VIDEO='v-0144p-0100k-libx264.mp4'
HOST='cwip-shaka-proxy.appspot.com'


def setup(peer, directory, public):
    data=(directory/VIDEO).read_bytes()
    mpd=(public/'dash.mpd').read_bytes()
    assert sha256(data).hexdigest()=='b4bcfe059c46088b0dc9ae9553ce5a9275c93025ef8e7da998dbc29a61992e8e'
    assert sha256(mpd).hexdigest()=='347b2255d013525f945649533aaa9aa5d964579e72b96a125e30a41d4d0fa94a'
    ns=media.NS
    root=ET.fromstring(mpd)
    period,=root.findall(ns+'Period')
    for track in period.findall(ns+'AdaptationSet'):
        if track.get('id')!='10':
            period.remove(track)
            continue
        for rep in track.findall(ns+'Representation'):
            if rep.findtext(ns+'BaseURL')!=VIDEO:
                track.remove(rep)
        for prop in track.findall(ns+'SupplementalProperty'):
            track.remove(prop)
    video,=period.findall(ns+'AdaptationSet')
    assert video.get('contentType')=='video' and len(video.findall(ns+'Representation'))==1
    xml=ET.tostring(root,encoding='utf-8',xml_declaration=True)
    peer.media={'/cenc.mpd':xml, '/'+VIDEO:data}
    return sha256(xml).hexdigest()


def once(handler):
    if handler.server.count:
        return
    handler.server.count=1
    client=handler.request
    client.settimeout(12)
    with socket.create_connection((HOST,443), timeout=7) as peer, selectors.DefaultSelector() as poll:
        poll.register(client,selectors.EVENT_READ,peer)
        poll.register(peer,selectors.EVENT_READ,client)
        while events:=poll.select(timeout=15):
            for key,_ in events:
                data=key.fileobj.recv(16384)
                if not data:
                    return
                key.data.sendall(data)
