#!/usr/bin/env python3
"""Find an app's entitlements file, and check they survived signing.

find            reads `xcodebuild -showBuildSettings -json` on stdin and prints
                the app target's entitlements path (nothing if it has none).
check <source>  reads the signed app's entitlements plist on stdin and fails
                unless every entitlement in <source> is there.
"""

import json
import os
import plistlib
import sys


def find(settings):
    apps = [t["buildSettings"] for t in settings if t["buildSettings"].get("WRAPPER_EXTENSION") == "app"]
    if len(apps) != 1:
        raise ValueError(f"expected one app target in the scheme, found {len(apps)}")
    path = apps[0].get("CODE_SIGN_ENTITLEMENTS", "")
    if not path:
        return ""
    path = os.path.join(apps[0]["SRCROOT"], path)
    with open(path, "rb") as f:
        # Xcode expands these while signing, which an unsigned archive skips.
        if b"$(" in f.read():
            raise ValueError(f"{path} uses build variables, which development-signing=false does not support")
    return path


def problems(source, signed):
    expected = dict(source)
    # Distribution signing turns the development push environment into production.
    if "aps-environment" in expected:
        expected["aps-environment"] = "production"
    return [
        f"{key}: expected {value!r}, got {signed.get(key)!r}"
        for key, value in expected.items()
        if signed.get(key) != value
    ]


def main(argv):
    if argv == ["find"]:
        print(find(json.load(sys.stdin)))
        return 0
    if len(argv) == 2 and argv[0] == "check":
        with open(argv[1], "rb") as f:
            source = plistlib.load(f)
        found = problems(source, plistlib.loads(sys.stdin.buffer.read() or plistlib.dumps({})))
        for problem in found:
            print(f"error: entitlement {problem}", file=sys.stderr)
        if not found:
            print(f"all {len(source)} entitlements are in the signed app")
        return 1 if found else 0
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    try:
        sys.exit(main(sys.argv[1:]))
    except ValueError as error:
        sys.exit(f"error: {error}")
