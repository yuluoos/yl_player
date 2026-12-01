"""Serve one self-signed RTMPS transport on loopback while running a test command."""
import json
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading

def check(receipt, command):
    events = []
    with tempfile.TemporaryDirectory(prefix="rtmps-fixture-") as tmp:
        key = Path(tmp) / "key.pem"
        cert = Path(tmp) / "cert.pem"
        subprocess.run(
            ["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "1",
             "-subj", "/CN=localhost", "-addext", "subjectAltName=IP:127.0.0.1,DNS:localhost",
             "-keyout", str(key), "-out", str(cert)],
            check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(cert, key)
        stop = threading.Event()
        with socket.socket() as listener:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            listener.bind(("127.0.0.1", 19351))
            listener.listen()
            listener.settimeout(0.25)

            def accept():
                while not stop.is_set():
                    try:
                        conn, _ = listener.accept()
                    except socket.timeout:
                        continue
                    event = {"clientHello": False, "tlsEstablished": False}
                    events.append(event)
                    with conn:
                        conn.settimeout(4)
                        try:
                            event["clientHello"] = conn.recv(1, socket.MSG_PEEK) == b"\x16"
                            with context.wrap_socket(conn, server_side=True):
                                event["tlsEstablished"] = True
                        except (OSError, ssl.SSLError):
                            pass
            thread = threading.Thread(target=accept)
            thread.start()
            try:
                code = subprocess.run(command, timeout=360).returncode
            finally:
                stop.set()
                thread.join()
    receipt.write_text(json.dumps({"connections": events, "commandExit": code}, indent=2) + "\n")
    return code or int(events != [{"clientHello": True, "tlsEstablished": False}])

if __name__ == "__main__":
    raise SystemExit(check(Path(sys.argv[1]), sys.argv[2:]))
