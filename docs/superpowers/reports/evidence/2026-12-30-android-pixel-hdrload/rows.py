import subprocess as sp

app = 'dev.ylplayer.acceptance.hdrload'


def sample():
    # Only request the central marker row when this clear test app is in front.
    cmd=('if dumpsys window | grep mCurrentFocus | grep -qF '+app+'; then '
         'date +%s%N; screencap 2>/dev/null | tail -c +8985617 | head -c 5760; date +%s%N; fi')
    data=sp.check_output(['adb','exec-out',cmd],timeout=6)
    if len(data)!=5800:
        return None
    line=data[20:5780]
    stripe=[line[4*(22+i*45)+1] for i in range(32)]
    pairs=list(zip(stripe,stripe[16:]))
    mark=sum((a>b)<<(15-i) for i,(a,b) in enumerate(pairs))
    valid=min(abs(a-b) for a,b in pairs)>=22 and mark>>12==10
    return [int(data[:19])//1000000,int(data[-20:])//1000000,(mark & 4095) if valid else -1]
