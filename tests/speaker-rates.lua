-- SPDX-License-Identifier: MIT
-- Unit tests for conf/aurora-speaker-rates.lua.
-- Run: lua tests/speaker-rates.lua conf/aurora-speaker-rates.lua

local hooks = {}
Log = {
  open_topic = function ()
    return {
      info = function () end,
      warning = function () end,
      notice = function () end,
    }
  end,
}
EventInterest = function (o) return o end
Constraint = function (c) return c end
SimpleEventHook = function (o)
  o.register = function () hooks [o.name] = o end
  return o
end
AsyncEventHook = SimpleEventHook
-- PipeWire's answers and the timeouts that are still due
local syncs, timeouts = {}, {}
Core = {
  sync = function (f) table.insert (syncs, f) end,
  timeout_add = function (_, f)
    table.insert (timeouts, f)
    return { destroy = function () timeouts = {} end }
  end,
}
Json = {
  Raw = function (text)
    local name = type (text) == "string" and text:match ('"name"%s*:%s*"([^"]*)"') or nil
    return {
      is_object = function () return name ~= nil end,
      parse = function () return { name = name } end,
    }
  end,
}

local client_errors = {}
local destroyed_nodes = {}
package.loaded ["common-utils"] = {
  parseBool = function (v)
    return v == true or v == "true" or v == "1"
  end,
}
package.loaded ["linking-utils"] = {
  unwrap_select_target_event = function (_, ev)
    return ev._source, nil, ev._si, ev._si_props, ev._si_flags, ev._target
  end,
  sendClientError = function (_, node, code, msg)
    table.insert (client_errors, { node = node, code = code, msg = msg })
  end,
}

dofile (arg [1] or "conf/aurora-speaker-rates.lua")

local function expect (got, want, label)
  assert (got == want, string.format ("%s: got %q, want %q", label, tostring (got), tostring (want)))
  print ("PASS " .. label)
end

-- 1. Pure predicate checks (capability-driven, no board/chip gating)
expect (fixedSpeakerRate ({
  ["media.class"] = "Audio/Sink",
  ["node.name"] = "sgv2.voicing.j316",
  ["node.force-rate"] = "48000",
  ["sgv2.machine"] = "j316",
}), 48000, "sgv2 voicing sink with node.force-rate=48000")

expect (fixedSpeakerRate ({
  ["media.class"] = "Audio/Sink",
  ["node.name"] = "sgv2.voicing.j316",
  ["audio.allowed-rates"] = "[ 44100, 48000, 88200, 96000 ]",
  ["sgv2.machine"] = "j316",
}), nil, "future multi-rate sgv2 voicing sink is not clamped")

expect (fixedSpeakerRate ({
  ["media.class"] = "Audio/Sink",
  ["node.name"] = "audio_effect.j700-convolver",
  ["audio.allowed-rates"] = "[48000]",
}), 48000, "single-rate convolver speaker sink")

expect (fixedSpeakerRate ({
  ["media.class"] = "Audio/Sink",
  ["node.name"] = "audio_effect.j316-convolver",
  ["audio.allowed-rates"] = "[96000, 88200, 48000, 44100]",
}), nil, "multi-rate legacy convolver is not clamped")

expect (fixedSpeakerRate ({
  ["media.class"] = "Audio/Sink",
  ["node.name"] = "alsa_output.platform-sound.HiFi__Headphones__sink",
}), nil, "headphone jack is not clamped")

expect (fixedSpeakerRate ({
  ["media.class"] = "Audio/Sink/Internal",
  ["node.name"] = "sgv2.speaker.j316",
  ["node.force-rate"] = "48000",
}), nil, "internal protection sink is ignored")

expect (streamForcedRate ({ ["node.rate"] = "1/44100" }), nil, "unforced stream")
expect (streamForcedRate ({ ["node.force-rate"] = "44100", ["node.rate"] = "1/44100" }), 44100, "explicit force-rate")
expect (streamForcedRate ({ ["node.force-rate"] = "0", ["node.rate"] = "1/88200" }), 88200, "force-rate=0 forces node.rate")

-- 2. Simulated WirePlumber world
local NATIVE = "[ 44100, 48000, 88200, 96000, 176400, 192000 ]"
local settings_kv = {
  ["clock.allowed-rates"] = NATIVE,
  ["clock.force-rate"] = "0",
}
local default_kv = {
  ["default.audio.sink"] = '{"name":"sgv2.voicing.j316"}',
}

local function makeMeta (tbl)
  return {
    find = function (_, subject, key)
      assert (subject == 0)
      return tbl [key]
    end,
    set = function (_, subject, key, _, val)
      assert (subject == 0)
      tbl [key] = val
    end,
  }
end

local settings_meta = makeMeta (settings_kv)
local default_meta = makeMeta (default_kv)

local SPEAKERS = {
  id = 10,
  bound_id = 40,
  properties = {
    ["node.name"] = "sgv2.voicing.j316",
    ["media.class"] = "Audio/Sink",
    ["node.force-rate"] = "48000",
    ["sgv2.stage"] = "voicing-pre",
    ["sgv2.machine"] = "j316",
  },
}
local HEADPHONES = {
  id = 11,
  bound_id = 41,
  properties = {
    ["node.name"] = "ExternalHeadphones",
    ["media.class"] = "Audio/Sink",
  },
}

local all_nodes = { SPEAKERS, HEADPHONES }
local live_links = {}

local function makeSource ()
  return {
    call = function (_, method, kind)
      assert (method == "get-object-manager")
      if kind == "metadata" then
        return {
          lookup = function (_, interest)
            local name = interest [1] [3]
            if name == "settings" then return settings_meta end
            if name == "default" then return default_meta end
            return nil
          end,
        }
      elseif kind == "node" then
        return {
          lookup = function (_, interest)
            local k, v = interest [1] [1], interest [1] [3]
            for _, n in ipairs (all_nodes) do
              if k == "node.name" and n.properties ["node.name"] == v then
                return n
              elseif k == "bound-id" and n.bound_id == v then
                return n
              end
            end
            return nil
          end,
          iterate = function ()
            local i = 0
            return function ()
              i = i + 1
              return all_nodes [i]
            end
          end,
        }
      elseif kind == "link" then
        return {
          iterate = function ()
            local i = 0
            return function ()
              i = i + 1
              return live_links [i]
            end
          end,
        }
      end
    end,
  }
end

local source = makeSource ()

-- Initial speakers default clamps clock.allowed-rates and saves native list
hooks ["default-nodes/aurora-speaker-rates"].execute {
  get_source = function () return source end,
}
expect (settings_kv ["clock.allowed-rates"], "[ 48000 ]", "speakers default clamps clock.allowed-rates")
expect (settings_kv [NATIVE_RATES_KEY], NATIVE, "native rates saved in metadata for WP restart")
expect (settings_kv ["clock.force-rate"], "0", "clock.force-rate remains 0 while idle")

-- Switch default to Headphones restores native list
default_kv ["default.audio.sink"] = '{"name":"ExternalHeadphones"}'
hooks ["default-nodes/aurora-speaker-rates"].execute {
  get_source = function () return source end,
}
expect (settings_kv ["clock.allowed-rates"], NATIVE, "headphones default restores native rates")

-- Forced 44.1 kHz stream (Lyra without resample.disable) targets Speakers while Headphones is default
local lyra_node = {
  bound_id = 80,
  properties = {
    ["node.name"] = "lyra",
    ["node.rate"] = "1/44100",
    ["node.force-rate"] = "44100",
  },
  request_destroy = function (self) table.insert (destroyed_nodes, self) end,
}
table.insert (all_nodes, lyra_node)
local lyra_si = {
  id = 200,
  get_associated_proxy = function (_, what) if what == "node" then return lyra_node end end,
}
local flags = {}
hooks ["linking/aurora-speaker-rates-before"].execute {
  _source = source,
  _si = lyra_si,
  _si_props = { ["item.node.direction"] = "output", ["node.name"] = "lyra" },
  _si_flags = flags,
  _target = SPEAKERS,
  set_data = function () end,
  stop_processing = function () end,
}
expect (settings_kv ["clock.allowed-rates"], "[ 48000 ]", "forced stream targeting speakers clamps allowed-rates")
expect (settings_kv ["clock.force-rate"], "48000", "forced stream targeting speakers sets clock.force-rate=48000 before link")

-- Simulate live link created on server
live_links = {
  { properties = { ["link.output.node"] = "80", ["link.input.node"] = "40" } },
}

-- Move stream off Speakers to Headphones: prepare-link removed WpSiStandardLink asynchronously,
-- so server still holds the live link for a few ms -> clock.force-rate MUST stay 48000!
hooks ["linking/aurora-speaker-rates-after"].execute {
  _source = source,
  _si = lyra_si,
  _si_props = { ["item.node.direction"] = "output" },
  _si_flags = { peer_id = nil },
  _target = HEADPHONES,
}
expect (settings_kv ["clock.force-rate"], "48000", "clock.force-rate stays held while live speaker link exists")

-- Now PipeWire server finishes removing the link -> link-removed releases force-rate & restores native
live_links = {}
hooks ["default-nodes/aurora-speaker-rates-link"].execute {
  get_source = function () return source end,
}
expect (settings_kv ["clock.force-rate"], "0", "link-removed clears clock.force-rate")
expect (settings_kv ["clock.allowed-rates"], NATIVE, "link-removed restores native allowed-rates")

-- Strict stream (resample.disable = true at 44.1 kHz) on Speakers gets clear error and is refused
local strict_node = {
  bound_id = 81,
  properties = {
    ["node.name"] = "lyra-strict",
    ["node.rate"] = "1/44100",
    ["node.force-rate"] = "44100",
    ["resample.disable"] = "true",
  },
  request_destroy = function (self) table.insert (destroyed_nodes, self) end,
}
local strict_si = {
  id = 201,
  get_associated_proxy = function (_, what) if what == "node" then return strict_node end end,
}
local stopped = false
local target_cleared = false
hooks ["linking/aurora-speaker-rates-before"].execute {
  _source = source,
  _si = strict_si,
  _si_props = { ["item.node.direction"] = "output", ["node.name"] = "lyra-strict" },
  _si_flags = { has_defined_target = true },
  _target = SPEAKERS,
  set_data = function (_, k, v) if k == "target" and v == nil then target_cleared = true end end,
  stop_processing = function () stopped = true end,
}
expect (target_cleared, true, "strict incompatible stream clears target")
expect (stopped, true, "strict incompatible stream stops link processing")
expect (#client_errors, 1, "strict incompatible stream sends clear client error")
expect (client_errors [1].code, -22, "strict incompatible stream returns -EINVAL")
expect (#destroyed_nodes, 1, "strict incompatible stream destroys incompatible node")

-- Strict stream at 48 kHz on Speakers is allowed
local strict48_node = {
  bound_id = 82,
  properties = {
    ["node.name"] = "lyra-strict-48",
    ["node.rate"] = "1/48000",
    ["node.force-rate"] = "48000",
    ["resample.disable"] = "true",
  },
  request_destroy = function (self) table.insert (destroyed_nodes, self) end,
}
local strict48_si = {
  id = 202,
  get_associated_proxy = function (_, what) if what == "node" then return strict48_node end end,
}
stopped = false
hooks ["linking/aurora-speaker-rates-before"].execute {
  _source = source,
  _si = strict48_si,
  _si_props = { ["item.node.direction"] = "output", ["node.name"] = "lyra-strict-48" },
  _si_flags = {},
  _target = SPEAKERS,
  set_data = function () end,
  stop_processing = function () stopped = true end,
}
expect (stopped, false, "strict 48 kHz stream is allowed on 48 kHz speakers")
expect (settings_kv ["clock.force-rate"], "0", "matching 48 kHz forced stream needs no global clock.force-rate")
hooks ["linking/aurora-speaker-rates-removed"].execute {
  get_subject = function () return strict48_si end,
  get_source = function () return source end,
}
expect (settings_kv ["clock.allowed-rates"], NATIVE, "removing speaker stream restores native rates")

-- 3. clock.force-rate set by the user. PipeWire reports every change of a
-- setting back later, in order, whoever made it. Nothing was reported above, so
-- load the script afresh.
local reports = {}
local function write (tbl, key, value)
  if tbl [key] ~= value then
    tbl [key] = value
    table.insert (reports, { key = key, value = value })
  end
end
settings_meta.set = function (_, _, key, _, value) write (settings_kv, key, value) end

local function reportNext ()
  local r = table.remove (reports, 1)
  hooks ["default-nodes/aurora-speaker-rates-metadata"].execute {
    get_properties = function ()
      return {
        ["metadata.name"] = "settings",
        ["event.type"] = "metadata-changed",
        ["event.subject.key"] = r.key,
        ["event.subject.value"] = r.value,
      }
    end,
    get_source = function () return source end,
  }
  return r.key
end
local function reportAll ()
  for _ = 1, 50 do
    if #reports == 0 then return end
    reportNext ()
  end
  error ("the script never stops writing settings")
end
local function userForces (rate)
  write (settings_kv, "clock.force-rate", rate)
  reportAll ()
end
local function setDefault (name)
  default_kv ["default.audio.sink"] = '{"name":"' .. name .. '"}'
  hooks ["default-nodes/aurora-speaker-rates"].execute {
    get_source = function () return source end,
  }
end

dofile (arg [1] or "conf/aurora-speaker-rates.lua")
userForces ("96000")
expect (settings_kv ["clock.force-rate"], "96000", "a rate the user forces on headphones stays")

setDefault ("sgv2.voicing.j316")
expect (settings_kv ["clock.force-rate"], "48000", "the speakers hold their own rate instead")
reportAll ()
expect (settings_kv ["clock.force-rate"], "48000", "the speakers' rate stays held")
setDefault ("ExternalHeadphones")
reportAll ()
expect (settings_kv ["clock.force-rate"], "96000", "the user's rate is back on headphones")
expect (settings_kv [USER_FORCE_KEY], nil, "nothing is left to restore")

-- Outputs switched faster than PipeWire reports: the late report of a held
-- rate is neither the user's choice nor the current value.
userForces ("0")
expect (settings_kv ["clock.force-rate"], "0", "the user can end the forced rate")
userForces ("96000")
setDefault ("sgv2.voicing.j316")
setDefault ("ExternalHeadphones")
repeat until reportNext () == "clock.force-rate"
setDefault ("sgv2.voicing.j316")
expect (settings_kv ["clock.force-rate"], "48000", "a late report does not stop the speakers' rate")
reportAll ()
setDefault ("ExternalHeadphones")
reportAll ()
expect (settings_kv ["clock.force-rate"], "96000", "late reports do not replace the user's rate")

-- The user's change and an output switch cross each other
setDefault ("sgv2.voicing.j316")
reportAll ()
write (settings_kv, "clock.force-rate", "192000")
setDefault ("ExternalHeadphones")
reportAll ()
expect (settings_kv ["clock.force-rate"], "192000", "a change made during a switch is kept")

-- A change made while the speakers are in use applies after them
setDefault ("sgv2.voicing.j316")
reportAll ()
userForces ("88200")
expect (settings_kv ["clock.force-rate"], "48000", "a rate forced on the speakers is not used there")
setDefault ("ExternalHeadphones")
reportAll ()
expect (settings_kv ["clock.force-rate"], "88200", "it applies once the speakers are left")
setDefault ("sgv2.voicing.j316")
reportAll ()
userForces ("0")
setDefault ("ExternalHeadphones")
reportAll ()
expect (settings_kv ["clock.force-rate"], "0", "a forced rate ended on the speakers stays ended")

-- WirePlumber restarts while the speakers' rate is held
userForces ("96000")
setDefault ("sgv2.voicing.j316")
reportAll ()
dofile (arg [1] or "conf/aurora-speaker-rates.lua")
setDefault ("ExternalHeadphones")
reportAll ()
expect (settings_kv ["clock.force-rate"], "96000", "the user's rate survives a WirePlumber restart")
expect (settings_kv ["clock.allowed-rates"], NATIVE, "and so do the native rates")

-- 4. PipeWire suspends the playing streams and starts them again when the forced
-- rate changes. A stream must not be moved in between.
local function makeStream (bound_id, state)
  local watchers = { ["state-changed"] = {}, ["pw-proxy-destroyed"] = {} }
  local node = {
    ["bound-id"] = bound_id,
    state = state,
    properties = { ["media.class"] = "Stream/Output/Audio" },
    get_state = function (self) return self.state end,
    connect = function (_, signal, f)
      table.insert (watchers [signal], f)
    end,
  }
  node.report = function (new)
    local old = node.state
    node.state = new
    for _, f in ipairs (watchers ["state-changed"]) do f (node, old, new) end
  end
  node.quit = function ()
    for _, f in ipairs (watchers ["pw-proxy-destroyed"]) do f (node) end
  end
  table.insert (all_nodes, node)
  return node
end
local function move (node, peer, target)
  local transition = { advanced = 0 }
  transition.advance = function (self) self.advanced = self.advanced + 1 end
  hooks ["linking/aurora-speaker-rates-settle"].steps.start.execute ({
    _source = source,
    _si = { id = 300, get_associated_proxy = function () return node end },
    _si_flags = { peer_id = peer and peer.id },
    _target = target,
  }, transition)
  return transition
end
local function pipewireAnswers ()
  local due = syncs
  syncs = {}
  for _, f in ipairs (due) do f () end
end

local player = makeStream (90, "running")
local paused = makeStream (91, "idle")
expect (move (player, HEADPHONES, SPEAKERS).advanced, 1, "a move without a new rate does not wait")
setDefault ("sgv2.voicing.j316")
reportAll ()
expect (settings_kv ["clock.force-rate"], "48000", "the speakers' rate restarts the streams")
expect (move (paused, HEADPHONES, SPEAKERS).advanced, 1, "a paused stream does not wait")
expect (move (player, nil, SPEAKERS).advanced, 1, "nor does one that was not linked yet")
expect (move (player, SPEAKERS, SPEAKERS).advanced, 1, "nor one that stays where it is")

local first = move (player, HEADPHONES, SPEAKERS)
local again = move (player, HEADPHONES, SPEAKERS)
expect (first.advanced, 0, "a playing stream waits for PipeWire's answer")
player.report ("suspended")
pipewireAnswers ()
expect (first.advanced, 0, "and until it is started again")
player.report ("running")
expect (first.advanced, 1, "then it is moved")
expect (again.advanced, 1, "also if it was handled twice meanwhile")
player.report ("suspended")
player.report ("running")
expect (first.advanced + again.advanced, 2, "each move goes on only once")
expect (#timeouts, 0, "no timeout is left behind")
expect (move (player, HEADPHONES, SPEAKERS).advanced, 1, "the next move does not wait")

setDefault ("ExternalHeadphones")
reportAll ()
local quick = move (player, SPEAKERS, HEADPHONES)
pipewireAnswers ()
expect (quick.advanced, 1, "a stream that is running once PipeWire answers does not wait longer")

setDefault ("sgv2.voicing.j316")
reportAll ()
local stopped = move (player, HEADPHONES, SPEAKERS)
player.report ("suspended")
pipewireAnswers ()
expect (stopped.advanced, 0, "a stream paused just now does not start again")
timeouts [1] ()
expect (stopped.advanced, 1, "so the wait ends after a while")

local quitting = makeStream (92, "running")
setDefault ("ExternalHeadphones")
reportAll ()
local gone = move (quitting, SPEAKERS, HEADPHONES)
quitting.report ("suspended")
pipewireAnswers ()
expect (gone.advanced, 0, "another playing stream waits too")
quitting.quit ()
expect (gone.advanced, 1, "a stream that quits is not waited for")
