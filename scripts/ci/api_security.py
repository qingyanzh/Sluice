"""Isolated control API security checks. Never changes system network settings."""
import http.client
import json
import os
from pathlib import Path
import socket
import subprocess
import sys
import tempfile
import time


def free_port():
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def request(port, method, path, headers=None):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3)
    try:
        conn.request(method, path, headers=headers or {})
        response = conn.getresponse()
        return response.status, json.loads(response.read() or b"{}")
    finally:
        conn.close()


def start(binary, config, token_dir):
    env = dict(os.environ, SLUICE_API_TOKEN_DIR=str(token_dir))
    return subprocess.Popen([str(binary), "run", str(config)], env=env,
                            stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)


def wait_ready(process, port, token):
    for _ in range(100):
        if process.poll() is not None:
            raise AssertionError(f"core exited: {process.stderr.read()[-2000:]}")
        if token.exists():
            try:
                if request(port, "GET", "/v1/status")[0] == 200:
                    return
            except OSError:
                pass
        time.sleep(0.05)
    raise AssertionError("control API did not become ready")


def main():
    binary = Path(sys.argv[1]).resolve()
    with tempfile.TemporaryDirectory(prefix="sluice-api-security-") as tmp:
        root = Path(tmp)
        token_dir = root / "tokens"
        token_dir.mkdir(mode=0o700)
        port = free_port()
        config = root / "test.conf"
        config.write_text(f"[General]\napi-listen = 127.0.0.1:{port}\nenhanced-mode = false\n[Rule]\nFINAL,DIRECT\n")
        token_file = token_dir / f"api-token-{port}"
        process = start(binary, config, token_dir)
        try:
            wait_ready(process, port, token_file)
            assert token_file.stat().st_mode & 0o777 == 0o600
            token = token_file.read_text()
            assert len(token) == 64
            assert request(port, "POST", "/v1/mode?set=global")[0] == 401
            auth = {"Authorization": "Bearer " + token}
            # Only `GET /v1/status` is open (readiness, says nothing else); every other read
            # needs the token too, since recent requests and DNS answers are a browsing history.
            assert request(port, "GET", "/v1/mode")[0] == 401
            assert request(port, "GET", "/v1/connections")[0] == 401
            status, body = request(port, "GET", "/v1/status")
            assert status == 200 and "config" not in body, body
            assert request(port, "GET", "/v1/mode", auth)[1]["mode"] == "rule"
            assert request(port, "POST", "/v1/mode?set=global", {"Authorization": "Bearer wrong"})[0] == 401
            assert request(port, "POST", "/v1/mode?set=global", {"Authorization": "Bearer " + token,
                                                                  "Origin": "http://evil.example"})[0] == 403
            assert request(port, "POST", "/v1/mode?set=global", {"Authorization": "Bearer " + token,
                                                                  "Host": "evil.example"})[0] == 403
            assert request(port, "POST", "/v1/mode?set=global", {"Authorization": "Bearer " + token})[0] == 200
            assert request(port, "GET", "/v1/mode", auth)[1]["mode"] == "global"
            assert request(port, "POST", "/v1/shutdown")[0] == 401
            assert process.poll() is None
            print("PASS control API token, permissions, request origin and state isolation")
        finally:
            process.terminate()
            try:
                process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()

        blocked = root / "blocked.conf"
        blocked.write_text(f"[General]\napi-listen = 0.0.0.0:{free_port()}\n[Rule]\nFINAL,DIRECT\n")
        process = start(binary, blocked, token_dir)
        try:
            assert process.wait(timeout=5) != 0
            assert "loopback" in process.stderr.read()
            print("PASS non-loopback API binding rejected")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()


if __name__ == "__main__":
    main()
