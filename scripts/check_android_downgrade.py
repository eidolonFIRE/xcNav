"""Abort a debug launch if it would downgrade the app on a connected Android device.

When `flutter run` installs an APK whose versionCode is lower than the one already
on the device, the install fails and flutter_tools silently uninstalls the app and
reinstalls it, wiping all app data. Flutter has no option to disable this, so this
script runs as a VS Code preLaunchTask and fails the launch before that can happen.

Exit codes: 0 = safe to launch, 1 = would downgrade (launch aborted).
If adb is missing or no device is connected, the check is skipped.
"""

import re
import shutil
import subprocess
import sys
from pathlib import Path

APP_ID = "com.xcnav"
PUBSPEC = Path(__file__).resolve().parent.parent / "pubspec.yaml"


def pubspec_version():
    text = PUBSPEC.read_text(encoding="utf-8")
    match = re.search(r"^version:\s*([\w.\-]+)\+(\d+)\s*$", text, re.MULTILINE)
    if not match:
        sys.exit(f"check_android_downgrade: could not parse version from {PUBSPEC}")
    return match.group(1), int(match.group(2))


def adb(*args, serial=None):
    cmd = ["adb"] + (["-s", serial] if serial else []) + list(args)
    return subprocess.run(cmd, capture_output=True, text=True, timeout=15).stdout


def connected_devices():
    devices = []
    for line in adb("devices").splitlines()[1:]:
        parts = line.split()
        if len(parts) >= 2 and parts[1] == "device":
            devices.append(parts[0])
    return devices


def installed_version(serial):
    """Returns (versionName, versionCode) of the installed app, or None if not installed."""
    out = adb("shell", "dumpsys", "package", APP_ID, serial=serial)
    codes = [int(c) for c in re.findall(r"versionCode=(\d+)", out)]
    if not codes:
        return None
    names = re.findall(r"versionName=(\S+)", out)
    return (names[0] if names else "?"), max(codes)


def main():
    if shutil.which("adb") is None:
        print("check_android_downgrade: adb not found on PATH, skipping check.")
        return 0

    name, code = pubspec_version()
    devices = connected_devices()
    if not devices:
        print("check_android_downgrade: no Android device connected, skipping check.")
        return 0

    blocked = False
    for serial in devices:
        installed = installed_version(serial)
        if installed is None:
            print(f"{serial}: {APP_ID} not installed, OK.")
            continue
        inst_name, inst_code = installed
        if inst_code > code:
            blocked = True
            print(
                f"{serial}: installed {inst_name}+{inst_code} is NEWER than this build {name}+{code}.\n"
                f"  flutter run would uninstall the app and WIPE ITS DATA. Launch aborted.\n"
                f"  Fix: merge main / raise the build number in pubspec.yaml above {inst_code},\n"
                f"  or use the 'xcNav (no downgrade check)' launch config if wiping data is OK."
            )
        else:
            print(f"{serial}: installed {inst_name}+{inst_code} <= build {name}+{code}, OK.")

    return 1 if blocked else 0


if __name__ == "__main__":
    sys.exit(main())
