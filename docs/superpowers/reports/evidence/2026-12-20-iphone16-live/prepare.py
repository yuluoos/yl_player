"""Reproduce the offline iPhone live fixtures in a disposable example copy."""
import hashlib
from pathlib import Path
import struct
import subprocess

base = Path("assets/test_media/dash")
source = base.parent / "h264_aac.flv"
digest = "cfe009b1b03b6cacf4ae9f037eed4441a32b99508d4fabccb429bea439cf570b"
if hashlib.sha256(source.read_bytes()).hexdigest() != digest or any(base.glob("owned*")):
    raise SystemExit("Use an unmodified example copy with the expected sample")

def ffmpeg(*args):
    subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", *args], check=True)

ffmpeg("-stream_loop", "-1", "-i", source, "-t", "135", "-map", "0:v", "-map", "0:a",
       "-c", "copy", "-flvflags", "no_duration_filesize", "-f", "flv", base / "owned.flv")
ffmpeg("-i", base / "owned.flv", "-map", "0:v", "-map", "0:a", "-c", "copy",
       "-hls_time", "2", "-hls_list_size", "0", "-hls_segment_filename", base / "owned%d.ts",
       "-f", "hls", base / "owned.m3u8")
# The phone sends a scripted handshake and replays the following timed records.
# Each record holds milliseconds, byte length and one RTMP message.
def amf(value):
    if value is None:
        return b"\x05"
    if isinstance(value, str):
        data = value.encode()
        return b"\x02" + struct.pack(">H", len(data)) + data
    if isinstance(value, dict):
        items = b"".join(amf(k)[1:] + amf(v) for k, v in value.items())
        return b"\x03" + items + b"\x00\x00\x09"
    return b"\x00" + struct.pack(">d", value)


output = bytearray()


def packet(kind, stream, ms, payload):
    header = (b"\x03" + ms.to_bytes(3, "big") + len(payload).to_bytes(3, "big")
              + bytes([kind]) + stream.to_bytes(4, "little"))
    chunks = b"\xc3".join(payload[i:i + 128] for i in range(0, len(payload), 128))
    output.extend(struct.pack(">II", ms, len(header) + len(chunks)) + header + chunks)


for stream, command in [
    (0, ["_result", 1, None, {"code": "NetConnection.Connect.Success"}]),
    (0, ["_result", 2, None, 1]),
    (1, ["onStatus", 0, None, {"code": "NetStream.Play.Start", "level": "status"}]),
]:
    packet(20, stream, 0, b"".join(map(amf, command)))

data = (base / "owned.flv").read_bytes()
offset = 13
while offset < len(data):
    kind = data[offset]
    size = int.from_bytes(data[offset + 1:offset + 4], "big")
    ms = int.from_bytes(data[offset + 4:offset + 7], "big") + (data[offset + 7] << 24)
    payload = data[offset + 11:offset + 11 + size]
    if kind in (8, 9) and not (kind == 9 and payload[1] == 2):
        packet(kind, 1, ms, payload)
    offset += size + 15
if offset != len(data):
    raise SystemExit("Incomplete FLV tag")
(base / "owned.bin").write_bytes(output)
