import asyncio
from pathlib import Path
import ssl
import subprocess
import tempfile
import unittest

import secure


class DebugResourcesTest(unittest.TestCase):
    def test_existing_override_survives_and_partial_anchor_is_removed(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp)
            (app / 'trusted.pem').write_bytes(b'temporary')
            src = app / 'android/app/src'
            for variant in ('main', 'debug'):
                config = src / variant / 'res/xml/yl_loopback_network_security.xml'
                config.parent.mkdir(parents=True)
                config.write_bytes(b'existing')
            anchor = src / 'debug/res/raw/yl_rtmps_ca.pem'
            with self.assertRaises(FileExistsError):
                with secure.debug_resources(app, app):
                    self.fail('must not replace existing config')
            self.assertEqual(config.read_bytes(), b'existing')
            self.assertFalse(anchor.exists())
            config.unlink()
            with self.assertRaises(InterruptedError):
                with secure.debug_resources(app, app):
                    self.assertEqual(anchor.read_bytes(), b'temporary')
                    self.assertIn('127.0.0.1', config.read_text())
                    raise InterruptedError()
            self.assertFalse(anchor.exists())
            self.assertFalse(config.exists())


class CertificateTest(unittest.IsolatedAsyncioTestCase):
    async def test_supplied_chain_keeps_hostname_and_issuer_failures_distinct(self):
        asyncio.get_running_loop().set_debug(False)
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            chain, key = directory / 'server.pem', directory / 'server.key'
            host = 'test.example'
            await asyncio.to_thread(subprocess.run, [
                'openssl', 'req', '-x509', '-newkey', 'rsa:2048', '-nodes', '-days', '1',
                '-subj', '/CN=' + host, '-addext', 'subjectAltName=DNS:' + host,
                '-keyout', str(key), '-out', str(chain),
            ], check=True, stderr=subprocess.PIPE)
            peers = await asyncio.to_thread(lambda: list(secure.certificates(directory, host, chain, key)))
            self.assertEqual([port for port, _ in peers], [19353, 19354, 19355])
            self.assertFalse((directory / 'trusted.pem').exists())
            client = ssl.create_default_context(cafile=str(chain))
            for port, context in peers:
                with self.subTest(port=port):
                    server = await asyncio.start_server(
                        lambda reader, writer: writer.close(), '127.0.0.1', 0, ssl=context)
                    async with server:
                        name = 'wrong.invalid' if port == 19354 else host
                        connect = asyncio.open_connection(*server.sockets[0].getsockname(),
                                                          ssl=client, server_hostname=name)
                        if port == 19353:
                            _, writer = await connect
                            writer.close()
                            await writer.wait_closed()
                        else:
                            with self.assertRaises(ssl.SSLCertVerificationError) as error:
                                await connect
                            expected = 'Hostname mismatch' if port == 19354 else 'issuer'
                            self.assertIn(expected, error.exception.verify_message)

    async def test_only_correct_identity_and_issuer_are_accepted(self):
        # The two negative handshakes deliberately reset the server side.
        asyncio.get_running_loop().set_debug(False)
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            servers = await asyncio.to_thread(lambda: list(secure.certificates(directory)))
            client = ssl.create_default_context(cafile=str(directory / 'trusted.pem'))
            for port, context in servers:
                with self.subTest(port=port):
                    server = await asyncio.start_server(
                        lambda reader, writer: writer.close(), '127.0.0.1', 0, ssl=context)
                    async with server:
                        address = server.sockets[0].getsockname()
                        connect = asyncio.open_connection(*address, ssl=client)
                        if port == 19353:
                            _, writer = await connect
                            writer.close()
                            await writer.wait_closed()
                        else:
                            with self.assertRaises(ssl.SSLCertVerificationError) as error:
                                await connect
                            if port == 19354:
                                self.assertIn('IP address mismatch', error.exception.verify_message)
                            else:
                                self.assertIn('issuer', error.exception.verify_message)
