#!/bin/bash
# Check both unstripped SwiftPM output and packaged executables. Don't hide nm/strings failures.
set -euo pipefail
export LC_ALL=C
pattern='SelfTest|DevCommands|DevCheckout|SurfaceProbe|DevicePrivacyContract|DesignLint|LatencyGate|STTBatch|MicLatency|FirstRunProbe|IdleProbe|WebhookE2EProbe|MeetingVideoE2EProbe|(Clips|HUD|Meetings|Onboarding|Public|Settings|Variants)Renderer|(E2E|Long|Polish|Stream)Bench|--(selftest|render-[a-z-]+|latency-gate|stt-batch|[a-z0-9-]+-(bench|probe)|mic-latency|cli-listen)'
if { nm "$1" && strings -a "$1"; } | grep -E "$pattern" >/dev/null; then
    echo "Dev-Code in $1. Ohne TELL_DEV_TOOLS bauen." >&2
    exit 1
else
    status=("${PIPESTATUS[@]}")
    [[ ${status[0]} == 0 && ${status[1]} == 1 ]] || exit 1
fi
