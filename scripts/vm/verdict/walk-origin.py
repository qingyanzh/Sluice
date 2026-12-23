"""The local origin of walk.sh: one path for each kind of answer the panel shows."""
import http.server
import json
import struct
import time
import zlib


def png(size=64):
    row = b"\0" + bytes((0x34, 0x64, 0xC1)) * size
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(row * size)) + chunk(b"IEND", b""))


NESTED = {"user": {"id": 7, "name": "上海", "tags": ["a", "b"], "active": True, "note": None}, "items": [{"n": n} for n in range(30)]}
ANSWERS = {
    "/ok": (200, "text/plain", b"ok"),
    "/json": (200, "application/json", json.dumps(NESTED, ensure_ascii=False).encode()),
    "/text": (200, "text/plain; charset=utf-8", b"alpha\n" * 200),
    "/image": (200, "image/png", png()),
    "/scripted": (200, "text/plain", b"raw answer"),
    "/large": (200, "application/json", json.dumps([{"index": n, "text": "x" * 80} for n in range(4000)]).encode()),
    "/slow": (200, "text/plain", b"slow"),
    "/error": (500, "application/json", b'{"error":"walk"}'),
}


class Origin(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def answer(self, status, kind, body):
        self.send_response(status)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        if self.command != "HEAD":
            self.wfile.write(body)

    def do_GET(self):
        path = self.path.partition("?")[0]
        if path == "/slow":
            time.sleep(3)
        self.answer(*ANSWERS.get(path, (404, "text/plain", b"not found")))

    do_HEAD = do_GET

    def do_POST(self):
        body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.answer(200, "application/json", json.dumps({"received": body.decode("utf-8", "replace"), "path": self.path}, ensure_ascii=False).encode())

    do_PUT = do_DELETE = do_PATCH = do_POST

    def log_message(self, *_):
        pass


if __name__ == "__main__":
    http.server.ThreadingHTTPServer(("127.0.0.1", 18110), Origin).serve_forever()
