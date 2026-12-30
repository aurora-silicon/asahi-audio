#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Regression test for the WirePlumber node/audio-group.lua loopback leak under
# pw-audio-namespace (Steam game launches): verifies that conf/wireplumber.conf
# disables node.audio-group and hooks.linking.target.find-audio-group cleanly,
# prevents leaked WirePlumber [client] loopback contexts across 5 simulated
# playback+capture cycles, and still links streams directly to the default
# sink and source.
# Run: bash tests/wireplumber-audio-group-leak.sh [conf/wireplumber.conf]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONF_FILE="${1:-$REPO_ROOT/conf/wireplumber.conf}"
[ -f "$CONF_FILE" ] || { echo "FAIL: config file not found: $CONF_FILE" >&2; exit 1; }

for tool in pipewire pipewire-pulse wireplumber pw-dump paplay parec python3; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "FAIL: $tool not found in PATH" >&2
        exit 1
    }
done

TMPD="$(mktemp -d)"
PW_PID=
PWP_PID=
WP_PID=
cleanup() {
    for p in "$WP_PID" "$PWP_PID" "$PW_PID"; do
        [ -z "$p" ] || { kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; }
    done
    rm -rf "$TMPD"
}
trap cleanup EXIT

mkdir -p "$TMPD/rt" \
    "$TMPD/cfg/pipewire/pipewire.conf.d" \
    "$TMPD/cfg/wireplumber/wireplumber.conf.d" \
    "$TMPD/data/wireplumber/scripts/device" \
    "$TMPD/data/wireplumber/scripts/node" \
    "$TMPD/data/wireplumber/scripts/default-nodes" \
    "$TMPD/data/wireplumber/scripts/lib" \
    "$TMPD/state"

# Stage the repo's WirePlumber config and Lua scripts into isolated XDG dirs.
cp "$CONF_FILE" "$TMPD/cfg/wireplumber/wireplumber.conf.d/99-aurora.conf"
for f in asahi-lock-volume.lua asahi-unplugged-routes.lua asahi-hide-devices.lua \
         asahi-jack-switch.lua asahi-headphone-law.lua; do
    cp "$REPO_ROOT/conf/$f" "$TMPD/data/wireplumber/scripts/device/$f"
done
for f in asahi-restore-volume.lua aurora-speaker-default.lua; do
    cp "$REPO_ROOT/conf/$f" "$TMPD/data/wireplumber/scripts/node/$f"
done
for f in aurora-network-sinks.lua aurora-raw-speakers.lua; do
    cp "$REPO_ROOT/conf/$f" "$TMPD/data/wireplumber/scripts/default-nodes/$f"
done
cp "$REPO_ROOT/conf/asahi-headphone-utils.lua" "$TMPD/data/wireplumber/scripts/lib/asahi-headphone-utils.lua"

cat > "$TMPD/cfg/wireplumber/wireplumber.conf.d/99-test-no-hw.conf" <<'EOF'
wireplumber.profiles = {
    main = {
        monitor.alsa = disabled
        monitor.bluez = disabled
        monitor.v4l2 = disabled
        monitor.libcamera = disabled
    }
}
EOF

cat > "$TMPD/cfg/pipewire/pipewire.conf.d/99-test-null.conf" <<'EOF'
context.objects = [
    { factory = adapter
      args = {
          factory.name     = support.null-audio-sink
          node.name        = "test.sink"
          node.description = "Test Sink"
          media.class      = Audio/Sink
          audio.position   = [ FL FR ]
          audio.rate       = 48000
      }
    }
    { factory = adapter
      args = {
          factory.name     = support.null-audio-sink
          node.name        = "test.source"
          node.description = "Test Source"
          media.class      = Audio/Source/Virtual
          audio.position   = [ MONO ]
          audio.rate       = 48000
      }
    }
]
EOF

python3 - "$TMPD/silence.wav" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(48000)
    w.writeframes(b"\x00" * (48000 * 4 * 4))
PY

export XDG_RUNTIME_DIR="$TMPD/rt"
export XDG_CONFIG_HOME="$TMPD/cfg"
export XDG_DATA_HOME="$TMPD/data"
export XDG_STATE_HOME="$TMPD/state"
export PULSE_SERVER="unix:$TMPD/rt/pulse/native"
export DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent"
unset PIPEWIRE_REMOTE

pipewire >"$TMPD/pw.log" 2>&1 &
PW_PID=$!
timeout 10 bash -c 'until [ -S "$0/pipewire-0" ]; do sleep 0.1; done' "$XDG_RUNTIME_DIR" ||
    { echo "FAIL: private PipeWire did not start" >&2; exit 1; }

pipewire-pulse >"$TMPD/pwp.log" 2>&1 &
PWP_PID=$!
timeout 10 bash -c 'until [ -S "$0/pulse/native" ]; do sleep 0.1; done' "$XDG_RUNTIME_DIR" ||
    { echo "FAIL: private pipewire-pulse did not start" >&2; exit 1; }

WIREPLUMBER_DEBUG=I wireplumber >"$TMPD/wp.log" 2>&1 &
WP_PID=$!
sleep 1.2
kill -0 "$WP_PID" 2>/dev/null || { cat "$TMPD/wp.log" >&2; echo "FAIL: wireplumber exited early" >&2; exit 1; }

python3 - "$TMPD" "$WP_PID" <<'PY'
import json, os, subprocess, sys, time

tmpd, wp_pid = sys.argv[1], int(sys.argv[2])
wav = os.path.join(tmpd, "silence.wav")
rec = os.path.join(tmpd, "rec.wav")

def inspect():
    d = json.loads(subprocess.check_output(["pw-dump"]))
    wpc = [
        o for o in d
        if o.get("type") == "PipeWire:Interface:Client"
        and "WirePlumber" in str((o.get("info") or {}).get("props", {}).get("application.name", ""))
    ]
    ag = [
        o for o in d
        if o.get("type") == "PipeWire:Interface:Node"
        and "audio_group" in str((o.get("info") or {}).get("props", {}).get("node.name", ""))
    ]
    nodes = {o["id"]: (o.get("info") or {}).get("props", {}).get("node.name") for o in d if o.get("type") == "PipeWire:Interface:Node"}
    links = [
        (nodes.get((o.get("info") or {}).get("output-node-id")),
         nodes.get((o.get("info") or {}).get("input-node-id")))
        for o in d if o.get("type") == "PipeWire:Interface:Link"
    ]
    fds = len(os.listdir(f"/proc/{wp_pid}/fd"))
    return len(wpc), len(ag), links, fds

base_wpc, base_ag, _, base_fds = inspect()
print(f"baseline: wp_clients={base_wpc} ag_nodes={base_ag} fds={base_fds}")
assert base_ag == 0, f"unexpected baseline audio_group nodes: {base_ag}"

child_code = f"""
import subprocess, time
out_p = subprocess.Popen(["paplay", "{wav}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(0.25)
in_p = subprocess.Popen(["parec", "--file-format=wav", "{rec}"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(0.35)
in_p.terminate(); in_p.wait()
time.sleep(0.25)
out_p.terminate(); out_p.wait()
"""

saw_direct_out = False
saw_direct_in = False
for i in range(1, 6):
    p = subprocess.Popen(["pw-audio-namespace", "-c", child_code], executable="/usr/bin/python3")
    if i == 1:
        time.sleep(0.45)
        wpc_mid, ag_mid, links_mid, _ = inspect()
        assert ag_mid == 0, f"audio_group nodes created during run 1: {ag_mid}"
        for out_n, in_n in links_mid:
            if out_n == "paplay" and in_n == "test.sink":
                saw_direct_out = True
            if out_n == "test.source" and in_n == "parec":
                saw_direct_in = True
    p.wait()
    time.sleep(0.25)
    wpc, ag, _, fds = inspect()
    print(f"after_game_{i}: wp_clients={wpc} ag_nodes={ag} fds={fds}")
    assert wpc == base_wpc, f"WirePlumber client count grew after run {i}: {wpc} != {base_wpc}"
    assert ag == 0, f"leaked audio_group nodes after run {i}: {ag}"
    assert fds <= base_fds + 4, f"FD leak after run {i}: {fds} > {base_fds + 4}"

assert saw_direct_out, "paplay did not link directly to test.sink"
assert saw_direct_in, "parec did not link directly to test.source"

wp_log = open(os.path.join(tmpd, "wp.log")).read()
assert "node/audio-group.lua" not in wp_log, "audio-group.lua was loaded despite being disabled"
assert "find-audio-group-target.lua" not in wp_log, "find-audio-group-target.lua was loaded despite being disabled"
print("PASS all")
PY
