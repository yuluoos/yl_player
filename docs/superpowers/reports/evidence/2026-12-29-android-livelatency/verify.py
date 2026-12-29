"""Reconstruct the complete evidence from immutable captures. This command is offline."""
import gzip
import hashlib
import json
from pathlib import Path
import sys
from report import summarize, digest
from score import DIGEST, PLAN

HERE=Path(__file__).resolve().parent


def need(ok, name):
    if not ok:
        raise ValueError(name)


def verify():
    need(__debug__, 'verify with assertions enabled')
    info=json.loads((HERE/'builds.json').read_bytes())
    hashes=json.loads((HERE/'hashes.json').read_bytes())
    need(DIGEST=='f7da937ad358bff0b9b4d602fbfa0698cd0921b86a615661aa1dfea5f32ab3e3','frozen protocol')
    need(digest(HERE/'display-plan.json')=='f7c1d9c4ca2ca1990fb3a2431928c6dca12fe3b0c7601407ff78a897acf6d7c0','display protocol')
    need(hashes=={p.name:digest(p) for p in HERE.iterdir()
                  if p.is_file() and p.name!='hashes.json'},'archive hashes')
    apk={b['label']:b['sha256'] for b in info['builds']}
    for name in hashes:
        if not name.endswith('.json.gz'):
            continue
        d=json.load(gzip.open(HERE/name))
        need(d['apk']==apk['display' if name.startswith('screen-') else 'live'], 'apk')
        need(d['source']['connections']>0,'no playback connection')
        need(len(d['source']['sourceUs'])<=4096,'marker rollover')
        need(not any('image' in item or 'pixels' in item for item in d['records']),'image data')
    result=summarize()
    need(result==json.loads((HERE/'results.json').read_bytes()), 'stored summary')
    for n in range(1,len(PLAN['order'])+1):
        need('run-%02d.json.gz'%n in result['attempts'],'missing scheduled trial')
    print(len(result['attempts']), 'total observations,',len(result['pairs']),'eligible pairs,',
          len(result['display']), 'display cases, open:',result['open'])
    if '--require-complete' in sys.argv:
        need(not result['open'], 'incomplete system observations')


if __name__=='__main__':
    verify()
