"""Verify the development app and its bare tool without printing signing data."""

import plistlib
import re
import subprocess
import sys
from pathlib import Path


def codesign(*arguments):
    return subprocess.run(
        ["codesign", *arguments], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )


def check_signing(app, folder):
    codesign("--verify", "--strict", "--deep", str(app))
    with (app / "Contents/Info.plist").open("rb") as stream:
        info = plistlib.load(stream)
    if (
        info.get("CFBundleIdentifier") != "com.p3ob7o.knot.dev"
        or info.get("KnotFlavour") != "dev"
        or info.get("KnotSyncAvailable") != "YES"
        or info.get("KnotDevStoreFolder") != folder
    ):
        return False

    for path in (app, app / "Contents/MacOS/knot-dev"):
        signature = codesign("-dv", str(path)).stderr
        team = re.search(rb"^TeamIdentifier=([A-Z0-9]{10})$", signature, re.MULTILINE)
        if team is None or info.get("KnotAppGroup") != team[1].decode() + ".com.p3ob7o.knot.dev":
            return False
        entitlements = plistlib.loads(codesign("-d", "--entitlements", "-", "--xml", str(path)).stdout)
        if (
            entitlements.get("com.apple.security.app-sandbox") is not True
            or entitlements.get("com.apple.security.application-groups") != [info["KnotAppGroup"]]
        ):
            return False
    return True


if __name__ == "__main__":
    try:
        verified = check_signing(Path(sys.argv[1]), sys.argv[2])
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError):
        verified = False
    if not verified:
        sys.exit("two-process: the app and tool must be development-signed for the same Team-ID sandbox group.")
