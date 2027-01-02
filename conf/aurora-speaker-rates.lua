-- SPDX-License-Identifier: MIT
--
-- Keep PipeWire's advertised clock.allowed-rates aligned with fixed-rate
-- built-in speakers, while preserving native sample rates on headphones,
-- HDMI/DP, USB and other multi-rate outputs.
--
-- asahi-audio's pipewire.conf enables [ 44100 48000 88200 96000 176400 192000 ]
-- so external DACs, headphones and HDMI play native rates without resampling.
-- Built-in speaker protection graphs (speakerguardd v2's sgv2.voicing.* sinks)
-- are currently fixed at 48 kHz with resample.disable on their internal
-- protection stages. Players that inspect settings metadata clock.allowed-rates
-- and set node.force-rate to a track's rate (such as Lyra) override the
-- speaker graph's older node.force-rate = 48000 in PipeWire's scheduler
-- (newest stamp wins), which tears down the protection graph with -EPERM and
-- produces silence.
--
-- Policy:
-- 1. While a fixed-rate built-in speaker sink is the default audio sink or any
--    playback stream targets it, publish clock.allowed-rates = "[ <rate> ]".
--    When another output (headphones, HDMI, USB) is default and no stream
--    targets the speakers, restore the configured native rate list.
-- 2. Save the native rate list in settings metadata under
--    aurora.native-allowed-rates so it survives WirePlumber restarts.
-- 3. If a playback stream carrying node.force-rate != <rate> targets a
--    fixed-rate speaker sink (for example, switched mid-song from headphones
--    to speakers, or a player that forces a rate anyway):
--    - with resample.disable = true (strict/exclusive rate): send a clear
--      client error and refuse the incompatible link instead of stalling the
--      speaker graph in silence;
--    - otherwise: hold clock.force-rate = <rate> before linking until the
--      stream leaves the speakers, so PipeWire converts it cleanly and keeps
--      the speaker protection graph running undisturbed at <rate>.
-- 4. A clock.force-rate the user set (pw-metadata -n settings 0
--    clock.force-rate 96000) stays as it is on every other output. Only while
--    a fixed-rate speaker sink is the default or targeted is <rate> held in
--    its place; the user's rate is kept in settings metadata under
--    aurora.user-force-rate meanwhile, and then set again.

cutils = require ("common-utils")
lutils = require ("linking-utils")
log = Log.open_topic ("s-default-nodes")

NATIVE_RATES_KEY = "aurora.native-allowed-rates"
USER_FORCE_KEY = "aurora.user-force-rate"
RESTART_TIMEOUT_MS = 1000

-- Active playback session items targeting a fixed-rate speaker sink:
-- si.id -> { rate = <Hz>, forced = <bool>, peer_id = <target si.id> }
speaker_streams = {}

-- Cached native clock.allowed-rates string (e.g. "[ 44100, 48000, ... ]").
native_allowed_rates = nil

-- Track last values we applied so syncSettings is idempotent and does not
-- trigger redundant PipeWire graph recalculations.
applied_allowed = nil
applied_force = nil

-- clock.force-rate as the user set it ("0": none), nil until first read.
user_force_rate = nil

-- The clock.force-rate values written here that PipeWire has not reported
-- back yet, oldest first: any other value it reports was set by the user.
force_writes = {}

-- Streams that were playing when a new clock.force-rate was written here, by
-- node id: PipeWire suspends them and starts them again at the new rate.
restarting = {}

local function objectManager (kind, source)
  source = source or Plugin.find ("standard-event-source")
  if not source then
    return nil
  end
  return source:call ("get-object-manager", kind)
end

local function findMetadata (name, source)
  local om = objectManager ("metadata", source)
  if not om then
    return nil
  end
  return om:lookup {
    Constraint { "metadata.name", "=", name },
  }
end

local function parseJsonName (value)
  if not value or value == "" then
    return nil
  end
  local json = Json.Raw (value)
  if not json or not json:is_object () then
    return nil
  end
  local parsed = json:parse ()
  return parsed and parsed.name or nil
end

local function parseSingleRate (list)
  if type (list) ~= "string" then
    return nil
  end
  local first = nil
  for n in list:gmatch ("%d+") do
    if first ~= nil then
      return nil
    end
    first = tonumber (n)
  end
  if first and first > 0 then
    return math.floor (first)
  end
  return nil
end

local function parseRateFraction (value)
  if type (value) ~= "string" then
    return nil
  end
  local num, denom = value:match ("^(%d+)%s*/%s*(%d+)$")
  num = tonumber (num)
  denom = tonumber (denom)
  if num and num > 0 and denom and denom > 0 then
    return math.floor (denom / num)
  end
  local plain = tonumber (value)
  if plain and plain > 0 then
    return math.floor (plain)
  end
  return nil
end

-- Returns the single fixed rate (Hz) of a fixed-rate built-in speaker sink,
-- or nil for multi-rate outputs (headphones, HDMI, USB, or future multi-rate
-- speaker graphs). Driven purely by PipeWire node properties.
function fixedSpeakerRate (props)
  if not props or props ["media.class"] ~= "Audio/Sink" then
    return nil
  end
  local name = tostring (props ["node.name"] or "")
  local is_speaker = props ["sgv2.machine"] ~= nil or
      props ["sgv2.stage"] ~= nil or
      name:find ("^sgv2%.voicing%.") ~= nil or
      name:find ("^audio_effect%..+%-convolver$") ~= nil or
      (name:find ("^alsa_output%.platform%-sound%.") ~= nil and
       (props ["device.icon-name"] == "audio-speakers" or name:find ("Speaker") ~= nil))
  if not is_speaker then
    return nil
  end
  local force = tonumber (props ["node.force-rate"])
  if force and force > 0 then
    return math.floor (force)
  end
  return parseSingleRate (props ["audio.allowed-rates"])
end

-- Returns the rate forced by a playback stream, or nil if it does not set
-- node.force-rate. In PipeWire (impl-node.c), node.force-rate = "0" forces
-- the stream's own node.rate, while an absent property does not force.
function streamForcedRate (props)
  if not props then
    return nil
  end
  local raw = props ["node.force-rate"]
  if raw == nil or raw == "" then
    return nil
  end
  local n = tonumber (raw)
  if not n then
    return nil
  end
  if n > 0 then
    return math.floor (n)
  end
  if n == 0 then
    return parseRateFraction (props ["node.rate"])
  end
  return nil
end

function streamRate (props)
  if not props then
    return nil
  end
  return streamForcedRate (props) or
      parseRateFraction (props ["node.rate"]) or
      tonumber (props ["audio.rate"])
end

local function nodePropsOf (si, fallback)
  if si and si.get_associated_proxy then
    local node = si:get_associated_proxy ("node")
    if node and node.properties then
      return node.properties, node
    end
  end
  return fallback, nil
end

local function defaultSinkNode (source)
  local def_meta = findMetadata ("default", source)
  local nodes = objectManager ("node", source)
  if not def_meta or not nodes then
    return nil
  end
  local name = parseJsonName (def_meta:find (0, "default.audio.sink"))
  if not name then
    return nil
  end
  return nodes:lookup {
    Constraint { "node.name", "=", name },
  }
end

local function captureNativeRates (settings_meta)
  local saved = settings_meta:find (0, NATIVE_RATES_KEY)
  if saved and saved ~= "" then
    native_allowed_rates = saved
    return
  end
  local current = settings_meta:find (0, "clock.allowed-rates")
  if current and current ~= "" then
    native_allowed_rates = current
  end
end

local function parseForceRate (value)
  local n = tonumber (value)
  return n and n > 0 and tostring (math.floor (n)) or "0"
end

local function captureUserForceRate (settings_meta)
  if user_force_rate then
    return
  end
  applied_force = parseForceRate (settings_meta:find (0, "clock.force-rate"))
  -- The key is there if WirePlumber stopped while the speakers' rate was held.
  user_force_rate = parseForceRate (
      settings_meta:find (0, USER_FORCE_KEY) or applied_force)
end

-- PipeWire reported a new clock.force-rate. By then a later write may already
-- be on its way, so go by the reported value, not by the current one.
local function forceRateChanged (value)
  value = parseForceRate (value)
  for i, written in ipairs (force_writes) do
    if written == value then
      -- ours; the ones before it changed nothing
      table.move (force_writes, i + 1, #force_writes + i, 1)
      return
    end
  end
  user_force_rate = value
  if #force_writes == 0 then
    applied_force = value
  end
end

local function noteRestarts (source)
  local nodes = objectManager ("node", source)
  if not nodes then
    return
  end
  local noted = {}
  for node in nodes:iterate () do
    local id = node ["bound-id"]
    local class = node.properties ["media.class"] or ""
    if restarting [id] or (class:find ("^Stream/") and
        node:get_state () == "running") then
      noted [id] = true
    end
  end
  restarting = noted
end

function syncSettings (source)
  local settings_meta = findMetadata ("settings", source)
  if not settings_meta then
    return
  end
  captureNativeRates (settings_meta)
  captureUserForceRate (settings_meta)

  local required_rate = nil
  local force_rate = nil

  -- 1. Any playback stream currently targeting a fixed-rate speaker sink
  --    (tracked ahead of link creation in select-target).
  for _, entry in pairs (speaker_streams) do
    required_rate = required_rate or entry.rate
    if entry.forced then
      force_rate = force_rate or entry.rate
    end
  end

  -- 2. Any live PipeWire link still attached to a fixed-rate speaker sink.
  --    Because WirePlumber tears down old links asynchronously during output
  --    switches, checking live links ensures clock.force-rate stays held until
  --    the server has actually removed the link (zero wrong-rate flash).
  local links = objectManager ("link", source)
  local nodes = objectManager ("node", source)
  if links and nodes then
    for l in links:iterate () do
      local lprops = l.properties
      local in_id = lprops and tonumber (lprops ["link.input.node"])
      local in_node = in_id and nodes:lookup {
        Constraint { "bound-id", "=", in_id, type = "gobject" },
      }
      local fixed = in_node and fixedSpeakerRate (in_node.properties)
      if fixed then
        required_rate = required_rate or fixed
        local out_id = tonumber (lprops ["link.output.node"])
        local out_node = out_id and nodes:lookup {
          Constraint { "bound-id", "=", out_id, type = "gobject" },
        }
        local forced = out_node and streamForcedRate (out_node.properties)
        if forced and forced ~= fixed then
          force_rate = force_rate or fixed
        end
      end
    end
  end

  -- 3. Default audio sink is a fixed-rate speaker sink.
  if not required_rate then
    local def_node = defaultSinkNode (source)
    if def_node then
      required_rate = fixedSpeakerRate (def_node.properties)
    end
  end

  local want_allowed = nil
  if required_rate then
    -- Preserve the original native list in settings metadata before clamping
    -- so a WirePlumber restart still knows what to restore.
    if native_allowed_rates and not settings_meta:find (0, NATIVE_RATES_KEY) then
      settings_meta:set (0, NATIVE_RATES_KEY, "", native_allowed_rates)
    end
    want_allowed = string.format ("[ %d ]", required_rate)
  elseif native_allowed_rates then
    want_allowed = native_allowed_rates
  end

  -- The rate the user forces would tear down the speaker graph like a
  -- stream's: hold the speakers' own rate in its place.
  if user_force_rate ~= "0" then
    force_rate = force_rate or required_rate
  end
  local want_force = force_rate and tostring (force_rate) or user_force_rate
  local saved_force = force_rate and user_force_rate or nil

  if want_allowed and want_allowed ~= applied_allowed then
    local cur = settings_meta:find (0, "clock.allowed-rates")
    if cur ~= want_allowed then
      log:info ("speaker-rates: clock.allowed-rates -> " .. want_allowed)
      settings_meta:set (0, "clock.allowed-rates", "", want_allowed)
    end
    applied_allowed = want_allowed
  end

  if settings_meta:find (0, USER_FORCE_KEY) ~= saved_force then
    settings_meta:set (0, USER_FORCE_KEY, saved_force and "", saved_force)
  end
  if want_force ~= applied_force then
    log:info ("speaker-rates: clock.force-rate -> " .. want_force)
    table.insert (force_writes, want_force)
    noteRestarts (source)
    settings_meta:set (0, "clock.force-rate", "", want_force)
    applied_force = want_force
  end
end

-- Before linking: protect fixed-rate speaker sinks from incoming streams that
-- force another rate (setting clock.force-rate ahead of link creation) and
-- fail fast with a clear error when resample.disable prevents conversion.
SimpleEventHook {
  name = "linking/aurora-speaker-rates-before",
  after = {
    "linking/find-defined-target",
    "linking/find-audio-group-target",
    "linking/find-filter-target",
    "linking/find-media-role-target",
    "linking/find-media-role-sink-target",
    "linking/find-default-target",
    "linking/find-best-target",
    "linking/get-filter-from-target",
  },
  before = "linking/prepare-link",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local source, _, si, si_props, si_flags, target =
        lutils:unwrap_select_target_event (event)
    if not si or not si_props or si_props ["item.node.direction"] ~= "output" then
      return
    end
    if not target then
      return
    end
    local tprops = nodePropsOf (target, target.properties)
    local fixed = fixedSpeakerRate (tprops)
    if not fixed then
      return
    end

    local nprops, node = nodePropsOf (si, si_props)
    local no_resample = cutils.parseBool (nprops ["resample.disable"]) or
        cutils.parseBool (si_props ["resample.disable"])
    local srate = streamRate (nprops) or streamRate (si_props)
    local forced = streamForcedRate (nprops) or streamForcedRate (si_props)

    if no_resample and srate and srate ~= fixed then
      log:warning (si, string.format (
          "refusing stream %s (%d Hz, resample.disable=true) on fixed %d Hz speaker sink %s",
          tostring (si_props ["node.name"]), srate, fixed,
          tostring (tprops ["node.name"])))
      event:set_data ("target", nil)
      si_flags.has_defined_target = false
      si_flags.has_node_defined_target = false
      si_flags.can_passthrough = false
      if node then
        lutils.sendClientError (event, node, -22, string.format (
            "built-in speakers are fixed at %d Hz; disable resample.disable to play %d Hz",
            fixed, srate))
        node:request_destroy ()
      end
      event:stop_processing ()
      return
    end

    speaker_streams [si.id] = {
      rate = fixed,
      forced = (forced ~= nil and forced ~= fixed),
      peer_id = target.id,
    }
    syncSettings (source)
  end
}:register ()

-- Do not move a stream while PipeWire restarts it at a new rate. It reports
-- "suspended" first and "running" later. In between, WirePlumber would not
-- suspend it before giving it the ports for the new target. The stream, already
-- started, refuses them, and WirePlumber waits for them forever and links no
-- other stream either.
AsyncEventHook {
  name = "linking/aurora-speaker-rates-settle",
  after = "linking/aurora-speaker-rates-before",
  before = "linking/prepare-link",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  steps = {
    start = {
      next = "none",
      execute = function (event, transition)
        local _, _, si, _, si_flags, target =
            lutils:unwrap_select_target_event (event)
        local node = si and si:get_associated_proxy ("node")
        local id = node and node ["bound-id"]
        if not id or not restarting [id] or not target or
            not si_flags.peer_id or si_flags.peer_id == target.id then
          transition:advance ()
          return
        end

        local done = false
        local timeout = nil
        local function finish ()
          if not done then
            done = true
            restarting [id] = nil
            if timeout then
              timeout:destroy ()
            end
            transition:advance ()
          end
        end
        -- PipeWire has seen the new rate once it answers, and the stream's
        -- state is current. A stream paused just now does not start again.
        Core.sync (function ()
          if node:get_state () ~= "suspended" then
            finish ()
            return
          end
          log:info (si, "speaker-rates: waiting for the stream to restart")
          node:connect ("state-changed", function (_, _, state)
            if state ~= "suspended" then
              finish ()
            end
          end)
          node:connect ("pw-proxy-destroyed", finish)
          timeout = Core.timeout_add (RESTART_TIMEOUT_MS, function ()
            timeout = nil
            log:info (si, "speaker-rates: the stream did not restart")
            finish ()
            return false
          end)
        end)
      end,
    },
  },
}:register ()

-- After prepare-link has removed any previous link (and before link-target
-- links the stream to its new non-speaker target): release speaker rate locks
-- once the stream is no longer linked to a fixed-rate speaker sink.
SimpleEventHook {
  name = "linking/aurora-speaker-rates-after",
  after = "linking/prepare-link",
  before = "linking/link-target",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local source, _, si, si_props, si_flags, target =
        lutils:unwrap_select_target_event (event)
    if not si or not speaker_streams [si.id] then
      return
    end
    local tprops = target and nodePropsOf (target, target.properties) or nil
    if tprops and fixedSpeakerRate (tprops) then
      return
    end
    -- Keep tracking if prepare-link preserved the old speaker link
    -- (for example node.dont-reconnect = true).
    if si_flags and si_flags.peer_id and
        si_flags.peer_id == speaker_streams [si.id].peer_id then
      return
    end
    speaker_streams [si.id] = nil
    syncSettings (source)
  end
}:register ()

SimpleEventHook {
  name = "linking/aurora-speaker-rates-removed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "session-item-removed" },
    },
  },
  execute = function (event)
    local si = event:get_subject ()
    if not si or not speaker_streams [si.id] then
      return
    end
    speaker_streams [si.id] = nil
    syncSettings (event:get_source ())
  end
}:register ()

SimpleEventHook {
  name = "default-nodes/aurora-speaker-rates",
  after = { "default-nodes/apply-default-node" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-default-node" },
      Constraint { "default-node.type", "=", "audio.sink" },
    },
  },
  execute = function (event)
    syncSettings (event:get_source ())
  end
}:register ()

SimpleEventHook {
  name = "default-nodes/aurora-speaker-rates-metadata",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-added" },
      Constraint { "metadata.name", "in-list", "default", "settings" },
    },
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "in-list", "default", "settings" },
    },
  },
  execute = function (event)
    local props = event:get_properties ()
    local mname = props ["metadata.name"]
    local source = event:get_source ()
    if mname == "settings" and props ["event.type"] == "metadata-changed" then
      local settings_meta = findMetadata ("settings", source)
      if settings_meta then
        -- If the user edited clock.allowed-rates externally while not clamped
        -- by us, adopt it as the new native list.
        local cur = settings_meta:find (0, "clock.allowed-rates")
        if cur and cur ~= "" and cur ~= applied_allowed then
          applied_allowed = cur
          local def_node = defaultSinkNode (source)
          local clamped = next (speaker_streams) ~= nil or
              (def_node ~= nil and fixedSpeakerRate (def_node.properties) ~= nil)
          if not clamped then
            native_allowed_rates = cur
            settings_meta:set (0, NATIVE_RATES_KEY, "", cur)
          end
        end
        if props ["event.subject.key"] == "clock.force-rate" then
          captureUserForceRate (settings_meta)
          forceRateChanged (props ["event.subject.value"])
        end
      end
    end
    syncSettings (source)
  end
}:register ()

SimpleEventHook {
  name = "default-nodes/aurora-speaker-rates-link",
  interests = {
    EventInterest {
      Constraint { "event.type", "c", "link-added", "link-removed" },
    },
  },
  execute = function (event)
    syncSettings (event:get_source ())
  end
}:register ()

SimpleEventHook {
  name = "default-nodes/aurora-speaker-rates-node",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "=", "Audio/Sink" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-removed" },
      Constraint { "media.class", "=", "Audio/Sink" },
    },
  },
  execute = function (event)
    syncSettings (event:get_source ())
  end
}:register ()
