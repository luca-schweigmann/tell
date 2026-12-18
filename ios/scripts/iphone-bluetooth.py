#!/usr/bin/env python3
"""Bluetooth of the lab iPhone, through Settings and ios-lab: state | off | on. Also: quit <bundle id>.

Opening Tell can take the microphone and pull someone's headphones over from another device, so
keyboard-on-iphone.sh turns Bluetooth off before Tell or a test starts. Settings' own switch, not
Control Center: that one only disconnects. Every answer is read from freshly opened Settings.
Exit 0 only when the iPhone is in the state asked for. Needs the ios-lab lock.
"""
import json, re, subprocess, sys, time, urllib.error, urllib.request

SETTINGS = "com.apple.Preferences"


def connect():
    for attempt in range(3):
        try:
            base = json.loads(subprocess.run(["ios-lab", "state"], capture_output=True, text=True, timeout=60).stdout)["wda_url"]
            session = call(base, "POST", "/session", {"capabilities": {"alwaysMatch": {}}})["sessionId"]
            return f"{base}/session/{session}"
        except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError):
            if attempt < 2:
                subprocess.run(["ios-lab", "wda", "ensure"], capture_output=True, timeout=240)
                time.sleep(5)
    sys.exit("STOP: ios-lab can't reach the iPhone")


def call(base, method, path, body=None):
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(base + path, method=method, data=data, headers={"Content-Type": "application/json"})
    return json.load(urllib.request.urlopen(request, timeout=60))["value"]


def app(session, action, bundle):
    return call(session, "POST", f"/wda/apps/{action}", {"bundleId": bundle})


def find(session, predicate, seconds=10):
    end = time.time() + seconds
    while time.time() < end:
        try:
            found = call(session, "POST", "/element", {"using": "predicate string", "value": predicate})
            return next(iter(found.values()))
        except (urllib.error.HTTPError, AttributeError):
            time.sleep(0.5)
    sys.exit(f"STOP: not found in Settings: {predicate}")


def row(session):
    """The Bluetooth row on the first page of Settings, and whether it says on."""
    app(session, "terminate", SETTINGS)
    app(session, "launch", SETTINGS)
    element = find(session, "name == 'com.apple.settings.bluetooth'")
    label = call(session, "GET", f"/element/{element}/attribute/label")
    # Anything but Off is on: the row names connected devices too.
    return element, not re.search(r"(Aus|Off)$", label)


def switch(session, on):
    # A page still sliding in makes WDA lose the switch. Each try reads the state first, so none turns it back.
    for _ in range(5):
        try:
            element, is_on = row(session)
            if is_on == on:
                app(session, "terminate", SETTINGS)
                return True
            call(session, "POST", f"/element/{element}/click", {})
            time.sleep(1)
            toggle = find(session, "type == 'XCUIElementTypeSwitch' AND label == 'Bluetooth'")
            box = call(session, "GET", f"/element/{toggle}/rect")  # the switch sits at the row's right end
            call(session, "POST", "/wda/tap", {"x": box["x"] + box["width"] - 35, "y": box["y"] + box["height"] / 2})
            time.sleep(2)
        except OSError:  # HTTPError is one
            time.sleep(1)
    return False


action = sys.argv[1] if len(sys.argv) > 1 else ""
if action not in ("state", "on", "off", "quit") or (action == "quit") != (len(sys.argv) == 3):
    sys.exit(__doc__)
session = connect()
if action == "quit":
    app(session, "terminate", sys.argv[2])
    sys.exit(0 if app(session, "state", sys.argv[2]) <= 1 else 1)
if action == "state":
    print("on" if row(session)[1] else "off")
    app(session, "terminate", SETTINGS)
else:
    done = switch(session, action == "on")
    print(f"Bluetooth is {action}" if done else f"STOP: Bluetooth didn't turn {action}")
    sys.exit(0 if done else 1)
