"""Local video clock for HLS, FLV and RTMP. Only the two device-facing ports need USB reverse."""
import asyncio
import hashlib
from pathlib import Path
import re
import tarfile
import time


def frame(n):
    if not 0 <= n < 4096:
        raise ValueError('frame id overflow')
    tag = n | 0xA000
    line = b''.join(bytes([166 if value & (1 << bit) else 76])*10
                    for value in (tag, tag ^ 65535) for bit in reversed(range(16)))
    return line * 180


class Source:
    def __init__(self, folder, protocol):
        self.folder, self.protocol = folder, protocol
        self.origin = time.monotonic_ns()
        self.receipt = dict(protocol=protocol, sourceUs=[], phases={}, connections=0, withheld=0)
        self.hold_until = 0
        self.children, self.servers, self.jobs = [], [], []

    def now(self):
        return (time.monotonic_ns() - self.origin)//1000

    async def emit(self, process):
        times = self.receipt['sourceUs']
        start, offset = self.now(), len(times)
        try:
            while True:
                n = len(times)
                data = frame(n)
                await asyncio.sleep(max(0, (start+(n-offset)*100000-self.now())/1e6))
                times.append(self.now())
                process.stdin.write(data)
                await process.stdin.drain()
        except (BrokenPipeError, ConnectionResetError):
            return

    async def encoder(self, *outputs):
        proc = await asyncio.create_subprocess_exec(
            'ffmpeg', '-nostdin', '-loglevel', 'error', '-f', 'rawvideo', '-pixel_format', 'gray',
            '-video_size', '320x180', '-framerate', '10', '-i', 'pipe:0', '-f', 'lavfi',
            '-i', 'anullsrc=r=48000:cl=stereo', '-c:a', 'aac', '-b:a', '64k',
            '-c:v', 'libx264', '-pix_fmt', 'yuv420p', '-threads:v', '1', '-preset', 'ultrafast',
            '-tune', 'zerolatency', '-g', '10', '-sc_threshold', '0', '-flush_packets', '1',
            *outputs, stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE,
            cwd=self.folder)
        self.children.append(proc)
        self.jobs.append(asyncio.create_task(self.emit(proc)))
        return proc

    async def send(self, writer, data):
        remaining = self.hold_until - self.now()
        if remaining > 0:
            self.receipt['withheld'] += 1
            await asyncio.sleep(remaining / 1e6)
        writer.write(data)
        await writer.drain()

    async def clock(self, reader, writer):
        try:
            request = await reader.readuntil(b'\r\n\r\n')
            path = request.split()[1][1:].decode('ascii')
            now = self.now()
            if path in ('smooth', 'low', 'hold', 'restore', 'reopen'):
                self.receipt['phases'][path] = now
                if path == 'hold':
                    self.hold_until = now + 4000000
            body = str(now).encode()
            writer.write(b'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n' % len(body) + body)
            await writer.drain()
        finally:
            writer.close()

    async def relay(self, reader, writer):
        upstream = None
        self.receipt['connections'] += 1
        try:
            if self.protocol == 'rtmp':
                remote, upstream = await asyncio.open_connection('127.0.0.1', 48945)

                async def forward():
                    try:
                        while data := await reader.read(65536):
                            upstream.write(data)
                            await upstream.drain()
                    finally:
                        upstream.close()
                self.jobs.append(asyncio.create_task(forward()))
                while data := await remote.read(65536):
                    await self.send(writer, data)
                return
            request = await reader.readuntil(b'\r\n\r\n')
            path = request.split()[1][1:].decode('ascii')
            if self.protocol == 'hls' and re.fullmatch(r'test(?:\.m3u8|[0-9]+\.ts)', path):
                body = (self.folder / path).read_bytes()
                mime = b'video/mp2t' if path.endswith('ts') else b'application/vnd.apple.mpegurl'
                await self.send(writer, b'HTTP/1.1 200 OK\r\nContent-Type: %s\r\nConnection: close\r\nContent-Length: %d\r\n\r\n' % (mime, len(body)) + body)
            elif self.protocol == 'flv' and path == 'test.flv':
                proc = await self.encoder('-flvflags', 'no_duration_filesize', '-f', 'flv', 'pipe:1')
                try:
                    await self.send(writer, b'HTTP/1.1 200 OK\r\nContent-Type: video/x-flv\r\nConnection: close\r\n\r\n')
                    while data := await proc.stdout.read(65536):
                        await self.send(writer, data)
                finally:
                    if proc.returncode is None:
                        proc.kill()
        except (ConnectionError, asyncio.IncompleteReadError):
            pass
        finally:
            if upstream:
                upstream.close()
            writer.close()

    async def start(self, peer):
        if self.protocol == 'rtmp':
            archive = peer/'mediamtx.tar.gz'
            assert hashlib.sha256(archive.read_bytes()).hexdigest() == '25e20ed41611f1f3103b8359585210b29b11b69fa0d9e11bd11b92f7bbcb42ef'
            with tarfile.open(archive) as package:
                assert package.extractfile('mediamtx').read() == (peer/'mediamtx').read_bytes()
            config = self.folder/'peer.yml'
            config.write_text('logLevel: error\nrtsp: false\nrtmp: true\nrtmpAddress: 127.0.0.1:48945\nhls: false\nwebrtc: false\nsrt: false\nmoq: false\napi: false\nmetrics: false\npprof: false\nplayback: false\npaths:\n  live/test:\n')
            self.children.append(await asyncio.create_subprocess_exec(peer/'mediamtx', config))
            await asyncio.sleep(1)
            assert self.children[-1].returncode is None
            await self.encoder('-f', 'flv', 'rtmp://127.0.0.1:48945/live/test')
            await asyncio.sleep(2)
        elif self.protocol == 'hls':
            await self.encoder('-f', 'hls', '-hls_time', '1', '-hls_list_size', '10',
                               '-hls_flags', 'temp_file+independent_segments', 'test.m3u8')
            await asyncio.sleep(9)
            assert (self.folder/'test.m3u8').exists()
        assert all(p.returncode is None for p in self.children)
        for handler, port in [(self.clock, 48943), (self.relay, 48944)]:
            self.servers.append(await asyncio.start_server(handler, '127.0.0.1', port))

    async def close(self):
        for server in self.servers:
            server.close()
            await server.wait_closed()
        for job in self.jobs:
            job.cancel()
        for proc in reversed(self.children):
            if proc.returncode is None:
                proc.kill()
            await proc.wait()
