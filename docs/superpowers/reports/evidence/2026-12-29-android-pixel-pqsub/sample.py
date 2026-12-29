"""Generate the 20 second PQ video fixture. Pass a new MP4 output path."""
import struct
import subprocess
import sys


def sample(n):
    return struct.pack('<H', n)


def frame(i):
    code = 0xA000 | i
    line = b''.join(sample(625 if v & (1 << b) else 140) * 20
                    for v in (code, 65535 ^ code) for b in reversed(range(16)))
    return (sample(255) * 640 * 60 + line * 170 +
            sample(190) * 640 * 130 + sample(512) * (640 * 180))


def write(path):
    params = (
        'pools=2:log-level=error:keyint=25:min-keyint=25:scenecut=0:bframes=0:'
        'repeat-headers=1:hdr10=1:colorprim=9:transfer=16:colormatrix=9:'
        'master-display=G(13250,34500)B(7500,3000)R(34000,16000)'
        'WP(15635,16450)L(10000000,1):max-cll=600,200'
    )
    args = [
        'ffmpeg', '-loglevel', 'error', '-n', '-f', 'rawvideo',
        '-pix_fmt', 'yuv420p10le', '-s', '640x360', '-framerate', '25',
        '-i', 'pipe:0', '-c:v', 'libx265', '-preset', 'ultrafast',
        '-x265-params', params, '-color_primaries', 'bt2020',
        '-color_trc', 'smpte2084', '-colorspace', 'bt2020nc',
        '-tag:v', 'hvc1', '-movflags', '+faststart', path,
    ]
    with subprocess.Popen(args, stdin=subprocess.PIPE) as process:
        for i in range(500):
            process.stdin.write(frame(i))
    if process.returncode:
        raise subprocess.CalledProcessError(process.returncode, args)


if __name__ == '__main__':
    write(sys.argv[1])
