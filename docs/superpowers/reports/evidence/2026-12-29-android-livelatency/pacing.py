"""Check idle scheduling jitter without changing other jobs or system settings."""
import os,time,ctypes,sys,runpy
from pathlib import Path
if sys.platform=='darwin':
    result=ctypes.CDLL(None).pthread_set_qos_class_self_np(0x19,0)
    print('source worker QoS user-initiated',result,flush=True)
limit=time.monotonic()+420
while True:
    now=time.monotonic()
    worst=0
    for i in range(80):
        time.sleep(.1)
        then=time.monotonic()
        worst=max(worst,then-now)
        now=then
    print('preflight 100ms timer, worst ms',round(worst*1000),'load',round(os.getloadavg()[0]),flush=True)
    if worst<.15 and os.getloadavg()[0]<65:
        break
    if time.monotonic()>limit:
        raise SystemExit('source scheduler unstable')
    time.sleep(7)
sys.argv=sys.argv[1:]
runpy.run_path(str(Path(__file__).resolve().parent/sys.argv[0]),run_name='__main__')
