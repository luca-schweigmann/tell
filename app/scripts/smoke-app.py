#!/usr/bin/env python3
"""Start the signed menu bar app without opening windows or using the user's profile."""
import json
import os
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import time
import uuid


def smoke(bundle):
    contents = bundle.resolve(strict=True) / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    for key in ("NSMicrophoneUsageDescription", "NSAudioCaptureUsageDescription",
                "NSCalendarsUsageDescription", "NSCalendarsFullAccessUsageDescription"):
        if not info.get(key):
            raise SystemExit(f"Missing usage description: {key}")
    kernels = contents / "Resources/SuperWispr_CohereMetal.bundle"
    for name in ("Kernels", "Alignment", "Compact"):
        if not any(f.stat().st_size for f in kernels.rglob(name + ".metal")):
            raise SystemExit(f"Missing Metal kernel: {name}")
    binary = contents / "MacOS/Tell"
    with tempfile.TemporaryDirectory(prefix="tell-launch-") as home:
        env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=home, CFFIXED_USER_HOME=home,
                   TMPDIR=home, SUPERWISPR_HOME=home, TELL_DEFAULTS_SUITE="test.tell." + str(uuid.uuid4()))
        status = Path(home) / "data/app-status.json"
        policy = '''(version 1)(allow default)
            (deny network-outbound (remote ip "*:*"))
            (deny file-read* file-write* (regex #"/Library/Application Support/SuperWispr(/|$)"))
        '''
        args = ["/usr/bin/sandbox-exec", "-p", policy, str(binary), "--quiet-launch",
                "-loginItemMigratedToTell", "YES", "-showMenuBarIcon", "NO", "-preRoll", "off"]
        start = time.monotonic()
        app = subprocess.Popen(args, cwd=home, env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            while not status.exists():
                if app.poll() is not None or time.monotonic() - start > 15:
                    raise SystemExit(f"Tell did not finish launching (exit {app.poll()})")
                time.sleep(0.005)
            elapsed = time.monotonic() - start
            state = json.loads(status.read_bytes())
            if (state["pid"], state["bundleID"], state["version"], state["build"]) != (
                    app.pid, info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"]):
                raise SystemExit("Launch status does not match package")
            time.sleep(0.35)
            if app.poll() is not None:
                raise SystemExit(f"Tell exited during startup ({app.returncode})")
            print(f"Tell {state['version']} ({state['build']}) ready in {elapsed * 1000:.1f} ms")
        finally:
            if app.poll() is None:
                app.terminate()
                try:
                    app.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    app.kill()
                    app.wait()


if __name__ == "__main__":
    smoke(Path(sys.argv[1]))
