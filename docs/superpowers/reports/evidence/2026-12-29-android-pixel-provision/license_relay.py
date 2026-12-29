"""Loopback to the single official license host. TLS terminates on Pixel and Google."""
import os
import selectors
import socket
import socketserver
import subprocess
import sys
import threading
from pathlib import Path

PORT = 48934


class Forward(socketserver.BaseRequestHandler):
    def handle(self):
        client = self.request
        client.settimeout(12)
        with socket.create_connection(('proxy.uat.widevine.com', 443), timeout=7) as peer:
            self.server.count += 1
            with selectors.DefaultSelector() as poll:
                poll.register(client, selectors.EVENT_READ, peer)
                poll.register(peer, selectors.EVENT_READ, client)
                while events := poll.select(timeout=15):
                    for key, _ in events:
                        data = key.fileobj.recv(16384)
                        if not data:
                            return
                        key.data.sendall(data)


class Local(socketserver.ThreadingTCPServer):
    allow_reuse_address = True
    daemon_threads = True
    count = 0

    def handle_error(self, request, client_address):
        pass


if __name__ == '__main__':
    work = Path(os.environ['b'])
    key = 'tcp:' + str(PORT)
    assert sys.argv[1:] and set(sys.argv[1:]) <= {'cenc','cbcs','faults','expire','renew'}
    with Local(('127.0.0.1', PORT), Forward) as server:
        subprocess.run(['adb', 'reverse', '--no-rebind', key, key], check=True)
        try:
            threading.Thread(target=server.serve_forever, daemon=True).start()
            subprocess.run([sys.executable, '-B', work/'prun.py', *sys.argv[1:]], check=True)
        finally:
            subprocess.run(['adb', 'reverse', '--remove', key], check=True)
            server.shutdown()
            print('upstream connections', server.count)
