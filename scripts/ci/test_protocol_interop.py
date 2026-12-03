"""Exercise TLS fixture isolation with real loopback sockets, without a proxy."""
import http.client
import http.server
import json
from pathlib import Path
import socket
import ssl
import subprocess
import tempfile
import threading
from types import SimpleNamespace
from unittest.mock import Mock, patch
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
        self.failed = threading.Event()
        self.events = []
        self.case = "first"

        def evidence(row):
            self.events.append(row)
            if row["event"] == "tls_failed":
                self.failed.set()

        class ObservedContext:
            def wrap_socket(self, *args, **kwargs):
                entered.set()
                return context.wrap_socket(*args, **kwargs)

        self.server = TLSOrigin(("127.0.0.1", 0), Handler, ObservedContext(), evidence=evidence,
                                trace_context=lambda: dict(case=self.case, phase="TLS fixture"))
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

    def testLateHandshakeFailureRetainsTheObservedCaseAtHandshakeStartAndRecordsRecovery(self):
        with socket.create_connection(self.server.server_address, timeout=2) as peer:
            self.assertTrue(self.entered.wait(timeout=2))
            self.case = "next"
            peer.sendall(b"invalid TLS handshake\n")
        self.assertTrue(self.failed.wait(timeout=2), "the actual TLS failure must be recorded")
        self.response()
        failed = next(row for row in self.events if row["event"] == "tls_failed")
        ready = next(row for row in self.events if row["event"] == "tls_ready")
        self.assertEqual(failed["case"], "first")
        self.assertEqual(ready["case"], "next")
        self.assertEqual(failed["phase"], "TLS fixture")
        self.assertEqual(failed["context_source"], "handler-start")
        self.assertTrue(failed["error"])
        self.assertGreaterEqual(failed["monotonic"], failed["started"])
        self.assertEqual(failed["peer"][0], "127.0.0.1")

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



def contract_suite(root):
    suite = object.__new__(Suite)
    suite.root = root
    suite.args = SimpleNamespace(output=root, tools=root, filter="")
    suite.nodes, suite.results, suite.missing = [], [], []
    suite.processes, suite.logs, suite.forwarders, suite.origins = [], [], [], []
    suite.reference_processes = {}
    suite.cert, suite.key = root / "cert.pem", root / "key.pem"
    suite.env = {}
    return suite


class MatrixContractTests(unittest.TestCase):
    def testDistinctWireGuardNodesNeverShareAnEndpointIdentity(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.binary = lambda name: "/reference/" + name
            suite.spawn = Mock()
            suite.ca = Path(directory) / "ca.pem"
            import base64
            keys = []
            for index in range(4):
                private = base64.urlsafe_b64encode(bytes([index + 1]) * 32).decode().rstrip("=")
                public = base64.urlsafe_b64encode(bytes([index + 5]) * 32).decode().rstrip("=")
                keys.append(f"PrivateKey: {private}\nPublicKey: {public}\n")
            with patch("protocol_interop.subprocess.check_output", side_effect=keys), patch("protocol_interop.subprocess.run"):
                suite.setup_userspace_peers()
            wireguards = [node for node in suite.nodes if node["name"] in ("wireguard-go", "wireguard-go-ipv6")]
            definitions = [dict(part.strip().split("=", 1) for part in node["definition"].split(",")[3:]) for node in wireguards]
            self.assertEqual(len(wireguards), 2)
            self.assertNotEqual(definitions[0]["private-key"], definitions[1]["private-key"])
            self.assertNotEqual(definitions[0]["public-key"], definitions[1]["public-key"])
            self.assertNotEqual(wireguards[0]["definition"].split(",")[2], wireguards[1]["definition"].split(",")[2])
            self.assertEqual({call.args[0] for call in suite.spawn.call_args_list if call.args[0].startswith("wireguard-go")}, {"wireguard-go", "wireguard-go-ipv6"})

    def testRepeatedCaseFailuresRetainTheirPhaseAndNeverRunLaterChecks(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.args.case_rounds = 2
            suite.node("stream", "ss, 127.0.0.1, 9")
            suite.node("parallel", "ss, 127.0.0.1, 9")
            for name in dir(suite):
                if name.startswith("setup_"):
                    setattr(suite, name, lambda: None)
            suite.wait_references = Mock()
            suite.start_core = Mock()
            suite.select = Mock()
            suite.udp = Mock(side_effect=AssertionError("failed TCP must not reach UDP"))

            def request(path, upload=None):
                if suite.current_node["name"] == "stream":
                    raise TimeoutError("sequential failure")
                if path == "/parallel":
                    raise TimeoutError("parallel failure")
                from protocol_interop import PAYLOAD
                import hashlib
                return PAYLOAD if upload is None else hashlib.sha256(PAYLOAD).hexdigest().encode()

            suite.request = request
            self.assertEqual(suite.run(), 1)
            rows = json.loads((suite.root / "results.json").read_text())
            self.assertEqual([row["case_round"] for row in rows], [1, 1, 2, 2])
            self.assertEqual([row["phase"] for row in rows], ["sequential_tcp", "parallel_tcp"] * 2)
            self.assertEqual([row["tcp"] for row in rows], ["NOT_RUN", "PASS"] * 2)
            self.assertTrue(all(row["tcp_parallel"] == "NOT_RUN" and row["udp"] == "NOT_RUN" for row in rows))
            suite.udp.assert_not_called()

    def testQuicReferencesDoNotWaitForATcpPortAndExitedProcessesFail(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            live = Mock()
            live.poll.return_value = None
            dead = Mock(returncode=7)
            dead.poll.return_value = 7
            suite.reference_processes = {"live": live, "dead": dead}
            suite.node("h1", "hysteria, 127.0.0.1, 9", process="live")
            suite.node("jq", "juicity, 127.0.0.1, 9", process="dead")
            with patch("protocol_interop.socket.create_connection", side_effect=AssertionError("QUIC was TCP-probed")):
                suite.wait_references(timeout=0)
            self.assertNotIn("reference_error", suite.nodes[0])
            self.assertIn("exited with status 7", suite.nodes[1]["reference_error"])

    def testNewCasesUseTheCoreMatrixAndEveryNegativeHasItsOwnPositive(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.binary = lambda name: "/reference/" + name
            suite.spawn = Mock()
            with patch("protocol_interop.subprocess.run", return_value=SimpleNamespace(returncode=0, stdout=b"", stderr=b"")):
                suite.setup_singbox_mux()
            suite.setup_hysteria_v1()
            suite.setup_juicity()
            names = {node["name"] for node in suite.nodes}
            self.assertEqual(len(names), 15)
            self.assertEqual(len(names), len(suite.nodes), "duplicate node names would share group selection")
            self.assertTrue(all(node["udp"] and node["definition"] and node["process"] for node in suite.nodes))
            from protocol_interop import NEGATIVE_CONTROLS
            for node in suite.nodes:
                if node["negative"]:
                    self.assertIn(NEGATIVE_CONTROLS[node["name"]], names)
            self.assertEqual({call.args[0] for call in suite.spawn.call_args_list},
                             {"singbox-mux", "hysteria1", "hysteria1-obfs", "juicity"})
            config = json.loads((suite.root / "singbox-mux.json").read_text())
            self.assertTrue(all(inbound["multiplex"]["enabled"] for inbound in config["inbounds"]))
            self.assertTrue(config["inbounds"][1]["multiplex"]["padding"])
            self.assertTrue(all(node["udp_sizes"][:3] == (32, 1024, 4096) for node in suite.nodes),
                            "new references do not silently weaken the common datagram checks")
            for node in suite.nodes:
                if node["name"] in ("hysteria1", "hysteria1-obfs"):
                    self.assertEqual(node["udp_sizes"], (32, 1024, 4096, 32))
                    self.assertEqual(node["udp_parallel"], 4)

    def testRejectedActualSingBoxConfigRetainsFailedCases(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.binary = lambda name: "/reference/sing-box"
            suite.spawn = Mock()
            with patch("protocol_interop.subprocess.run", return_value=SimpleNamespace(returncode=1, stdout=b"", stderr=b"bad config")):
                suite.setup_singbox_mux()
            suite.spawn.assert_not_called()
            self.assertEqual(len(suite.nodes), 8)
            self.assertTrue(all(suite.reference_problem(node) for node in suite.nodes))
            self.assertIn("bad config", (suite.root / "singbox-mux-check.log").read_text())

    def testEmptyFilterAndNoReferencesCannotReportSuccess(self):
        for has_node in (False, True):
            with self.subTest(has_node=has_node), tempfile.TemporaryDirectory() as directory:
                suite = contract_suite(Path(directory))
                if has_node:
                    suite.node("available", "ss, 127.0.0.1, 9")
                suite.args.filter = "does-not-match"
                suite.missing = ["hysteria1"]
                for name in dir(suite):
                    if name.startswith("setup_"):
                        setattr(suite, name, lambda: None)
                suite.start_core = Mock(side_effect=AssertionError("empty matrix must not start core"))
                self.assertEqual(suite.run(), 1)
                suite.start_core.assert_not_called()
                rows = json.loads((suite.root / "results.json").read_text())
                self.assertTrue(any(row["result"] == "FAIL" for row in rows))
                self.assertIn(dict(name="hysteria1", result="MISSING_REFERENCE"), rows)

    def testReferenceCrashAfterThePositiveControlIsNotARefusalPass(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.args.filter = "^juicity-wrong-password$"
            live = Mock(returncode=None)
            live.poll.return_value = None
            suite.reference_processes["jq"] = live
            suite.node("juicity", "juicity, 127.0.0.1, 9", process="jq")
            suite.node("juicity-wrong-password", "juicity, 127.0.0.1, 9", negative=True, process="jq")
            for name in dir(suite):
                if name.startswith("setup_"):
                    setattr(suite, name, lambda: None)
            suite.start_core = lambda: None
            suite.select = lambda name: None
            def request(path):
                if suite.current_node["name"] == "juicity":
                    return b"protocol interop ok"
                live.returncode = 7
                live.poll.return_value = 7
                raise OSError("reference crashed")
            suite.request = request
            self.assertEqual(suite.run(), 1)
            self.assertIn("reference failed during negative check", suite.results[0]["error"])
            self.assertEqual(suite.results[0]["result"], "FAIL")

    def testCleanupErrorsPreserveResultsAndContinueClosingOtherResources(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            origin = Mock()
            origin.shutdown.side_effect = OSError("shutdown failed")
            suite.origins = [origin]
            suite.setup_xray = Mock(side_effect=RuntimeError("setup failed"))
            self.assertEqual(suite.run(), 1)
            origin.server_close.assert_called_once()
            rows = json.loads((suite.root / "results.json").read_text())
            self.assertEqual([row["result"] for row in rows], ["FAIL", "FAIL"])
            suite.cleanup = Mock(side_effect=RuntimeError("unexpected cleanup failure"))
            suite.results = []
            self.assertEqual(suite.run(), 1)
            rows = json.loads((suite.root / "results.json").read_text())
            self.assertEqual(rows[-1]["name"], "cleanup")
            self.assertIn("unexpected cleanup failure", rows[-1]["error"])

    def testSetupFailureStillSavesEvidenceAndReapsOwnedProcess(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            process = suite.spawn("owned", ["/bin/sh", "-c", "sleep 30"])
            suite.setup_xray = Mock(side_effect=RuntimeError("broken setup"))
            self.assertEqual(suite.run(), 1)
            self.assertIsNotNone(process.poll())
            rows = json.loads((suite.root / "results.json").read_text())
            self.assertEqual(rows, [dict(name="suite", result="FAIL", error="broken setup")])


if __name__ == "__main__":
    unittest.main()
