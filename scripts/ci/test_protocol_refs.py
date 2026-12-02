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


def release_with(assets, downloaded):
    """A fake GitHub API: the release JSON plus the asset bodies, chosen by URL."""
    def fetch(url):
        for name, body in downloaded.items():
            if url.endswith("/" + name):
                return body
        return json.dumps(dict(assets=assets)).encode()
    return fetch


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

    def testPinnedReferencesAreTheOfficialNewOnes(self):
        # juicity ships official macOS builds; Hysteria v1 is a separate pinned release.
        darwin = {(repo, asset) for repo, _, asset, _ in refs.items_for("darwin-arm64")}
        self.assertIn(("juicity/juicity", "juicity-macos-arm64.zip"), darwin)
        linux = {(repo, asset, tuple(binaries)) for repo, _, asset, binaries in refs.items_for("linux-amd64")}
        self.assertIn(("juicity/juicity", "juicity-linux-x86_64.zip", ("juicity-server",)), linux)
        self.assertEqual(refs.HYSTERIA1["tag"], "v1.3.5")
        self.assertEqual(refs.HYSTERIA1["binary"], "hysteria1", "must not overwrite the v2 `hysteria`")
        self.assertEqual(refs.HYSTERIA1["asset"]["darwin-arm64"], "hysteria-darwin-arm64")

    def testWrongDigestNeverPublishesAnExecutable(self):
        with tempfile.TemporaryDirectory() as directory:
            tools = Path(directory)
            executable = tools / "peer"
            executable.write_bytes(b"previous verified bytes")
            artifact = b"tampered"
            asset = dict(name="peer.bin", browser_download_url="https://example.invalid/peer",
                         digest="sha256:" + hashlib.sha256(b"expected").hexdigest())
            fetch = release_with([asset], {"peer": artifact})
            with self.assertRaisesRegex(ValueError, "checksum mismatch"):
                refs.install(("vendor/peer", "v1", "peer.bin", ["peer"]), tools, fetch)
            self.assertEqual(executable.read_bytes(), b"previous verified bytes")

    def testAbsentUpstreamDigestIsExplicitInTheManifest(self):
        with tempfile.TemporaryDirectory() as directory:
            tools = Path(directory)
            asset = dict(name="peer.bin", browser_download_url="https://example.invalid/peer")
            fetch = release_with([asset], {"peer": b"peer bytes"})
            result = refs.install(("vendor/peer", "v1", "peer.bin", ["peer"]), tools, fetch)
            self.assertEqual(result["verification"], "official_https_local_digest_only")
            self.assertEqual(result["sha256"], hashlib.sha256(b"peer bytes").hexdigest())

    def testAnAssetMissingFromTheReleaseIsRefused(self):
        with tempfile.TemporaryDirectory() as directory:
            fetch = release_with([], {})
            with self.assertRaisesRegex(ValueError, "has no asset"):
                refs.install(("vendor/peer", "v1", "peer.bin", ["peer"]), Path(directory), fetch)

    def testAmbiguousArchiveBasenamesAreRefused(self):
        data = io.BytesIO()
        with zipfile.ZipFile(data, "w") as archive:
            archive.writestr("one/peer", b"one")
            archive.writestr("two/peer", b"two")
        with self.assertRaisesRegex(ValueError, "ambiguous archive"):
            refs.unpack("peer.zip", data.getvalue(), "peer")

    def testATruncatedTransferIsReadAsAFailure(self):
        # A body shorter than the announced length is a broken download, not a reference.
        class Response(io.BytesIO):
            headers = {"Content-Length": "10"}

            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

        calls = []

        def urlopen(request, timeout):
            calls.append(timeout)
            return Response(b"short")

        original = refs.urllib.request.urlopen
        refs.urllib.request.urlopen = urlopen
        try:
            with self.assertRaisesRegex(OSError, "short read"):
                refs.get("https://example.invalid/x")
        finally:
            refs.urllib.request.urlopen = original
        self.assertEqual(len(calls), 3, "a short body is retried")


class Hysteria1Tests(unittest.TestCase):
    def release(self, asset, digest, hashes=None, body=b"hysteria v1 binary"):
        hashes = hashes if hashes is not None else f"{digest}  ./{asset}\n"
        return release_with(
            [
                dict(name=asset, browser_download_url="https://example.invalid/hysteria1"),
                dict(name="hashes.txt", browser_download_url="https://example.invalid/hashes"),
            ],
            {"hysteria1": body, "hashes": hashes.encode()},
        )

    def testTheReleaseChecksumFileIsRequired(self):
        with tempfile.TemporaryDirectory() as directory:
            body = b"hysteria v1 binary"
            digest = hashlib.sha256(body).hexdigest()
            result = refs.hysteria1("darwin-arm64", Path(directory),
                                    self.release("hysteria-darwin-arm64", digest, body=body))
            self.assertEqual(result["verification"], "release_hashes_txt")
            self.assertEqual(result["sha256"], digest)
            self.assertEqual((Path(directory) / "hysteria1").read_bytes(), body)

    def testAMismatchWithTheReleaseHashesNeverPublishes(self):
        with tempfile.TemporaryDirectory() as directory:
            target = Path(directory) / "hysteria1"
            target.write_bytes(b"previous verified bytes")
            other = hashlib.sha256(b"something else").hexdigest()
            with self.assertRaisesRegex(ValueError, "does not match hashes.txt"):
                refs.hysteria1("darwin-arm64", Path(directory),
                               self.release("hysteria-darwin-arm64", other))
            self.assertEqual(target.read_bytes(), b"previous verified bytes")

    def testAPlatformWithoutAHysteria1AssetIsMissing(self):
        result = refs.hysteria1("windows-arm64", Path("unused"))
        self.assertEqual(result["status"], "MISSING_PLATFORM_ASSET")

    def testChecksumLinesAreParsedLikeSha256sum(self):
        sums = refs.parse_hashes("a" * 64 + " *./file\n\n" + "B" * 64 + "   other-file\n")
        self.assertEqual(sums, {"file": "a" * 64, "other-file": "b" * 64})
        with self.assertRaisesRegex(ValueError, "malformed"):
            refs.parse_hashes("abc file")
        with self.assertRaisesRegex(ValueError, "ambiguous"):
            refs.parse_hashes("a" * 64 + " one/file\n" + "b" * 64 + " two/file\n")


class NegativeControlTests(unittest.TestCase):
    def fixture(self, reply):
        suite = object.__new__(Suite)
        control = dict(name="ssh-openssh")
        negative = dict(name="ssh-wrong-host-key")
        suite.nodes = [control, negative]
        suite.reference_processes = {}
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
