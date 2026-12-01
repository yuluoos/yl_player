"""Run the installed RTMP Profile test app against the Mac's loopback fixture over USB."""
import argparse
import asyncio
import os
from pathlib import Path


async def copy_stream(reader, writer):
    while block := await reader.read(65536):
        writer.write(block)
        await writer.drain()


async def serve_fixture(usb_port, fixture_port):
    while True:
        writers = []
        tasks = []
        try:
            phone, wire = await asyncio.open_connection('127.0.0.1', usb_port)
            writers.append(wire)
            if await phone.readexactly(1) != b'\x01':
                raise ValueError('Unexpected fixture signal')
            downstream, peer = await asyncio.open_connection('127.0.0.1', fixture_port)
            writers.append(peer)
            tasks = [
                asyncio.create_task(copy_stream(phone, peer)),
                asyncio.create_task(copy_stream(downstream, wire)),
            ]
            await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        except (OSError, asyncio.IncompleteReadError):
            await asyncio.sleep(0.5)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)
            for writer in writers:
                writer.close()


async def run(options):
    artifacts = options.flutter_sdk / 'bin/cache/artifacts'
    libraries = ':'.join(str(artifacts / pkg) for pkg in ('libusbmuxd', 'libimobiledeviceglue', 'libplist'))
    forward = await asyncio.create_subprocess_exec(
        str(artifacts / 'libusbmuxd/iproxy'), '39151:19451', '39152:19452',
        '--local', '--source', '127.0.0.1', '--udid', options.device,
        env={**os.environ, 'DYLD_LIBRARY_PATH': libraries},
        stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
    )
    workers = []
    app = None
    try:
        await asyncio.sleep(0.3)
        if forward.returncode is not None:
            raise RuntimeError('Could not start the USB fixture')
        app = await asyncio.create_subprocess_exec(
            'xcrun', 'devicectl', 'device', 'process', 'launch', '--console',
            '--terminate-existing', '--device', options.device, options.bundle,
        )
        for usb, fixture in [(39151, 19351), (39152, 19352)]:
            workers.extend(asyncio.create_task(serve_fixture(usb, fixture)) for _ in range(4))
        return await asyncio.wait_for(app.wait(), timeout=300)
    finally:
        for worker in workers:
            worker.cancel()
        await asyncio.gather(*workers, return_exceptions=True)
        for process in (app, forward):
            if process is not None and process.returncode is None:
                process.terminate()
                await process.wait()


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--device', required=True)
    parser.add_argument('--flutter-sdk', required=True, type=Path)
    parser.add_argument('--bundle', required=True)
    raise SystemExit(asyncio.run(run(parser.parse_args())))
