"""Exercise TLS fixture isolation with real loopback sockets, without a proxy."""
import http.client
import http.server
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
from types import SimpleNamespace
import unittest

from protocol_interop import Suite, TLSOrigin


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.send_response(200)
        self.send_header("Content-Length", "2")
        self.end_headers()
        self.wfile.write(b"ok")


class TLSOriginTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.directory = tempfile.TemporaryDirectory(prefix="sluice-tls-fixture-")
        root = Path(cls.directory.name)
        cls.cert, cls.key = root / "cert.pem", root / "key.pem"
        subprocess.run(["openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
                        "-keyout", str(cls.key), "-out", str(cls.cert), "-days", "1",
                        "-subj", "/CN=localhost"], check=True, capture_output=True, timeout=20)

    @classmethod
    def tearDownClass(cls):
        cls.directory.cleanup()

    def setUp(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(self.cert, self.key)
        self.entered = threading.Event()
        entered = self.entered

        class ObservedContext:
            def wrap_socket(self, *args, **kwargs):
                entered.set()
                return context.wrap_socket(*args, **kwargs)

        self.server = TLSOrigin(("127.0.0.1", 0), Handler, ObservedContext())
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        self.assertFalse(self.thread.is_alive())

    def response(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.check_hostname = False
        context.verify_mode = ssl.CERT_NONE  # Only this generated loopback fixture.
        connection = http.client.HTTPSConnection("127.0.0.1", self.server.server_port,
                                                 context=context, timeout=2)
        try:
            connection.request("GET", "/")
            result = connection.getresponse()
            self.assertEqual(result.status, 200)
            self.assertEqual(result.read(), b"ok")
        finally:
            connection.close()

    def testStalledHandshakeDoesNotBlockTheNextConnection(self):
        with socket.create_connection(self.server.server_address, timeout=2):
            self.assertTrue(self.entered.wait(timeout=2), "first TLS handshake must actually be pending")
            self.response()

    def testMalformedHandshakeDoesNotPoisonTheListener(self):
        with socket.create_connection(self.server.server_address, timeout=2) as peer:
            peer.sendall(b"this is not a TLS client hello\n")
        self.assertTrue(self.entered.wait(timeout=2))
        self.response()

    def testSuiteCertificatePassesStrictVerification(self):
        with tempfile.TemporaryDirectory(prefix="sluice-cert-fixture-") as directory:
            suite = Suite(SimpleNamespace(output=Path(directory)))
            try:
                context = ssl.create_default_context(cafile=str(suite.ca))
                context.verify_flags |= ssl.VERIFY_X509_STRICT
                connection = http.client.HTTPSConnection("127.0.0.1", suite.origins[1].server_port,
                                                         context=context, timeout=2)
                try:
                    connection.request("GET", "/")
                    result = connection.getresponse()
                    self.assertEqual(result.status, 200)
                    self.assertEqual(result.read(), b"protocol interop ok")
                finally:
                    connection.close()
            finally:
                for origin in suite.origins:
                    origin.shutdown()
                    origin.server_close()


if __name__ == "__main__":
    unittest.main()
