"""Smoke-test the installed gateways against a loopback ICY fixture (Python 3.8+)."""

import os
import shutil
import socket
import subprocess
import tempfile
import time
from contextlib import closing
from http.client import HTTPConnection, parse_headers
from pathlib import Path

DEPLOY = Path(__file__).resolve().parents[1] / "deploy"
HOST = "127.0.0.1"


def configure(name, directory, port, upstream):
    filename = "Caddyfile" if name == "caddy" else "nginx.conf"
    config = (DEPLOY / filename).read_text()
    if name == "caddy":
        old = "radio.example.com {"
        new = f"http://{HOST}:{port} {{\n\tbind {HOST}"
        config = "{\n\tadmin off\n\tauto_https off\n}\n" + config
        args = ["run", "--config", filename]
    else:
        old = "listen 80;"
        new = f"listen {HOST}:{port};"
        # Override absolute paths compiled into packaged nginx builds.
        config = """daemon off; master_process off;
pid nginx.pid; lock_file nginx.lock; error_log stderr;
events {}
http {
    access_log off; gzip on; gzip_types audio/aac;
    client_body_temp_path body; proxy_temp_path proxy;
    fastcgi_temp_path fastcgi; scgi_temp_path scgi; uwsgi_temp_path uwsgi;
""" + config + "}\n"
        args = ["-e", "stderr", "-p", directory, "-c", filename]
    if config.count(old) != 1 or config.count("127.0.0.1:8000") != 1:
        raise ValueError(f"Cannot isolate {filename}; check listener and upstream")
    config = config.replace(old, new).replace("127.0.0.1:8000", f"{HOST}:{upstream}")
    (Path(directory) / filename).write_text(config)
    return [name, *args]


def probe(process, port, backend, metadata):
    with closing(HTTPConnection(HOST, port, timeout=3)) as client:
        deadline = time.monotonic() + 3
        while True:
            try:
                client.connect()
                break
            except ConnectionRefusedError:
                if process.poll() is not None or time.monotonic() >= deadline:
                    raise
                time.sleep(0.025)
        headers = {"Accept-Encoding": "gzip"}
        if metadata:
            headers["Icy-MetaData"] = "1"
        client.request("GET", "/stream?format=aac", headers=headers)
        with backend.accept()[0] as origin, origin.makefile("rb") as request:
            origin.settimeout(3)
            assert request.readline().split()[:2] == [b"GET", b"/stream?format=aac"]
            received = parse_headers(request)
            assert received.get("Icy-MetaData") == headers.get("Icy-MetaData")
            assert received.get("Accept-Encoding") in (None, "identity")
            origin.sendall(b"HTTP/1.0 200 OK\r\nContent-Type: audio/aac\r\n"
                           b"Connection: close\r\nicy-name: Test\r\n"
                           + (b"icy-metaint: 4\r\n" if metadata else b"") + b"\r\nABCD")
            with client.getresponse() as response:
                assert response.status == 200 and not response.getheader("Content-Encoding")
                assert response.getheader("Content-Type") == "audio/aac"
                assert response.getheader("icy-name") == "Test"
                assert response.getheader("icy-metaint") == ("4" if metadata else None)
                # Both reads must complete before the origin closes the stream.
                assert response.read(4) == b"ABCD"
                data = b"\x01StreamTitle='X';EFGH\x00" if metadata else b"EFGH"
                origin.sendall(data)
                assert response.read(len(data)) == data


def test(name):
    with tempfile.TemporaryDirectory() as tmp, socket.create_server((HOST, 0)) as backend:
        backend.settimeout(3)
        with socket.socket() as listener:
            listener.bind((HOST, 0))
            port = listener.getsockname()[1]
            command = configure(name, tmp, port, backend.getsockname()[1])
        env = dict(os.environ, HOME=tmp, XDG_CONFIG_HOME=tmp, XDG_DATA_HOME=tmp)
        with subprocess.Popen(command, cwd=tmp, env=env) as process:
            try:
                for metadata in (True, False):
                    probe(process, port, backend, metadata)
            finally:
                process.terminate()
                try:
                    process.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    process.kill()


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Gateway checks require Python assertions; disable -O.")
    for gateway in ("caddy", "nginx"):
        if shutil.which(gateway):
            test(gateway)
            print("PASS", gateway)
        else:
            print("SKIP", gateway, "(not on PATH)")
