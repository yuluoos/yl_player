"""Run the Apple RTMP fault test against FFmpeg's own RTMP listener.

Run from the repository root. Supply an output JSON path and the test command.
The control proxy is the one used for MediaMTX. Each reader gets a fresh FFmpeg
process because its RTMP listener serves one connection.
"""
import asyncio
import hashlib
import json
from pathlib import Path
import shutil
import socket
import sys

sys.path.insert(0, str(Path.cwd() / "tool/rtmp_acceptance"))
from run import Proxy

LOOPBACK = "127.0.0.1"
MEDIA = Path("tool/consumer_fixtures/apple_flutter/Resources/h264_aac.flv")


async def pipe(reader, writer):
    while block := await reader.read(65536):
        writer.write(block)
        await writer.drain()


async def serve(receipt, command):
    if hashlib.sha256(MEDIA.read_bytes()).hexdigest() != "cfe009b1b03b6cacf4ae9f037eed4441a32b99508d4fabccb429bea439cf570b":
        raise ValueError("Unexpected RTMP fixture")
    ffmpeg = shutil.which("ffmpeg")
    if not ffmpeg:
        raise FileNotFoundError("ffmpeg")
    proxy = Proxy()
    sessions = set()
    listeners = []
    failures = []
    opened = 0
    closed = 0

    async def stream(client, output):
        nonlocal opened, closed
        owner = asyncio.current_task()
        sessions.add(owner)
        reader = None
        process = None
        pending = []
        try:
            with socket.socket() as reservation:
                reservation.bind((LOOPBACK, 0))
                port = reservation.getsockname()[1]
            process = await asyncio.create_subprocess_exec(
                ffmpeg, "-nostdin", "-loglevel", "error", "-re", "-stream_loop", "-1",
                "-i", str(MEDIA), "-c", "copy", "-listen", "1", "-f", "flv",
                f"rtmp://{LOOPBACK}:{port}/live/owned",
                stdout=asyncio.subprocess.DEVNULL, stderr=asyncio.subprocess.DEVNULL,
            )
            for _ in range(100):
                if process.returncode is not None:
                    raise RuntimeError("FFmpeg listener exited during startup")
                try:
                    upstream, reader = await asyncio.open_connection(LOOPBACK, port)
                    break
                except ConnectionRefusedError:
                    await asyncio.sleep(0.04)
            else:
                raise TimeoutError("FFmpeg listener startup")
            opened += 1
            pending = [asyncio.create_task(pipe(client, reader)), asyncio.create_task(pipe(upstream, output))]
            done, _ = await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        except (ConnectionResetError, BrokenPipeError):
            pass
        except Exception as error:
            failures.append(type(error).__name__)
        finally:
            for task in pending:
                task.cancel()
            await asyncio.gather(*pending, return_exceptions=True)
            output.close()
            if reader:
                reader.close()
                closed += 1
            if process and process.returncode is None:
                process.terminate()
                try:
                    await asyncio.wait_for(process.wait(), 3)
                except asyncio.TimeoutError:
                    process.kill()
                    await process.wait()
            sessions.discard(owner)

    result = None
    child = None
    try:
        for callback, port in [(stream, 19350), (proxy.reader, 19351), (proxy.control, 19352)]:
            listeners.append(await asyncio.start_server(callback, LOOPBACK, port))
        child = await asyncio.create_subprocess_exec(*command)
        result = await asyncio.wait_for(child.wait(), 600)
    finally:
        if child is not None and child.returncode is None:
            child.terminate()
            await child.wait()
        for listener in listeners:
            listener.close()
        cleanup = await proxy.close()
        tasks = list(sessions)
        for task in tasks:
            task.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)
        for listener in listeners:
            await listener.wait_closed()
        report = dict(commandExit=result, proxy=proxy.stats(), cleanup=cleanup,
                      ffmpegReaders=opened, closedReaders=closed, errors=failures)
        receipt.write_text(json.dumps(report, indent=2) + "\n")
    if failures or not cleanup["complete"] or opened != closed:
        raise RuntimeError("Fixture or cleanup failed")
    return result


if __name__ == "__main__":
    raise SystemExit(asyncio.run(serve(Path(sys.argv[1]), sys.argv[2:])))
