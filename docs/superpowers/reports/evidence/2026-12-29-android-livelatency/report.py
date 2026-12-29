"""Rebuild paired and compositor results. Keep every attempt in the ledger."""
from pathlib import Path
import json
import hashlib
import gzip
from score import score, PLAN
from compositor import measure, POLICY

HERE=Path(__file__).resolve().parent


def digest(p):
    return hashlib.sha256(p.read_bytes()).hexdigest()


def summarize(folder=HERE):
    archive={}
    cells={}
    screen={}
    open_items=[]
    for pattern,compute in [('run-*.json.gz',score),('screen-*.json.gz',measure)]:
        for p in sorted(folder.glob(pattern)):
            data=compute(p)
            archive[p.name]=data
            # The first attempt with eligible source and clock wins. A slow
            # player or an incomplete run is never discarded for a faster run.
            if 'sourceGap' in data['failed'] or 'readClock' in data['failed']:
                continue
            table,key=(cells,data['index']) if compute==score else (screen,data['case'])
            if key in table:
                raise ValueError('repeat of eligible trial '+str(key))
            table[key]=p.name
            if data['failed']:
                open_items.append(p.name)
    pairs=[]
    for i in range(1,len(PLAN['order'])+1,2):
        if not {i,i+1}<=cells.keys():
            open_items.append('pair-'+str(i))
            continue
        a,b=sorted((archive[cells[n]] for n in (i,i+1)),key=lambda r:r['case'].endswith('low'))
        name=a['case'].split('-')[0]
        assert a['case']==name+'-smooth' and b['case']==name+'-low'
        comparison=dict(protocol=name,smooth=cells[a['index']],low=cells[b['index']])
        for kind in ('steadyP50','steadyP95','recoveredP95'):
            delta=round(b[kind]-a[kind],1)
            comparison[kind+'LowMinusSmoothMs']=delta
            if delta>PLAN['maxLowVsSmoothAgeDeltaMs']:
                open_items.append(str(i)+'-'+kind)
        wait=a['wait']-b['wait']
        comparison['waitSmoothMinusLowMs']=wait
        if wait>PLAN['maxSmoothVsLowWaitDeltaMs']:
            open_items.append(str(i)+'-stall')
        pairs.append(comparison)
    for label in POLICY['coldCases']:
        if label not in screen: open_items.append('screen-'+label)
    return dict(attempts=archive,pairs=pairs,display=screen,open=open_items)


if __name__=='__main__':
    print(json.dumps(summarize(),indent=2))
