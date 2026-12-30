#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Regression test for native sample-rate policy on headphones and HDMI/DP:
# 1. All six music rates are configured in pipewire.conf and pipewire-pulse.conf,
#    and notification/event stream.rules merge cleanly into client.conf and
#    pipewire-pulse.conf.
# 2. A solo stream follows all six rates from idle; overlapping streams do not
#    hop rates; native and PulseAudio notification/event streams do not switch
#    the clock.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PW_CONF="${1:-$REPO_ROOT/conf/pipewire.conf}"
CLIENT_CONF="${2:-$REPO_ROOT/conf/client.conf}"
PW_SHARE="${PW_SHARE:-/usr/share/pipewire}"

for f in "$PW_CONF" "$CLIENT_CONF"; do
    [ -f "$f" ] || { echo "FAIL: missing $f" >&2; exit 1; }
done

for cmd in pw-config pipewire wireplumber pw-cat pw-top; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "FAIL: $cmd not found" >&2; exit 1; }
done

TD="$(mktemp -d)"
cleanup() {
    kill "${PWP_PID:-}" "${WP_PID:-}" "${PW_PID:-}" 2>/dev/null || true
    wait 2>/dev/null || true
    rm -rf "${TD:?TD empty}"
}
trap cleanup EXIT

mkdir -p "$TD/run" "$TD/home" "$TD/empty" \
    "$TD/cfg/pipewire/pipewire.conf.d" \
    "$TD/cfg/pipewire/pipewire-pulse.conf.d" \
    "$TD/cfg/pipewire/client.conf.d"

# 1. Static pw-config merge checks
mkdir -p "$TD/check/pipewire.conf.d" "$TD/check/pipewire-pulse.conf.d" "$TD/check/client.conf.d"
for base in pipewire.conf pipewire-pulse.conf client.conf; do
    ln -s "$PW_SHARE/$base" "$TD/check/$base"
done
cp "$PW_CONF" "$TD/check/pipewire.conf.d/99-aurora.conf"
cp "$PW_CONF" "$TD/check/pipewire-pulse.conf.d/99-aurora.conf"
cp "$CLIENT_CONF" "$TD/check/client.conf.d/99-aurora.conf"

for cfg in pipewire.conf pipewire-pulse.conf; do
    props="$(PIPEWIRE_CONFIG_DIR="$TD/check" XDG_CONFIG_HOME="$TD/empty" \
        pw-config -n "$cfg" merge context.properties)"
    grep -Fq '"default.clock.rate": 48000' <<< "$props" || { echo "FAIL: $cfg missing default.clock.rate" >&2; exit 1; }
    for r in 44100 48000 88200 96000 176400 192000; do
        grep -Fq "$r" <<< "$props" || { echo "FAIL: $cfg missing rate $r" >&2; exit 1; }
    done
done

for cfg in client.conf pipewire-pulse.conf; do
    rules="$(PIPEWIRE_CONFIG_DIR="$TD/check" XDG_CONFIG_HOME="$TD/empty" \
        pw-config -n "$cfg" merge stream.rules)"
    grep -Eq '"?node\.lock-rate"?[[:space:]]*[:=][[:space:]]*true' <<< "$rules" || { echo "FAIL: $cfg missing node.lock-rate" >&2; exit 1; }
    grep -Eq '"?node\.rate"?[[:space:]]*[:=][[:space:]]*"1/48000"' <<< "$rules" || { echo "FAIL: $cfg missing node.rate" >&2; exit 1; }
done
echo "PASS: static pw-config merges verified"

# 2. Live isolated PipeWire + WirePlumber + pipewire-pulse checks
cat > "$TD/cfg/pipewire/pipewire.conf.d/98-null.conf" <<'CONF'
context.objects = [
    { factory = adapter
      args = {
          factory.name       = support.null-audio-sink
          node.name          = "SilentJack"
          media.class        = "Audio/Sink"
          audio.position     = [ FL FR ]
          monitor.channel-volumes = true
          node.pause-on-idle = true
      }
    }
]
CONF
cp "$PW_CONF" "$TD/cfg/pipewire/pipewire.conf.d/99-aurora.conf"
cp "$PW_CONF" "$TD/cfg/pipewire/pipewire-pulse.conf.d/99-aurora.conf"
cp "$CLIENT_CONF" "$TD/cfg/pipewire/client.conf.d/99-aurora.conf"

export XDG_RUNTIME_DIR="$TD/run" PIPEWIRE_RUNTIME_DIR="$TD/run" HOME="$TD/home"
export XDG_CONFIG_HOME="$TD/cfg" XDG_STATE_HOME="$TD/home"
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$TD/no-bus" PIPEWIRE_REMOTE="pipewire-0"
unset PIPEWIRE_CONFIG_DIR PIPEWIRE_CONFIG_NAME

pipewire >"$TD/pw.log" 2>&1 &
PW_PID=$!
for _ in $(seq 1 50); do [ -S "$TD/run/pipewire-0" ] && break; sleep 0.05; done
wireplumber -p policy >"$TD/wp.log" 2>&1 &
WP_PID=$!
if command -v pipewire-pulse >/dev/null 2>&1 && command -v paplay >/dev/null 2>&1; then
    pipewire-pulse >"$TD/pwp.log" 2>&1 &
    PWP_PID=$!
    for _ in $(seq 1 50); do [ -S "$TD/run/pulse/native" ] && break; sleep 0.05; done
    export PULSE_SERVER="unix:$TD/run/pulse/native"
fi
sleep 0.5

check_rate() {
    local label="$1" expect="$2" line rate
    line="$(pw-top -b -n 2 2>/dev/null | grep "SilentJack" | tail -n 1 || true)"
    rate="$(awk '{print $4}' <<< "$line")"
    if [ "$rate" != "$expect" ]; then
        echo "FAIL: $label (expected $expect, got $rate)" >&2
        exit 1
    fi
    echo "PASS: $label -> $rate Hz"
}

pw-cat -p --target SilentJack --rate 44100 --channels 2 --format s16 --raw --media-role Notification - < /dev/zero >/dev/null 2>&1 &
C1=$!; sleep 0.5; check_rate "native Notification 44.1k at idle 48k" "48000"
kill "$C1" 2>/dev/null || true; wait "$C1" 2>/dev/null || true; sleep 0.4

if [ -n "${PWP_PID:-}" ]; then
    paplay --raw --rate=44100 --channels=2 --format=s16le --property=media.role=event /dev/zero >/dev/null 2>&1 &
    C2=$!; sleep 0.5; check_rate "Pulse media.role=event 44.1k at idle 48k" "48000"
    kill "$C2" 2>/dev/null || true; wait "$C2" 2>/dev/null || true; sleep 0.4

    paplay --raw --rate=44100 --channels=2 --format=s16le --property=event.id=bell /dev/zero >/dev/null 2>&1 &
    C3=$!; sleep 0.5; check_rate "Pulse event.id=bell 44.1k at idle 48k" "48000"
    kill "$C3" 2>/dev/null || true; wait "$C3" 2>/dev/null || true; sleep 0.4

    paplay --raw --rate=44100 --channels=2 --format=s16le --property=media.role=music /dev/zero >/dev/null 2>&1 &
    C4=$!; sleep 0.5; check_rate "Pulse music 44.1k from idle" "44100"
    paplay --raw --rate=48000 --channels=2 --format=s16le --property=media.role=event /dev/zero >/dev/null 2>&1 &
    C5=$!; sleep 0.5; check_rate "Pulse event 48k over music 44.1k" "44100"
    kill "$C5" 2>/dev/null || true; wait "$C5" 2>/dev/null || true
    kill "$C4" 2>/dev/null || true; wait "$C4" 2>/dev/null || true; sleep 0.4
fi

for sr in 44100 88200 96000 176400 192000 48000; do
    pw-cat -p --target SilentJack --rate "$sr" --channels 2 --format s16 --raw --media-role Music - < /dev/zero >/dev/null 2>&1 &
    CM=$!; sleep 0.5; check_rate "solo Music ${sr}" "$sr"
    kill "$CM" 2>/dev/null || true; wait "$CM" 2>/dev/null || true; sleep 0.4
done

pw-cat -p --target SilentJack --rate 44100 --channels 2 --format s16 --raw --media-role Music - < /dev/zero >/dev/null 2>&1 &
CM1=$!; sleep 0.5; check_rate "overlap start Music1 44.1k" "44100"
pw-cat -p --target SilentJack --rate 96000 --channels 2 --format s16 --raw --media-role Music - < /dev/zero >/dev/null 2>&1 &
CM2=$!; sleep 0.5; check_rate "overlap Music1 44.1k + Music2 96k (no hop)" "44100"
kill "$CM1" 2>/dev/null || true; wait "$CM1" 2>/dev/null || true
sleep 0.5; check_rate "overlap Music1 exits, Music2 continues (no hop)" "44100"
kill "$CM2" 2>/dev/null || true; wait "$CM2" 2>/dev/null || true

echo "ALL PASS"
