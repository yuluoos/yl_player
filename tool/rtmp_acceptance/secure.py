"""Loopback RTMPS with either a disposable debug CA or Android system trust."""
import asyncio
import contextlib
from datetime import datetime, timedelta, timezone
import json
import os
from pathlib import Path
import re
import ssl
import subprocess
import sys
import tempfile

import run


def certificates(directory, host=None, chain=None, key=None):
    def openssl(*args):
        subprocess.run(['openssl', *args], cwd=directory, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    # The device clock can trail the issuing host. Keep verification enabled
    # and allow five minutes of skew on the short-lived test certificates.
    start = (datetime.now(timezone.utc) - timedelta(minutes=5)).strftime('%Y%m%d%H%M%SZ')

    def ca(name):
        openssl('req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1', '-not_before', start,
                '-subj', '/CN=YL Test ' + name, '-keyout', name + '.key',
                '-out', name + '.pem', '-addext', 'basicConstraints=critical,CA:TRUE',
                '-addext', 'keyUsage=critical,keyCertSign,cRLSign')

    if host is None:
        ca('trusted')
    else:
        if not re.fullmatch(r'[a-z0-9.-]+', host) or host == 'wrong.invalid':
            raise ValueError('Expected a lowercase test DNS name')
        # Use the very same chain for the positive and wrong-host cases.
        for port in (19353, 19354):
            ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            ctx.minimum_version = ssl.TLSVersion.TLSv1_2
            ctx.load_cert_chain(chain, key)
            yield port, ctx
    ca('unknown')
    openssl('req', '-new', '-newkey', 'rsa:2048', '-nodes', '-keyout', 'leaf.key',
            '-out', 'leaf.csr', '-subj', '/CN=loopback.invalid')
    leaves = [(19355, 'unknown', 'DNS:' + host if host else 'IP:127.0.0.1')]
    if host is None:
        leaves[:0] = [(19353, 'trusted', 'IP:127.0.0.1'), (19354, 'trusted', 'DNS:wrong.invalid')]
    for port, issuer, san in leaves:
        (directory / 'extensions').write_text(
            'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n'
            'subjectAltName=' + san + '\n')
        openssl('x509', '-req', '-in', 'leaf.csr', '-days', '1', '-not_before', start, '-set_serial',
                str(port), '-CA', issuer + '.pem', '-CAkey', issuer + '.key',
                '-extfile', 'extensions', '-out', 'leaf.pem')
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        ctx.minimum_version = ssl.TLSVersion.TLSv1_2
        ctx.load_cert_chain(directory / 'leaf.pem', directory / 'leaf.key')
        yield port, ctx


@contextlib.contextmanager
def debug_resources(app, directory):
    res = app / 'android/app/src/debug/res'
    if not (app / 'android/app/src/main/res/xml/yl_loopback_network_security.xml').is_file():
        raise ValueError('Expected a disposable copy of the Android loopback app')
    with contextlib.ExitStack() as stack:
        def write(relative, data):
            path = res / relative
            path.parent.mkdir(parents=True, exist_ok=True)
            with path.open('xb') as out:
                stack.callback(path.unlink, missing_ok=True)
                out.write(data)

        write('raw/yl_rtmps_ca.pem', (directory / 'trusted.pem').read_bytes())
        write('xml/yl_loopback_network_security.xml', b"""<network-security-config>
    <base-config cleartextTrafficPermitted="false" />
    <domain-config cleartextTrafficPermitted="true">
        <domain includeSubdomains="false">127.0.0.1</domain>
        <trust-anchors><certificates src="@raw/yl_rtmps_ca" /></trust-anchors>
    </domain-config>
</network-security-config>
""")
        yield


async def pump(reader, writer):
    while block := await reader.read(65536):
        writer.write(block)
        await writer.drain()


async def main(app, command, host=None):
    active = set()
    handshakes = {19353: 0, 19354: 0, 19355: 0}
    matched_sni = dict.fromkeys(handshakes, 0)

    def check_name(port):
        def record(sock, name, context):
            if name == ('wrong.invalid' if port == 19354 else host):
                matched_sni[port] += 1
        return record

    async def forward(reader, writer):
        task = asyncio.current_task()
        active.add(task)
        pipes = []
        upstream = None
        try:
            port = writer.get_extra_info('sockname')[1]
            handshakes[port] += 1
            if port != 19353:
                return
            print('RTMPS protocol:', writer.get_extra_info('ssl_object').version(), flush=True)
            source, upstream = await asyncio.open_connection('127.0.0.1', 19351)
            pipes = [asyncio.create_task(pump(source, writer)),
                     asyncio.create_task(pump(reader, upstream))]
            await asyncio.wait(pipes, return_when=asyncio.FIRST_COMPLETED)
        finally:
            for pipe in pipes:
                pipe.cancel()
            if upstream:
                upstream.close()
            writer.close()
            await asyncio.gather(*pipes, return_exceptions=True)
            active.discard(task)

    with tempfile.TemporaryDirectory() as tmp:
        directory = Path(tmp)
        if host is None:
            peers = list(certificates(directory))
            resources = debug_resources(app, directory)
        else:
            peers = list(certificates(directory, host, os.environ.pop('YL_RTMPS_FULLCHAIN'),
                                      os.environ.pop('YL_RTMPS_KEY')))
            resources = contextlib.nullcontext()
        servers = []
        try:
            for port, ctx in peers:
                if host is not None:
                    ctx.set_servername_callback(check_name(port))
                servers.append(await asyncio.start_server(
                    forward, '127.0.0.1', port, ssl=ctx, ssl_handshake_timeout=10))
            with resources:
                result = await run.main(command)
        finally:
            for server in servers:
                server.close()
            for task in list(active):
                task.cancel()
            await asyncio.gather(*active, return_exceptions=True)
            print('RTMPS handshakes:', json.dumps(handshakes))
            if host is not None:
                print('RTMPS matching SNI:', json.dumps(matched_sni))
        if result == 0 and host is not None and (
                handshakes[19353] != 1 or any(count != 1 for count in matched_sni.values())):
            raise RuntimeError('Expected one connection with the correct SNI per listener')
        # Only the valid listener may authenticate. A failed candidate may
        # require one live reopen to restore the previous decoder lease.
        if result == 0 and (not 1 <= handshakes[19353] <= 3 or
                            handshakes[19354] or handshakes[19355]):
            raise RuntimeError('Unexpected authenticated TLS connection count')
        return result


if __name__ == '__main__':
    if len(sys.argv) >= 5 and sys.argv[1] == '--system' and sys.argv[3] == '--':
        raise SystemExit(asyncio.run(main(None, sys.argv[4:], host=sys.argv[2])))
    if len(sys.argv) >= 4 and sys.argv[2] == '--' and sys.argv[1] != '--system':
        raise SystemExit(asyncio.run(main(Path(sys.argv[1]), sys.argv[3:])))
    raise SystemExit('secure.py (DISPOSABLE_EXAMPLE | --system HOST) -- COMMAND ...')
