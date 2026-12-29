"""Run only the requested trial IDs on one authorized Pixel. No raw log or image retention."""
import asyncio
from contextlib import ExitStack
import gzip
import hashlib
import json
from pathlib import Path
import re
import subprocess as sp
import sys
import tempfile
import time
from source import Source

ROOT = Path(__file__).resolve().parent
APP = 'dev.ylplayer.acceptance.pixelliveclock'
PLAN = json.loads((ROOT/'plan.json').read_bytes())
PEER = Path(sys.argv[1]).resolve()


def sha(name):
    return hashlib.sha256((ROOT/name).read_bytes()).hexdigest()


def adb(*args, timeout=25):
    return sp.check_output(['adb', *args], timeout=timeout, text=True).strip()


def shell(*args):
    return adb('shell', *args)


def conditions():
    battery = shell('dumpsys battery')
    return dict(thermal=int(re.search(r'Thermal Status: (\d+)',shell('dumpsys thermalservice'))[1]),
                batteryDeciC=int(re.search(r'temperature: (\d+)',battery)[1]),
                powered='powered: true' in battery,unlocked='showing=false' in shell('dumpsys window policy |grep showing='))


async def attempt(index, suffix):
    case = PLAN['order'][index-1]
    target = ROOT / ('run-%02d%s.json.gz' % (index, suffix))
    assert not target.exists()
    env = conditions()
    print(index,case,env,flush=True)
    assert env['unlocked'] and env['powered'] and env['thermal']==0 and env['batteryDeciC']<=380
    trial = dict(case=case, index=index, plan=sha('plan.json'), apk=sha('live.apk'), start=env,
                 hostEpochMs=time.time_ns()//1000000,records=[])
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        source=Source(Path(tmp),case.split('-')[0])
        try:
            await source.start(PEER)
            start=await asyncio.to_thread(shell,'am','start','-W','-S','-n',APP+'/.MainActivity','--es','profile',case)
            assert 'Status: ok' in start
            pid=await asyncio.to_thread(shell,'pidof',APP)
            assert pid.isdigit()
            until=time.monotonic()+76
            while time.monotonic()<until:
                await asyncio.sleep(1)
                logs=await asyncio.to_thread(adb,'logcat','-d','--pid='+pid,'-v','raw','-s','flutter:I')
                rows=[json.loads(line.split('YL_CLOCK=')[1]) for line in logs.splitlines() if 'YL_CLOCK=' in line]
                if rows:
                    trial['records']=rows
                    if 'passed' in rows[-1]:
                        break
                if not await asyncio.to_thread(shell,'pidof '+APP+' || true'):
                    break
        finally:
            await source.close()
            shell('am','force-stop',APP)
            trial.update(source=source.receipt,end=conditions())
            target.write_bytes(gzip.compress(json.dumps(trial,separators=(',',':')).encode(),mtime=0))
        data=trial['records']
        samples=[row for row in data if 'id' in row]
        print(index,case,len(samples),data[-2:] if data else [],'wait',samples[-1]['wait'] if samples else None,
              'held',trial['source']['withheld'],trial['end'],flush=True)
        if not data or not data[-1].get('passed'):
            print('failed',[r for r in data if 'id' not in r],flush=True)
            raise ValueError('incomplete playback')


def remove():
    assert adb('uninstall',APP)=='Success'
    assert not shell('pm list packages '+APP)
    print('test app removed',flush=True)


def main():
    assert shell('getprop ro.build.fingerprint')=='google/raven/raven:16/CP1A.260405.005/15001963:user/release-keys'
    assert not shell('pm list packages '+APP) and conditions()['unlocked']
    assert sha('plan.json')=='f7da937ad358bff0b9b4d602fbfa0698cd0921b86a615661aa1dfea5f32ab3e3'
    initial=adb('reverse','--list')
    with ExitStack() as cleanup:
        assert 'Success' in adb('install','--no-incremental',str(ROOT/'live.apk'),timeout=100)
        cleanup.callback(remove)
        for port in (48943,48944):
            key='tcp:'+str(port)
            adb('reverse','--no-rebind',key,key)
            cleanup.callback(adb,'reverse','--remove',key)
        for token in sys.argv[2:]:
            i, suffix = re.fullmatch(r'(\d+)([a-z]*)',token).groups()
            assert 1<=int(i)<=len(PLAN['order'])
            asyncio.run(attempt(int(i),suffix))
    assert adb('reverse','--list')==initial
    print('USB mappings restored',flush=True)


if __name__=='__main__':
    main()
