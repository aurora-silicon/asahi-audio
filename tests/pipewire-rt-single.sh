#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Regression test for aurora-silicon/asahi-audio#70:
# conf/pipewire.conf must override libpipewire-module-rt via module.rt.args
# and load libpipewire-module-rt only once. Both profiles also need the
# complete set of music rates, so an idle graph can follow the next stream.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CONF_FILE="${1:-$REPO_ROOT/conf/pipewire.conf}"

if [ ! -f "$CONF_FILE" ]; then
    echo "FAIL: config file not found: $CONF_FILE" >&2
    exit 1
fi

command -v pw-config >/dev/null 2>&1 || {
    echo "FAIL: pw-config not found in PATH" >&2
    exit 1
}

command -v python3 >/dev/null 2>&1 || {
    echo "FAIL: python3 not found in PATH" >&2
    exit 1
}

PW_SHARE="${PW_SHARE:-/usr/share/pipewire}"
for base in pipewire.conf pipewire-pulse.conf; do
    if [ ! -f "$PW_SHARE/$base" ]; then
        echo "FAIL: system PipeWire config not found: $PW_SHARE/$base" >&2
        exit 1
    fi
done

TMPD="$(mktemp -d)"
cleanup() {
    rm -rf "${TMPD:?TMPD empty}"
}
trap cleanup EXIT

mkdir -p "$TMPD/pipewire.conf.d" "$TMPD/pipewire-pulse.conf.d" "$TMPD/empty"
ln -s "$PW_SHARE/pipewire.conf" "$TMPD/pipewire.conf"
ln -s "$PW_SHARE/pipewire-pulse.conf" "$TMPD/pipewire-pulse.conf"
cp "$CONF_FILE" "$TMPD/pipewire.conf.d/99-aurora.conf"
cp "$CONF_FILE" "$TMPD/pipewire-pulse.conf.d/99-aurora.conf"

fail=0

check_cfg() {
    local cfg="$1"
    local modules rt_count rt_args props

    modules="$(PIPEWIRE_CONFIG_DIR="$TMPD" XDG_CONFIG_HOME="$TMPD/empty" \
        pw-config -n "$cfg" merge context.modules)"
    rt_count="$(grep -c 'libpipewire-module-rt' <<< "$modules" || true)"
    if [ "$rt_count" -ne 1 ]; then
        echo "FAIL: $cfg merged context.modules has $rt_count libpipewire-module-rt entries (expected 1)" >&2
        fail=1
    else
        echo "PASS: $cfg merged context.modules has exactly 1 libpipewire-module-rt entry"
    fi

    rt_args="$(PIPEWIRE_CONFIG_DIR="$TMPD" XDG_CONFIG_HOME="$TMPD/empty" \
        pw-config -n "$cfg" merge module.rt.args)"
    local args_ok=1
    for key_val in '"nice.level": -11' '"uclamp.min": 0' '"uclamp.max": 128'; do
        if ! grep -Fq "$key_val" <<< "$rt_args"; then
            echo "FAIL: $cfg module.rt.args missing $key_val (got: $rt_args)" >&2
            fail=1
            args_ok=0
        fi
    done
    if [ "$args_ok" -eq 1 ]; then
        echo "PASS: $cfg module.rt.args carries nice.level=-11, uclamp.min=0, uclamp.max=128"
    fi

    props="$(PIPEWIRE_CONFIG_DIR="$TMPD" XDG_CONFIG_HOME="$TMPD/empty" \
        pw-config -r -n "$cfg" merge context.properties)"
    # Check the actual array. A surviving 192000 alone hid lost music rates.
    if ! python3 -c '
import json, sys
props = json.load(sys.stdin)
required = {44100, 48000, 88200, 96000, 176400, 192000}
rates = props.get("default.clock.allowed-rates")
sys.exit(0 if props.get("default.clock.rate") == 48000 and
         isinstance(rates, list) and all(rate in rates for rate in required) else 1)
' <<< "$props"; then
        echo "FAIL: $cfg requires a 48000 Hz default and all six native rates" >&2
        fail=1
    else
        echo "PASS: $cfg context.properties preserves default.clock.rate=48000 and allowed-rates"
    fi
}

check_cfg pipewire.conf
check_cfg pipewire-pulse.conf

if [ "$fail" -ne 0 ]; then
    exit 1
fi
echo "ALL PASS"
