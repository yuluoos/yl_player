import subprocess as sp

app = 'dev.ylplayer.acceptance.hdrload'


def sample():
    # One app-only central band, from y=1560 through y=1952, for both
    # the frame marker and the white text at y=1803..1952. No images stored.
    size=5760*393
    cmd=('if dumpsys window | grep mCurrentFocus | grep -qF '+app+'; then '
         'date +%s%N; screencap 2>/dev/null | tail -c +8985617 | head -c '+str(size)+'; date +%s%N; fi')
    data=sp.check_output(['adb','exec-out',cmd],timeout=6)
    if len(data)!=size+40:
        return None
    stripe=[data[20+4*(22+i*45)+1] for i in range(32)]
    pairs=list(zip(stripe,stripe[16:]))
    mark=sum((a>b)<<(15-i) for i,(a,b) in enumerate(pairs))
    valid=min(abs(a-b) for a,b in pairs)>=22 and mark>>12==10
    if not valid: return None
    left,right,count = 1440,-1,0
    for y in range(243,393):
        start=20+5760*y+4*330+2
        row=data[start:start+4*780:4]
        lit=[x for x,v in enumerate(row,330) if v>140]
        if lit:
            left=min(left,lit[0])
            right=max(right,lit[-1])
            count+=len(lit)
    return [int(data[:19])//1000000,int(data[-20:])//1000000,mark & 4095,count,left,right]
