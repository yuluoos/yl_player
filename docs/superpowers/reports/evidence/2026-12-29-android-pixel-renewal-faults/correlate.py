"""Match only harness output, known DRM error names and Android lifecycle events."""
from pathlib import Path
import re, os, json, subprocess, sys, urllib.parse, datetime
root=Path(__file__).resolve().parent
def adb(*args):
    return subprocess.check_output(['adb','logcat','-d',*args],text=True)
def collect(label):
    data=json.loads((root/(label+'.json')).read_bytes())
    mark=next(r for r in data['records'] if r.get('step')=='playing' or r.get('command'))
    uid='YL_WVT='+json.dumps(mark,separators=(',',':'))
    candidates={s.split()[2] for s in adb('-v','threadtime','-s','flutter:I').splitlines() if uid in s}
    if not candidates:
        ids=[pair[0] for pair in data['diagnostics']]
        candidates={s.split()[2] for s in adb('-v','threadtime','-s','YlPlayer:V').splitlines() if any(i in s for i in ids)}
    assert len(candidates)==1
    pid=candidates.pop()
    logs=adb('--pid='+pid,'-v','raw','-s','YlPlayer:V','flutter:I','ExoPlayerImplInternal:E')
    urls=re.findall(r'https?://[^\s]+',logs,re.I)
    metrics={'flutterDoc':sum(urllib.parse.urlparse(v).hostname=='docs.flutter.dev' for v in urls),
             'otherUrl':sum(urllib.parse.urlparse(v).hostname!='docs.flutter.dev' for v in urls),
             'licenseParse':adb('--pid='+pid,'-v','raw','-s','MediaDrm-JNI:E').count('ERROR_DRM_LICENSE_PARSE')}
    events=adb('--pid='+pid,'-b','events','-v','epoch','-s','wm_on_resume_called:I','wm_on_stop_called:I','wm_on_start_called:I','wm_on_restart_called:I','wm_on_paused_called:I')
    sequence=[]
    for s in events.splitlines():
        if 'dev.ylplayer.acceptance.pixelwv.MainActivity' in s:
            moment=round(1000*float(s.split()[0]))
            if not sequence: start=moment
            sequence.append([moment-start,re.search('wm_on_([a-z]+)_called',s)[1]])
    metrics['lifecycle']=sequence
    print(label,metrics)
    (root/(label+'.metrics.json')).write_text(json.dumps(metrics,indent=2)+'\n')
if __name__=='__main__':
    for label in sys.argv[1:]:collect(label)
