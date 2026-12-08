#!/usr/bin/env bash
# Tell QA Lab: runtime unit gates (incl. reconstructed Build-15 sensitivity proofs) + host source audit
# + TellQAHost UI scenarios, then logs, crash/Jetsam reports and one report in /tmp/tell-qa-lab-latest/.
#
#   run-tell-qa-lab.sh --simulator          iPhone 17 simulator; shut down again on exit
#   run-tell-qa-lab.sh --device <UDID>      physical iPhone via xcodebuild + devicectl (no debugger attached)
#   run-tell-qa-lab.sh --self-test-parser   verify JetsamEvent body parsing & missing-telemetry gating
#
# Exit 0 only if every gate passed, telemetry collection succeeded, and no Tell / TellKeyboard /
# TellWidgets / TellQAHost crash OR Jetsam termination appeared during the run.
set -euo pipefail

SIM_UDID="35CEE44A-EBAF-4ABF-87A3-B58FC6126678"   # iPhone 17 (never the iPhone 18 Pro simulator)
OUT="/tmp/tell-qa-lab-latest"
IOS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PROJECT="$IOS_DIR/TellIOS.xcodeproj"
APP_GROUP="group.app.usetell.tell"
# Pure runtime unit gates (zero Mac `#filePath` reads — safe on both Simulator and physical iPhone!)
RUNTIME_UNIT_SUITES=(TellQALabSensitivityTests TellOraclePhase1Tests TellE2EProofTests TellD020Tests
                     TellBuild16KeyboardCutTests TellMeetingSpikeTests TellRelayDeleteTests TellRelease10Tests WarmAudioPipeTests)
# Host-only static source-audit checks (Oracle 2nd Audit P1.6: run on Simulator/Host, never on iPhone)
HOST_SOURCE_SUITES=(TellHostSourceAuditTests)

usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }

parse_crashes_py() {
  cat <<'PY'
import datetime, glob, json, os, sys

WATCHED = ("Tell", "TellKeyboard", "TellWidgets", "TellQAHost")

def _parse_ips_timestamp(ts, path):
    if ts:
        for fmt in ("%Y-%m-%d %H:%M:%S.%f %z", "%Y-%m-%d %H:%M:%S %z"):
            try:
                return datetime.datetime.strptime(ts, fmt).timestamp()
            except ValueError:
                pass
    return os.path.getmtime(path)

def _load_ips(path):
    with open(path, errors="replace") as f:
        first = f.readline()
        rest = f.read()
    header = json.loads(first)
    body = None
    rest_stripped = rest.strip()
    if rest_stripped:
        try:
            body = json.loads(rest_stripped)
        except Exception:
            body = None
    return header, body

def parse_crash_file(path, start_epoch):
    """Returns a list of Tell crash/Jetsam events found in `path` (Oracle 2nd Audit P1.8).
    Reads BOTH header and JSON body so `JetsamEvent*.ips` terminating TellKeyboard via
    `processes[].reason` (e.g. `per-process-limit`) is ALWAYS caught!"""
    try:
        header, body = _load_ips(path)
    except Exception:
        return []
    ts = header.get("timestamp", "")
    when = _parse_ips_timestamp(ts, path)
    if when < start_epoch:
        return []

    base = os.path.basename(path)
    bug_type = str(header.get("bug_type") or "")
    events = []

    # 1. JetsamEvent body inspection (Apple documents killed process via `processes[].reason`).
    if isinstance(body, dict) and isinstance(body.get("processes"), list):
        for proc in body["processes"]:
            if not isinstance(proc, dict):
                continue
            pname = proc.get("name") or ""
            reason = proc.get("reason")
            if pname in WATCHED and reason:
                events.append({
                    "process": pname,
                    "file": base,
                    "timestamp": ts,
                    "type": "JetsamEvent",
                    "bug_type": bug_type or "298",
                    "reason": str(reason),
                })

    if events:
        return events

    # 2. Standard crash / exception report matched via header app_name/name or filename prefix.
    name = header.get("app_name") or header.get("name") or base.split("-")[0]
    proc_prefix = base.split("-")[0].split(".")[0]
    if name in WATCHED or proc_prefix in WATCHED:
        events.append({
            "process": name if name in WATCHED else proc_prefix,
            "file": base,
            "timestamp": ts,
            "type": "Crash",
            "bug_type": bug_type,
            "reason": header.get("termination", {}).get("indicator") if isinstance(header.get("termination"), dict) else None,
        })
    return events
PY
}

MODE="${1:-}"
if [[ "$MODE" == "--self-test-parser" ]]; then
  python3 -I - <<PY
import json, tempfile, os
$(parse_crashes_py)

with tempfile.TemporaryDirectory() as td:
    now_ts = "2026-12-03 01:30:00.00 +0100"
    start = datetime.datetime.strptime("2026-12-03 01:00:00 +0100", "%Y-%m-%d %H:%M:%S %z").timestamp()

    # 1. JetsamEvent killing TellKeyboard via processes[].reason = per-process-limit
    jetsam_path = os.path.join(td, "JetsamEvent-2026-12-03-013000.ips")
    with open(jetsam_path, "w") as f:
        f.write(json.dumps({"bug_type": "298", "timestamp": now_ts, "os_version": "iPhone OS 26.0"}) + "\n")
        f.write(json.dumps({
            "processes": [
                {"name": "SpringBoard", "rpages": 5000},
                {"name": "TellKeyboard", "rpages": 11500, "reason": "per-process-limit"},
                {"name": "Tell", "rpages": 4000}
            ]
        }))
    jetsam_hits = parse_crash_file(jetsam_path, start)
    assert len(jetsam_hits) == 1, f"Expected 1 Jetsam hit, got {jetsam_hits}"
    assert jetsam_hits[0]["process"] == "TellKeyboard"
    assert jetsam_hits[0]["type"] == "JetsamEvent"
    assert jetsam_hits[0]["reason"] == "per-process-limit"

    # 2. Benign JetsamEvent where TellKeyboard was NOT killed (no reason)
    benign_path = os.path.join(td, "JetsamEvent-2026-12-03-013100.ips")
    with open(benign_path, "w") as f:
        f.write(json.dumps({"bug_type": "298", "timestamp": now_ts}) + "\n")
        f.write(json.dumps({"processes": [{"name": "TellKeyboard", "rpages": 2000}, {"name": "OtherApp", "reason": "highwater"}]}))
    assert parse_crash_file(benign_path, start) == [], "Non-killed TellKeyboard must not false-positive"

    # 3. Standard TellKeyboard crash
    crash_path = os.path.join(td, "TellKeyboard-2026-12-03-013200.ips")
    with open(crash_path, "w") as f:
        f.write(json.dumps({"app_name": "TellKeyboard", "bug_type": "309", "timestamp": now_ts}) + "\n{}")
    crash_hits = parse_crash_file(crash_path, start)
    assert len(crash_hits) == 1 and crash_hits[0]["process"] == "TellKeyboard"

print("PASS: JetsamEvent body parser & standard crash parser verified")
PY
  exit 0
fi

case "$MODE" in
  --simulator) DEST_ID="$SIM_UDID" ;;
  --device) [[ -n "${2:-}" ]] || usage; DEST_ID="$2" ;;
  *) usage ;;
esac

rm -rf "$OUT"
mkdir -p "$OUT/logs" "$OUT/crashes"
START_EPOCH="$(date +%s)"
echo "$START_EPOCH" > "$OUT/.started"

if [[ "$MODE" == "--simulator" ]]; then
  trap 'xcrun simctl shutdown "$SIM_UDID" >/dev/null 2>&1 || true' EXIT
  DESTINATION="platform=iOS Simulator,id=$SIM_UDID"
  SIGNING=()
else
  DESTINATION="platform=iOS,id=$DEST_ID"
  SIGNING=(-allowProvisioningUpdates)
fi

xcb() { nice -n 10 xcodebuild -project "$PROJECT" -destination "$DESTINATION" ${SIGNING[@]+"${SIGNING[@]}"} "$@"; }
step() { printf '\n== %s\n' "$*"; }

# 1. Build ---------------------------------------------------------------------------------------------
step "Build Tell + unit tests ($MODE)"
xcb build-for-testing -scheme TellIOS -quiet > "$OUT/logs/build-tell.log" 2>&1 \
  || { echo "Build failed: $OUT/logs/build-tell.log"; exit 1; }
step "Build TellQAHost + UI tests"
xcb build-for-testing -scheme TellQAHost -quiet > "$OUT/logs/build-qahost.log" 2>&1 \
  || { echo "Build failed: $OUT/logs/build-qahost.log"; exit 1; }

# 2. Runtime unit gates (English locale so string assertions stay locale-independent) ------------------
step "Runtime unit gates: ${RUNTIME_UNIT_SUITES[*]}"
ONLY=(); for s in "${RUNTIME_UNIT_SUITES[@]}"; do ONLY+=("-only-testing:TellIOSTests/$s"); done
set +e
xcb test-without-building -scheme TellIOS -testLanguage en -testRegion US \
  -resultBundlePath "$OUT/unit.xcresult" "${ONLY[@]}" > "$OUT/logs/unit.log" 2>&1
UNIT_EXIT=$?
set -e

# 2b. Host static source audit (P1.6: runs on simulator/host, NEVER reading Mac paths on iPhone!) ------
HOST_AUDIT_EXIT=0
step "Host source audit: ${HOST_SOURCE_SUITES[*]}"
HOST_ONLY=(); for s in "${HOST_SOURCE_SUITES[@]}"; do HOST_ONLY+=("-only-testing:TellIOSTests/$s"); done
set +e
if [[ "$MODE" == "--simulator" ]]; then
  xcb test-without-building -scheme TellIOS -testLanguage en -testRegion US \
    -resultBundlePath "$OUT/host-audit.xcresult" "${HOST_ONLY[@]}" > "$OUT/logs/host-audit.log" 2>&1
  HOST_AUDIT_EXIT=$?
else
  # On a --device run, execute the static source audit cleanly on the local iPhone 17 simulator & shut it down.
  nice -n 10 xcodebuild -project "$PROJECT" -scheme TellIOS -destination "platform=iOS Simulator,id=$SIM_UDID" \
    -testLanguage en -testRegion US -resultBundlePath "$OUT/host-audit.xcresult" \
    "${HOST_ONLY[@]}" test > "$OUT/logs/host-audit.log" 2>&1
  HOST_AUDIT_EXIT=$?
  xcrun simctl shutdown "$SIM_UDID" >/dev/null 2>&1 || true
fi
set -e

# 3. Install the Tell app the UI scenarios drive. ------------------------------------------------------
if [[ "$MODE" == "--simulator" ]]; then
  PRODUCTS="$(xcodebuild -project "$PROJECT" -scheme TellIOS -destination "$DESTINATION" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}')"
  xcrun simctl bootstatus "$SIM_UDID" -b > /dev/null
  xcrun simctl install "$SIM_UDID" "$PRODUCTS/Tell.app"
else
  step "Release build of Tell for the iPhone"
  xcb build -scheme TellIOS -configuration Release -quiet > "$OUT/logs/build-tell-release.log" 2>&1 \
    || { echo "Release build failed: $OUT/logs/build-tell-release.log"; exit 1; }
  PRODUCTS="$(xcodebuild -project "$PROJECT" -scheme TellIOS -configuration Release -destination "$DESTINATION" -showBuildSettings 2>/dev/null \
    | awk -F' = ' '/ BUILT_PRODUCTS_DIR = /{print $2; exit}')"
  xcrun devicectl device install app --device "$DEST_ID" "$PRODUCTS/Tell.app" > "$OUT/logs/install-tell.log" 2>&1
fi

# 4. UI scenarios 1–9 (German UI, as shipped). ---------------------------------------------------------
step "UI scenarios (TellQAHostUITests)"
set +e
TEST_RUNNER_TELL_QA_TELL_INSTALLED=1 xcb test-without-building -scheme TellQAHost -testLanguage de -testRegion DE \
  -retry-tests-on-failure -test-iterations 3 \
  -resultBundlePath "$OUT/ui.xcresult" > "$OUT/logs/ui.log" 2>&1
UI_EXIT=$?
set -e

# 5. Probe log, crash/Jetsam reports, processes (P1.8: track collection exit codes — NO silent || true!).
step "Collect probe log and crash/Jetsam reports"
PROBE_COLLECT_OK=1
CRASH_COLLECT_OK=1
if [[ "$MODE" == "--simulator" ]]; then
  GROUP_DIR="$(xcrun simctl get_app_container "$SIM_UDID" app.usetell.Tell groups 2>/dev/null \
    | awk -v g="$APP_GROUP" '$1 == g {sub(/^[^ \t]+[ \t]+/, ""); print; exit}')"
  if [[ -n "$GROUP_DIR" && -f "$GROUP_DIR/keyboard-capture-probe.log" ]]; then
    cp -p "$GROUP_DIR/keyboard-capture-probe.log" "$OUT/" || PROBE_COLLECT_OK=0
  fi
  if [[ -d "$HOME/Library/Logs/DiagnosticReports" ]]; then
    find "$HOME/Library/Logs/DiagnosticReports" -maxdepth 1 -name '*.ips' -newer "$OUT/.started" \
      -exec cp {} "$OUT/crashes/" \; 2>/dev/null || CRASH_COLLECT_OK=0
  fi
else
  set +e
  xcrun devicectl device copy from --device "$DEST_ID" --domain-type appGroupDataContainer \
    --domain-identifier "$APP_GROUP" --source keyboard-capture-probe.log \
    --destination "$OUT/keyboard-capture-probe.log" > "$OUT/logs/copy-probe.log" 2>&1
  [[ $? -eq 0 ]] || PROBE_COLLECT_OK=0
  xcrun devicectl device copy from --device "$DEST_ID" --domain-type systemCrashLogs --source . \
    --destination "$OUT/crashes" > "$OUT/logs/copy-crashes.log" 2>&1
  [[ $? -eq 0 ]] || CRASH_COLLECT_OK=0
  xcrun devicectl device info processes --device "$DEST_ID" --json-output "$OUT/processes.json" \
    > "$OUT/logs/processes.log" 2>&1 || true
  set -e
fi

for bundle in unit host-audit ui; do
  xcrun xcresulttool get test-results tests --path "$OUT/$bundle.xcresult" > "$OUT/logs/$bundle-tests.json" 2>/dev/null || echo '{}' > "$OUT/logs/$bundle-tests.json"
  xcrun xcresulttool export attachments --path "$OUT/$bundle.xcresult" --output-path "$OUT/attachments-$bundle" > /dev/null 2>&1 || true
done

# 6. Report ---------------------------------------------------------------------------------------------
python3 -I - "$OUT" "$MODE" "$DEST_ID" "$START_EPOCH" "$UNIT_EXIT" "$HOST_AUDIT_EXIT" "$UI_EXIT" "$PROBE_COLLECT_OK" "$CRASH_COLLECT_OK" <<PY
$(parse_crashes_py)

out = sys.argv[1]
mode = sys.argv[2]
dest = sys.argv[3]
start = int(sys.argv[4])
unit_exit = int(sys.argv[5])
host_audit_exit = int(sys.argv[6])
ui_exit = int(sys.argv[7])
probe_collect_ok = sys.argv[8] == "1"
crash_collect_ok = sys.argv[9] == "1"

def cases(path):
    try:
        root = json.load(open(path))
    except Exception:
        return []
    found = []
    def walk(node, suite):
        kind = node.get("nodeType")
        if kind == "Test Case":
            runs = [c for c in node.get("children", []) if c.get("nodeType") in ("Repetition", "Test Case Run")]
            found.append({"suite": suite, "test": node.get("name"), "result": node.get("result"),
                          "attempts": max(1, len(runs)),
                          "retryReasons": sorted({m.get("name") for r in runs if r.get("result") == "Failed"
                                                  for m in r.get("children", []) if m.get("nodeType") == "Failure Message"}),
                          "seconds": round(node.get("durationInSeconds") or 0, 3),
                          "messages": [c.get("name") for c in node.get("children", []) if c.get("nodeType") in ("Failure Message", "Skip Message")]})
            return
        for child in node.get("children", []):
            walk(child, node.get("name") if kind == "Test Suite" else suite)
    for node in root.get("testNodes", []):
        walk(node, None)
    return found

unit = cases(f"{out}/logs/unit-tests.json")
host_audit = cases(f"{out}/logs/host-audit-tests.json")
ui = cases(f"{out}/logs/ui-tests.json")

crashes = []
for p in glob.glob(f"{out}/crashes/**/*.ips", recursive=True):
    crashes.extend(parse_crash_file(p, start))

matrix = None
for p in glob.glob(f"{out}/attachments-unit/*.json"):
    try:
        data = json.load(open(p))
    except Exception:
        continue
    if isinstance(data, list) and data and "signature" in data[0]:
        matrix = data

probe = f"{out}/keyboard-capture-probe.log"
probe_exists = os.path.exists(probe)
probe_lines = 0
probe_fresh_lines = 0
if probe_exists:
    import re
    ts_re = re.compile(r"^(\d{4}-\d{2}-\d{2}[ T]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)")
    with open(probe, errors="replace") as pf:
        for line in pf:
            probe_lines += 1
            m = ts_re.match(line.strip())
            if m:
                try:
                    raw_ts = m.group(1).replace(" ", "T").replace("Z", "+00:00")
                    dt = datetime.datetime.fromisoformat(raw_ts)
                    if dt.timestamp() >= start - 2:
                        probe_fresh_lines += 1
                except ValueError:
                    pass
# Freshness is proved by actual log events from this run (not by cp mtime!).
probe_fresh = probe_fresh_lines > 0

def count(rows, result):
    return sum(1 for r in rows if r["result"] == result)

failed = count(unit, "Failed") + count(host_audit, "Failed") + count(ui, "Failed")
skipped_ui = count(ui, "Skipped")
sensitivity_ok = bool(matrix) and all(r["build15Red"] and r["currentGreen"] for r in matrix)
is_device = mode == "--device"

telemetry_ok = crash_collect_ok and (not is_device or (probe_collect_ok and probe_fresh))
device_scenarios_complete = (not is_device) or (skipped_ui == 0)

ok = (
    failed == 0
    and not crashes
    and unit_exit == 0
    and host_audit_exit == 0
    and ui_exit == 0
    and sensitivity_ok
    and telemetry_ok
    and device_scenarios_complete
    and bool(unit)
    and bool(host_audit)
    and bool(ui)
)
verdict = "PASS" if ok else ("NOT_VERIFIED" if (not telemetry_ok or not device_scenarios_complete) and failed == 0 and not crashes else "FAIL")

report = {
    "verdict": verdict,
    "mode": mode.lstrip("-"),
    "destination": dest,
    "startedAt": datetime.datetime.fromtimestamp(start).isoformat(timespec="seconds"),
    "runtimeUnit": {"passed": count(unit, "Passed"), "failed": count(unit, "Failed"), "skipped": count(unit, "Skipped"), "xcodebuildExit": unit_exit},
    "hostSourceAudit": {"passed": count(host_audit, "Passed"), "failed": count(host_audit, "Failed"), "skipped": count(host_audit, "Skipped"), "xcodebuildExit": host_audit_exit},
    "ui": {"passed": count(ui, "Passed"), "failed": count(ui, "Failed"), "skipped": count(ui, "Skipped"), "xcodebuildExit": ui_exit},
    "sensitivity": {"scope": "reconstructed-build15-regression-gates", "allBuild15Red": sensitivity_ok, "matrix": matrix},
    "telemetry": {"crashCollectionOk": crash_collect_ok, "probeCollectionOk": probe_collect_ok, "probeFresh": probe_fresh, "probeFreshLines": probe_fresh_lines, "probeLogLines": probe_lines},
    "crashes": crashes,
    "tests": unit + host_audit + ui,
}
json.dump(report, open(f"{out}/qa-report.json", "w"), indent=2, ensure_ascii=False)

md = [
    f"# Tell QA Lab · {verdict}",
    "",
    f"- Lauf: {report['mode']} \`{dest}\` · Start {report['startedAt']}",
    f"- Runtime-Unit-Gates: {report['runtimeUnit']['passed']} grün, {report['runtimeUnit']['failed']} rot, {report['runtimeUnit']['skipped']} übersprungen",
    f"- Host-Source-Audit (separat, ohne Geräte-Dateipfade): {report['hostSourceAudit']['passed']} grün, {report['hostSourceAudit']['failed']} rot",
    f"- UI-Szenarien: {report['ui']['passed']} grün ({sum(1 for t in ui if t['result'] == 'Passed' and t['attempts'] > 1)} erst nach Wiederholung), {report['ui']['failed']} rot, {report['ui']['skipped']} übersprungen",
    f"- Build-15-Sensitivität (rekonstruierte Regressionstests): {'alle 5 Signaturen rot auf Build 15, grün auf aktuell' if sensitivity_ok else 'NICHT belegt'}",
    f"- Crash- & Jetsam-Reports (Header + Body \`processes[].reason\`): {len(crashes)} (Erhebung: {'ok' if crash_collect_ok else 'FEHLGESCHLAGEN'})",
    f"- keyboard-capture-probe.log: {probe_lines} Zeilen gesamt, {probe_fresh_lines} aus diesem Lauf (Erhebung: {'ok' if probe_collect_ok else 'FEHLGESCHLAGEN'})",
    "",
]
if not is_device:
    md += [
        "> Offene Real-Hardware-Prüfungen (durch Simulator-Lauf NICHT belegt): physisches Mikrofon (Szenario 8), Lockscreen-Meeting, TellKeyboard-Live-Capture und Spotify/Apple-Music+AirPods-Rückgabe.",
        "",
    ]
else:
    md += [
        "> Weiterhin offene manuelle Hardware-Prüfungen (durch diesen automatischen Device-Lauf NICHT belegt): Lockscreen-Meeting bei gesperrtem Display, TellKeyboard-Live-Capture in Dritt-Apps sowie Spotify/Apple-Music+AirPods-Rückgabe.",
        "",
    ]
if matrix:
    md += ["| Signatur (rekonstruiert) | Build 15 | Aktuell |", "|---|---|---|"]
    md += [f"| {r['signature']} | {'rot' if r['build15Red'] else 'GRÜN (nicht sensitiv)'} | {'grün' if r['currentGreen'] else 'ROT'} |" for r in matrix]
    md.append("")
retried = [t for t in unit + host_audit + ui if t["result"] == "Passed" and t["attempts"] > 1]
if retried:
    md += ["## Grün nach Wiederholung", ""] + [f"- {t['suite']}/{t['test']}: {t['attempts']} Versuche · {'; '.join(t['retryReasons'])}" for t in retried] + [""]
bad = [t for t in unit + host_audit + ui if t["result"] in ("Failed", "Skipped")]
if bad:
    md += ["## Rot oder übersprungen", ""] + [f"- {t['result']}: {t['suite']}/{t['test']} {'; '.join(m for m in t['messages'] if m)}" for t in bad] + [""]
if crashes:
    md += ["## Crashes & Jetsam", ""] + [f"- {c['type']} · {c['process']} · reason={c.get('reason')} · {c['timestamp']} · {c['file']}" for c in crashes] + [""]
open(f"{out}/qa-report.md", "w").write("\n".join(md))
print("\n".join(md))
sys.exit(0 if ok else 1)
PY
