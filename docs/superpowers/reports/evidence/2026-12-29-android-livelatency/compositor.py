"""Bound monotonic clock offset and join decoded visible patterns to layer timestamps."""
from pathlib import Path
import gzip
import json
import math
import hashlib
from score import PLAN, quantile

HERE=Path(__file__).resolve().parent
PROTOCOL=(HERE/'display-plan.json').read_bytes()
POLICY=json.loads(PROTOCOL)


def measure(path):
    t=json.load(gzip.open(path))
    s=t['source']
    name=t['case']
    ts=s['sourceUs']
    assert t['plan']==hashlib.sha256(PROTOCOL).hexdigest()
    result=dict(case=name,failed=[])
    bad=result['failed']
    rows=t['records']
    if not rows or not rows[-1].get('passed'):
        bad.append('incomplete')
        return result
    assert rows[0]['case']==name and rows[-2]['stopped'] and name in POLICY['coldCases']
    proto,mode=name.split('-')
    assert s['protocol']==proto and s['withheld']==0 and 'hold' not in s['phases']
    origin=s['phases']['steady']
    samples=[x for x in rows if 'mark' in x]
    assert all(x['start']==origin and x['session']==rows[1]['session'] and
               x['mode']==('lowLatency' if mode=='low' else 'smoothPlayback') for x in samples)
    if any(t[k]['thermal']!=0 or t[k]['batteryDeciC']>380 or not t[k]['powered']
           or not t[k]['unlocked'] for k in ('start','end')):
        bad.append('environment')
    if any(x['wait']!=0 for x in samples):
        bad.append('wait')
    # a <= phoneStart + offset <= phoneEnd + offset <= b. Account for
    # rounding of the host microsecond timestamps and rate error to each fence.
    sync=[]
    for x in samples:
        code,start,end=x['mark']
        assert start<=end and x['a']<=x['b']
        sync.append((start//1000,x['a']-math.ceil(start/1000),x['b']+1-end//1000))
        assert code<0 or code<len(ts) and ts[code]<=x['b']

    def bounds(phoneUs):
        limits=[]
        for stamp,lower,upper in sync:
            drift=math.ceil((abs(stamp-phoneUs)+1)*POLICY['clockDriftPpm']/1e6)
            limits.append((lower-drift,upper+drift))
        lo=max(x[0] for x in limits)
        hi=min(x[1] for x in limits)
        if lo>hi:
            raise ValueError('clocks disagree')
        return phoneUs+lo,phoneUs+hi+1

    frames=sorted({tuple(v) for period,group in t['layers'] for v in group
                   if len(v)==3 and 0<min(v) and max(v)<2**62},key=lambda v:v[1])
    # SF tuples are desired present, actual present, ready (ns). Match only
    # between a completed presentation and the next buffer's earliest signal.
    matched=[]
    conflicts=warmup_conflicts=0
    margin=POLICY['stableMarginUs']*1000
    for i,(wanted,present,ready) in enumerate(frames[:-1]):
        if ready>present:
            continue
        following=frames[i+1]
        ids={code for code,a,b in (x['mark'] for x in samples)
             if code>=0 and a>=present+margin and b<=min(following)-margin}
        lo,hi=bounds(present//1000)
        if lo<origin+POLICY['firstAnalyzedMs']*1000:
            warmup_conflicts+=len(ids)>1
            continue
        if len(ids)!=1:
            conflicts+=len(ids)>1
            continue
        code,=ids
        if hi-lo>POLICY['maxCalibrationWidthUs'] or lo<ts[code]:
            bad.append('clock')
            break
        matched.append((code,lo,hi,bounds(following[1]//1000)[1]))
    visible=[(a,b,i) for a,b,i in t['screen'] if i>=0 and a>=origin+POLICY['firstAnalyzedMs']*1000]
    assert all(i<len(ts) and ts[i]<=b and a<=b for a,b,i in visible)
    verified=[i for a,b,i in visible if any(code==i and lo<=b and stop>=a for code,lo,hi,stop in matched)]
    gap=max(b-a for a,b in zip(ts,ts[1:]))
    span=(matched[-1][1]-matched[0][1])/1000 if matched else 0
    result.update(sourceGapMs=round(gap/1000,2),samples=len(samples),fences=len(frames),matched=len(matched),
                  ambiguous=conflicts,warmupAmbiguous=warmup_conflicts,spanMs=round(span,1),reads=len(t['screen']),readable=sum(i>=0 for _,_,i in t['screen']),
                  screenAfterWarmup=len(visible),confirmed=len(set(verified)),
                  maxClockWidthUs=max((hi-lo for _,lo,hi,_ in matched),default=None))
    if gap>POLICY['maxSourceGapMs']*1000:bad.append('sourceGap')
    if len(matched)<POLICY['minimumMatchedPresentations'] or span<POLICY['minimumSpanMs']:bad.append('presentation')
    if len(set(verified))<POLICY['minimumScreenMatches']:bad.append('composition')
    if conflicts:bad.append('ambiguous')
    if any(b[0]<a[0] for a,b in zip(matched,matched[1:])):bad.append('reverse')
    if matched:
        ages=[(hi-ts[i])/1000 for i,lo,hi,_ in matched]
        for p in (50,95):
            key='steadyP'+str(p)
            result[key]=quantile(ages,p)
            if result[key]>PLAN['upperMs'][proto][key]:
                bad.append(key)
    return result


if __name__=='__main__':
    for path in sorted(HERE.glob('screen-*.json.gz')):
        print(path.name,measure(path))
