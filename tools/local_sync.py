"""Run the optional TTT draft store on this Mac's local network.

Start with: python3 tools/local_sync.py
The HTTPS certificate must be installed and trusted on each client device.
"""
import argparse
import hashlib
import json
import os
import secrets
import socket
import ssl
import subprocess
import tempfile
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ORIGIN = "https://bbackbagi2.github.io"
MAX_BODY = 80 * 1024 * 1024
PORT = 8766
LOCK = threading.Lock()


def save_atomic(path, content, mode=0o600):
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, temp = tempfile.mkstemp(dir=path.parent)
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "wb") as output:
            output.write(content)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temp, path)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def certificate(folder, host):
    cert, key = folder / "mac.crt", folder / "mac.key"
    if cert.exists() and key.exists():
        return cert, key
    request = folder / "mac.csr"
    subprocess.run(
        ["openssl", "req", "-new", "-newkey", "rsa:3072", "-nodes",
         "-keyout", str(key), "-out", str(request), "-subj", f"/CN={host}"],
        check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    os.chmod(key, 0o600)
    subprocess.run(
        ["openssl", "x509", "-req", "-in", str(request), "-signkey", str(key),
         "-out", str(cert), "-days", "3650", "-sha256",
         "-extfile", "/dev/stdin"],
        input=f"subjectAltName=DNS:{host}\nbasicConstraints=critical,CA:TRUE\n",
        text=True, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
    )
    request.unlink()
    return cert, key


def etag(data):
    return '"' + hashlib.sha256(data).hexdigest() + '"'


class Handler(BaseHTTPRequestHandler):
    def cors(self):
        if self.headers.get("Origin") in self.server.allowed_origins:
            self.send_header("Access-Control-Allow-Origin", self.headers["Origin"])
            self.send_header("Access-Control-Expose-Headers", "ETag")
            self.send_header("Vary", "Origin")

    def respond(self, status, body=b"", content_type="application/json", version=None):
        self.send_response(status)
        self.cors()
        self.send_header("Cache-Control", "no-store")
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        if version is not None:
            self.send_header("ETag", version)
        self.end_headers()
        self.wfile.write(body)

    def authorized(self):
        supplied = self.headers.get("Authorization", "")
        return secrets.compare_digest(supplied, "Bearer " + self.server.secret)

    def do_OPTIONS(self):
        if self.path != "/v1/drafts" or self.headers.get("Origin") not in self.server.allowed_origins:
            return self.respond(403)
        self.send_response(204)
        self.cors()
        self.send_header("Access-Control-Allow-Methods", "GET, PUT, OPTIONS")
        self.send_header("Access-Control-Allow-Headers", "Authorization, Content-Type, If-Match")
        self.send_header("Access-Control-Allow-Private-Network", "true")
        self.send_header("Access-Control-Max-Age", "600")
        self.end_headers()

    def do_GET(self):
        if self.path != "/v1/drafts":
            return self.respond(404)
        if self.headers.get("Origin") and self.headers["Origin"] not in self.server.allowed_origins:
            return self.respond(403)
        if not self.authorized():
            return self.respond(401)
        with LOCK:
            data = self.server.data_file.read_bytes() if self.server.data_file.exists() else b'{"items":[]}'
        self.respond(200, data, version=etag(data))

    def do_PUT(self):
        if self.path != "/v1/drafts":
            return self.respond(404)
        if self.headers.get("Origin") and self.headers["Origin"] not in self.server.allowed_origins:
            return self.respond(403)
        if not self.authorized():
            return self.respond(401)
        try:
            length = int(self.headers.get("Content-Length", "0"))
        except ValueError:
            return self.respond(400)
        if not 0 < length <= MAX_BODY:
            return self.respond(413)
        body = self.rfile.read(length)
        try:
            document = json.loads(body)
            items = document["items"]
            if not isinstance(items, list) or len(items) > 20:
                raise ValueError()
            if any(not isinstance(item, dict) or not isinstance(item.get("id"), str) for item in items):
                raise ValueError()
        except (ValueError, KeyError, TypeError):
            return self.respond(400)
        data = json.dumps({"items": items}, ensure_ascii=False, separators=(",", ":")).encode()
        with LOCK:
            prior = self.server.data_file.read_bytes() if self.server.data_file.exists() else b'{"items":[]}'
            if self.headers.get("If-Match") != etag(prior):
                return self.respond(412)
            save_atomic(self.server.data_file, data)
        self.respond(200, b'{"ok":true}', version=etag(data))


def main():
    local_name = subprocess.run(
        ["scutil", "--get", "LocalHostName"], capture_output=True, text=True
    )
    host = (local_name.stdout.strip() if local_name.returncode == 0 else socket.gethostname().split(".")[0]) + ".local"
    parser = argparse.ArgumentParser()
    parser.add_argument("--data-dir", type=Path, default=Path.home() / "Library/Application Support/TTT Sync")
    parser.add_argument("--host", default=host)
    parser.add_argument("--dev-origin", help="Optional origin for local browser testing")
    args = parser.parse_args()
    folder = args.data_dir.expanduser()
    folder.mkdir(parents=True, exist_ok=True, mode=0o700)
    secret_file = folder / "pairing-key"
    if not secret_file.exists():
        save_atomic(secret_file, secrets.token_urlsafe(32).encode())
    cert, key = certificate(folder, args.host)
    server = ThreadingHTTPServer(("0.0.0.0", PORT), Handler)
    server.data_file = folder / "drafts.json"
    server.secret = secret_file.read_text().strip()
    server.allowed_origins = {ORIGIN}
    if args.dev_origin:
        server.allowed_origins.add(args.dev_origin)
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print(f"TTT 동기화 주소: https://{args.host}:{PORT}", flush=True)
    print(f"연결 키: {server.secret}", flush=True)
    print(f"아이폰에 설치해 신뢰할 인증서: {cert}", flush=True)
    print("종료: Ctrl+C", flush=True)
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
