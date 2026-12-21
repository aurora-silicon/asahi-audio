-- SPDX-License-Identifier: MIT
--
-- Make a built-in headphone jack the default sink (and a headset microphone
-- the default source) when something is plugged into it.
--
-- WirePlumber keeps a default chosen by hand (default.configured.*) for as
-- long as that node is available, whatever the priorities. On a Mac whose
-- speakers are speakerguardd v2's voicing sink, the speakers and the jack are
-- two separate nodes, so plugging in headphones would leave the sound on the
-- speakers. For nodes that set asahi.jack.switch-on-plug = true, select the
-- node as the configured default on the transition from unplugged to
-- plugged (the jack's EnumRoute becoming available), and at its creation if
-- it is already plugged. On unplug nothing is set: WirePlumber's stored
-- defaults fall back to the previous choice (the speakers).
--
-- A jack node that sets asahi.jack.default-node selects that node instead of
-- itself: the volume-law filter that asahi-headphone-law.lua puts in front
-- of it while it is plugged. That filter appears some time after the plug,
-- and is selected only once asahi-headphone-law.lua reports it ready (its
-- current generation, with its jack's route open), the jack is still
-- plugged, and the configured default is still the one from the moment of
-- the plug (a default the user chose by hand in between stays). Unplugging
-- cancels a selection that still waits. The plug counts as handled (no new
-- selection until the next unplug) only once the selection was made or
-- given up for the user's choice.
--
-- At startup the jack node, its device, the filter and the default
-- metadata come in any order. The device's arrival and the metadata's
-- arrival look at the plug again. When the metadata arrives, WirePlumber's
-- stored default (default-nodes/metadata-added, which runs first) is the
-- configured default "from the moment of the plug", not a choice made by
-- hand after it.
--
-- A jack node that sets asahi.headphones.filter-path plays at the DAC's full
-- scale behind its filter. It is never a candidate for the default sink,
-- and neither is a filter sink that is not ready (a failed one is unloaded).
-- While such a jack is plugged, this Mac's own speakers are no candidate
-- either, nor the best target of a stream that names no target: until its
-- filter is ready (and after the filter failed, until the next plug), the
-- sound waits instead of going to the speakers with headphones in.

cutils = require ("common-utils")
hutils = require ("asahi-headphone-utils")
lutils = require ("linking-utils")
log = Log.open_topic ("s-default-nodes")

LAW_PROP = "asahi.headphones.filter-path"
GEN_PROP = "asahi.headphones.generation"

-- node.name -> true once the plug of its jack route has been handled
plugged = {}

-- node local object id -> node.name, for the removal (the removed proxy
-- may have no properties and no bound id any more)
node_names = {}

-- node.name -> { target = node name to select, key = metadata key,
--                configured = the configured default at the plug (false
--                while there is no default metadata), law = whether the
--                target is a volume-law filter }
pending = {}

nodes_om = ObjectManager {
  Interest {
    type = "node",
    Constraint { "asahi.jack.switch-on-plug", "=", "true", type = "pw" },
  }
}
nodes_om:activate ()

function objectManager (kind, source)
  source = source or Plugin.find ("standard-event-source")
  if not source then
    return nil
  end
  return source:call ("get-object-manager", kind)
end

function defaultMetadata (source)
  local om = objectManager ("metadata", source)
  if not om then
    return nil
  end
  return om:lookup {
    Constraint { "metadata.name", "=", "default" },
  }
end

function deviceOf (node, source)
  local device_id = node.properties ["device.id"]
  if not device_id then
    return nil
  end
  local om = objectManager ("device", source)
  if not om then
    return nil
  end
  return om:lookup {
    Constraint { "bound-id", "=", device_id, type = "gobject" },
  }
end

function jackPlugged (device, node)
  local cpd = tonumber (node.properties ["card.profile.device"])
  local want = node.properties ["media.class"] == "Audio/Sink" and "Output" or "Input"
  if not cpd then
    return false
  end
  for p in device:iterate_params ("EnumRoute") do
    local route = cutils.parseParam (p, "EnumRoute")
    if route and route.direction == want and type (route.devices) == "table" and
        cutils.arrayContains (route.devices, cpd) and route.available == "yes" then
      return true
    end
  end
  return false
end

function defaultKey (node)
  return node.properties ["media.class"] == "Audio/Sink" and
      "default.configured.audio.sink" or "default.configured.audio.source"
end

function configuredName (metadata, key)
  local value = metadata:find (0, key)
  if not value then
    return nil
  end
  local json = Json.Raw (value)
  if not json:is_object () then
    return nil
  end
  return json:parse ().name
end

function jackNode (name)
  return nodes_om:lookup {
    Constraint { "node.name", "=", name, type = "pw" },
  }
end

-- the target exists and can take the sound: a volume-law filter sink only
-- in its current, ready generation
function targetHealthy (p, source)
  local nodes = objectManager ("node", source)
  if not nodes then
    return false
  end
  if not p.law then
    return nodes:lookup { Constraint { "node.name", "=", p.target } } ~= nil
  end
  local status = hutils.filter_status (p.target)
  if not status or not status.ready or not status.capture_id then
    return false
  end
  local node = nodes:lookup {
    Constraint { "bound-id", "=", status.capture_id, type = "gobject" },
  }
  return node ~= nil and node.properties ["node.name"] == p.target and
      tonumber (node.properties [GEN_PROP]) == status.gen
end

-- true once the selection is made, or given up because the user chose a
-- default by hand after the plug; false while it has to wait
function trySelect (jack_name, source)
  local p = pending [jack_name]
  local metadata = defaultMetadata (source)
  if not p or not metadata then
    return false
  end
  if p.configured == false then
    -- the metadata did not exist at the plug: take the current value
    p.configured = configuredName (metadata, p.key) or ""
  end
  if not targetHealthy (p, source) then
    return false
  end
  local now = configuredName (metadata, p.key) or ""
  if now ~= p.configured and now ~= p.target then
    log:notice ("jack plugged: keeping " .. p.key .. " = " .. now ..
        ", chosen after the plug")
    return true
  end
  log:notice ("jack plugged: " .. p.key .. " = " .. p.target)
  metadata:set (0, p.key, "Spa:String:JSON",
      Json.Object { ["name"] = p.target }:to_string ())
  return true
end

function settle (jack_name, source)
  local p = pending [jack_name]
  if not p then
    return
  end
  -- the plug as it is now, not as it was when the selection started
  local node = jackNode (jack_name)
  if not node then
    pending [jack_name] = nil
    return
  end
  local devices = objectManager ("device", source)
  if not devices then
    return
  end
  local device_id = node.properties ["device.id"]
  local device = device_id and devices:lookup {
    Constraint { "bound-id", "=", device_id, type = "gobject" },
  } or nil
  if not device or not jackPlugged (device, node) then
    if device then
      plugged [jack_name] = nil
    end
    pending [jack_name] = nil
    return
  end
  if trySelect (jack_name, source) then
    pending [jack_name] = nil
    plugged [jack_name] = true
  end
end

function update (device, node, may_switch, source)
  local name = node.properties ["node.name"]
  if not name then
    return
  end
  local now = jackPlugged (device, node)
  if not now then
    -- unplugged: the next plug selects again, a waiting selection is void
    plugged [name] = nil
    pending [name] = nil
    return
  end
  if plugged [name] then
    return
  end
  if not may_switch then
    plugged [name] = true
    return
  end
  if not pending [name] then
    local key = defaultKey (node)
    local metadata = defaultMetadata (source)
    local target = node.properties ["asahi.jack.default-node"]
    pending [name] = {
      target = target or name,
      key = key,
      configured = metadata and (configuredName (metadata, key) or "") or false,
      law = target ~= nil and node.properties [LAW_PROP] ~= nil,
    }
  end
  settle (name, source)
end

function updateDevice (device, source)
  local id = device ["bound-id"]
  for node in nodes_om:iterate () do
    if tonumber (node.properties ["device.id"]) == id then
      update (device, node, true, source)
    end
  end
end

-- a filter's readiness changed: settle a selection that waits for it, and
-- let WirePlumber choose the defaults again (the candidates changed)
hutils.subscribe (function (name, status)
  local source = Plugin.find ("standard-event-source")
  for jack_name, p in pairs (pending) do
    if p.target == name then
      settle (jack_name, source)
    end
  end
  if source then
    source:call ("schedule-rescan", "default-nodes")
  end
end)

SimpleEventHook {
  name = "default-nodes/asahi-jack-switch-node-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "asahi.jack.switch-on-plug", "=", "true" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    local source = event:get_source ()
    node_names [node.id] = node.properties ["node.name"]
    local device = deviceOf (node, source)
    if device then
      update (device, node, true, source)
    end
  end
}:register ()

SimpleEventHook {
  name = "default-nodes/asahi-jack-switch-node-removed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-removed" },
      Constraint { "asahi.jack.switch-on-plug", "=", "true" },
    },
  },
  execute = function (event)
    -- by the local id recorded at the addition, else by the properties the
    -- event took when it was made
    local id = event:get_subject ().id
    local name = node_names [id] or event:get_properties () ["node.name"]
    node_names [id] = nil
    -- a new node of the same name that is already there keeps its state
    if name and not jackNode (name) then
      plugged [name] = nil
      pending [name] = nil
    end
  end
}:register ()

-- the device of a jack node, when it comes after the node (cold boot)
SimpleEventHook {
  name = "default-nodes/asahi-jack-switch-device-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-added" },
    },
  },
  execute = function (event)
    updateDevice (event:get_subject (), event:get_source ())
  end
}:register ()

SimpleEventHook {
  name = "default-nodes/asahi-jack-switch-routes",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-params-changed" },
      Constraint { "event.subject.param-id", "=", "EnumRoute" },
    },
  },
  execute = function (event)
    updateDevice (event:get_subject (), event:get_source ())
  end
}:register ()

-- the default metadata, when it comes after the plug (cold boot): what
-- WirePlumber restored into it is the default from before the plug
SimpleEventHook {
  name = "default-nodes/asahi-jack-switch-metadata-added",
  after = "default-nodes/metadata-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-added" },
      Constraint { "metadata.name", "=", "default" },
    },
  },
  execute = function (event)
    local source = event:get_source ()
    local metadata = event:get_subject () or defaultMetadata (source)
    if not metadata then
      return
    end
    for _, p in pairs (pending) do
      p.configured = configuredName (metadata, p.key) or ""
    end
    -- plugs not seen yet, then the waiting selections
    for node in nodes_om:iterate () do
      local device = deviceOf (node, source)
      if device then
        update (device, node, true, source)
      end
    end
  end
}:register ()

-- a selection that waits for its target: retry when a node appears
SimpleEventHook {
  name = "default-nodes/asahi-jack-switch-target-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { "media.class", "c", "Audio/Sink", "Audio/Source" },
    },
  },
  execute = function (event)
    local name = event:get_subject ().properties ["node.name"]
    local source = event:get_source ()
    for jack_name, p in pairs (pending) do
      if p.target == name then
        settle (jack_name, source)
      end
    end
  end
}:register ()

-- a jack behind a volume-law filter has something plugged into it
function lawJackPlugged (source)
  for node in nodes_om:iterate () do
    if node.properties [LAW_PROP] and node.properties ["media.class"] == "Audio/Sink" then
      local device = deviceOf (node, source)
      if device and jackPlugged (device, node) then
        return true
      end
    end
  end
  return false
end

-- this Mac's own speakers: a speaker graph or speakerguardd v2 stage in
-- front of them, or the card's speaker node itself (never a Bluetooth or
-- USB sink, whatever its icon)
function builtinSpeakers (props)
  local name = tostring (props ["node.name"] or "")
  local icon = props ["device.icon-name"]
  if props ["media.class"] ~= "Audio/Sink" then
    return false
  end
  if props ["sgv2.machine"] then
    return true
  end
  if name:find ("^alsa_output%.platform%-sound%.") then
    return icon == "audio-speakers" or name:find ("Speaker") ~= nil
  end
  return icon == "audio-speakers" and
      (name:match ("^audio_effect%.j%d+%-convolver$") ~= nil or
       name == "audio_effect.mini-convolver" or name == "audio_effect.studio-convolver")
end

-- never offer a jack node that sits behind a volume-law filter as default,
-- nor a volume-law filter sink that is not ready; and while such a jack is
-- plugged, never this Mac's speakers either. With headphones in, a filter
-- that is not ready yet, has lost readiness or has failed must not hand
-- the default to the speakers: the sound waits (or goes to a sink that is
-- not built in) until the filter is ready, as the speakers leave the
-- output list on macOS while the jack is in use.
SimpleEventHook {
  name = "default-nodes/asahi-skip-volume-law-jack",
  before = { "default-nodes/find-selected-default-node",
             "default-nodes/find-stored-default-node",
             "default-nodes/find-best-default-node" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-default-node" },
    },
  },
  execute = function (event)
    if event:get_properties () ["default-node.type"] ~= "audio.sink" then
      return
    end
    local available = event:get_data ("available-nodes")
    available = available and available:parse ()
    if not available then
      return
    end
    local kept = {}
    local skipped = false
    local plugged_law = lawJackPlugged (event:get_source ())
    for _, props in ipairs (available) do
      local name = props ["node.name"]
      if plugged_law and builtinSpeakers (props) then
        log:debug ("not a default candidate while the jack is plugged: " ..
            tostring (name))
        skipped = true
      elseif props [LAW_PROP] then
        log:debug ("not a default candidate: " .. tostring (name))
        skipped = true
      elseif props [GEN_PROP] and
          not hutils.filter_ready (name, tonumber (props [GEN_PROP])) then
        log:debug ("not a default candidate yet: " .. tostring (name))
        skipped = true
      else
        table.insert (kept, Json.Object (props))
      end
    end
    if skipped then
      event:set_data ("available-nodes", Json.Array (kept))
    end
  end
}:register ()

-- with no default sink, WirePlumber still links a stream to the best
-- target it finds: while a jack behind a volume-law filter is plugged, that
-- target is never this Mac's speakers, unless the stream (or the user, by
-- moving it) named them. A stream left without a target waits as it does
-- when there is no sink at all, and is linked once the filter is ready (or
-- the jack is unplugged).
SimpleEventHook {
  name = "linking/asahi-jack-plugged-no-speakers",
  after = { "linking/find-defined-target",
            "linking/find-audio-group-target",
            "linking/find-filter-target",
            "linking/find-media-role-target",
            "linking/find-media-role-sink-target",
            "linking/find-default-target",
            "linking/find-best-target",
            "linking/get-filter-from-target",
            "linking/asahi-headphone-law-target" },
  before = "linking/prepare-link",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local _, _, si, si_props, si_flags, target =
        lutils:unwrap_select_target_event (event)
    if not target or si_flags.has_defined_target or
        si_props ["media.class"] ~= "Stream/Output/Audio" then
      return
    end
    local tnode = target:get_associated_proxy ("node")
    if not tnode or not builtinSpeakers (tnode.properties) or
        not lawJackPlugged (event:get_source ()) then
      return
    end
    log:info (si, "... " .. tostring (si_props ["node.name"]) ..
        " not linked to " .. tostring (tnode.properties ["node.name"]) ..
        ": headphones are plugged in and their filter is not ready")
    event:set_data ("target", nil)
  end
}:register ()
