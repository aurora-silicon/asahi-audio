-- SPDX-License-Identifier: MIT
--
-- Start built-in Mac speaker sinks audible and at a usable default volume.
--
-- Built-in Mac speakers are PipeWire filter-chain Audio/Sink nodes without
-- device routes (sgv2.voicing.<board> under speakerguardd v2, and
-- audio_effect.<board>-convolver under the legacy speakersafetyd opt-out), so
-- WirePlumber restores their volume and mute through node/restore-stream
-- (stream-properties) rather than device/apply-routes.
--
-- Two failure modes leave speakers silent or too quiet at session start:
--
-- 1. A stored mute or all-zero channel volume in stream-properties (from a
--    "mute every sink" action, a script, or stale state) is restored silently
--    when the speaker sink comes up.
-- 2. With nothing stored (a fresh install, a new user, or the login screen),
--    sgv2.voicing.* starts at its state.default-volume of 0.064 (40 % cubic),
--    which is too quiet; 50 % cubic (0.125 linear, matching the built-in
--    headphone jack default) is audible and comfortable.
--
-- On node-added, right after node/restore-stream, ensure a built-in speaker
-- Audio/Sink starts unmuted with an audible volume:
-- - missing, unusable or all-zero stored channel volumes -> default volume,
--   unmuted (keeping a higher state.default-volume on legacy speaker graphs);
-- - stored mute with positive channel volumes -> unmuted, keeping the stored
--   volume;
-- - stored scalar volume <= 0 or unusable -> reset to 1.0;
-- - positive, unmuted stored volume -> left untouched.
--
-- Muting or lowering the volume to zero during a running session is never
-- overridden. Internal protection/voicing streams (Audio/Sink/Internal and
-- Stream/Output/Audio) and nodes managed by asahi-restore-volume.lua are not
-- matched.

cutils = require ("common-utils")
log = Log.open_topic ("s-node")

FALLBACK_DEFAULT = 0.125 -- 50 % on a cubic volume slider

stream_rules = Conf.get_section_as_json ("stream.rules", Json.Array {})

-- In-memory mirror of the last seen Props per stream-properties key, so a
-- speaker sink recreated before state-stream's save timeout flushes to disk
-- does not see stale on-disk state.
last_known = {}

local function isVolume (v)
  return type (v) == "number" and v == v and v >= 0.0 and v <= 1.0
end

local function isPositiveVolume (v)
  return isVolume (v) and v > 0.0
end

local function usableAudibleVolumes (vols)
  if type (vols) ~= "table" or #vols == 0 then
    return false
  end
  local any_positive = false
  for _, v in ipairs (vols) do
    if not isVolume (v) then
      return false
    end
    if v > 0.0 then
      any_positive = true
    end
  end
  return any_positive
end

local function isTargetSpeaker (props)
  if not props then
    return false
  end
  if props ["media.class"] ~= "Audio/Sink" then
    return false
  end
  local routes = props ["device.routes"]
  if routes ~= nil and tostring (routes) ~= "0" then
    return false
  end
  if props ["asahi.restore-props"] ~= nil then
    return false
  end
  local name = props ["node.name"]
  if type (name) ~= "string" then
    return false
  end
  return name:find ("^sgv2%.voicing%.[^.]+$") ~= nil or
      name:find ("^audio_effect%..+%-convolver$") ~= nil
end

-- Same stream-properties key derivation as WirePlumber's node/state-stream.lua.
local function formKey (props)
  local class = (props ["media.class"] or ""):gsub ("^Stream/", "")
  if class == "" then
    return nil
  end
  if props ["media.role"] == "Notification" then
    return class .. ":media.role:Notification"
  end
  for _, k in ipairs ({ "application.id", "application.name", "media.name",
      "node.name" }) do
    local v = props [k]
    if v then
      return string.format ("%s:%s:%s", class, k, v)
    end
  end
  return nil
end

local function loadStreamProps (key)
  local tbl = State ("stream-properties"):load ()
  local raw = tbl and tbl [key]
  if not raw then
    return nil
  end
  local json = Json.Raw (raw)
  if json and json:is_object () then
    return json:parse ()
  end
  return nil
end

local function defaultVolume (node)
  local sink_def = Settings.get_float ("device.routes.default-sink-volume")
  if not isPositiveVolume (sink_def) then
    sink_def = FALLBACK_DEFAULT
  end
  local name = node.properties ["node.name"] or ""
  -- speakerguardd v2 emits state.default-volume = 0.064 (WirePlumber's old
  -- 40 % default); follow the configured default sink volume (50 % cubic)
  -- instead. Legacy speaker graphs with a higher explicit default keep it.
  if name:find ("^sgv2%.voicing%.[^.]+$") then
    return sink_def
  end
  local node_def = tonumber (node.properties ["state.default-volume"])
  if isPositiveVolume (node_def) and node_def >= sink_def then
    return node_def
  end
  return sink_def
end

local function channelCount (node, stored)
  local n = tonumber (node.properties ["audio.channels"])
  if n and n >= 1 then
    return math.floor (n)
  end
  if node.iterate_params then
    for pod in node:iterate_params ("Format") do
      local parsed = pod and pod:parse ()
      local ch = parsed and parsed.properties and parsed.properties.channels
      if type (ch) == "number" and ch >= 1 then
        return math.floor (ch)
      elseif type (ch) == "table" and type (ch [1]) == "number" and ch [1] >= 1 then
        return math.floor (ch [1])
      end
    end
  end
  if stored and type (stored.channelVolumes) == "table" and
      #stored.channelVolumes > 0 then
    return #stored.channelVolumes
  end
  return 2
end

local function currentProps (node)
  if not node.iterate_params then
    return nil
  end
  for p in node:iterate_params ("Props") do
    local props = cutils.parseParam (p, "Props")
    if props and type (props.channelVolumes) == "table" and
        #props.channelVolumes > 0 then
      local vols = {}
      for _, v in ipairs (props.channelVolumes) do
        table.insert (vols, v)
      end
      return {
        channelVolumes = vols,
        mute = props.mute,
        volume = props.volume,
      }
    end
  end
  return nil
end

local function effectiveProps (node)
  local props = node.properties
  if JsonUtils and JsonUtils.match_rules_update_properties then
    return JsonUtils.match_rules_update_properties (stream_rules, props)
  end
  return props
end

SimpleEventHook {
  name = "node/aurora-speaker-default",
  after = "node/restore-stream",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "=", "Audio/Sink" },
      Constraint { "node.name", "matches", "sgv2.voicing.*" },
      Constraint { "asahi.restore-props", "is-absent" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "=", "Audio/Sink" },
      Constraint { "node.name", "matches", "audio_effect.*-convolver" },
      Constraint { "asahi.restore-props", "is-absent" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    if not isTargetSpeaker (node.properties) then
      return
    end
    local stream_props = effectiveProps (node)
    if stream_props ["state.restore-props"] == "false" then
      return
    end
    local key = formKey (stream_props)
    if not key then
      return
    end

    local stored = nil
    if Settings.get_boolean ("node.stream.restore-props") then
      stored = last_known [key] or loadStreamProps (key)
    end

    local need_volume = not (stored and usableAudibleVolumes (stored.channelVolumes))
    local need_unmute = stored ~= nil and stored.mute == true
    local need_master = stored ~= nil and stored.volume ~= nil and
        not isPositiveVolume (stored.volume)

    if not need_volume and not need_unmute and not need_master then
      return
    end

    local props = {
      "Spa:Pod:Object:Param:Props", "Props",
    }
    local new_vols = stored and stored.channelVolumes or nil
    if need_volume then
      local def = defaultVolume (node)
      local n = channelCount (node, stored)
      new_vols = {}
      for i = 1, n do
        new_vols [i] = def
      end
      props.channelVolumes = Pod.Array ({ "Spa:Float", table.unpack (new_vols) })
      props.mute = false
    elseif need_unmute then
      props.mute = false
    end
    if need_master then
      props.volume = 1.0
    end

    local name = tostring (node.properties ["node.name"])
    if need_volume then
      log:info (node, string.format (
          "%s: starting audible at default volume %s (key %s)",
          name, tostring (new_vols [1]), key))
    elseif need_unmute then
      log:info (node, string.format (
          "%s: not applying stored mute at startup (key %s)", name, key))
    elseif need_master then
      log:info (node, string.format (
          "%s: resetting unusable stored master volume to 1.0 (key %s)",
          name, key))
    end

    last_known [key] = {
      channelVolumes = new_vols,
      mute = false,
      volume = need_master and 1.0 or (stored and stored.volume),
    }
    node:set_param ("Props", Pod.Object (props))
  end
}:register ()

SimpleEventHook {
  name = "node/aurora-speaker-default-track",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-params-changed" },
      Constraint { "event.subject.param-id", "=", "Props" },
      Constraint { "media.class", "=", "Audio/Sink" },
      Constraint { "node.name", "matches", "sgv2.voicing.*" },
      Constraint { "asahi.restore-props", "is-absent" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-params-changed" },
      Constraint { "event.subject.param-id", "=", "Props" },
      Constraint { "media.class", "=", "Audio/Sink" },
      Constraint { "node.name", "matches", "audio_effect.*-convolver" },
      Constraint { "asahi.restore-props", "is-absent" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    if not isTargetSpeaker (node.properties) then
      return
    end
    local stream_props = effectiveProps (node)
    if stream_props ["state.restore-props"] == "false" then
      return
    end
    local key = formKey (stream_props)
    if not key then
      return
    end
    local cur = currentProps (node)
    if cur then
      last_known [key] = cur
    end
  end
}:register ()
