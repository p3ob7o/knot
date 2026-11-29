"""Verify the development app and its bare tool without printing signing data."""

import platform
import plistlib
import re
import subprocess
import sys
from pathlib import Path


def codesign(*arguments):
    return subprocess.run(
        ["codesign", *arguments], check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE
    )

def embedded_info(path):
    output = subprocess.run(
        ["xcrun", "otool", "-arch", platform.machine(), "-v", "-s", "__TEXT", "__info_plist", str(path)],
        check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
    ).stdout
    _, _, plist = output.partition(b"(__TEXT,__info_plist) section\n")
    return plistlib.loads(plist.strip())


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

    tool = app / "Contents/MacOS/knot-dev"
    tool_info = embedded_info(tool)
    if tool_info.get("CFBundleIdentifier") != "com.p3ob7o.knot.dev.cli" or any(
        tool_info.get(key) != info.get(key)
        for key in ("KnotDevStoreFolder", "KnotFlavour", "KnotAppGroup", "KnotSyncAvailable")
    ):
        return False

    for path in (app, tool):
        signature = codesign("-dv", str(path)).stderr
        team = re.search(rb"^TeamIdentifier=([A-Z0-9]{10})$", signature, re.MULTILINE)
        if team is None or info.get("KnotAppGroup") != team[1].decode() + ".com.p3ob7o.knot.dev":
            return False
        entitlements = plistlib.loads(codesign("-d", "--entitlements", "-", "--xml", str(path)).stdout)
        if (
            entitlements.get("com.apple.security.app-sandbox") is not True
            or entitlements.get("com.apple.security.application-groups") != [info["KnotAppGroup"]]
            or any(key.startswith(("com.apple.developer.icloud", "com.apple.developer.ubiquity"))
                   for key in entitlements)
            or "com.apple.developer.aps-environment" in entitlements
            or "aps-environment" in entitlements
        ):
            return False
    return True


if __name__ == "__main__":
    try:
        verified = check_signing(Path(sys.argv[1]), sys.argv[2])
    except (OSError, ValueError, plistlib.InvalidFileException, subprocess.CalledProcessError):
        verified = False
    if not verified:
        sys.exit("two-process: the app and tool must be development-signed for the same Team-ID sandbox group and store folder, without iCloud or Push entitlements.")
