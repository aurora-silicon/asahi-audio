#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Three-way regression and startup test for conf/aurora-audio-group.lua and
# conf/wireplumber.conf:
#   1. stock    - upstream WirePlumber node/audio-group.lua: preserves
#                 pw-audio-namespace -t <target>, leaks 10 audio_group nodes
#                 (+5 WirePlumber [client] contexts) across 5 playback+capture
#                 cycles.
#   2. disabled - stock audio-group features disabled without replacement:
#                 leaks 0 nodes, but loses pw-audio-namespace -t <target>
#                 (routes to default.sink instead of other.sink).
#   3. aurora   - full conf/wireplumber.conf + conf/aurora-audio-group.lua
#                 (staged via make core): preserves pw-audio-namespace -t
#                 <target> (routes to other.sink) AND leaks 0 nodes / 0
#                 WirePlumber clients / flat FDs across 5 cycles, tears down
#                 the input loopback immediately when capture exits while
#                 playback stays open, and starts WirePlumber cleanly under
#                 main, policy, and missing-script fallback.
#
# Run: bash tests/wireplumber-audio-group-leak.sh [all|stock|disabled|aurora]
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODE="${1:-all}"

for tool in pipewire pipewire-pulse wireplumber pw-dump paplay parec python3 make; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "FAIL: $tool not found in PATH" >&2
        exit 1
    }
done

stage_pw_null_sinks() {
    local cfg_dir="$1"
    mkdir -p "$cfg_dir/pipewire/pipewire.conf.d"
    cat > "$cfg_dir/pipewire/pipewire.conf.d/99-test-null.conf" <<'EOF'
context.objects = [
    { factory = adapter
      args = {
          factory.name     = support.null-audio-sink
          node.name        = "default.sink"
          node.description = "Default Sink"
          media.class      = Audio/Sink
          audio.position   = [ FL FR ]
          audio.rate       = 48000
          priority.session = 2000
      }
    }
    { factory = adapter
      args = {
          factory.name     = support.null-audio-sink
          node.name        = "other.sink"
          node.description = "Other Sink"
          media.class      = Audio/Sink
          audio.position   = [ FL FR ]
          audio.rate       = 48000
          priority.session = 100
      }
    }
    { factory = adapter
      args = {
          factory.name     = support.null-audio-sink
          node.name        = "test.mic"
          node.description = "Test Mic"
          media.class      = Audio/Source/Virtual
          audio.position   = [ MONO ]
          audio.rate       = 48000
      }
    }
]
EOF
}

write_silence_wav() {
    python3 - "$1" <<'PY'
import sys, wave
with wave.open(sys.argv[1], "wb") as w:
    w.setnchannels(2)
    w.setsampwidth(2)
    w.setframerate(48000)
    w.writeframes(b"\x00" * (48000 * 4 * 8))
PY
}

# Run one isolated PipeWire + WirePlumber scenario (stock | disabled | aurora)
run_three_way_case() {
    local mode="$1"
    local tmpd pw_pid="" pwp_pid="" wp_pid=""
    tmpd="$(mktemp -d)"
    trap 'for p in "${wp_pid:-}" "${pwp_pid:-}" "${pw_pid:-}"; do [ -z "$p" ] || { kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; }; done; rm -rf "$tmpd"' RETURN

    mkdir -p "$tmpd/rt" "$tmpd/cfg/wireplumber/wireplumber.conf.d" "$tmpd/data" "$tmpd/state"
    chmod 700 "$tmpd/rt"
    stage_pw_null_sinks "$tmpd/cfg"
    write_silence_wav "$tmpd/silence.wav"

    case "$mode" in
        stock)
            cat > "$tmpd/cfg/wireplumber/wireplumber.conf.d/99-test.conf" <<'EOF'
wireplumber.profiles = {
    main = {
        monitor.alsa = disabled
        monitor.bluez = disabled
        monitor.v4l2 = disabled
        monitor.libcamera = disabled
    }
}
EOF
            ;;
        disabled)
            cat > "$tmpd/cfg/wireplumber/wireplumber.conf.d/99-test.conf" <<'EOF'
wireplumber.profiles = {
    main = {
        monitor.alsa = disabled
        monitor.bluez = disabled
        monitor.v4l2 = disabled
        monitor.libcamera = disabled
        node.audio-group = disabled
        hooks.linking.target.find-audio-group = disabled
    }
}
EOF
            ;;
        aurora)
            make -C "$REPO_ROOT" --no-print-directory core DESTDIR="$tmpd/stage" PREFIX="/usr" >/dev/null
            mkdir -p "$tmpd/data/wireplumber"
            cp -a "$tmpd/stage/usr/share/wireplumber/scripts" "$tmpd/data/wireplumber/"
            cp "$tmpd/stage/usr/share/wireplumber/wireplumber.conf.d/99-aurora.conf" \
                "$tmpd/cfg/wireplumber/wireplumber.conf.d/99-aurora.conf"
            cat > "$tmpd/cfg/wireplumber/wireplumber.conf.d/99-test-no-hw.conf" <<'EOF'
wireplumber.profiles = {
    main = {
        monitor.alsa = disabled
        monitor.bluez = disabled
        monitor.v4l2 = disabled
        monitor.libcamera = disabled
    }
}
EOF
            ;;
        *)
            echo "FAIL: unknown mode $mode" >&2
            return 1
            ;;
    esac

    export XDG_RUNTIME_DIR="$tmpd/rt"
    export XDG_CONFIG_HOME="$tmpd/cfg"
    export XDG_DATA_HOME="$tmpd/data"
    export XDG_STATE_HOME="$tmpd/state"
    export PULSE_SERVER="unix:$tmpd/rt/pulse/native"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent"
    unset PIPEWIRE_REMOTE

    pipewire >"$tmpd/pw.log" 2>&1 &
    pw_pid=$!
    timeout 10 bash -c 'until [ -S "$0/pipewire-0" ]; do sleep 0.1; done' "$XDG_RUNTIME_DIR" ||
        { echo "FAIL [$mode]: private PipeWire did not start" >&2; return 1; }

    pipewire-pulse >"$tmpd/pwp.log" 2>&1 &
    pwp_pid=$!
    timeout 10 bash -c 'until [ -S "$0/pulse/native" ]; do sleep 0.1; done' "$XDG_RUNTIME_DIR" ||
        { echo "FAIL [$mode]: private pipewire-pulse did not start" >&2; return 1; }

    WIREPLUMBER_DEBUG=I wireplumber >"$tmpd/wp.log" 2>&1 &
    wp_pid=$!
    sleep 1.5
    kill -0 "$wp_pid" 2>/dev/null || { cat "$tmpd/wp.log" >&2; echo "FAIL [$mode]: wireplumber exited early" >&2; return 1; }

    python3 - "$mode" "$tmpd" "$wp_pid" <<'PY'
import json, os, subprocess, sys, time

mode, tmpd, wp_pid = sys.argv[1], sys.argv[2], int(sys.argv[3])
wav = os.path.join(tmpd, "silence.wav")
rec = os.path.join(tmpd, "rec.wav")

def dump():
    return json.loads(subprocess.check_output(["pw-dump"]))

def inspect():
    d = dump()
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
    nodes = {
        o["id"]: (o.get("info") or {}).get("props", {}).get("node.name")
        for o in d if o.get("type") == "PipeWire:Interface:Node"
    }
    links = sorted({
        (nodes.get((o.get("info") or {}).get("output-node-id")),
         nodes.get((o.get("info") or {}).get("input-node-id")))
        for o in d if o.get("type") == "PipeWire:Interface:Link"
    }, key=str)
    fds = len(os.listdir(f"/proc/{wp_pid}/fd"))
    return len(wpc), len(ag), links, fds

base_wpc, base_ag, _, base_fds = inspect()
assert base_ag == 0, f"[{mode}] unexpected baseline audio_group nodes: {base_ag}"

# 1. Target routing test: pw-audio-namespace -t other.sink
t_code = f"import subprocess; subprocess.run(['paplay', {wav!r}], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)"
g = subprocess.Popen(
    ["pw-audio-namespace", "-c", t_code, "-t", "other.sink"],
    executable="/usr/bin/python3",
)
time.sleep(1.5)
_, ag_target, target_links, _ = inspect()
subprocess.run(["pkill", "-P", str(g.pid)], stderr=subprocess.DEVNULL)
g.wait()
time.sleep(0.5)

landed_on = "none"
for out_n, in_n in target_links:
    if in_n == "other.sink" and (out_n == "paplay" or (out_n and out_n.startswith("stream.audio_group:"))):
        landed_on = "other.sink"
    elif in_n == "default.sink" and (out_n == "paplay" or (out_n and out_n.startswith("stream.audio_group:"))):
        if landed_on == "none":
            landed_on = "default.sink"

# 2. Five playback+capture cycles where capture exits before playback
c2 = f"""
import subprocess, time
p = subprocess.Popen(["paplay", {wav!r}], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(0.25)
r = subprocess.Popen(["parec", "--file-format=wav", {rec!r}], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
time.sleep(0.45)
r.terminate(); r.wait()
time.sleep(0.55)
p.terminate(); p.wait()
"""

mid_both_ag = None
mid_after_cap_ag = None
for i in range(1, 6):
    p = subprocess.Popen(
        ["pw-audio-namespace", "-c", c2],
        executable="/usr/bin/python3",
        stderr=subprocess.DEVNULL,
    )
    if i == 1 and mode == "aurora":
        time.sleep(0.55)
        _, mid_both_ag, _, _ = inspect()
        time.sleep(0.45)
        _, mid_after_cap_ag, _, _ = inspect()
    p.wait()
    time.sleep(0.25)

time.sleep(0.5)
end_wpc, end_ag, _, end_fds = inspect()
print(
    f"mode={mode:8s} target={landed_on:12s} "
    f"wp_clients={base_wpc}->{end_wpc} ag_nodes={end_ag} fds={base_fds}->{end_fds}"
)

wp_log = open(os.path.join(tmpd, "wp.log")).read()

if mode == "stock":
    assert landed_on == "other.sink", f"[stock] expected other.sink, got {landed_on} ({target_links})"
    assert end_ag == 10, f"[stock] expected 10 leaked audio_group nodes, got {end_ag}"
    assert end_wpc == base_wpc + 5, f"[stock] expected +5 WirePlumber clients, got {base_wpc}->{end_wpc}"
elif mode == "disabled":
    assert landed_on == "default.sink", f"[disabled] expected default.sink, got {landed_on} ({target_links})"
    assert end_ag == 0, f"[disabled] expected 0 audio_group nodes, got {end_ag}"
    assert end_wpc == base_wpc, f"[disabled] expected flat WirePlumber clients, got {base_wpc}->{end_wpc}"
elif mode == "aurora":
    assert landed_on == "other.sink", f"[aurora] expected other.sink, got {landed_on} ({target_links})"
    assert ag_target == 2, f"[aurora] expected 2 group nodes during -t playback, got {ag_target}"
    assert mid_both_ag == 4, f"[aurora] expected 4 group nodes during playback+capture, got {mid_both_ag}"
    assert mid_after_cap_ag == 2, (
        f"[aurora] expected input loopback torn down immediately after capture exit "
        f"(2 group nodes left while playback runs), got {mid_after_cap_ag}"
    )
    assert end_ag == 0, f"[aurora] expected 0 leaked audio_group nodes, got {end_ag}"
    assert end_wpc == base_wpc, f"[aurora] expected flat WirePlumber clients, got {base_wpc}->{end_wpc}"
    assert end_fds <= base_fds + 4, f"[aurora] FD leak: {base_fds}->{end_fds}"
    assert "node/audio-group.lua" not in wp_log, "[aurora] stock node/audio-group.lua was loaded"
    assert "node/aurora-audio-group.lua" in wp_log, "[aurora] node/aurora-audio-group.lua was not loaded"
    assert "linking/find-audio-group-target.lua" in wp_log, "[aurora] find-audio-group-target.lua was not loaded"
    for line in wp_log.splitlines():
        low = line.lower()
        if "support.dbus" in low or "support.logind" in low or "support.portal" in low or "/nonexistent" in low:
            continue
        for bad in ("lua error", "failed to load", "conflict", "aurora-audio-group.lua:"):
            if bad == "aurora-audio-group.lua:" and ("warning" not in low and "error" not in low and "critical" not in low):
                continue
            assert bad not in low, f"[aurora] unexpected error '{bad}' in WirePlumber log: {line}"
PY
}

# Start test of WirePlumber with our config under:
#   - profile 'policy' (multi-instance profile)
#   - profile 'main' with node/aurora-audio-group.lua missing (optional safety)
run_startup_checks() {
    local tmpd pw_pid="" wp_pid=""
    tmpd="$(mktemp -d)"
    trap 'for p in "${wp_pid:-}" "${pw_pid:-}"; do [ -z "$p" ] || { kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; }; done; rm -rf "$tmpd"' RETURN

    mkdir -p "$tmpd/rt" "$tmpd/cfg/wireplumber/wireplumber.conf.d" "$tmpd/data/wireplumber" "$tmpd/state"
    chmod 700 "$tmpd/rt"
    stage_pw_null_sinks "$tmpd/cfg"

    make -C "$REPO_ROOT" --no-print-directory core DESTDIR="$tmpd/stage" PREFIX="/usr" >/dev/null
    cp -a "$tmpd/stage/usr/share/wireplumber/scripts" "$tmpd/data/wireplumber/"
    cp "$tmpd/stage/usr/share/wireplumber/wireplumber.conf.d/99-aurora.conf" \
        "$tmpd/cfg/wireplumber/wireplumber.conf.d/99-aurora.conf"
    cat > "$tmpd/cfg/wireplumber/wireplumber.conf.d/99-test-no-hw.conf" <<'EOF'
wireplumber.profiles = {
    main = {
        monitor.alsa = disabled
        monitor.bluez = disabled
        monitor.v4l2 = disabled
        monitor.libcamera = disabled
    }
}
EOF

    export XDG_RUNTIME_DIR="$tmpd/rt"
    export XDG_CONFIG_HOME="$tmpd/cfg"
    export XDG_DATA_HOME="$tmpd/data"
    export XDG_STATE_HOME="$tmpd/state"
    export DBUS_SESSION_BUS_ADDRESS="unix:path=/nonexistent"
    unset PIPEWIRE_REMOTE

    pipewire >"$tmpd/pw.log" 2>&1 &
    pw_pid=$!
    timeout 10 bash -c 'until [ -S "$0/pipewire-0" ]; do sleep 0.1; done' "$XDG_RUNTIME_DIR" ||
        { echo "FAIL [startup]: private PipeWire did not start" >&2; return 1; }

    # 1. Start WirePlumber with -p policy
    WIREPLUMBER_DEBUG=I wireplumber -p policy >"$tmpd/wp-policy.log" 2>&1 &
    wp_pid=$!
    sleep 1.2
    kill -0 "$wp_pid" 2>/dev/null || { cat "$tmpd/wp-policy.log" >&2; echo "FAIL [policy]: wireplumber exited early" >&2; return 1; }
    kill "$wp_pid" 2>/dev/null || true
    wait "$wp_pid" 2>/dev/null || true
    wp_pid=""
    grep -Fq "node/aurora-audio-group.lua" "$tmpd/wp-policy.log" ||
        { echo "FAIL [policy]: aurora-audio-group.lua not loaded in policy profile" >&2; return 1; }
    ! grep -Fq "node/audio-group.lua" "$tmpd/wp-policy.log" ||
        { echo "FAIL [policy]: stock node/audio-group.lua loaded in policy profile" >&2; return 1; }
    echo "PASS startup: policy profile loads aurora-audio-group.lua cleanly"

    # 2. Missing-script resilience: remove node/aurora-audio-group.lua and verify
    #    WirePlumber still starts cleanly because aurora.audio-group is optional.
    rm -f "$tmpd/data/wireplumber/scripts/node/aurora-audio-group.lua"
    WIREPLUMBER_DEBUG=I wireplumber >"$tmpd/wp-missing.log" 2>&1 &
    wp_pid=$!
    sleep 1.2
    kill -0 "$wp_pid" 2>/dev/null || { cat "$tmpd/wp-missing.log" >&2; echo "FAIL [missing-script]: wireplumber died when optional aurora-audio-group.lua was absent" >&2; return 1; }
    kill "$wp_pid" 2>/dev/null || true
    wait "$wp_pid" 2>/dev/null || true
    wp_pid=""
    echo "PASS startup: main profile stays up when aurora-audio-group.lua is absent (optional)"
}

case "$MODE" in
    all)
        run_three_way_case stock
        run_three_way_case disabled
        run_three_way_case aurora
        run_startup_checks
        echo "PASS all"
        ;;
    stock|disabled|aurora)
        run_three_way_case "$MODE"
        echo "PASS $MODE"
        ;;
    *)
        echo "usage: $0 [all|stock|disabled|aurora]" >&2
        exit 2
        ;;
esac
