"""Test-only single CONNECT tunnel. No certificate, request or response inspection."""
import selectors
import socket
import socketserver
import threading

PORT = 48933
HOST = 'www.googleapis.com'


class Tunnel(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        client.settimeout(12)
        header = bytearray()
        while len(header) < 4096 and not header.endswith(b'\r\n\r\n'):
            chunk = client.recv(1)
            if not chunk:
                return
            header.extend(chunk)
        if (not header.endswith(b'\r\n\r\n') or
                header.split(b'\r\n', 1)[0] != b'CONNECT www.googleapis.com:443 HTTP/1.1' or
                self.server.used):
            client.sendall(b'HTTP/1.1 403 Forbidden\r\nConnection: close\r\n\r\n')
            return
        self.server.used = True
        with socket.create_connection((HOST, 443), timeout=7) as upstream:
            client.sendall(b'HTTP/1.1 200 Connection Established\r\n\r\n')
            self.server.connected = True
            with selectors.DefaultSelector() as poll:
                poll.register(client, selectors.EVENT_READ, upstream)
                poll.register(upstream, selectors.EVENT_READ, client)
                while events := poll.select(timeout=15):
                    for key, _ in events:
                        data = key.fileobj.recv(16384)
                        if not data:
                            return
                        key.data.sendall(data)


class Relay(socketserver.TCPServer):
    used = False
    connected = False

    def handle_error(self, request, client_address):
        pass


if __name__ == '__main__':
    import os
    from pathlib import Path
    import subprocess
    import sys
    work = Path(os.environ['b'])
    key = 'tcp:' + str(PORT)
    with Relay(('127.0.0.1', PORT), Tunnel) as server:
        subprocess.run(['adb', 'reverse', '--no-rebind', key, key], check=True)
        try:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            subprocess.run([sys.executable, '-B', work/'prun.py', 'provision'], check=True)
        finally:
            subprocess.run(['adb', 'reverse', '--remove', key], check=True)
            server.shutdown()
            print('CONNECT accepted', server.used, 'upstream connected', server.connected)
