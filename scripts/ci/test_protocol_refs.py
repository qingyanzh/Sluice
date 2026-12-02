import hashlib
import io
import json
from pathlib import Path
import tempfile
import subprocess
import sys
from types import SimpleNamespace
import unittest
import zipfile

import download_protocol_refs as refs
from protocol_interop import Suite, ssr_launcher


class ReferenceTests(unittest.TestCase):
    def testExistingResultsAreNeverOverwritten(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            previous = root / "results.json"
            previous.write_text("previous evidence")
            with self.assertRaisesRegex(ValueError, "directory must be empty"):
                Suite(SimpleNamespace(output=root))
            self.assertEqual(previous.read_text(), "previous evidence")

    def testPlatformsChooseOnlyTheirOwnAssets(self):
        self.assertEqual(refs.target("Darwin", "arm64"), "darwin-arm64")
        self.assertEqual(refs.target("Linux", "x86_64"), "linux-amd64")
        with self.assertRaises(ValueError):
            refs.target("Linux", "aarch64")
        for _, _, asset, _ in refs.items_for("darwin-arm64"):
            self.assertTrue("darwin" in asset or "macos" in asset or "apple-darwin" in asset, asset)
        self.assertEqual(refs.snell("5.0.1", "darwin-arm64", Path("unused"))["status"], "MISSING_PLATFORM_ASSET")

    def testWrongDigestNeverPublishesAnExecutable(self):
        with tempfile.TemporaryDirectory() as directory:
            tools = Path(directory)
            executable = tools / "peer"
            executable.write_bytes(b"previous verified bytes")
            artifact = b"tampered"
            asset = dict(name="peer.bin", browser_download_url="https://example.invalid/peer",
                         digest="sha256:" + hashlib.sha256(b"expected").hexdigest())
            fetch = lambda url: artifact if url.endswith("/peer") else json.dumps(dict(assets=[asset])).encode()
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                refs.install(("vendor/peer", "v1", "peer.bin", ["peer"]), tools, fetch)
            self.assertEqual(executable.read_bytes(), b"previous verified bytes")

    def testAbsentUpstreamDigestIsExplicitInTheManifest(self):
        with tempfile.TemporaryDirectory() as directory:
            tools = Path(directory)
            asset = dict(name="peer.bin", browser_download_url="https://example.invalid/peer")
            fetch = lambda url: b"peer bytes" if url.endswith("/peer") else json.dumps(dict(assets=[asset])).encode()
            result = refs.install(("vendor/peer", "v1", "peer.bin", ["peer"]), tools, fetch)
            self.assertEqual(result["verification"], "official_https_local_digest_only")
            self.assertEqual(result["sha256"], hashlib.sha256(b"peer bytes").hexdigest())

    def testAmbiguousArchiveBasenamesAreRefused(self):
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            archive.writestr("one/peer", b"one")
            archive.writestr("two/peer", b"two")
        with self.assertRaisesRegex(ValueError, "ambiguous archive"):
            refs.unpack("peer.zip", data.getvalue(), "peer")


class NegativeControlTests(unittest.TestCase):
    def fixture(self, reply):
        suite = object.__new__(Suite)
        control = dict(name="ssh-openssh")
        negative = dict(name="ssh-wrong-host-key")
        suite.nodes = [control, negative]
        suite.current_node = negative
        selected = []
        suite.select = selected.append
        suite.request = reply
        return suite, negative, selected

    def testBrokenPositivePathIsNotARefusalPass(self):
        def broken(path):
            raise OSError("origin unavailable")
        suite, node, selected = self.fixture(broken)
        with self.assertRaisesRegex(OSError, "origin unavailable"):
            suite.verify_negative_control(node)
        self.assertEqual(selected, ["ssh-openssh", "ssh-wrong-host-key"])
        self.assertIs(suite.current_node, node)

    def testValidControlChecksContentAndRestoresTheSelectedNode(self):
        suite, node, selected = self.fixture(lambda path: b"protocol interop ok")
        suite.verify_negative_control(node)
        self.assertEqual(selected, ["ssh-openssh", "ssh-wrong-host-key"])
        suite.request = lambda path: b"wrong origin"
        with self.assertRaisesRegex(ValueError, "content mismatch"):
            suite.verify_negative_control(node)


class SSRLauncherTests(unittest.TestCase):
    def testExplicitCryptoLoaderKeepsTheUpstreamSourceUntouched(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "shadowsocks").mkdir()
            source = root / "shadowsocks/server.py"
            library = root / "library with spaces/libcrypto.dylib"
            sodium = root / "library with spaces/libsodium.dylib"
            original = ("import ctypes.util, pathlib\n"
                        "assert ctypes.util.find_library('crypto') == " + repr(str(library)) + "\n"
                        "assert ctypes.util.find_library('sodium') == " + repr(str(sodium)) + "\n"
                        "pathlib.Path(" + repr(str(root / "ready")) + ").write_text('upstream ran')\n")
            source.write_text(original)
            subprocess.run([sys.executable, "-c", ssr_launcher(root, library, sodium)],
                           check=True, capture_output=True, timeout=10)
            self.assertEqual(source.read_text(), original)
            self.assertEqual((root / "ready").read_text(), "upstream ran")


if __name__ == "__main__":
    unittest.main()
