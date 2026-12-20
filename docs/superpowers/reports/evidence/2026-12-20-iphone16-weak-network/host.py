"""Run the signed ios_live_baseline example against an owned USB-only relay."""
import asyncio
import contextlib
import hashlib
import json
import os
from pathlib import Path
import shutil
import socket
import subprocess
import sys
import tarfile
import time

from aggregate_live import make_plan, summarize_experiment
from live_fixture import LiveFixture, SOURCE, SOURCE_SHA256
from live_relay import LiveRelay
from network_profile import load_profiles

ROOT = Path.cwd()
NET = ROOT / 'tool/playback_network'
LOOP = '127.0.0.1'
BUNDLE = 'dev.ylplayer.ylPlayerExample'
PROFILE = load_profiles(NET / 'profiles.json')['down-and-recover-v1']
FFMPEG = shutil.which('ffmpeg')


def save(path, data):
    path.write_text(json.dumps(data, indent=2, allow_nan=False) + '\n')


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def unused_port():
    with socket.socket() as s:
        s.bind((LOOP, 0))
        return s.getsockname()[1]


@contextlib.contextmanager
def child(command, log, **kwargs):
    with log.open('wb') as dest:
        proc = subprocess.Popen(command, stdout=dest, stderr=subprocess.STDOUT, **kwargs)
        try:
            yield proc
        finally:
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(3)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


@contextlib.contextmanager
def publisher(trial, work, peer):
    protocol = trial['protocol']
    if protocol != 'rtmp':
        with LiveFixture(protocol, SOURCE, work / 'live', trial['runId'], FFMPEG) as fixture:
            if protocol == 'hls':
                # Start with a full live window, not a one-segment VOD-like playlist.
                until = time.monotonic() + 20
                while (fixture.output / 'live.m3u8').read_text().count('#EXTINF') < 6:
                    if time.monotonic() >= until:
                        raise TimeoutError('missing HLS window')
                    time.sleep(.2)
            yield fixture.port
        return
    port = unused_port()
    config = work / 'peer.yml'
    config.write_text(f"""logLevel: info
rtsp: false
rtmp: true
rtmpAddress: 127.0.0.1:{port}
hls: false
webrtc: false
srt: false
moq: false
api: false
metrics: false
pprof: false
playback: false
paths:
  all_others:
""")
    log = work / 'peer.log'
    with child([str(peer / 'mediamtx'), str(config)], log) as server:
        until = time.monotonic() + 12
        while f'listener on 127.0.0.1:{port}' not in log.read_text():
            if server.poll() is not None or time.monotonic() >= until:
                raise RuntimeError('MediaMTX failed to start')
            time.sleep(.1)
        with child([FFMPEG, '-nostdin', '-hide_banner', '-loglevel', 'warning', '-re',
                    '-stream_loop', '-1', '-i', str(SOURCE), '-c', 'copy', '-f', 'flv',
                    f'rtmp://127.0.0.1:{port}/live/owned'], work / 'publish.log') as pub:
            time.sleep(2)
            if pub.poll() is not None or 'publishing' not in log.read_text():
                raise RuntimeError('publisher failed')
            yield port


async def transfer(reader, writer):
    while data := await reader.read(16384):
        writer.write(data)
        await writer.drain()


async def reserve(port, relay):
    # Unused reservations never contact LiveRelay. The app sends 0x01 before
    # forwarding a player socket, so each real connection has its own stream.
    while True:
        links, pending = [], []
        try:
            phone, device = await asyncio.open_connection(LOOP, port)
            links.append(device)
            if await phone.readexactly(1) != b'\x01':
                raise ValueError('unexpected device preface')
            media, server = await asyncio.open_connection(LOOP, relay.port)
            links.append(server)
            pending = [asyncio.create_task(transfer(phone, server)),
                       asyncio.create_task(transfer(media, device))]
            await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, asyncio.IncompleteReadError):
            await asyncio.sleep(.1)
        finally:
            for task in pending:
                task.cancel()
            for writer in links:
                writer.close()
            await asyncio.gather(*pending, return_exceptions=True)


async def capture(trial, work, target, relay, device, iproxy):
    tag = trial['runId']
    config = work / 'trial.json'
    save(config, dict(runId=tag, protocol=trial['protocol'], baselineMode=trial['baselineMode'],
                      profileId=PROFILE.id, profileHash=PROFILE.sha256, mediaHash=SOURCE_SHA256))
    args = ['xcrun', 'devicectl', 'device']
    with (work / 'copy.log').open('wb') as log:
        subprocess.run([*args, 'copy', 'to', '--device', device, '--domain-type', 'appDataContainer',
                        '--domain-identifier', BUNDLE, '--source', str(config),
                        '--destination', 'Documents/trial.json', '--timeout', '15'],
                       stdout=log, stderr=subprocess.STDOUT, check=True, timeout=25)
    proc = await asyncio.create_subprocess_exec(*args, 'process', 'launch', '--device', device,
        '--console', '--terminate-existing', BUNDLE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
    tasks = []
    try:
        with contextlib.ExitStack() as stack, target.open('w') as out, (work/'console.log').open('wb') as raw:
            async with asyncio.timeout(90):
                async for line in proc.stdout:
                    raw.write(line)
                    raw.flush()
                    if line.startswith(b'YL_USB_PORT='):
                        if tasks:
                            raise ValueError('duplicate launch')
                        phone_port = int(line.split(b'=')[1])
                        port = unused_port()
                        base = iproxy.parent.parent
                        paths = ':'.join(str(base / lib) for lib in ('libusbmuxd','libimobiledeviceglue','libplist'))
                        proxy = stack.enter_context(child([str(iproxy), '-u', device, '-l', '-s', LOOP,
                            f'{port}:{phone_port}'], work / 'proxy.log', env=dict(os.environ,DYLD_LIBRARY_PATH=paths)))
                        await asyncio.sleep(.3)
                        if proxy.poll() is not None:
                            raise RuntimeError('USB proxy did not start')
                        tasks = [asyncio.create_task(reserve(port, relay)) for _ in range(8)]
                    if line.startswith((b'YL_LIVE_', b'YL_DEVICE ', b'YL_USB_DONE=', b'YL_USB_FAILED=')):
                        out.write(line.decode().rstrip() + '\n')
                return await proc.wait()
    finally:
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        if proc.returncode is None:
            proc.terminate()
            await proc.wait()

async def main(device, copy, archive, work_root, iproxy, peer, name, attempts):
    assert sha(SOURCE) == SOURCE_SHA256
    bundle = peer / 'mediamtx.tar.gz'
    assert sha(bundle) == '25e20ed41611f1f3103b8359585210b29b11b69fa0d9e11bd11b92f7bbcb42ef'
    with tarfile.open(bundle) as tar:
        assert hashlib.sha256(tar.extractfile('mediamtx').read()).hexdigest() == sha(peer / 'mediamtx')
    manifest = json.loads((ROOT/'tool/release_readiness/inventory.json').read_text())
    conditions = dict(platform='ios', device='iPhone16', os='27.3', architecture='arm64',
        deviceKind='physical', buildMode='release', profileId=PROFILE.id, profileHash=PROFILE.sha256,
        sourceSha256=manifest['source']['sha256'], dependencySha256=sha(copy/'pubspec.lock'),
        artifactSha256=sha(copy/'baseline.app/Frameworks/App.framework/App'),mediaHash=SOURCE_SHA256)
    plan = make_plan(name, conditions, int(attempts), ['os-cache-uncontrolled'])
    archive.mkdir()
    work_root.mkdir()
    save(archive/'plan.json', plan)
    for trial in plan['trials']:
        tag = trial['runId']
        print('start',tag,flush=True)
        work = work_root / tag
        work.mkdir()
        files = {key:archive/(tag+'.'+suffix) for key,suffix in
                 [('capture','capture.log'),('connections','connections.jsonl'),('receipt','receipt.json')]}
        with publisher(trial,work,peer) as upstream, files['connections'].open('x') as log:
            relay=LiveRelay(PROFILE, log, run_id=tag,protocol=trial['protocol'],
                            media_hash=SOURCE_SHA256, upstream_port=upstream)
            await relay.start()
            try:
                result = await capture(trial,work,files['capture'],relay,device,iproxy)
            finally:
                await relay.close()
                save(files['receipt'],relay.receipt())
        trial['exitCode']=result
        trial['artifacts']={k:dict(path=p.name,sha256=sha(p)) for k,p in files.items()}
        save(archive/'experiment.json',plan)
        summary=summarize_experiment(plan, archive)
        row=next(x for x in summary['trials'] if x['runId']==tag)
        print('finish',tag,result,row['status'],relay.receipt()['recordedConnections'],flush=True)
        save(archive/'summary.json',summary)
        if row['status']!='eligible':
            return 1
    return 0 if summary['matrixComplete'] else 1


if __name__=='__main__':
    sys.exit(asyncio.run(main(sys.argv[1],*map(Path,sys.argv[2:7]),*sys.argv[7:])))
