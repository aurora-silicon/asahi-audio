#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Regression test for aurora-silicon/asahi-audio#78: WirePlumber's own rule
# matcher applies monitor.alsa.rules to made-up ALSA nodes. The raw speaker
# PCM gets no node in Pro Audio; HiFi's speaker node, the jack and other
# cards keep theirs. It runs a private PipeWire without any sound card.
# Run: bash tests/raw-speakers-pro-audio.sh [conf/wireplumber.conf]
set -euo pipefail

CONF_FILE="${1:-$(dirname "$0")/../conf/wireplumber.conf}"
RULES="$(sed -n '/^monitor\.alsa\.rules = \[/,/^\]/p' "$CONF_FILE" | sed '1s/.*/[/')"
[ -n "$RULES" ] || { echo "FAIL: no monitor.alsa.rules in $CONF_FILE" >&2; exit 1; }

TMPD="$(mktemp -d)"
PW=
cleanup() {
    [ -z "$PW" ] || { kill "$PW" 2>/dev/null || true; wait "$PW" 2>/dev/null || true; }
    rm -rf "$TMPD"
}
trap cleanup EXIT

export XDG_RUNTIME_DIR="$TMPD" PIPEWIRE_RUNTIME_DIR="$TMPD" XDG_CONFIG_HOME="$TMPD"
unset DBUS_SESSION_BUS_ADDRESS PIPEWIRE_REMOTE
cat > "$TMPD/pipewire.conf" <<'EOF'
context.properties = { core.daemon = true core.name = pipewire-0 }
context.spa-libs = { support.* = support/libspa-support }
context.modules = [
    { name = libpipewire-module-protocol-native }
    { name = libpipewire-module-metadata }
    { name = libpipewire-module-access }
    { name = libpipewire-module-client-node }
]
EOF
timeout 30 pipewire -c "$TMPD/pipewire.conf" &
PW=$!
timeout 10 bash -c 'until [ -S "$0/pipewire-0" ]; do sleep 0.1; done' "$TMPD" ||
    { echo "FAIL: the private PipeWire did not start" >&2; exit 1; }

{
    printf 'local rules = Json.Raw ([==[%s]==])\n' "$RULES"
    cat <<'EOF'
local failed = 0
local function node (what, disabled, raw, props)
  props ["api.alsa.pcm.stream"] = props ["api.alsa.pcm.stream"] or "playback"
  local p = JsonUtils.match_rules_update_properties (rules, props)
  local got_disabled = p ["node.disabled"] == "true"
  local got_raw = p ["aurora.speakers.raw"] == "true"
  local ok = got_disabled == disabled and got_raw == raw
  if not ok then failed = failed + 1 end
  print (string.format ("%s %s: disabled=%s raw=%s", ok and "PASS" or "FAIL", what,
      tostring (got_disabled), tostring (got_raw)))
end

for _, board in ipairs { "J293", "J604", "J614", "J713", "J773g", "K114" } do
  local id = "Apple" .. board
  node (board .. " HiFi speakers", false, true,
      { ["alsa.id"] = id, ["api.alsa.path"] = "hw:" .. id .. ",1", ["alsa.device"] = "1" })
  node (board .. " Pro Audio speakers", true, false,
      { ["alsa.id"] = id, ["api.alsa.path"] = "hw:2,1", ["alsa.device"] = "1" })
  -- PipeWire could not open the PCM at the probe: no alsa.device
  node (board .. " Pro Audio speakers, busy at the probe", true, false,
      { ["alsa.id"] = id, ["api.alsa.path"] = "hw:2,1" })
  node (board .. " speakers without ACP", true, false,
      { ["api.alsa.card.id"] = id, ["api.alsa.path"] = "hw:2,1", ["api.alsa.pcm.device"] = "1" })
  node (board .. " Pro Audio jack", false, false,
      { ["alsa.id"] = id, ["api.alsa.path"] = "hw:2,0", ["alsa.device"] = "0" })
end
node ("jack card, Pro Audio PCM 1", false, false,
    { ["alsa.id"] = "AppleJack", ["api.alsa.path"] = "hw:1,1", ["alsa.device"] = "1" })
node ("microphone card, capture PCM 0", false, false,
    { ["alsa.id"] = "AppleJ604Mic", ["api.alsa.path"] = "hw:0,0", ["alsa.device"] = "0",
      ["api.alsa.pcm.stream"] = "capture" })
node ("Mac speaker card, device 10", false, false,
    { ["alsa.id"] = "AppleJ604", ["api.alsa.path"] = "hw:2,10", ["alsa.device"] = "10" })
node ("USB card, Pro Audio PCM 1", false, false,
    { ["alsa.id"] = "Audio", ["api.alsa.path"] = "hw:3,1", ["alsa.device"] = "1" })

print (failed == 0 and "PASS all" or "FAIL " .. failed)
Core.quit ()
EOF
} > "$TMPD/test.lua"
OUT="$(timeout 10 wpexec "$TMPD/test.lua")" || { echo "$OUT"; echo "FAIL: wpexec" >&2; exit 1; }
echo "$OUT"
grep -qx 'PASS all' <<< "$OUT"
