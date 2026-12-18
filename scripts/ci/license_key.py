#!/usr/bin/env python3
"""The license public key gate for app builds (docs/release.md section 0.3).

The app verifies licenses with the Ed25519 key in Info.plist (`SluiceLicensePublicKey`,
apps/macos/Sources/SluiceApp/App/License.swift). Without a key that parses, it runs `unchecked`:
no license is checked at all. So a build must either carry a valid key or say out loud that
it is a development build that skips the check:

    python3 -I scripts/ci/license_key.py key          # checks $LICENSE_PUBLIC_KEY before building
    python3 -I scripts/ci/license_key.py app X.app    # checks X.app/Contents/Info.plist after building

Policy (the same for both commands):
  - a key that is present must decode (strict base64) to exactly 32 bytes, always;
  - a missing key fails, unless ALLOW_UNLICENSED_BUILD=1 declares a development build;
  - RELEASE_BUILD=1 (set by .github/workflows/release.yml and docs/release.md 0.3) forbids
    ALLOW_UNLICENSED_BUILD, so a release cannot skip the check even by mistake;
  - `app` with LICENSE_PUBLIC_KEY set also requires the app to carry exactly that key, so an
    app built earlier with another valid key (a test server's) is not packaged or published.
Nothing defaults to skipping: with neither variable set, a missing key fails.
"""
import base64
import binascii
import xml.parsers.expat
import os
import plistlib
import sys

PLIST_KEY = "SluiceLicensePublicKey"


def key_problem(value):
    """Why `value` is not a usable Ed25519 public key, or None if it is."""
    if not isinstance(value, str):
        return "不是字符串 / not a string"
    text = value.strip(" \t")  # License.swift trims .whitespaces the same way
    try:
        raw = base64.b64decode(text, validate=True)
    except (binascii.Error, ValueError):
        return "不是合法的 base64 / not valid base64"
    if len(raw) != 32:
        return f"解码后 {len(raw)} 字节，应为 32 / decodes to {len(raw)} bytes, expected 32"
    return None


def decide(value, env):
    """(ok, message) for a key value (None when absent) under the build policy in `env`."""
    release = env.get("RELEASE_BUILD") == "1"
    allow = env.get("ALLOW_UNLICENSED_BUILD") == "1"
    if release and allow:
        return False, ("正式发布构建（RELEASE_BUILD=1）不能设置 ALLOW_UNLICENSED_BUILD=1 / "
                       "a release build (RELEASE_BUILD=1) cannot set ALLOW_UNLICENSED_BUILD=1")
    if value is None or (isinstance(value, str) and not value.strip()):
        if allow:
            return True, ("警告：开发构建，未内嵌许可证公钥，应用不校验许可证 / "
                          "warning: development build without a license public key; the app will not check licenses")
        return False, ("缺少许可证公钥：设置 LICENSE_PUBLIC_KEY（GET https://sluice.top/api/v1/license/public-key），"
                       "开发构建可显式设置 ALLOW_UNLICENSED_BUILD=1 / "
                       "missing license public key: set LICENSE_PUBLIC_KEY, or ALLOW_UNLICENSED_BUILD=1 for a development build")
    problem = key_problem(value)
    if problem:
        return False, f"许可证公钥无效 / invalid license public key: {problem}"
    return True, "许可证公钥有效 / license public key OK"


def app_key(app):
    """The key in an app bundle's Info.plist, or None when the key is absent."""
    with open(os.path.join(app, "Contents", "Info.plist"), "rb") as f:
        return plistlib.load(f).get(PLIST_KEY)


def main(argv, env):
    if len(argv) == 2 and argv[1] == "key":
        value, where = env.get("LICENSE_PUBLIC_KEY"), "LICENSE_PUBLIC_KEY"
    elif len(argv) == 3 and argv[1] == "app":
        try:
            value = app_key(argv[2])
        except (OSError, ValueError, plistlib.InvalidFileException, xml.parsers.expat.ExpatError) as e:
            print(f"无法读取 {argv[2]} 的 Info.plist / cannot read Info.plist: {e}", file=sys.stderr)
            return 1
        where = f"{argv[2]} {PLIST_KEY}"
    else:
        print("usage: license_key.py key | license_key.py app <path.app>", file=sys.stderr)
        return 2
    ok, message = decide(value, env)
    expected = env.get("LICENSE_PUBLIC_KEY", "").strip(" \t")
    if ok and argv[1] == "app" and expected and (value or "").strip(" \t") != expected:
        ok, message = False, ("应用里的许可证公钥与 LICENSE_PUBLIC_KEY 不一致 / "
                              "the app's license public key differs from LICENSE_PUBLIC_KEY")
    print(f"{where}: {message}", file=sys.stderr)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main(sys.argv, os.environ))
