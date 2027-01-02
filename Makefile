# SPDX-License-Identifier: MIT
# Copyright (C) 2023 The Asahi Linux Contributors

PREFIX ?= /usr/
DATA_DIR ?= $(PREFIX)/share/

all: aliases

aliases: aliases-j274 aliases-j293 aliases-j314 aliases-j316 aliases-j375 aliases-j413 aliases-j415 aliases-j714

aliases-j274:
	make -f $$PWD/Makefile -C firs/j274 graph-j473.json graph-j474.json

aliases-j375:
	make -f $$PWD/Makefile -C firs/j375 graph-j475.json graph-j575.json

aliases-j293:
	make -f $$PWD/Makefile -C firs/j293 graph-j493.json mic-j493.json

aliases-j314:
	make -f $$PWD/Makefile -C firs/j314 graph-j414.json mic-j414.json graph-j504.json mic-j504.json graph-j514.json mic-j514.json

# J714 (MacBook Pro 14", M5 Max) takes the J314 tuning. Its ADT puts the
# speakers in slots LW1 RW1 LW2 RW2 LT RT, so the tweeter outputs move last.
aliases-j714:
	make -f $$PWD/Makefile -C firs/j314 graph-j714.json

graph-j714.json: graph.json
	sed -E -e "s/([^/][jJ])314/\1714/g" \
		-e '/^ *"tweeter_peak:out_[lr]",$$/d' \
		-e 's/^( *)"copyRW2:Out"$$/\1"copyRW2:Out",\n\1"tweeter_peak:out_l",\n\1"tweeter_peak:out_r"/' $< >$@

aliases-j316:
	make -f $$PWD/Makefile -C firs/j316 graph-j416.json mic-j416.json graph-j516.json mic-j516.json

aliases-j413:
	make -f $$PWD/Makefile -C firs/j413 graph-j613.json mic-j613.json graph-j713.json mic-j713.json mic-j813.json

aliases-j415:
	make -f $$PWD/Makefile -C firs/j415 graph-j615.json mic-j615.json mic-j715.json mic-j815.json

graph-%.json: graph.json
	sed -E "s/([^/][jJ])$$(basename "$$PWD" | tr -d j)/\1$(patsubst graph-j%.json,%,$@)/g" $< >$@

mic-%.json: mic.json
	sed -E "s/([^/][jJ])$$(basename "$$PWD" | tr -d j)/\1$(patsubst mic-j%.json,%,$@)/g" $< >$@

clean:
	rm -f firs/*/graph-*.json firs/*/mic-*.json

core:
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/lib/
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/wireplumber/wireplumber.conf.d/
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire.conf.d/
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire-pulse.conf.d/
	install -pm0644 conf/wireplumber.conf $(DESTDIR)/$(DATA_DIR)/wireplumber/wireplumber.conf.d/99-aurora.conf
	install -pm0644 conf/asahi-lock-volume.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-lock-volume.lua
	install -pm0644 conf/asahi-unplugged-routes.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-unplugged-routes.lua
	install -pm0644 conf/asahi-hide-devices.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-hide-devices.lua
	install -pm0644 conf/asahi-jack-switch.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-jack-switch.lua
	install -pm0644 conf/asahi-headphone-law.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-headphone-law.lua
	install -pm0644 conf/asahi-headphone-utils.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/lib/asahi-headphone-utils.lua
	install -pm0644 conf/asahi-restore-volume.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/asahi-restore-volume.lua
	install -pm0644 conf/aurora-speaker-default.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/aurora-speaker-default.lua
	install -pm0644 conf/aurora-audio-group.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/aurora-audio-group.lua
	install -pm0644 conf/aurora-network-sinks.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/aurora-network-sinks.lua
	install -pm0644 conf/aurora-raw-speakers.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/aurora-raw-speakers.lua
	install -pm0644 conf/aurora-speaker-rates.lua $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/aurora-speaker-rates.lua
	install -pm0644 conf/pipewire.conf $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire.conf.d/99-aurora.conf
	install -pm0644 conf/pipewire.conf $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire-pulse.conf.d/99-aurora.conf
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/pipewire/client.conf.d/
	install -pm0644 conf/client.conf $(DESTDIR)/$(DATA_DIR)/pipewire/client.conf.d/99-aurora.conf
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/asahi-audio/

j%: core
	install -dDm0755 $(DESTDIR)/$(DATA_DIR)/asahi-audio/$@/
	install -pm0644 -t $(DESTDIR)/$(DATA_DIR)/asahi-audio/$@/ $(wildcard firs/$@/*)


# Boards whose speakers speakerguardd v2 drives from the Mac's own Apple tuning
# (Plan A, voicing_pre): no asahi-audio speaker graph is installed for them.
# Their FIRs stay where an alias graph of another board still uses them
# (j316 for j416/j516/j616, j413 for j613); the microphone graphs stay.
V2_SPEAKER_BOARDS = j316 j413 j616 j700

install: aliases core j274 j293 j313 j314 j316 j413 j415 j375 j604 j614 j616 j700 j704 j714
	for b in $(V2_SPEAKER_BOARDS); do rm -f $(DESTDIR)/$(DATA_DIR)/asahi-audio/$$b/graph.json; done
	rm -f $(DESTDIR)/$(DATA_DIR)/asahi-audio/j700/48.wav

uninstall:
	rm -rf $(DESTDIR)/$(DATA_DIR)/asahi-audio/
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/wireplumber.conf.d/99-aurora.conf
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/wireplumber.conf.d/99-asahi.conf
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-limit-volume.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-lock-volume.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-unplugged-routes.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-hide-devices.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-jack-switch.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/asahi-restore-volume.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/aurora-speaker-default.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/node/aurora-audio-group.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/aurora-network-sinks.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/aurora-raw-speakers.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/default-nodes/aurora-speaker-rates.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/device/asahi-headphone-law.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/wireplumber/scripts/lib/asahi-headphone-utils.lua
	rm -rf $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire.conf.d/99-aurora.conf
	rm -rf $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire.conf.d/99-asahi.conf
	rm -rf $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire-pulse.conf.d/99-aurora.conf
	rm -rf $(DESTDIR)/$(DATA_DIR)/pipewire/pipewire-pulse.conf.d/99-asahi.conf
	rm -rf $(DESTDIR)/$(DATA_DIR)/pipewire/client.conf.d/99-aurora.conf
