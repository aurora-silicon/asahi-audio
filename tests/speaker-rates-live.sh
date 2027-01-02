#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Live PipeWire + WirePlumber regression test for conf/aurora-speaker-rates.lua:
# 1. Fixed-rate built-in speakers clamp clock.allowed-rates to [ 48000 ].
# 2. Streams that set node.force-rate != 48000 (44.1, 88.2, 96, 192 kHz) convert
#    cleanly to 48 kHz with zero -EPERM and zero speaker-graph breakdown.
# 3. Streams with resample.disable=true at a non-48 kHz rate fail fast with a
#    clear client error instead of stalling in silence; 48 kHz still plays.
# 4. Headphones / external outputs restore the full native rate list and run
#    natively at 44.1, 96 and 192 kHz.
# 5. Mid-song output switching Headphones <-> Speakers works seamlessly in both
#    directions with zero -EPERM and zero WirePlumber Lua errors.
# 6. Explicit targeting of speakers while Headphones is default clamps while
#    active and restores on exit; WirePlumber restarts preserve native rates.
# 7. A clock.force-rate the user sets holds on Headphones, gives way to the
#    speakers' rate on Speakers, and is back afterwards, also when WirePlumber
#    restarted in between.
# 8. Streams that play while the forced rate changes move to the new output each
#    time, also if the outputs start as slowly as real ones (needs a C compiler).
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
PW_CONF="${1:-$REPO_ROOT/conf/pipewire.conf}"
SCRIPT="${2:-$REPO_ROOT/conf/aurora-speaker-rates.lua}"

for f in "$PW_CONF" "$SCRIPT"; do
    [ -f "$f" ] || { echo "FAIL: missing $f" >&2; exit 1; }
done
for cmd in pipewire wireplumber pw-cat pw-top pw-metadata pw-link; do
    command -v "$cmd" >/dev/null 2>&1 || { echo "FAIL: $cmd not found" >&2; exit 1; }
done

TD="$(mktemp -d)"
cleanup() {
    kill "${WP_PID:-}" "${PW_PID:-}" 2>/dev/null || true
    wait 2>/dev/null || true
    rm -rf "${TD:?TD empty}"
}
trap cleanup EXIT

mkdir -p "$TD/run" "$TD/home" \
    "$TD/cfg/pipewire/pipewire.conf.d" \
    "$TD/cfg/wireplumber/wireplumber.conf.d" \
    "$TD/data/wireplumber/scripts/default-nodes"

cp "$PW_CONF" "$TD/cfg/pipewire/pipewire.conf.d/99-aurora.conf"
cp "$SCRIPT" "$TD/data/wireplumber/scripts/default-nodes/aurora-speaker-rates.lua"

cat > "$TD/cfg/wireplumber/wireplumber.conf.d/99-aurora-test.conf" <<'CONF'
wireplumber.components = [
    {
        name = default-nodes/aurora-speaker-rates.lua, type = script/lua,
        provides = hooks.aurora.speaker-rates
        requires = [ metadata.default ]
        before = [ support.standard-event-source ]
    }
]
wireplumber.profiles = {
    policy = {
        hooks.aurora.speaker-rates = required
    }
}
CONF

# Minimal sgv2-equivalent fixed-48 kHz speaker topology (null sink + builtin
# copy filter-chains with sgv2's exact rate/force-rate/resample.disable props)
# plus a multi-rate ExternalHeadphones sink.
cat > "$TD/cfg/pipewire/pipewire.conf.d/90-sgv2-sim.conf" <<'CONF'
context.objects = [
    {   factory = adapter
        args = {
            factory.name           = support.null-audio-sink
            node.name              = "sgv2.speaker.sim"
            media.class            = "Audio/Sink/Internal"
            node.link-group        = "sgv2.speakers.sim"
            audio.rate             = 48000
            audio.channels         = 2
            audio.position         = [ AUX0 AUX1 ]
            node.group             = "sgv2.speakers.sim"
            node.force-quantum     = 512
            node.lock-quantum      = true
            node.force-rate        = 48000
            priority.driver        = 2000
            priority.session       = 0
            node.autoconnect       = false
            node.pause-on-idle     = true
            resample.disable       = true
            channelmix.disable     = true
            monitor.channel-volumes = false
        }
    }
    {   factory = adapter
        args = {
            factory.name           = support.null-audio-sink
            node.name              = "ExternalHeadphones"
            node.description       = "External Headphones"
            media.class            = "Audio/Sink"
            audio.channels         = 2
            audio.position         = [ FL FR ]
            priority.driver        = 900
            priority.session       = 900
            node.pause-on-idle     = true
        }
    }
]

context.modules = [
    {   name = libpipewire-module-filter-chain
        args = {
            node.description = "Sim protect"
            media.name       = "Sim protect"
            filter.graph = {
                nodes = [
                    { type = builtin name = c0 label = copy }
                    { type = builtin name = c1 label = copy }
                ]
                inputs  = [ "c0:In" "c1:In" ]
                outputs = [ "c0:Out" "c1:Out" ]
            }
            capture.props = {
                node.name          = "alsa_output.platform-sound.RawSpeakers"
                media.class        = "Audio/Sink/Internal"
                audio.rate         = 48000
                node.force-rate    = 48000
                node.force-quantum = 512
                audio.channels     = 2
                audio.position     = [ AUX0 AUX1 ]
                priority.session   = 0
                priority.driver    = 0
                node.group         = "sgv2.pregrant.sim"
                node.lock-quantum  = true
                node.pause-on-idle = false
                stream.dont-remix  = true
                channelmix.disable = true
                resample.disable   = true
                sgv2.stage         = "protect"
            }
            playback.props = {
                node.name          = "sgv2.protect.sim.out"
                audio.rate         = 48000
                audio.channels     = 2
                audio.position     = [ AUX0 AUX1 ]
                node.group         = "sgv2.pregrant.sim"
                node.autoconnect   = false
                node.dont-reconnect = true
                node.passive       = false
                node.pause-on-idle = false
                stream.dont-remix  = true
                channelmix.disable = true
                resample.disable   = true
            }
        }
    }
    {   name = libpipewire-module-filter-chain
        args = {
            node.description = "MacBook Pro Speakers"
            media.name       = "MacBook Pro Speakers"
            filter.graph = {
                nodes = [
                    { type = builtin name = v0 label = copy }
                    { type = builtin name = v1 label = copy }
                ]
                inputs  = [ "v0:In" "v1:In" ]
                outputs = [ "v0:Out" "v1:Out" ]
            }
            capture.props = {
                node.name          = "sgv2.voicing.sim"
                node.description   = "MacBook Pro Speakers"
                media.class        = "Audio/Sink"
                node.virtual       = false
                audio.rate         = 48000
                node.force-rate    = 48000
                node.force-quantum = 512
                audio.channels     = 2
                audio.position     = [ FL FR ]
                priority.session   = 1000
                node.group         = "sgv2.pregrant.sim"
                sgv2.stage         = "voicing-pre"
                sgv2.machine       = "sim"
            }
            playback.props = {
                node.name          = "sgv2.voicing.sim.out"
                target.object      = "alsa_output.platform-sound.RawSpeakers"
                audio.rate         = 48000
                audio.channels     = 2
                audio.position     = [ AUX0 AUX1 ]
                node.group         = "sgv2.pregrant.sim"
                node.passive       = true
                stream.dont-remix  = true
                channelmix.disable = true
                resample.disable   = true
            }
        }
    }
]
CONF

export XDG_RUNTIME_DIR="$TD/run" PIPEWIRE_RUNTIME_DIR="$TD/run" HOME="$TD/home"
export XDG_CONFIG_HOME="$TD/cfg" XDG_STATE_HOME="$TD/home" XDG_DATA_HOME="$TD/data"
export DBUS_SYSTEM_BUS_ADDRESS="unix:path=$TD/no-bus" PIPEWIRE_REMOTE="pipewire-0"
unset PIPEWIRE_CONFIG_DIR PIPEWIRE_CONFIG_NAME

# A null sink starts at once. This makes the sinks start as slowly as real
# hardware, by the milliseconds in $TD/slow-ms while that file exists.
SLOW=""
if command -v cc >/dev/null 2>&1; then
    cat > "$TD/slow.c" <<'C'
#define _GNU_SOURCE
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/timerfd.h>
#include <unistd.h>
int timerfd_settime(int fd, int flags, const struct itimerspec *new, struct itimerspec *old)
{
    int (*real)(int, int, const struct itimerspec *, struct itimerspec *) =
        dlsym(RTLD_NEXT, "timerfd_settime");
    FILE *f = gettid() == getpid() ? fopen(getenv("SLOW_MS_FILE"), "r") : NULL;
    int ms = 0;
    if (f) {
        if (fscanf(f, "%d", &ms) == 1 && (new->it_value.tv_sec || new->it_value.tv_nsec))
            usleep(ms * 1000);
        fclose(f);
    }
    return real(fd, flags, new, old);
}
C
    cc -shared -fPIC -o "$TD/slow.so" "$TD/slow.c" && SLOW="$TD/slow.so"
fi

SLOW_MS_FILE="$TD/slow-ms" LD_PRELOAD="$SLOW" PIPEWIRE_DEBUG=2 \
    pipewire >"$TD/pw.log" 2>&1 &
PW_PID=$!
for _ in $(seq 1 50); do [ -S "$TD/run/pipewire-0" ] && break; sleep 0.05; done
wireplumber -p policy >"$TD/wp.log" 2>&1 &
WP_PID=$!
sleep 0.8

link_speakers() {
    pw-link "sgv2.protect.sim.out:output_AUX0" "sgv2.speaker.sim:playback_AUX0"
    pw-link "sgv2.protect.sim.out:output_AUX1" "sgv2.speaker.sim:playback_AUX1"
}
link_speakers
sleep 0.4

NATIVE="[ 44100, 48000, 88200, 96000, 176400, 192000 ]"
get_setting() {
    pw-metadata -n settings 0 "$1" 2>/dev/null | sed -n "s/.*value:'\([^']*\)'.*/\1/p" | tail -n 1
}
set_default_sink() {
    pw-metadata -n default 0 default.configured.audio.sink "{\"name\":\"$1\"}" Spa:String:JSON >/dev/null
    sleep 0.4
}
check_eq() {
    local label="$1" got="$2" want="$3"
    if [ "$got" != "$want" ]; then
        echo "FAIL: $label (got='$got', want='$want')" >&2
        exit 1
    fi
    echo "PASS: $label -> '$got'"
}
check_sink_rate() {
    local label="$1" sink="$2" want="$3"
    local got
    got="$(pw-top -b -n 3 2>/dev/null | awk -v s="$sink" '$1=="R" && index($0, s) { r=$4 } END { print r }')"
    check_eq "$label" "$got" "$want"
}

check_eq "speakers default allowed-rates" "$(get_setting clock.allowed-rates)" "[ 48000 ]"
check_eq "speakers idle force-rate" "$(get_setting clock.force-rate)" "0"

for sr in 44100 88200 96000 192000; do
    pw-cat -p --rate "$sr" --channels 2 --format s16 --raw \
        -P "{ media.role=Music node.rate=1/$sr node.force-rate=$sr }" - < /dev/zero >/dev/null 2>&1 &
    CPID=$!
    sleep 0.5
    check_sink_rate "forced $sr on speakers stays 48k" "sgv2.speaker.sim" "48000"
    check_eq "forced $sr holds clock.force-rate" "$(get_setting clock.force-rate)" "48000"
    kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true
    sleep 0.3
    check_eq "forced $sr exit clears clock.force-rate" "$(get_setting clock.force-rate)" "0"
done

# Strict 44.1 kHz fails fast with a clear error
set +e
timeout 2 pw-cat -p --rate 44100 --channels 2 --format s16 --raw \
    -P "{ media.role=Music node.rate=1/44100 node.force-rate=44100 resample.disable=true }" \
    - < /dev/zero >/dev/null 2>"$TD/strict.err"
RC=$?
set -e
[ "$RC" -ne 0 ] && [ "$RC" -ne 124 ] || { echo "FAIL: strict 44.1k did not error (rc=$RC)" >&2; exit 1; }
grep -Fq "fixed at 48000 Hz" "$TD/strict.err" || { echo "FAIL: missing clear error message: $(cat "$TD/strict.err")" >&2; exit 1; }
echo "PASS: strict 44.1k returned clear error (rc=$RC)"

# Strict 48 kHz plays cleanly
pw-cat -p --rate 48000 --channels 2 --format s16 --raw \
    -P "{ media.role=Music node.rate=1/48000 node.force-rate=48000 resample.disable=true }" \
    - < /dev/zero >/dev/null 2>&1 &
CPID=$!
sleep 0.5
check_sink_rate "strict 48k plays on speakers" "sgv2.speaker.sim" "48000"
kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true
sleep 0.3

# Switch default to Headphones -> native rates restored
set_default_sink "ExternalHeadphones"
check_eq "headphones default allowed-rates" "$(get_setting clock.allowed-rates)" "$NATIVE"

for sr in 44100 96000 192000; do
    pw-cat -p --rate "$sr" --channels 2 --format s16 --raw \
        -P "{ media.role=Music node.rate=1/$sr node.force-rate=$sr }" - < /dev/zero >/dev/null 2>&1 &
    CPID=$!
    sleep 0.5
    check_sink_rate "headphones native $sr" "ExternalHeadphones" "$sr"
    kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true
    sleep 0.3
done

# Mid-song switch: Headphones (forced 44.1k) -> Speakers -> Headphones
pw-cat -p --rate 44100 --channels 2 --format s16 --raw \
    -P "{ media.role=Music node.rate=1/44100 node.force-rate=44100 }" - < /dev/zero >/dev/null 2>&1 &
CPID=$!
sleep 0.5
check_sink_rate "mid-song start on Headphones" "ExternalHeadphones" "44100"
set_default_sink "sgv2.voicing.sim"
sleep 0.4
check_eq "mid-song -> Speakers allowed-rates" "$(get_setting clock.allowed-rates)" "[ 48000 ]"
check_eq "mid-song -> Speakers force-rate" "$(get_setting clock.force-rate)" "48000"
check_sink_rate "mid-song -> Speakers rate" "sgv2.speaker.sim" "48000"
set_default_sink "ExternalHeadphones"
sleep 0.4
check_eq "mid-song -> Headphones allowed-rates" "$(get_setting clock.allowed-rates)" "$NATIVE"
check_eq "mid-song -> Headphones force-rate" "$(get_setting clock.force-rate)" "0"
check_sink_rate "mid-song -> Headphones rate" "ExternalHeadphones" "44100"
kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true
sleep 0.3

# Explicit target=Speakers while Headphones is default
pw-cat -p --target sgv2.voicing.sim --rate 96000 --channels 2 --format s16 --raw \
    -P "{ media.role=Music node.rate=1/96000 node.force-rate=96000 }" - < /dev/zero >/dev/null 2>&1 &
CPID=$!
sleep 0.5
check_eq "explicit target speakers allowed-rates" "$(get_setting clock.allowed-rates)" "[ 48000 ]"
check_sink_rate "explicit target speakers rate" "sgv2.speaker.sim" "48000"
kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true
sleep 0.3
check_eq "explicit target exit restores allowed-rates" "$(get_setting clock.allowed-rates)" "$NATIVE"
check_eq "explicit target exit clears force-rate" "$(get_setting clock.force-rate)" "0"

# WirePlumber restart while Speakers default still restores native list
set_default_sink "sgv2.voicing.sim"
check_eq "before WP restart" "$(get_setting clock.allowed-rates)" "[ 48000 ]"
sleep 1.2
kill "$WP_PID"; wait "$WP_PID" 2>/dev/null || true
wireplumber -p policy >>"$TD/wp.log" 2>&1 &
WP_PID=$!
sleep 0.8
check_eq "after WP restart (speakers)" "$(get_setting clock.allowed-rates)" "[ 48000 ]"
set_default_sink "ExternalHeadphones"
check_eq "after WP restart -> Headphones" "$(get_setting clock.allowed-rates)" "$NATIVE"

ep="$(grep -c "Operation not permitted" "$TD/pw.log" || true)"
[ "$ep" -eq 0 ] || { echo "FAIL: $ep EPERM errors in pw.log" >&2; exit 1; }

# A clock.force-rate the user sets. It is global, so the idle speaker graph
# refuses it (EPERM) while another output uses it; it must run at its own rate
# again as soon as the speakers are used.
link_speakers  # gone with the WirePlumber restart above
user_forces() {
    pw-metadata -n settings 0 clock.force-rate "$1" >/dev/null
    sleep 0.3
}
pw-cat -p --rate 48000 --channels 2 --format s16 --raw \
    -P "{ media.role=Music }" - < /dev/zero >/dev/null 2>&1 &
CPID=$!
sleep 0.4
user_forces 96000
check_eq "user-forced rate on Headphones" "$(get_setting clock.force-rate)" "96000"
check_sink_rate "user-forced rate is used" "ExternalHeadphones" "96000"
set_default_sink "sgv2.voicing.sim"
check_eq "user-forced rate -> Speakers" "$(get_setting clock.force-rate)" "48000"
check_sink_rate "Speakers keep their rate" "sgv2.speaker.sim" "48000"
kill "$WP_PID"; wait "$WP_PID" 2>/dev/null || true
wireplumber -p policy >>"$TD/wp.log" 2>&1 &
WP_PID=$!
sleep 0.8
check_eq "after WP restart (speakers) force-rate" "$(get_setting clock.force-rate)" "48000"
set_default_sink "ExternalHeadphones"
check_eq "user-forced rate back on Headphones" "$(get_setting clock.force-rate)" "96000"
check_sink_rate "and used again" "ExternalHeadphones" "96000"
user_forces 0
check_eq "user ends the forced rate" "$(get_setting clock.force-rate)" "0"
kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true

# The forced rate changes with the output, which restarts the playing streams.
# Moving one in the middle of that would leave it, and every later stream,
# without an output. Its ports are only set up again if the two outputs differ,
# so use one with four channels.
player_output() {
    pw-link -l | sed -n '/^move-test:/,/^[^ ]/s/.*|-> \([^:]*\):.*/\1/p' | sort -u | xargs
}
if [ -n "$SLOW" ]; then
    pw-cli create-node adapter "{ factory.name=support.null-audio-sink \
        node.name=Surround media.class=Audio/Sink object.linger=true \
        audio.position=[ FL FR RL RR ] }" >/dev/null
    for ms in 1 2 4; do
        echo "$ms" > "$TD/slow-ms"
        for _ in 1 2 3 4 5 6; do
            set_default_sink "Surround"
            user_forces 96000
            pw-cat -p --rate 48000 --channels 2 --format s16 --raw \
                -P "{ node.name=move-test media.role=Music }" - < /dev/zero >/dev/null 2>&1 &
            CPID=$!
            sleep 0.5
            set_default_sink "sgv2.voicing.sim"
            sleep 0.2
            moved="$(player_output)"
            kill "$CPID" 2>/dev/null || true; wait "$CPID" 2>/dev/null || true
            [ "$moved" = "sgv2.voicing.sim" ] || {
                echo "FAIL: playing stream stuck on '$moved' with outputs that start ${ms} ms late" >&2
                exit 1
            }
        done
    done
    rm "$TD/slow-ms"
    echo "PASS: playing stream moved 18 of 18 times with slowly starting outputs"
else
    echo "SKIP: no C compiler, moving streams between slow outputs not tested"
fi

lua_errs="$(grep -c "_wplua_errhandler" "$TD/wp.log" || true)"
[ "$lua_errs" -eq 0 ] || { echo "FAIL: $lua_errs wplua errors in wp.log" >&2; exit 1; }
echo "ALL PASS"
