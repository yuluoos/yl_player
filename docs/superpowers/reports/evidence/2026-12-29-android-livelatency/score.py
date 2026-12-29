"""Evaluate the predeclared paired PixelCopy trials. No inference of optical latency."""
from pathlib import Path
import gzip
import hashlib
import json
import math

HERE = Path(__file__).resolve().parent
PLAN = json.loads((HERE/'plan.json').read_bytes())
DIGEST = hashlib.sha256((HERE/'plan.json').read_bytes()).hexdigest()


def quantile(values, p):
    return round(sorted(values)[math.ceil(len(values)*p/100)-1],1)


def score(path):
    t=json.load(gzip.open(path))
    label=t['case']
    protocol, mode=label.split('-')
    assert PLAN['order'][t['index']-1]==label and t['plan']==DIGEST
    rows=t['records']
    source=t['source']
    times=source['sourceUs']
    assert source['protocol']==protocol and all(a<b for a,b in zip(times,times[1:]))
    r=dict(case=label,index=t['index'],failed=[])
    bad=r['failed']
    if not rows or rows[-1].get('passed') is not True:
        bad.append('incomplete')
        return r
    assert rows[0]['case']==label and rows[-2]['stopped']
    assert all(t[k]['thermal']==0 and t[k]['batteryDeciC']<=380 and t[k]['powered'] and t[k]['unlocked']
               for k in ('start','end'))
    phases=source['phases']
    assert source['withheld']>0 and list(phases)==['load','first','steady','hold']
    assert phases['first']==rows[1]['firstUs'] and phases['load']==rows[1]['loadUs']
    sid=rows[1]['session']
    samples=[x for x in rows if 'id' in x]
    assert all(sid==x['session'] and x['mode']==('lowLatency' if mode=='low' else 'smoothPlayback')
               and x['a']<=x['b'] for x in samples)
    assert all(x['b']<=y['a'] for x,y in zip(samples,samples[1:]))
    read=[x for x in samples if x['id']>=0]
    assert all(x['id']<len(times) and times[x['id']]<=x['b'] for x in read)
    at=phases['hold']
    resume=at+PLAN['outageMs']*1000
    end=resume+PLAN['afterOutageMs']*1000
    start=phases['steady']+PLAN['warmupMs']*1000
    before=[x for x in samples if x['b']<=at]
    steady=[x for x in read if start<=x['a'] and x['b']<=at]
    recovered=[x for x in read if end-PLAN['recoveredWindowMs']*1000<=x['a'] and x['b']<=end]
    fresh=next((x for x in read if times[x['id']]>=resume),None)
    def ages(group):
        return [(x['b']-times[x['id']])/1000 for x in group]
    r.update(samples=len(samples),readable=len(read),sourceGap=round(max(b-a for a,b in zip(times,times[1:]))/1000,2),
        bracketP95=quantile([(x['b']-x['a'])/1000 for x in samples],95),
        firstEventMs=round((phases['first']-phases['load'])/1000,1),
        steadyCount=len(steady),recoveredCount=len(recovered),
        steadyWait=before[-1]['wait'],wait=samples[-1]['wait']-before[-1]['wait'],
        waitEvents=samples[-1]['rebuffers']-before[-1]['rebuffers'],
        buffered=max(x['buffer'] if x['buffer'] is not None else max(0,x['buffered']-x['pos']) for x in samples),
        reconnects=samples[-1]['reconnects'],firstFresh=round((fresh['b']-resume)/1000,1) if fresh else None)
    for key,group in [('steady',steady),('recovered',recovered)]:
        if len(group)<PLAN['minimumSamples'][key] or len(set(x['id'] for x in group))<2:
            bad.append(key+'Samples')
        for p in (50,95):
            r[key+'P'+str(p)]=quantile(ages(group),p) if group else None
    if r['sourceGap']>PLAN['maxSourceGapMs']:bad.append('sourceGap')
    if r['bracketP95']>PLAN['maxReadBracketP95Ms']:bad.append('readClock')
    if len(read)/len(samples)<PLAN['minReadableFraction']:bad.append('readable')
    if r['waitEvents']>PLAN['maxWaitEvents']: bad.append('waitEvents')
    if r['steadyWait']>PLAN['maxSteadyWaitMs']:bad.append('steadyWait')
    if r['buffered']>PLAN['maxBufferedMs'][mode]:bad.append('buffered')
    for k,limit in PLAN['upperMs'][protocol].items():
        if r[k] is None or r[k]>limit:bad.append(k)
    return r


if __name__=='__main__':
    for p in sorted(HERE.glob('run-*.json.gz')):
        r=score(p)
        print(p.name, r['case'],*[r.get(k) for k in ('sourceGap','steadyP50','steadyP95','recoveredP95','firstFresh','wait','waitEvents','buffered','failed')])
