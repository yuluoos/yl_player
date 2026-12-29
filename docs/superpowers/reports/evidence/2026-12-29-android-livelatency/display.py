"""Test only the visible test app. Discard screen pixels immediately after decoding the marker."""
import asyncio
from contextlib import ExitStack
from pathlib import Path
import gzip
import json
import re
import shlex
import subprocess as sp
import sys
import tempfile
import time
from run import ROOT, APP, PEER, adb, shell, conditions, remove, sha
from source import Source


def row_id():
    # 16 byte header, 1440 x 3120 RGBA. Only the middle row leaves the device.
    cmd=('if dumpsys window | grep mCurrentFocus | grep -qF '+APP+'; then '
         'screencap 2>/dev/null | tail -c +8985617 | head -c 5760; fi')
    line=sp.check_output(['adb','exec-out',cmd],timeout=8)
    if len(line)!=5760:
        return -1
    stripe=[line[4*(22+i*45)+1] for i in range(32)]
    if min(abs(a-b) for a,b in zip(stripe,stripe[16:])) < 48:
        return -2
    mark=sum((a>b)<<(15-i) for i,(a,b) in enumerate(zip(stripe,stripe[16:])))
    return mark & 4095 if mark>>12==10 else -3


def layer_name():
    layers=shell('dumpsys SurfaceFlinger --list |grep -F '+APP+' || true')
    found=re.findall(r'RequestedLayerState\{([0-9a-f]+ SurfaceView\['+re.escape(APP+'/'+APP+'.MainActivity')+r'\]\(BLAST\)#\d+)',layers)
    return found[0] if len(found)==1 else None


def latency(layer):
    data=shell('dumpsys SurfaceFlinger --latency '+shlex.quote(layer)).splitlines()
    return [int(data[0]),[list(map(int,row.split())) for row in data[1:] if row.strip()]]


async def measure(case,suffix):
    dest=ROOT/('screen-'+case+suffix+'.json.gz')
    assert not dest.exists()
    start=conditions()
    assert start['unlocked'] and start['thermal']==0 and start['powered'] and start['batteryDeciC']<=380
    trial=dict(case=case,apk=sha('display.apk'),plan=sha('display-plan.json'),start=start,
               screen=[],layers=[],records=[],hostEpochMs=time.time_ns()//1000000)
    print(case,suffix,start,flush=True)
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        src=Source(Path(tmp),case.split('-')[0])
        try:
            await src.start(PEER)
            status=await asyncio.to_thread(shell,'am','start','-W','-S','-n',APP+'/.MainActivity','--es','profile',case)
            assert 'Status: ok' in status
            pid=await asyncio.to_thread(shell,'pidof',APP)
            assert pid.isdigit()
            until=time.monotonic()+35
            while 'steady' not in src.receipt['phases'] and time.monotonic()<until:
                await asyncio.sleep(.1)
            origin=src.receipt['phases']['steady']
            layer=await asyncio.to_thread(layer_name)
            assert layer
            trial['layer']=layer.split('#')[-1]
            for i in range(17):
                target=origin+1200000+i*530000
                await asyncio.sleep(max(0,(target-src.now())/1e6))
                if src.now()>origin+9800000:
                    break
                a=src.now()
                marker=await asyncio.to_thread(row_id)
                trial['screen'].append([a,src.now(),marker])
                if i in (2,8,15):
                    trial['layers'].append(await asyncio.to_thread(latency,layer))
            assert layer==await asyncio.to_thread(layer_name)
            trial['layers'].append(await asyncio.to_thread(latency,layer))
            await asyncio.sleep(max(0,(origin+11200000-src.now())/1e6))
            logs=await asyncio.to_thread(adb,'logcat','-d','--pid='+pid,'-v','raw','-s','flutter:I')
            trial['records']=[json.loads(line.split('YL_CLOCK=')[1]) for line in logs.splitlines() if 'YL_CLOCK=' in line]
        finally:
            await src.close()
            shell('am','force-stop',APP)
            trial.update(source=src.receipt,end=conditions())
            dest.write_bytes(gzip.compress(json.dumps(trial,separators=(',',':')).encode(),mtime=0))
        print(case,len(trial['records']),[r[2] for r in trial['screen']],len(trial['layers'][-1][1]),trial['records'][-1],flush=True)
        assert trial['records'][-1]['passed'] and any(r[2]>=0 for r in trial['screen'])


def main():
    plan=json.loads((ROOT/'display-plan.json').read_bytes())
    assert shell('getprop ro.build.fingerprint')=='google/raven/raven:16/CP1A.260405.005/15001963:user/release-keys'
    assert not shell('pm list packages '+APP) and conditions()['unlocked']
    assert shell('wm size')=='Physical size: 1440x3120'
    initial=adb('reverse','--list')
    with ExitStack() as cleanup:
        assert 'Success' in adb('install','--no-incremental',str(ROOT/'display.apk'),timeout=100)
        cleanup.callback(remove)
        for port in (48943,48944):
            key='tcp:'+str(port)
            adb('reverse','--no-rebind',key,key)
            cleanup.callback(adb,'reverse','--remove',key)
        for token in sys.argv[2:]:
            case,_,suffix=token.partition('.')
            assert case in plan['coldCases'] and re.fullmatch('[a-z]*',suffix)
            asyncio.run(measure(case,suffix))
    assert adb('reverse','--list')==initial
    print('USB mappings restored',flush=True)


if __name__=='__main__':
    main()
