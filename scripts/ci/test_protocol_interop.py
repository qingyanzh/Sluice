"""Exercise TLS fixture isolation with real loopback sockets, without a proxy."""
import http.client
import http.server
import errno
import hashlib
import json
from pathlib import Path
import re
import socket
import ssl
import subprocess
import tempfile
import threading
from types import SimpleNamespace
from unittest.mock import Mock, patch
import unittest

import protocol_interop
from protocol_interop import PAYLOAD, Suite, TLSOrigin, UDPFixtureError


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

    # The suite's origins require TLS 1.3; macOS's system Python (LibreSSL 2.8) has none, so the
    # test says it was skipped instead of failing on the interpreter.
    @unittest.skipUnless(ssl.HAS_TLSv1_3, "this Python's TLS library has no TLS 1.3")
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


class UDPOriginTests(unittest.TestCase):
    def testOriginSetupFailuresAreFixtureFailuresAndCloseAnyCreatedSocket(self):
        for stage in ("create", "bind", "settimeout", "thread"):
            with self.subTest(stage=stage), tempfile.TemporaryDirectory() as directory:
                suite = contract_suite(Path(directory))
                suite.current_node = dict(name="setup-failure", udp_sizes=(32,))
                origin = Mock()
                thread = Mock()
                failure = OSError(errno.ENOBUFS, "injected origin " + stage + " failure")
                if stage in ("bind", "settimeout"):
                    getattr(origin, stage).side_effect = failure
                if stage == "thread":
                    thread.start.side_effect = failure
                with patch("protocol_interop.socket.socket", side_effect=failure if stage == "create" else None,
                           return_value=origin), patch("protocol_interop.threading.Thread", return_value=thread), \
                        patch("protocol_interop.socks_connect") as connect:
                    with self.assertRaisesRegex(UDPFixtureError, "injected origin " + stage):
                        suite.udp()
                connect.assert_not_called()
                if stage != "create":
                    origin.close.assert_called_once()
                thread.join.assert_not_called()

    def run_udp(self, mode, sizes=(32,), holders=None):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.socks_port = 1
            suite.current_node = dict(name="test-udp", udp_sizes=sizes)
            suite.current_case_round = 7
            origin = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            client = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            relay = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            relay.bind(("127.0.0.1", 0))
            relay.settimeout(2)
            control = Mock()
            thread_errors = []
            original_open = Path.open
            main_thread = threading.current_thread()

            class OriginSocket:
                def __getattr__(self, name):
                    return getattr(origin, name)

                def settimeout(self, seconds):
                    origin.settimeout(0.05)

                def sendto(self, data, peer):
                    if mode == "short":
                        return len(data) - 1
                    if mode == "send_error":
                        raise OSError(errno.ENOBUFS, "injected origin send failure")
                    return origin.sendto(data, peer)

            class ClientSocket:
                def __getattr__(self, name):
                    return getattr(client, name)

                def settimeout(self, seconds):
                    self.requested_timeout = seconds
                    client.settimeout(0.2)

            def evidence_open(path, *args, **kwargs):
                if mode == "evidence_error" and threading.current_thread() is not main_thread:
                    raise OSError(errno.ENOSPC, "injected evidence write failure")
                if mode == "main_evidence_error" and threading.current_thread() is main_thread:
                    raise OSError(errno.ENOSPC, "injected main evidence write failure")
                return original_open(path, *args, **kwargs)

            def forward():
                for _ in sizes:
                    data, peer = relay.recvfrom(65535)
                    destination = (socket.inet_ntoa(data[4:8]), int.from_bytes(data[8:10], "big"))
                    relay.sendto(data[10:], destination)
                    if mode == "drop":
                        relay.recvfrom(65535)  # the echo reaches the relay; its reply is never forwarded
                    if mode == "ok":
                        reply, _ = relay.recvfrom(65535)
                        relay.sendto(data[:10] + reply, peer)

            worker = threading.Thread(target=forward)
            worker.start()
            client_socket = ClientSocket()
            outcome = None
            try:
                with patch("protocol_interop.socket.socket", side_effect=[OriginSocket(), client_socket]), \
                        patch("protocol_interop.socks_connect", return_value=(control, relay.getsockname())), \
                        patch("threading.excepthook", side_effect=lambda args: thread_errors.append(args.exc_value)), \
                        patch("protocol_interop.udp_port_holders", side_effect=holders or (lambda port: [])), \
                        patch.object(Path, "open", evidence_open):
                    try:
                        suite.udp()
                    except (RuntimeError, TimeoutError) as error:
                        outcome = error
                log = suite.root / "udp-evidence.jsonl"
                events = [json.loads(line) for line in log.read_text().splitlines()] if log.exists() else []
                self.assertFalse(thread_errors, "worker failures must be propagated, not leaked")
                control.close.assert_called_once()
                self.assertEqual(origin.fileno(), -1)
                self.assertEqual(client.fileno(), -1)
                self.assertEqual(client_socket.requested_timeout, 5, "production deadline stays unchanged")
                self.assertTrue(all(row["case"] == "test-udp" and row["case_round"] == 7 for row in events))
            finally:
                worker.join(timeout=3)
                relay.close()
                origin.close()
                client.close()
            self.assertFalse(worker.is_alive())
            return outcome, events

    def testSendErrorIsReportedByTheMainTestWithoutClaimingSuccessfulEcho(self):
        outcome, events = self.run_udp("send_error")
        self.assertIsNotNone(outcome)
        self.assertIn("UDP echo fixture failed", str(outcome))
        failed = next(row for row in events if row["event"] == "echo_failed")
        self.assertEqual(failed["errno"], errno.ENOBUFS)
        self.assertNotIn("echo_sent", [row["event"] for row in events])

    def testShortSendIsAFixtureFailure(self):
        outcome, events = self.run_udp("short")
        self.assertIsNotNone(outcome)
        self.assertIn("short UDP echo send", str(outcome))
        self.assertIn("echo_received", [row["event"] for row in events])
        self.assertNotIn("echo_sent", [row["event"] for row in events])

    def testEvidenceWriteFailureIsPropagatedEvenWhenItsFailureCannotBeLogged(self):
        outcome, events = self.run_udp("evidence_error")
        self.assertIsNotNone(outcome)
        self.assertIn("injected evidence write failure", str(outcome))
        self.assertNotIn("echo_sent", [row["event"] for row in events])

    def testMainThreadEvidenceFailureIsAlsoClassifiedAsAFixtureFailure(self):
        outcome, _ = self.run_udp("main_evidence_error")
        self.assertIsInstance(outcome, UDPFixtureError)
        self.assertIn("injected main evidence write failure", str(outcome))

    def testRealLoopbackEchoRecordsEachCompleteSendAndRetainsAllPayloadSizes(self):
        outcome, events = self.run_udp("ok", (32, 1024, 4096, 32))
        self.assertIsNone(outcome)
        self.assertEqual([row["size"] for row in events if row["event"] == "echo_sent"], [32, 1024, 4096, 32])
        self.assertEqual(len([row for row in events if row["event"] == "reply"]), 4)
        self.assertNotIn("echo_failed", [row["event"] for row in events])

    def testOriginAndClientPortsStayBelowTheEphemeralRange(self):
        outcome, events = self.run_udp("ok")
        self.assertIsNone(outcome)
        send = next(row for row in events if row["event"] == "send")
        self.assertLess(send["origin"][1], ephemeral_first())
        self.assertLess(send["client"][1], ephemeral_first())

    def testLostReplyToASharedPortIsAFixtureFailureWithItsHolders(self):
        shared = lambda port: [dict(command="reference", family="IPv6", name=f"*:{port}"),
                               dict(command="other", family="IPv4", name=f"127.0.0.1:{port}")]
        outcome, events = self.run_udp("drop", holders=shared)
        self.assertIsInstance(outcome, UDPFixtureError)
        self.assertIn("shared", str(outcome))
        timeout = next(row for row in events if row["event"] == "timeout")
        self.assertEqual(len(timeout["reply_port_holders"]), 2)
        self.assertEqual(timeout["reply_port"], next(row for row in events if row["event"] == "echo_sent")["peer"][1])

    def testLostReplyToAnUnsharedPortStaysAProtocolFailure(self):
        single = lambda port: [dict(command="reference", family="IPv6", name=f"*:{port}")]
        outcome, events = self.run_udp("drop", holders=single)
        self.assertIsInstance(outcome, TimeoutError)
        self.assertNotIsInstance(outcome, UDPFixtureError)
        self.assertEqual(len(next(row for row in events if row["event"] == "timeout")["reply_port_holders"]), 1)

    def testAssociateRefusalStopsTheOriginWithoutLeakingItsSocket(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.socks_port = 1
            suite.current_node = dict(name="refused", udp_sizes=(32,))
            origin = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
            try:
                with patch("protocol_interop.socket.socket", return_value=origin), \
                        patch("protocol_interop.socks_connect", side_effect=OSError("associate refused")):
                    with self.assertRaisesRegex(OSError, "associate refused"):
                        suite.udp()
                self.assertEqual(origin.fileno(), -1)
            finally:
                origin.close()


def ephemeral_first():
    """The first port the OS hands out for bind(port 0)."""
    linux = Path("/proc/sys/net/ipv4/ip_local_port_range")
    if linux.exists():
        return int(linux.read_text().split()[0])
    return int(subprocess.run(["/usr/sbin/sysctl", "-n", "net.inet.ip.portrange.first"],
                              capture_output=True, text=True, check=True).stdout)


class FixturePortTests(unittest.TestCase):
    """macOS gives an IPv6 wildcard UDP socket ([::]:0, the outbound socket of the Go reference
    servers) an ephemeral port that an IPv4 UDP socket already holds, and datagrams to
    127.0.0.1:<port> then reach the IPv4 socket. Fixture-owned UDP ports must never be ephemeral."""

    def testListenerPortsStayBelowTheEphemeralRangeAndAreNotHandedOutTwice(self):
        seen = set()
        for udp in (False, True) * 40:
            value = protocol_interop.port(udp)
            self.assertLess(value, ephemeral_first())
            self.assertNotIn(value, seen)
            seen.add(value)

    def testPortForwardFrontsStayBelowTheEphemeralRange(self):
        forward = protocol_interop.UDPPortForward(("127.0.0.1", 9))
        try:
            self.assertTrue(all(value < ephemeral_first() for value in forward.front))
        finally:
            forward.close()

    def testNoFixtureSocketBindsAnEphemeralPort(self):
        source = Path(protocol_interop.__file__).read_text()
        self.assertEqual(re.findall(r"\.bind\(\([^()]*,\s*0\)\)", source), [])

    def testPortHoldersReadOnlyTheLocalSideOfEachSocket(self):
        output = ("COMMAND PID USER FD TYPE DEVICE SIZE/OFF NODE NAME\n"
                  "mihomo 1 u 9u IPv6 0x1 0t0 UDP *:61581\n"
                  "python3 2 u 7u IPv4 0x2 0t0 UDP 127.0.0.1:61581\n"
                  "client 3 u 5u IPv4 0x3 0t0 UDP 127.0.0.1:50000->127.0.0.1:61581\n")
        run = Mock(return_value=SimpleNamespace(stdout=output, returncode=0))
        holders = protocol_interop.udp_port_holders(61581, run=run)
        self.assertEqual([(row["command"], row["family"], row["name"]) for row in holders],
                         [("mihomo", "IPv6", "*:61581"), ("python3", "IPv4", "127.0.0.1:61581")])

    def testMihomoLoopbackDetectorIsOffBecauseItComparesOnlyPortNumbers(self):
        # Mihomo rejects a UDP dial whose client TCP source port equals the port number of one of
        # its own live UDP sockets ("reject loopback connection"); on loopback that is chance.
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "mihomo").write_text("")
            suite = contract_suite(root)
            suite.args.tools = root
            suite.spawn = Mock()
            suite.setup_mihomo()
            name, command = suite.spawn.call_args.args[:2]
            self.assertEqual(name, "mihomo")
            self.assertEqual(suite.spawn.call_args.kwargs.get("extra_env"), {"DISABLE_LOOPBACK_DETECTOR": "1"})

    def testMissingLsofIsRecordedRatherThanRaised(self):
        holders = protocol_interop.udp_port_holders(1, run=Mock(side_effect=FileNotFoundError("lsof")))
        self.assertEqual(holders, [dict(error="FileNotFoundError: lsof")])


class MatrixContractTests(unittest.TestCase):
    def testParallelUdpPreservesAllFailuresAndCannotHideTheFixtureError(self):
        suite = object.__new__(Suite)
        suite.udp = Mock(side_effect=[TimeoutError("first protocol timeout"), UDPFixtureError("second origin failed")])
        with self.assertRaisesRegex(UDPFixtureError, "second origin failed") as raised:
            suite.run_udp_associations(2)
        self.assertIn("first protocol timeout", str(raised.exception))
        self.assertEqual(suite.udp.call_count, 2)

    def testParallelUdpRetainsMultipleProtocolErrorsWithoutCallingThemFixtureErrors(self):
        suite = object.__new__(Suite)
        suite.udp = Mock(side_effect=[TimeoutError("first timeout"), ValueError("second corrupt reply")])
        with self.assertRaisesRegex(RuntimeError, "first timeout") as raised:
            suite.run_udp_associations(2)
        self.assertNotIsInstance(raised.exception, UDPFixtureError)
        self.assertIn("second corrupt reply", str(raised.exception))
        self.assertEqual(suite.udp.call_count, 2)

    def testParallelUdpCompletesEveryAssociation(self):
        suite = object.__new__(Suite)
        suite.udp = Mock()
        suite.run_udp_associations(4)
        self.assertEqual(suite.udp.call_count, 4)

    def testOriginFailureIsClassifiedAsFixtureFailureInTheActualMatrix(self):
        with tempfile.TemporaryDirectory() as directory:
            suite = contract_suite(Path(directory))
            suite.node("udp-test", "socks5, 127.0.0.1, 9")
            for name in dir(suite):
                if name.startswith("setup_"):
                    setattr(suite, name, lambda: None)
            suite.start_core = suite.wait_references = lambda: None
            suite.select = lambda name: None
            suite.request = lambda path, upload=None: (PAYLOAD if path == "/data" else
                hashlib.sha256(upload).hexdigest().encode() if upload is not None else b"protocol interop ok")
            suite.udp = Mock(side_effect=UDPFixtureError("injected origin failure"))
            self.assertEqual(suite.run(), 1)
            row, = json.loads((suite.root / "results.json").read_text())
            self.assertEqual(row["result"], "FAIL")
            self.assertEqual(row["failure_kind"], "fixture")
            self.assertEqual(row["phase"], "udp")
            self.assertEqual(row["udp"], "NOT_RUN")
            self.assertEqual(row["tcp_parallel"], "PASS")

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
