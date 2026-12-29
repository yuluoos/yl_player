from pathlib import Path
import subprocess as sp,os,json,re,sys,threading,time,hashlib
p=Path(__file__).parent
sys.path.insert(0,os.environ['ef'])
import media
pkg='dev.ylplayer.acceptance.pixelwv'
def adb(*cmd,t=18):
 return sp.check_output(['adb',*cmd],text=True,timeout=t).strip()
def shell(*cmd):return adb('shell',*cmd)
def installed():return shell('pm list packages '+pkg)
def records(logs):
 result=[]
 for line in logs.splitlines():
  if "YL_WVT=" not in line: continue
  value=line.split("YL_WVT=")[1]
  try: row=json.loads(value)
  except json.JSONDecodeError:
   if '"timings":[' not in value:raise
   pieces=value.split('"timings":[')[1].split('},')
   row=dict(timings=[json.loads(item+'}') for item in pieces[:-1]],truncated=True)
  result.append(row)
 return result
def check():
 assert shell('getprop ro.build.fingerprint')=='google/raven/raven:16/CP1A.260405.005/15001963:user/release-keys'
 assert 'showing=false' in shell('dumpsys window policy |grep showing='),'locked'
def clean():
 assert (p/'installed').is_file() and installed()=='package:'+pkg
 print(adb('uninstall',pkg))
 assert not installed()
 (p/'installed').unlink()
def run(case):
 check()
 assert case in ['provision','denied','timeout','cancel','expire','cenc','cbcs','faults','renew']
 assert installed()=='package:'+pkg
 f=p/((p/'installed').read_text()+'-'+case+'.json')
 assert not f.exists(),f
 if case == 'provision':
  shell('am','start','-S','-n',pkg+'/.MainActivity','--es','profile',case)
  time.sleep(1)
  pid=shell('pidof',pkg)
  assert pid.isdigit()
  try:
   for _ in range(36):
    time.sleep(1)
    logs=adb('logcat','-d','--pid='+pid,'-v','raw','-s','flutter:I')
    rows=[json.loads(line.split('YL_WVT=')[1]) for line in logs.splitlines() if 'YL_WVT=' in line]
    if rows:
     print(rows)
     f.write_text(json.dumps(dict(records=rows),indent=2)+'\n')
     return
   raise RuntimeError('no response')
  finally:shell('am','force-stop',pkg)
 peer=media.serve(p/'public')
 thr=threading.Thread(target=peer.serve_forever,daemon=True)
 thr.start()
 key='tcp:48932'
 assert key not in adb('reverse','--list')
 adb('reverse','--no-rebind',key,key)
 try:
  print('start',case,flush=True)
  res=shell('am','start','-S','-W','-n',pkg+'/.MainActivity','--es','profile',case)
  assert 'Status: ok' in res
  pid=shell('pidof',pkg)
  assert pid.isdigit()
  end=time.monotonic()+88
  prev=0
  while time.monotonic()<end:
   time.sleep(1)
   logs=adb('logcat','-d','--pid='+pid,'-v','raw','-s','flutter:I')
   rows=records(logs)
   for row in rows[prev:]:
    if row.get('step')!='observe':print(row,flush=True)
   prev=len(rows)
   trace=[]
   if f.name.startswith('trace-'):
    trace=adb('logcat','-d','--pid='+pid,'-v','raw','-s','YWVT:I').splitlines()
   f.write_text(json.dumps(dict(records=rows,media=peer.requests,trace=trace),indent=2)+'\n')
   if rows and 'passed'in rows[-1]:break
   if not shell('pidof '+pkg+' || true'):break
  print('requests',len(peer.requests))
 finally:
  shell('am','force-stop',pkg)
  adb('reverse','--remove',key)
  peer.shutdown()
  peer.server_close()
  assert key not in adb('reverse','--list')
for c in sys.argv[1:]:
 if c.startswith('install:'):
  check()
  assert not (p/'installed').exists() and not installed()
  label=c.split(':')[1]
  apk=p/(label+'.apk')
  print(adb('install','--no-incremental',str(apk),t=80))
  assert installed()=='package:'+pkg
  (p/'installed').write_text(label)
  print('apk sha256',hashlib.sha256(apk.read_bytes()).hexdigest())
 elif c=='remove':clean()
 else:run(c)
