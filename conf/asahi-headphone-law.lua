-- SPDX-License-Identifier: MIT
--
-- Give a headphone jack the volume law of macOS through a filter in front of
-- it, and keep the jack silent whenever that filter cannot do its job.
--
-- The desktop's volume slider is cubic, and the jack's DAC follows it in
-- dB: 60 * log10 (slider). macOS uses -63.5 * (1 - sqrt (slider)), which
-- is up to 25 dB louder at the low steps. For a jack node that sets
-- asahi.headphones.filter-path (a filter-chain JSON file), this script
-- loads that filter-chain while something is plugged into the jack, and
-- unloads it on unplug. The filter's sink is what the user sees and sets;
-- its graph turns the slider into the macOS gain, per channel.
--
-- Every load is a new generation: its two nodes carry the generation and
-- the jack's name as properties, and only the nodes of the current
-- generation count. A node counts as the filter's only if its owner is a
-- PipeWire client of WirePlumber's own process (the client's
-- pipewire.sec.pid, which the server sets and no client can change, is the
-- one of WirePlumber's own client), both nodes have the same owner, and no
-- second node claims the same role. The filter-chain runs inside
-- WirePlumber but connects to PipeWire on a core of its own, so its owner
-- is a client of WirePlumber's process, never WirePlumber's own client.
-- A node whose owner's client (or WirePlumber's own) is not known yet
-- waits, and the filter is not ready meanwhile; the arrival of a client
-- admits it, or turns it away.
-- The filter's playback stream is
-- bound to the jack node (the file's target.object is replaced by the
-- node's actual name), never falls back to another sink and never moves
-- (the file must set node.dont-fallback and node.dont-move).
--
-- Behind the filter the DAC sits at full scale, so nothing but the
-- filter's playback stream may play into the jack node. The node is hidden
-- from clients, asahi-jack-switch.lua never offers it as default, and the
-- linking hooks below turn away every other stream that WirePlumber would
-- link to it (a target named by the stream or remembered for it, or the
-- best target when no default applies). A direct link that exists anyway
-- is removed before the route opens.
--
-- For the jack's output route, named by the device property
-- asahi.headphones.route, the route props are set to unity on every channel
-- before WirePlumber applies the route (after its stored props and those
-- of asahi-unplugged-routes.lua are composed), and again whenever
-- something changes them. The route is muted until the filter is ready:
--  - the migration below is decided (it is not pending);
--  - its sink reported the volume and mute it was given (the restore of
--    asahi-restore-volume.lua, the first-use volume, or the migration
--    below), in a report that came after the node appeared;
--  - its playback stream reported unity, unmuted, on every channel it has;
--  - the playback stream is linked to this jack node and nothing else, by
--    one port link per channel of its audio.position (each output port to
--    the input port of the same channel, both ports known by their
--    audio.channel: FL to FL and FR to FR), every link negotiated (paused
--    or active), and no other node is linked to the jack (a port that
--    arrives after its link evaluates again);
--  - neither node, nor the jack node, is in the error state, from the
--    moment each appeared.
-- Readiness that is lost mutes the route again; the mute is sent even when
-- the route last reported muted, if the last command to the route was an
-- unmute (its report may still be on its way), and even when the route is
-- not reported yet (a selection that activates it), by the index the
-- unmute was sent to. Only a Route report that the device made after it
-- applied the unmute (one that reached this script after a round trip that
-- followed the command) can show that the device moved on from the route;
-- an older report that comes late never does. A filter that is not ready
-- within CONFIRM_MS of its load (or of losing readiness), whose node fails
-- or goes away, is unloaded, and the jack stays muted until it is plugged
-- in again; so a failed sink never stays selected while the jack is muted.
--
-- The first time the route is taken over, the volume and mute that
-- WirePlumber stored for it move to the filter's sink, unless that sink
-- had a stored volume of its own. A stored record counts by its presence
-- (a saved 100 % unmuted, or a mute alone, moves too). The migration
-- counts as done only once the sink has reported the moved values and
-- asahi-restore-volume.lua has written them to its state file (a write
-- that fails keeps it pending, and the route muted); the values to move
-- are written to the disk before the sink is given them (if that fails,
-- the sink is not touched). The stored props come from a selection of the
-- route at this plug while device.restore-routes is on, or, when none came
-- by, from what asahi-unplugged-routes.lua holds in memory, else from
-- WirePlumber's state file once a route change has had time to reach it.
-- With device.restore-routes off, nothing moves at this plug. Until
-- then it is pending (with the values to move, once they are known), and an
-- interrupted one is resumed with the same values at the next plug if the
-- sink still holds what it held before. A done migration keeps the values
-- it moved: if the sink comes back with no stored record at all (its state
-- file lost the write), they are moved again.
--
-- Removed objects: WirePlumber may run a removal hook after the proxy is
-- gone, when its properties are empty and its bound id is invalid (and the
-- number may already belong to a new object). Every removal is matched by
-- the object's local id (WpObject id), recorded when it was added.

cutils = require ("common-utils")
lutils = require ("linking-utils")
futils = require ("filter-utils")
devinfo = require ("device-info-cache")
hutils = require ("asahi-headphone-utils")
log = Log.open_topic ("s-device")

PATH_PROP = "asahi.headphones.filter-path"
ROUTE_PROP = "asahi.headphones.route"
GEN_PROP = "asahi.headphones.generation"
JACK_PROP = "asahi.headphones.jack"
CONFIRM_MS = 5000
FIRST_USE_VOLUME = 0.015625 -- 25 % on a cubic slider, -31.75 dB
TOLERANCE = 1e-4
-- WirePlumber writes a state file 1000 ms after the last save request
-- (WpState's save_after_timeout, restarted by each request); state-routes.lua
-- requests one at each Route report, after a round trip. A route change
-- reaches the default-routes file only after a quiet time this long
ROUTE_SAVE_US = 1500000

-- the generation of the last filter load
generation = 0

-- jack node name -> { name, node_id (bound id of the jack node), obj (its
--   local object id), device_id, cpd, path, failed, raw_error, module, gen,
--   capture, playback (the filter's node names), cap, pb (endpoints: { id,
--   obj, node, client, channels, positions, intended = { vols, mute },
--   last, confirmed, ok, state_ok }), verdict, timer, mig, legacy (what a
--   selection of the route carried while it was plugged in: { present,
--   channelVolumes, volume, mute }; scoped to legacy_dev_obj and forgotten
--   at unplug, device replacement, and device.restore-routes changes) }
jacks = {}

-- local object id -> what a removal needs, recorded at the addition:
-- jack nodes (-> jack name), filter nodes (-> { jack, role, gen }) and
-- links (-> { in_id, out_id })
jack_objs = {}
endpoint_objs = {}
link_objs = {}

-- "<device object id>:<card profile device>" -> the last command to the
-- jack's route (by the route selection below or by a direct write):
-- { index, device (card profile device), mute, channels, select,
-- after_sync1, settled }. The index lets a mute override an unmute the
-- device has not reported yet, even while the cached Route list still shows
-- the route selected before it. settled becomes true once a second round
-- trip after the server applied the command completes (guaranteeing the
-- Route parameter cache has caught up to at least that command, or once a
-- post-sync1 Route report arrives).
commanded = {}

-- device local object id -> whether its params-changed signal is watched
route_watch = {}

-- shared default-routes State timer tracker across ALL devices:
-- device/state-routes.lua writes every device's route/profile records
-- through one State("default-routes") object whose single 1000 ms timeout
-- restarts on every save_after_timeout() from any device. dirty is true
-- once a law route reported save=true since the last quiet ROUTE_SAVE_US;
-- last advances on any device's Route report while dirty.
shared_route_save = { dirty = false, last = nil }

-- links whose state is watched, and links being removed (by object id)
watched_links = {}
purging = {}

state = State ("asahi-headphone-law")
state_table = state:load ()

-- the nodes of a current filter generation whose owner is not known yet:
-- admitted (or turned away) once the clients are known
local admitWaiting

clients_om = ObjectManager {
  Interest { type = "client" }
}

local function hideFromClients (bound_id)
  for client in clients_om:iterate () do
    if not client.properties ["wireplumber.daemon"] then
      client:update_permissions { [bound_id] = "-" }
    end
  end
end

clients_om:connect ("object-added", function (_, client)
  if not client.properties ["wireplumber.daemon"] then
    for _, j in pairs (jacks) do
      client:update_permissions { [j.node_id] = "-" }
    end
  end
  -- WirePlumber's own client or the filter's may come after the filter's
  -- nodes
  admitWaiting ()
end)
clients_om:activate ()

local function clientById (id)
  return id and clients_om:lookup {
    Constraint { "bound-id", "=", id, type = "gobject" },
  } or nil
end

-- the process of WirePlumber's own PipeWire client, as the server saw it
-- connect (pipewire.sec.pid: set by the server, refused from clients)
local function ownPid ()
  local ok, own = pcall (Core.get_own_bound_id)
  if not ok or type (own) ~= "number" then
    return nil
  end
  local client = clientById (own)
  local pid = client and client.properties ["pipewire.sec.pid"]
  return (pid ~= nil and pid ~= "") and pid or nil
end

-- whether a node's owner (its client.id, which the server sets) is a
-- client of WirePlumber's own process: "trusted", "untrusted", or
-- "unknown" while the owner's client or WirePlumber's own client is not
-- known here yet (the object manager can add a client after its nodes)
local function ownerStatus (client_id)
  local id = tonumber (client_id)
  if not id then
    return "untrusted"
  end
  local client = clientById (id)
  if not client then
    return "unknown"
  end
  local pid = ownPid ()
  if not pid then
    return "unknown"
  end
  return client.properties ["pipewire.sec.pid"] == pid and "trusted" or
      "untrusted"
end

local function trustedOwner (client_id)
  return ownerStatus (client_id) == "trusted"
end

local function objectManager (kind, source)
  local om
  if source then
    local ok, res = pcall (source.call, source, "get-object-manager", kind)
    if ok then
      om = res
    end
  end
  if om then
    return om
  end
  local plugin = Plugin.find ("standard-event-source")
  if not plugin or plugin == source then
    return nil
  end
  return plugin:call ("get-object-manager", kind)
end

local function deviceById (id, source)
  local devices_om = objectManager ("device", source)
  if not devices_om then
    return nil
  end
  return devices_om:lookup {
    Constraint { "bound-id", "=", id, type = "gobject" },
  }
end

local function scheduleRescan (context, source)
  if source then
    local ok = pcall (source.call, source, "schedule-rescan", context)
    if ok then
      return
    end
  end
  local plugin = Plugin.find ("standard-event-source")
  if plugin and plugin ~= source then
    plugin:call ("schedule-rescan", context)
  end
end

local function isLawRoute (device, route)
  local name = device.properties [ROUTE_PROP]
  return name ~= nil and route.direction == "Output" and route.name == name
end

local function jackForRoute (device_id, cpd)
  for _, j in pairs (jacks) do
    if j.device_id == device_id and j.cpd == cpd then
      return j
    end
  end
  return nil
end

local function finite (v)
  return type (v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- ACP and the adapter report back the float they were given; allow for a
-- rounding step so that a report never starts another write
local function isUnity (v)
  return finite (v) and math.abs (v - 1.0) < TOLERANCE
end

local function validVolumes (vols)
  if type (vols) ~= "table" or #vols == 0 then
    return false
  end
  for _, v in ipairs (vols) do
    if not finite (v) or v < 0.0 then
      return false
    end
  end
  return true
end

local function copyList (t)
  local out = {}
  for i, v in ipairs (t) do
    out [i] = v
  end
  return out
end

local function fill (value, n)
  local out = {}
  for i = 1, n do
    out [i] = value
  end
  return out
end

-- { vols, mute } states
local function sameState (a, b)
  if type (a) ~= "table" or type (b) ~= "table" or a.mute ~= b.mute or
      type (a.vols) ~= "table" or type (b.vols) ~= "table" or
      #a.vols ~= #b.vols then
    return false
  end
  for i = 1, #a.vols do
    local x, y = a.vols [i], b.vols [i]
    if not finite (x) or not finite (y) then
      return false
    end
    -- a silent channel is exactly zero (PipeWire's zero-volume soft mute):
    -- a small volume is not silence
    if x == 0.0 or y == 0.0 then
      if x ~= y then
        return false
      end
    elseif math.abs (x - y) > TOLERANCE then
      return false
    end
  end
  return true
end

local function stateText (s)
  if not s then
    return "?"
  end
  local parts = {}
  for _, v in ipairs (s.vols) do
    table.insert (parts, string.format ("%.6f", v))
  end
  return "[" .. table.concat (parts, ", ") .. "] " ..
      (s.mute and "muted" or "unmuted")
end

local function ready (j)
  return j ~= nil and j.module ~= nil and j.verdict == true
end

local function routePlugged (device, cpd)
  for p in device:iterate_params ("EnumRoute") do
    local route = cutils.parseParam (p, "EnumRoute")
    if route and isLawRoute (device, route) and type (route.devices) == "table" and
        cutils.arrayContains (route.devices, cpd) then
      return route.available == "yes"
    end
  end
  return false
end

-- channel volumes and mute of the first Props object with channel volumes
-- (the converter's, which holds the node's volume)
local function propsFrom (iter, it_state)
  for p in iter, it_state do
    local props = cutils.parseParam (p, "Props")
    if props and type (props.channelVolumes) == "table" and
        #props.channelVolumes > 0 then
      return copyList (props.channelVolumes), props.mute
    end
  end
  return nil, nil
end

local function writeProps (node, vols, mute)
  local pod = { "Spa:Float" }
  for _, v in ipairs (vols) do
    table.insert (pod, v)
  end
  node:set_param ("Props", Pod.Object {
    "Spa:Pod:Object:Param:Props", "Props",
    mute = mute,
    channelVolumes = Pod.Array (pod),
  })
end

-- the filter-chain arguments: the playback bound to the jack node, both
-- nodes tagged with the jack and the generation
local function filterArgs (path, jack_name, gen)
  local conf = Conf (path, {
    ["as-section"] = "node.software-dsp.graph",
    ["no-fragments"] = true,
  })
  local err = conf:open ()
  if err then
    return nil, "cannot open " .. path .. ": " .. tostring (err)
  end
  local json = conf:get_section_as_json ("node.software-dsp.graph")
  if not json or not json:is_object () then
    return nil, path .. " holds no JSON object"
  end
  local graph = json:parse ()
  local cprops = graph ["capture.props"]
  local pprops = graph ["playback.props"]
  local capture = type (cprops) == "table" and cprops ["node.name"]
  local playback = type (pprops) == "table" and pprops ["node.name"]
  if not capture or not playback then
    return nil, path .. " names no capture or playback node"
  end
  if pprops ["node.dont-move"] ~= true or pprops ["node.dont-fallback"] ~= true then
    return nil, path .. " must set node.dont-move and node.dont-fallback " ..
        "to true in playback.props"
  end

  local quoted = '"' .. (jack_name:gsub ('[\\"]', '\\%0')) .. '"'
  local args, n = json:to_string ():gsub ('("target%.object"%s*:%s*)"[^"]*"',
      function (prefix) return prefix .. quoted end)
  if n ~= 1 then
    return nil, path .. " must set target.object exactly once (in playback.props)"
  end
  local tag = string.format ('"%s": %d, "%s": %s, ', GEN_PROP, gen, JACK_PROP, quoted)
  for _, section in ipairs ({ "capture", "playback" }) do
    args, n = args:gsub ('("' .. section .. '%.props"%s*:%s*{)',
        function (open) return open .. tag end)
    if n ~= 1 then
      return nil, path .. " must hold " .. section .. ".props exactly once"
    end
  end
  return args, capture, playback
end

local function routeVolumes (props, device, route_index)
  local n = type (props.channelVolumes) == "table" and #props.channelVolumes or 0
  if n == 0 then
    for p in device:iterate_params ("Route") do
      local r = cutils.parseParam (p, "Route")
      if r and r.index == route_index and r.props and
          type (r.props.properties.channelVolumes) == "table" then
        n = #r.props.properties.channelVolumes
      end
    end
  end
  return fill (1.0, math.max (n, 2))
end

local function commandKey (device, cpd)
  return tostring (device.id) .. ":" .. tostring (cpd)
end

-- watch Route params-changed on the device so a post-sync1 Route report
-- settles any command waiting on the cache to catch up
local function watchRoutes (device)
  local obj = device.id
  if route_watch [obj] then
    return
  end
  route_watch [obj] = true
  local prefix = tostring (obj) .. ":"
  device:connect ("params-changed", function (_, id)
    if id == "Route" then
      for key, cmd in pairs (commanded) do
        if key:sub (1, #prefix) == prefix and cmd.after_sync1 then
          cmd.settled = true
        end
      end
    end
  end)
end

-- the first round trip after set_param("Route") has completed, so the server
-- has applied the command and delivered any info(PARAMS) update causing
-- WirePlumber to queue enum_params("Route"). A second round trip settles
-- unconditionally once that cache refresh has returned (even if a later
-- client already switched away before the follow-up hook ran, or if the
-- set_param was a no-op that emitted no Route event).
local function settleAfterSync1 (key, cmd)
  cmd.after_sync1 = true
  Core.sync (function ()
    if commanded [key] == cmd then
      cmd.settled = true
    end
  end)
end

-- send the jack's route unity on every channel, muted or not, and record
-- the command
local function commandRoute (device, index, cpd, channels, mute, with_volume)
  watchRoutes (device)
  local n = math.max (channels or 0, 2)
  local unity = { "Spa:Float" }
  for _ = 1, n do
    table.insert (unity, 1.0)
  end
  local props = {
    "Spa:Pod:Object:Param:Props", "Route",
    mute = mute,
    channelVolumes = Pod.Array (unity),
  }
  if with_volume then
    props.volume = 1.0
  end
  local key = commandKey (device, cpd)
  local cmd = { index = index, device = cpd, mute = mute, channels = n,
                after_sync1 = false, settled = false }
  commanded [key] = cmd
  device:set_param ("Route", Pod.Object {
    "Spa:Pod:Object:Param:Route", "Route",
    index = index,
    device = cpd,
    props = Pod.Object (props),
  })
  Core.sync (function ()
    if commanded [key] == cmd then
      settleAfterSync1 (key, cmd)
    end
  end)
end

-- set the props of the jack's output route if they are not what they must
-- be: unity on every channel, muted unless the filter is ready
function applyRoutePolicy (device)
  watchRoutes (device)
  -- card profile devices whose jack route the cached Route list shows
  local listed = {}
  for p in device:iterate_params ("Route") do
    local route = cutils.parseParam (p, "Route")
    if not route or not isLawRoute (device, route) or not route.props then
      goto next_route
    end

    do
      listed [route.device] = true
      local pr = route.props.properties
      local want_mute = not ready (jackForRoute (device ["bound-id"], route.device))
      local vols = type (pr.channelVolumes) == "table" and pr.channelVolumes or {}
      local ok = #vols > 0 and pr.mute == want_mute and
          (pr.volume == nil or isUnity (pr.volume))
      for _, v in ipairs (vols) do
        if not isUnity (v) then
          ok = false
        end
      end
      -- the report may predate the last command: an unmute that was sent
      -- is overridden even while the route still reports muted
      local cmd = commanded [commandKey (device, route.device)]
      if ok and cmd ~= nil and cmd.mute ~= want_mute then
        ok = false
      end
      if ok then
        goto next_route
      end

      log:info (device, string.format ("headphone route %s: unity, %s",
          route.name, want_mute and "muted (filter not ready)" or "unmuted"))
      commandRoute (device, route.index, route.device, #vols, want_mute,
          pr.volume ~= nil)
    end

    ::next_route::
  end

  -- an unmute sent to a jack route that the cached Route list does not show
  -- (a selection that activates the route has not been reported, or the
  -- list is older than the command): the device may still apply it, or
  -- have applied it, so a revoked readiness overrides it by the index it
  -- was sent with. Only a list reported after the device applied the
  -- unmute shows that the device moved on from the route since; then the
  -- route is not selected again
  local prefix = tostring (device.id) .. ":"
  for key, cmd in pairs (commanded) do
    if key:sub (1, #prefix) == prefix and not listed [cmd.device] and
        cmd.mute == false and not cmd.settled and
        not ready (jackForRoute (device ["bound-id"], cmd.device)) then
      log:info (device, string.format ("headphone route %s (not reported " ..
          "yet): unity, muted (filter not ready)", tostring (cmd.index)))
      commandRoute (device, cmd.index, cmd.device, cmd.channels, true, false)
    end
  end
end

local function remute (j, source)
  local device = deviceById (j.device_id, source)
  if device then
    applyRoutePolicy (device)
  end
end

local function publish (j)
  if j.capture then
    hutils.set_filter_status (j.capture, {
      ready = ready (j),
      gen = j.gen,
      capture_id = j.cap and j.cap.id or nil,
      jack = j.name,
    })
  end
end

local function retire (j)
  if j.timer then
    j.timer:destroy ()
    j.timer = nil
  end
  if j.module then
    -- unload now: waiting for the object to be collected would leave the
    -- filter's sink available, and default, after the unplug
    log:info ("unloading the volume-law filter of " .. j.name ..
        " (generation " .. tostring (j.gen) .. ")")
    j.module:unload ()
  end
  j.module = nil
  if j.mig and j.mig.defer then
    j.mig.defer:destroy ()
  end
  -- what a selection carried belongs to this plug
  j.legacy, j.legacy_dev_obj = nil, nil
  j.cap, j.pb, j.verdict, j.mig, j.waiting = nil, nil, false, nil, nil
  publish (j)
end

-- the filter cannot do its job: unload it, and keep the jack muted until
-- it is plugged in again
local function fail (j, why, source)
  if not j.module then
    return
  end
  log:warning ("volume-law filter of " .. j.name .. " (generation " ..
      tostring (j.gen) .. ") failed: " .. why ..
      "; the jack stays muted until it is plugged in again")
  retire (j)
  j.failed = true
  remute (j, source)
end

local function armTimer (j, source)
  if j.timer then
    j.timer:destroy ()
  end
  local gen = j.gen
  j.timer = Core.timeout_add (CONFIRM_MS, function ()
    if jacks [j.name] == j and j.gen == gen then
      j.timer = nil
      if j.module and not j.verdict then
        fail (j, "not ready within " .. CONFIRM_MS .. " ms", source)
      end
    end
    return false
  end)
end

local function loadFilter (j, source)
  generation = generation + 1
  local gen = generation
  local args, capture, playback = filterArgs (j.path, j.name, gen)
  if not args then
    log:warning ("volume-law filter of " .. j.name .. " not loaded: " .. capture)
    j.failed = true
    return
  end
  j.capture, j.playback, j.gen = capture, playback, gen
  if j.mig and j.mig.defer then
    j.mig.defer:destroy ()
  end
  j.cap, j.pb, j.verdict, j.mig, j.waiting = nil, nil, false, nil, nil
  local ok, module = pcall (LocalModule, "libpipewire-module-filter-chain", args, {})
  if not ok or not module then
    log:warning ("volume-law filter of " .. j.name .. " failed to load: " ..
        tostring (module))
    j.failed = true
    publish (j)
    return
  end
  log:info ("loaded the volume-law filter of " .. j.name .. " from " .. j.path ..
      " (generation " .. gen .. ")")
  j.module = module
  armTimer (j, source)
  publish (j)
end

local tryMigrate

-- load or unload the filter of a jack node to match its route
function reconcile (j, source, device)
  device = device or deviceById (j.device_id, source)
  if not device then
    -- device-added reconciles once the device is there
    return
  end
  if routePlugged (device, j.cpd) then
    if not j.module and not j.failed then
      loadFilter (j, source)
    elseif j.module and j.mig and (j.mig.plan or j.mig.need_device) then
      tryMigrate (j, source, device)
    end
  else
    retire (j)
    -- a failed filter is tried again at the next plug
    j.failed = nil
  end
  applyRoutePolicy (device)
end

-- the jack and role of a node of a current filter generation, by the tags
-- the filter's nodes carry
local function filterEndpoint (props)
  local j = jacks [props [JACK_PROP] or ""]
  local gen = tonumber (props [GEN_PROP])
  if not j or not j.module or gen ~= j.gen then
    return nil, nil
  end
  local name = props ["node.name"]
  if name == j.capture and props ["media.class"] == "Audio/Sink" then
    return j, "cap"
  elseif name == j.playback and props ["media.class"] == "Stream/Output/Audio" then
    return j, "pb"
  end
  return nil, nil
end

-- the jack and role of a current endpoint, by the node's local object id
local function endpointByObj (obj_id)
  local e = obj_id and endpoint_objs [obj_id]
  local j = e and jacks [e.jack]
  if j and j.module and j.gen == e.gen and j [e.role] and
      j [e.role].obj == obj_id then
    return j, e.role
  end
  return nil, nil
end

-- the current jack of a jack node, by the node's local object id
local function jackByObj (obj_id)
  local name = obj_id and jack_objs [obj_id]
  local j = name and jacks [name]
  if j and j.obj == obj_id then
    return j
  end
  return nil
end

-- a node state that is not an error (creating, suspended, idle, running)
local function validState (s)
  return s == "creating" or s == "suspended" or s == "idle" or s == "running"
end

-- whether a node is the admitted playback stream of the jack's current
-- filter: the very node, with the owner it was admitted with
local function allowedPlayback (j, props, node_id)
  local owner, role = filterEndpoint (props)
  return owner == j and role == "pb" and j.pb ~= nil and
      j.pb.id == node_id and tonumber (props ["client.id"]) == j.pb.client
end

local function guardedJack (node_id)
  for _, j in pairs (jacks) do
    if j.node_id == node_id then
      return j
    end
  end
  return nil
end

local function lookupSiLink (si_om, si_id, si_target_id)
  return si_om:lookup {
    type = "SiLink",
    Constraint { "out.item.id", "=", si_id },
    Constraint { "in.item.id", "=", si_target_id },
  } or si_om:lookup {
    type = "SiLink",
    Constraint { "in.item.id", "=", si_id },
    Constraint { "out.item.id", "=", si_target_id },
  }
end

local function unlinkDirect (j, out_id, link, source)
  if purging [link.id] then
    return
  end
  purging [link.id] = true
  log:warning (string.format (
      "removing the direct link from node %s to %s: only its volume-law " ..
      "filter plays there", tostring (out_id), j.name))
  local si_om = objectManager ("session-item", source)
  local out_si = si_om and si_om:lookup {
    type = "SiLinkable",
    Constraint { "node.id", "=", tostring (out_id) },
  }
  local in_si = si_om and si_om:lookup {
    type = "SiLinkable",
    Constraint { "node.id", "=", tostring (j.node_id) },
  }
  local silink = out_si and in_si and lookupSiLink (si_om, out_si.id, in_si.id)
  if silink then
    local flags = lutils:get_flags (out_si.id)
    if flags.peer_id == in_si.id then
      flags.peer_id = nil
    end
    if silink.properties:get_boolean ("is.role.policy.link") then
      local ok, err = pcall (lutils.clearPriorityMediaRoleLink, silink)
      if not ok then
        log:warning ("cannot clear priority media role link: " .. tostring (err))
      end
    end
    silink:remove ()
  else
    link:request_destroy ()
  end
  -- the stream gets a new target, which the hooks below keep off the jack
  scheduleRescan ("linking", source)
end

-- remove every link into the jack node but the filter's own; true if
-- there was one (or if links/nodes cannot be inspected)
local function purgeDirectLinks (j, source)
  local links_om = objectManager ("link", source)
  if not links_om then
    return true
  end
  local nodes_om = objectManager ("node", source)
  local found = false
  for l in links_om:iterate () do
    local p = l.properties
    local out_id = tonumber (p ["link.output.node"])
    if tonumber (p ["link.input.node"]) == j.node_id then
      if not nodes_om then
        found = true
        if not j.pb or out_id ~= j.pb.id then
          unlinkDirect (j, out_id, l, source)
        end
      else
        local out = nodes_om:lookup {
          Constraint { "bound-id", "=", out_id, type = "gobject" },
        }
        if not out or not allowedPlayback (j, out.properties, out_id) then
          found = true
          unlinkDirect (j, out_id, l, source)
        end
      end
    end
  end
  return found
end

local evaluate

local function watchLink (l, source)
  if watched_links [l.id] then
    return
  end
  watched_links [l.id] = true
  l:connect ("state-changed", function (_, old_state, new_state)
    log:debug ("link " .. tostring (l.id) .. ": " .. tostring (old_state) ..
        " -> " .. tostring (new_state))
    for _, j in pairs (jacks) do
      if j.module then
        evaluate (j, source)
      end
    end
  end)
end

-- the channel a port of the given node names (audio.channel), or nil while
-- the port, or its channel, is not known
local function portChannel (port_id, node_id, source)
  local ports_om = port_id and objectManager ("port", source)
  local port = ports_om and ports_om:lookup {
    Constraint { "bound-id", "=", port_id, type = "gobject" },
  }
  if not port or tonumber (port.properties ["node.id"]) ~= node_id then
    return nil
  end
  local channel = port.properties ["audio.channel"]
  return (channel ~= nil and channel ~= "") and channel or nil
end

-- the channels the playback stream must carry into the jack, each once
local function expectedChannels (ep)
  local list = ep.positions
  if #list == 0 and ep.channels == 2 then
    list = { "FL", "FR" }
  end
  if #list ~= ep.channels then
    return nil
  end
  local set = {}
  for _, pos in ipairs (list) do
    if set [pos] then
      return nil
    end
    set [pos] = true
  end
  return set, #list
end

-- the playback stream's actual peer: the jack node, and nothing else, by
-- one negotiated port link per channel, each from the stream's port of a
-- channel into the jack's port of the same channel (FL to FL, FR to FR),
-- both ports known by their channel
local function playbackLinked (j, source)
  local want, n_want = expectedChannels (j.pb)
  if not want then
    log:warning (string.format ("the volume-law filter of %s names no " ..
        "usable channel positions", j.name))
    return false
  end
  local links_om = objectManager ("link", source)
  if not links_om then
    return false
  end
  local outs, ins, covered = {}, {}, {}
  local n_out, n_in, n_links = 0, 0, 0
  local links = {}
  for l in links_om:iterate () do
    if tonumber (l.properties ["link.output.node"]) == j.pb.id then
      -- every link of the stream: a state change of any evaluates again
      watchLink (l, source)
      table.insert (links, l)
    end
  end
  for _, l in ipairs (links) do
    local p = l.properties
    do
      if tonumber (p ["link.input.node"]) ~= j.node_id then
        log:warning (string.format ("the volume-law filter of %s plays into " ..
            "node %s, not the jack", j.name, tostring (p ["link.input.node"])))
        return false
      end
      -- negotiated: paused (an idle passive link) or active; init,
      -- negotiating and allocating are not there yet, error and unlinked
      -- carry nothing
      local link_state = l ["state"]
      if link_state ~= "paused" and link_state ~= "active" then
        return false
      end
      local op = tonumber (p ["link.output.port"])
      local ip = tonumber (p ["link.input.port"])
      if not op or not ip then
        return false
      end
      if outs [op] or ins [ip] then
        -- a port in two links: one of them carries a second channel
        return false
      end
      outs [op], n_out = true, n_out + 1
      ins [ip], n_in = true, n_in + 1
      n_links = n_links + 1
      -- a port whose channel is not known yet is no verdict: the port's
      -- arrival evaluates again
      local oc, ic = portChannel (op, j.pb.id, source),
          portChannel (ip, j.node_id, source)
      if not oc or not ic then
        return false
      end
      if oc ~= ic then
        log:warning (string.format ("the volume-law filter of %s plays its " ..
            "%s into the jack's %s", j.name, oc, ic))
        return false
      end
      if not want [oc] or covered [oc] then
        return false
      end
      covered [oc] = true
    end
  end
  -- every channel of the stream, each by exactly one link
  if n_links ~= n_want or n_out ~= n_want or n_in ~= n_want then
    return false
  end
  for pos in pairs (want) do
    if not covered [pos] then
      return false
    end
  end
  return true
end

local function endpointReady (ep)
  return ep ~= nil and ep.confirmed and ep.ok and ep.state_ok
end

evaluate = function (j, source)
  if jacks [j.name] ~= j then
    return
  end
  if j.mig and (j.mig.plan or j.mig.need_device) then
    tryMigrate (j, source)
    if jacks [j.name] ~= j then
      return
    end
  end
  -- the jack node belongs to the filter's playback alone, whatever the
  -- state of the filter
  local direct = purgeDirectLinks (j, source)
  -- a pending migration may still change the sink's volume and mute; a
  -- node that claims a role while its owner is unknown may be a second one
  local ok = j.module ~= nil and not j.raw_error and not direct and
      j.mig == nil and (j.waiting == nil or next (j.waiting) == nil) and
      endpointReady (j.cap) and endpointReady (j.pb) and
      j.cap.client ~= nil and j.cap.client == j.pb.client and
      trustedOwner (j.cap.client)
  if ok then
    ok = playbackLinked (j, source)
  end
  if ok ~= (j.verdict == true) then
    local was = j.verdict
    j.verdict = ok
    if ok then
      if j.timer then
        j.timer:destroy ()
        j.timer = nil
      end
      log:info ("volume-law filter of " .. j.name .. " ready (generation " ..
          tostring (j.gen) .. ")")
    elseif was and j.module then
      log:info ("volume-law filter of " .. j.name .. " no longer ready")
      armTimer (j, source)
    end
    publish (j)
  end
  remute (j, source)
end

-- migration of the route's stored props to the filter's sink

local function lawKey (j, source, device)
  device = device or deviceById (j.device_id, source)
  local route = device and device.properties [ROUTE_PROP]
  local name = device and device.properties ["device.name"]
  return route and name and (name .. ":" .. route) or nil
end

local function stateFromJson (t)
  if type (t) ~= "table" or not validVolumes (t.channelVolumes) or
      type (t.mute) ~= "boolean" then
    return nil
  end
  return { vols = copyList (t.channelVolumes), mute = t.mute }
end

local function stateToJson (s)
  return Json.Object {
    channelVolumes = Json.Array (copyList (s.vols)),
    mute = s.mute,
  }
end

-- nil (never seen), { status = "kept" }, { status = "done", expect,
-- target } (expect and target nil for a record without them), or
-- { status = "pending", expect, target }
local function migState (key)
  local v = state_table [key]
  if v == nil then
    return nil
  elseif v == "migrated" or v == "done" then
    return { status = "done" }
  elseif v == "kept" then
    return { status = "kept" }
  end
  local json = Json.Raw (v)
  if json:is_object () then
    local t = json:parse ()
    if t.status == "pending" or t.status == "done" then
      return { status = t.status, expect = stateFromJson (t.expect),
               target = stateFromJson (t.target) }
    end
  end
  -- unknown: never migrate over it
  return { status = "done" }
end

-- the decision is written to the disk at once: the order of this file's
-- writes and of asahi-restore-volume.lua's is what a restart recovers from.
-- A write that fails leaves the table as it was: what migState reads in
-- this process is always what the disk holds
local function setMig (key, value)
  local old = state_table [key]
  if type (value) == "table" then
    local o = { status = value.status or "pending" }
    if value.expect then
      o.expect = stateToJson (value.expect)
    end
    if value.target then
      o.target = stateToJson (value.target)
    end
    state_table [key] = Json.Object (o):to_string ()
  else
    state_table [key] = value
  end
  local ok, err = state:save (state_table)
  if not ok then
    state_table [key] = old
    log:warning ("cannot save the headphone route migration state: " ..
        tostring (err))
  end
  return ok == true
end

-- the stored route props for a sink that now holds base
local function legacyTarget (rec, base)
  local n = #base.vols
  local src = type (rec.channelVolumes) == "table" and #rec.channelVolumes > 0 and
      rec.channelVolumes or nil
  local vols = {}
  for i = 1, n do
    local v
    if src then
      v = src [i] or src [#src]
    elseif rec.volume ~= nil then
      v = rec.volume
    else
      v = base.vols [i]
    end
    if not finite (v) or v < 0.0 then
      -- unusable: keep the sink's volume
      vols = copyList (base.vols)
      break
    end
    vols [i] = math.min (v, 1.0)
  end
  local mute = base.mute
  if type (rec.mute) == "boolean" then
    mute = rec.mute
  end
  return { vols = vols, mute = mute }
end

-- what WirePlumber stored for a route, from its props as a selection
-- carries them or as a state file holds them (an empty table: nothing)
local function legacyRecord (props)
  local rec = {
    present = props.mute ~= nil or props.volume ~= nil or
        props.channelVolumes ~= nil,
    volume = props.volume,
    mute = props.mute,
  }
  if type (props.channelVolumes) == "table" then
    rec.channelVolumes = copyList (props.channelVolumes)
  end
  return rec
end

local route_states = {}

local function storedRoutes (name)
  route_states [name] = route_states [name] or State (name)
  local ok, t = pcall (function () return route_states [name]:load () end)
  return ok and t or nil
end

local function parsedObject (value)
  local json = type (value) == "string" and Json.Raw (value) or nil
  if json and json:is_object () then
    return json:parse ()
  end
  return nil
end

-- a Route report on ANY device: device/state-routes.lua writes every
-- device's route and profile records through one shared State("default-routes")
-- object whose single 1000 ms timer restarts on every save_after_timeout().
-- So any device's Route report can postpone an already-pending flush of a
-- law route's props until a quiet ROUTE_SAVE_US has elapsed across all devices.
local function noteRouteReport (device)
  local now = GLib.get_monotonic_time ()
  if shared_route_save.dirty and shared_route_save.last and
      now - shared_route_save.last >= ROUTE_SAVE_US then
    -- a quiet ROUTE_SAVE_US elapsed before this event: the prior save flushed
    shared_route_save.dirty = false
  end
  local law_dirty = false
  if device.properties and device.properties [ROUTE_PROP] then
    for p in device:iterate_params ("Route") do
      local route = cutils.parseParam (p, "Route")
      if route and isLawRoute (device, route) and route.save then
        law_dirty = true
      end
    end
  end
  if law_dirty then
    shared_route_save.dirty = true
    shared_route_save.last = now
  elseif shared_route_save.dirty then
    -- another device's Route report can call save_after_timeout() on the
    -- shared default-routes State object and restart its timer
    shared_route_save.last = now
  end
end

-- how long (µs) until a pending law-route change has surely reached the
-- shared default-routes state file; 0 when none can be on its way
local function routeSaveWait ()
  if not shared_route_save.dirty or not shared_route_save.last then
    return 0
  end
  local left = shared_route_save.last + ROUTE_SAVE_US - GLib.get_monotonic_time ()
  if left <= 0 then
    shared_route_save.dirty = false
    return 0
  end
  return left
end

-- what WirePlumber would apply to the jack's route when it selects it, for
-- a plug at which no selection of the route came by (device.restore-routes
-- is on): the props asahi-unplugged-routes.lua stores for the route while
-- it is unavailable (they replace WirePlumber's own at every selection, on
-- devices that set asahi.routes.select-unplugged), read from its memory,
-- else WirePlumber's own (device/state-routes.lua: "<device name>:
-- <direction>:<route name>" in the default-routes state), which only its
-- state file shows: read once a route change has had time to reach it.
-- Returns the record; or nil and the time to wait (µs) before the state
-- files can be read; or nil if the device is not known
local function storedRouteRecord (j, source, device)
  device = device or deviceById (j.device_id, source)
  local dev_name = device and device.properties ["device.name"]
  local route = device and device.properties [ROUTE_PROP]
  if not dev_name or not route then
    return nil
  end
  local key = dev_name .. ":output:" .. route
  local props = nil
  local unplugged = device.properties ["asahi.routes.select-unplugged"] == "true"
  local from = nil
  if unplugged then
    local known, value, pending = hutils.unplugged_record (key)
    if known then
      props = parsedObject (value)
      if props then
        from = "asahi-unplugged-routes (memory" ..
            (pending and ", not on the disk yet)" or ")")
      end
      -- not there: WirePlumber's own record applies
      unplugged = false
    end
  end
  if props == nil then
    local wait = routeSaveWait ()
    if wait > 0 then
      return nil, wait
    end
    if unplugged then
      local t = storedRoutes ("asahi-unplugged-routes")
      props = t and parsedObject (t [key])
      from = props and "asahi-unplugged-routes (state file)" or nil
    end
    if props == nil then
      local t = storedRoutes ("default-routes")
      props = t and parsedObject (t [key])
      from = props and "default-routes (state file)" or nil
    end
  end
  log:info ("headphone route " .. key .. ": no selection delivered its " ..
      "stored props; " .. (props and ("using those of " .. from) or
      "found no stored props"))
  return legacyRecord (props or {})
end

local probe

-- the migration is done once the sink reported its target: the sink's own
-- record is written to the disk first, then the marker, so that a restart
-- in between finds the target on the sink (and resumes the pending marker
-- as applied) and never a done marker over a sink without it
local function finishMigration (j)
  local mig, ep = j.mig, j.cap
  if not (mig and mig.target and ep and ep.confirmed and
      sameState (ep.intended, mig.target)) then
    return
  end
  -- what the sink holds now: the target it acknowledged, or what the user
  -- set on it since (a retry after a failed write must not save the older
  -- target over it)
  local final = ep.last
  if not final or not validVolumes (final.vols) or type (final.mute) ~= "boolean" then
    -- no usable report: the next one tries again
    return
  end
  log:notice ("headphone route " .. mig.key .. ": its volume is now on " ..
      j.capture .. " (" .. stateText (mig.target) .. ")" ..
      (sameState (final, mig.target) and "" or
          ("; the user has set " .. stateText (final) .. " since")))
  -- either write failing keeps the migration pending (and the route
  -- muted): the next report of the sink tries again, and a restart resumes
  -- from what reached the disk
  if not hutils.persist_restored (j.capture, final.vols, final.mute) then
    log:warning ("headphone route " .. mig.key .. ": the volume of " ..
        j.capture .. " could not be saved; the jack stays muted")
    return
  end
  if not setMig (mig.key, { status = "done", expect = mig.expect, target = mig.target }) then
    log:warning ("headphone route " .. mig.key .. ": the finished move could " ..
        "not be saved; the jack stays muted")
    return
  end
  j.mig = nil
end

-- the migration is decided: readiness may follow, once the decision is on
-- the disk (a write that fails keeps it pending and the route muted; the
-- next report of the sink tries again)
local function resolveMigration (j, status, source)
  if status and not setMig (j.mig.key, status) then
    log:warning ("headphone route " .. j.mig.key .. ": the decision (" ..
        status .. ") could not be saved; the jack stays muted")
    evaluate (j, source)
    return
  end
  if j.mig.defer then
    j.mig.defer:destroy ()
  end
  j.mig = nil
  evaluate (j, source)
end

local planMigration

tryMigrate = function (j, source, device)
  local mig, ep = j.mig, j.cap
  if not mig or not ep or not j.module then
    return
  end
  if mig.plan then
    planMigration (j, mig.rec, source, device)
    return
  end
  if mig.keep then
    -- a terminal "kept" decision whose earlier save failed: retry before
    -- allowing readiness
    resolveMigration (j, "kept", source)
    return
  end
  if mig.target and sameState (ep.intended, mig.target) then
    -- applied; done once the sink reports it
    finishMigration (j)
    if not j.mig then
      evaluate (j, source)
    end
    return
  end
  -- a volume the user set on the sink since it appeared stays
  if not sameState (ep.intended, mig.expect) or
      (ep.confirmed and ep.last and not sameState (ep.last, mig.expect)) then
    log:info ("keeping the volume of " .. j.capture ..
        ": it changed before the headphone route's volume could move")
    resolveMigration (j, "kept", source)
    return
  end
  -- a target already chosen (an interrupted migration) is kept: the
  -- route's props may have changed since, the values to move have not
  local target = mig.target
  if not target then
    if not Settings.get_boolean ("device.restore-routes") then
      -- WirePlumber restores no route props now: nothing to take over at
      -- this plug (the pending marker stays, for a plug with it on)
      resolveMigration (j, nil, source)
      return
    end
    local dev = device
    if not dev then
      local devices_om = objectManager ("device", source)
      if not devices_om then
        mig.need_device = true
        return
      end
      dev = devices_om:lookup {
        Constraint { "bound-id", "=", j.device_id, type = "gobject" },
      }
    end
    if j.legacy ~= nil and (not dev or j.legacy_dev_obj ~= dev.id) then
      -- cached selection belonged to a previous device proxy
      j.legacy, j.legacy_dev_obj = nil, nil
    end
    if not dev then
      mig.need_device = true
      return
    end
    mig.need_device = nil
    local rec = j.legacy
    if rec ~= nil and mig.defer then
      -- a selection came before the state files could be read
      mig.defer:destroy ()
      mig.defer = nil
    end
    if rec == nil then
      if mig.defer then
        -- waiting for the state files already
        return
      end
      -- no selection of the route delivered its stored props (WirePlumber
      -- need not select it at this plug): what WirePlumber stored for it
      local wait
      rec, wait = storedRouteRecord (j, source, dev)
      if rec == nil then
        if wait then
          -- a route change may not be on the disk yet: decide once it is,
          -- or at a selection that comes before
          log:info ("headphone route " .. mig.key .. ": waiting " ..
              tostring (math.ceil (wait / 1000)) .. " ms for the state files")
          local gen = j.gen
          mig.defer = Core.timeout_add (math.ceil (wait / 1000), function ()
            if jacks [j.name] == j and j.gen == gen and j.mig == mig then
              mig.defer = nil
              tryMigrate (j, source)
            end
            return false
          end)
        end
        return
      end
    end
    if not rec.present then
      log:info ("headphone route " .. mig.key .. ": no stored volume to move")
      resolveMigration (j, "done", source)
      return
    end
    target = legacyTarget (rec, ep.intended)
    -- on the disk before the sink is given it: if it cannot be saved, the
    -- sink is not touched and the route stays muted (a later call tries
    -- again)
    if not setMig (mig.key, { expect = mig.expect, target = target }) then
      log:warning ("headphone route " .. mig.key .. ": the volume to move " ..
          "could not be saved; the jack stays muted")
      return
    end
    mig.target, mig.unsaved = target, nil
  elseif mig.unsaved then
    -- the pending record (with this target) never reached the disk
    if not setMig (mig.key, { expect = mig.expect, target = target }) then
      log:warning ("headphone route " .. mig.key .. ": the volume to move " ..
          "could not be saved; the jack stays muted")
      return
    end
    mig.unsaved = nil
  end
  if sameState (target, ep.intended) then
    finishMigration (j)
    if not j.mig then
      evaluate (j, source)
    end
    return
  end
  log:notice (ep.node, "moving the headphone route's volume to " .. j.capture ..
      ": " .. stateText (target))
  ep.intended = target
  ep.confirmed, ep.ok = false, false
  writeProps (ep.node, target.vols, target.mute)
  evaluate (j, source)
  probe (j, "cap", source)
end

-- decide, when the sink appears, whether the route's props move to it
-- (or retry once device lookup recovers if it was deferred)
planMigration = function (j, rec, source, device)
  local was_deferred = j.mig ~= nil and j.mig.plan == true
  j.mig = nil
  if not hutils.restore_enabled () then
    if was_deferred then
      evaluate (j, source)
    end
    return
  end
  if not j.cap or not j.module then
    return
  end
  local dev = device or deviceById (j.device_id, source)
  if not dev then
    -- device lookup is temporarily unavailable: keep migration planning
    -- pending (and the jack fail-closed muted) until the device is known
    j.mig = { plan = true, rec = rec }
    return
  end
  local key = lawKey (j, source, dev)
  if not key then
    if was_deferred then
      evaluate (j, source)
    end
    return
  end
  local m = migState (key)
  local now = j.cap.intended
  if m and m.status == "done" and m.expect and m.target and
      rec and rec.source == "default" and sameState (now, m.expect) and
      not sameState (now, m.target) then
    -- the marker reached the disk but the sink's record did not (the sink
    -- has no stored record at all): move the same values again
    log:notice ("headphone route " .. key .. ": " .. j.capture ..
        " lost the moved volume; moving it again")
    m = { status = "pending", expect = m.expect, target = m.target }
    m.unsaved = not setMig (key, m)
  end
  if m and m.status ~= "pending" then
    if was_deferred then
      evaluate (j, source)
    end
    return
  end
  if not m then
    if not rec or rec.source ~= "default" then
      log:info ("keeping the stored volume of " .. j.capture)
      j.mig = { key = key, keep = true }
      resolveMigration (j, "kept", source)
      return
    end
    m = { expect = { vols = copyList (now.vols), mute = now.mute } }
    -- stored now: a restart before the outcome resumes from here; if it
    -- cannot be, the sink is given nothing until it is
    m.unsaved = not setMig (key, m)
  elseif m.target and sameState (now, m.target) then
    -- an earlier plug applied it; confirmed with this restore
  elseif not m.expect or not sameState (now, m.expect) then
    log:info ("keeping the volume of " .. j.capture .. ": it changed since " ..
        "the headphone route's volume was to move")
    j.mig = { key = key, keep = true }
    resolveMigration (j, "kept", source)
    return
  end
  j.mig = { key = key, expect = m.expect, target = m.target, unsaved = m.unsaved }
  tryMigrate (j, source, dev)
end

-- a selection of the jack's route: the props it carries are what
-- WirePlumber stores for the route now, for this plug and this device proxy
-- only, and only while device.restore-routes is on (with it off, they are
-- nothing stored)
local function noteLegacy (j, device, props, source)
  if not j or not (j.module or routePlugged (device, j.cpd)) then
    return
  end
  if Settings.get_boolean ("device.restore-routes") then
    j.legacy = legacyRecord (props)
    j.legacy_dev_obj = device.id
  else
    j.legacy, j.legacy_dev_obj = nil, nil
  end
  -- a selection that comes after the sink appeared
  if j.mig then
    tryMigrate (j, source, device)
  end
end

-- what a selection carried no longer tells what WirePlumber stores; a
-- migration that waits for it decides with the setting as it is now
Settings.subscribe ("device.restore-routes", function ()
  for _, j in pairs (jacks) do
    j.legacy, j.legacy_dev_obj = nil, nil
  end
  for _, j in pairs (jacks) do
    if j.mig and not j.mig.target then
      tryMigrate (j)
    end
  end
end)

-- readiness of the endpoints

-- a report of the node's Props that came from the server after the node
-- appeared (a params-changed event or an enumeration)
local function observe (j, role, vols, mute, source)
  local ep = j [role]
  if not ep then
    return
  end
  if not validVolumes (vols) or type (mute) ~= "boolean" then
    -- the Props are gone or unusable: no verdict holds
    ep.ok, ep.last = false, nil
  else
    ep.last = { vols = vols, mute = mute }
    if role == "pb" then
      -- the filter's playback stream must not attenuate a second time, on
      -- any of its channels; a report of fewer channels than the stream
      -- has is no verdict on the missing ones
      local unity = not mute
      for _, v in ipairs (vols) do
        if not isUnity (v) then
          unity = false
        end
      end
      if not unity then
        log:info (ep.node, "setting the volume-law filter's playback stream to unity")
        ep.intended = { vols = fill (1.0, math.max (#vols, ep.channels)), mute = false }
        writeProps (ep.node, ep.intended.vols, false)
      end
      local complete = unity and #vols >= ep.channels
      if unity and not complete then
        log:warning (ep.node, string.format ("the volume-law filter's playback " ..
            "stream reports %d of its %d channels", #vols, ep.channels))
      end
      ep.ok = complete
      ep.confirmed = ep.confirmed or complete
    else
      -- before the first confirmation, only the values the sink was given
      -- count; after it, whatever the user sets
      if not ep.confirmed and sameState (ep.last, ep.intended) then
        ep.confirmed = true
      end
      ep.ok = ep.confirmed
      if ep.confirmed and j.mig then
        -- completes a move the sink acknowledged, or retries a decision
        -- whose write failed, with this report
        tryMigrate (j, source)
      end
    end
  end
  evaluate (j, source)
end

-- ask the server for the node's Props (the cached ones may predate a write)
probe = function (j, role, source)
  local ep = j [role]
  if not ep then
    return
  end
  local gen, obj = j.gen, ep.obj
  ep.node:enum_params ("Props", function (it, err)
    local cur = jacks [j.name] == j and j.module and j.gen == gen and
        j [role] and j [role].obj == obj
    if not cur then
      return
    end
    if err or not it then
      log:warning (j [role].node, "cannot read the Props of a volume-law " ..
          "filter node: " .. tostring (err) .. "; the jack stays muted")
      j [role].ok = false
      evaluate (j, source)
      return
    end
    local vols, mute = propsFrom (it:iterate ())
    observe (j, role, vols, mute, source)
  end)
end

-- the channel positions a node's audio.position names
local function positionsOf (props)
  local out = {}
  local s = props ["audio.position"]
  if type (s) == "string" then
    for pos in s:gmatch ("[%w_]+") do
      table.insert (out, pos)
    end
  end
  return out
end

local function roleText (role)
  return role == "cap" and "its sink" or "its playback stream"
end

local function addEndpoint (j, role, node, source)
  local id = node ["bound-id"]
  local props = node.properties
  local client = tonumber (props ["client.id"])
  -- the filter's nodes belong to a client of WirePlumber's own process
  local owner = ownerStatus (client)
  if owner == "unknown" then
    -- not admitted and not dropped: a client that arrives later admits it
    -- (or turns it away); until then the filter is not ready
    log:info (node, string.format ("the owner (client %s) of a node of the " ..
        "volume-law filter of %s is not known yet; waiting for it",
        tostring (props ["client.id"]), j.name))
    j.waiting = j.waiting or {}
    j.waiting [node.id] = { node = node, role = role, source = source }
    evaluate (j, source)
    return
  end
  if j.waiting then
    j.waiting [node.id] = nil
  end
  if owner ~= "trusted" then
    log:warning (node, string.format ("node of client %s claims to be the " ..
        "volume-law filter of %s, but that client is not WirePlumber's; ignored",
        tostring (props ["client.id"]), j.name))
    evaluate (j, source)
    return
  end
  if j [role] then
    if j [role].obj ~= node.id then
      -- two nodes of WirePlumber's own claim one role: which one plays is
      -- unknown
      fail (j, "a second node claims to be " .. roleText (role), source)
    end
    return
  end
  local other = j [role == "cap" and "pb" or "cap"]
  if other and other.client ~= client then
    fail (j, "its two nodes have different owners", source)
    return
  end
  local positions = positionsOf (props)
  local n = #positions > 0 and #positions or
      math.max (math.floor (tonumber (props ["audio.channels"]) or 2), 1)
  local ep = { id = id, obj = node.id, node = node, client = client,
               channels = n, positions = positions,
               confirmed = false, ok = false, state_ok = false }
  j [role] = ep
  endpoint_objs [node.id] = { jack = j.name, role = role, gen = j.gen }
  -- a node that is in error already sends no further transition
  local node_state, node_err = node:get_state ()
  if node_state == "error" then
    fail (j, roleText (role) .. " is in error: " .. tostring (node_err), source)
    return
  end
  ep.state_ok = validState (node_state)
  if role == "cap" then
    local rec = hutils.restored (node.id)
    if rec and validVolumes (rec.vols) then
      ep.intended = { vols = copyList (rec.vols), mute = rec.mute == true }
    else
      -- nothing restored the sink: give it its first-use volume
      local v = tonumber (props ["state.default-volume"])
      if not finite (v) or v < 0.0 or v > 1.0 then
        v = FIRST_USE_VOLUME
      end
      ep.intended = { vols = fill (v, n), mute = false }
      writeProps (node, ep.intended.vols, false)
    end
    log:info (node, "volume-law filter sink of " .. j.name .. " (generation " ..
        tostring (j.gen) .. ") must report " .. stateText (ep.intended))
    planMigration (j, rec, source)
  else
    ep.intended = { vols = fill (1.0, n), mute = false }
    -- a select-target that ran before this saw no endpoint
    scheduleRescan ("linking", source)
  end
  evaluate (j, source)
  probe (j, role, source)
end

-- a client arrived: try the waiting nodes of every current filter again
admitWaiting = function ()
  for _, j in pairs (jacks) do
    if j.module and j.waiting then
      local list = {}
      for obj, w in pairs (j.waiting) do
        table.insert (list, { obj = obj, node = w.node, role = w.role,
                              source = w.source })
      end
      table.sort (list, function (a, b) return a.obj < b.obj end)
      for _, w in ipairs (list) do
        -- the filter may have failed meanwhile, or the node gone
        local cur, role = filterEndpoint (w.node.properties)
        if jacks [j.name] == j and j.module and j.waiting and
            j.waiting [w.obj] and cur == j and role == w.role then
          if ownerStatus (tonumber (w.node.properties ["client.id"])) ~= "unknown" then
            j.waiting [w.obj] = nil
            addEndpoint (j, w.role, w.node, w.source)
          end
        end
      end
    end
  end
end

-- linking: nothing but the filter's playback links to the jack node

-- the jack whose admitted filter playback this stream is; and whether
-- it is an output stream that carries the tags of a volume-law filter
local function playbackJack (si)
  local node = si:get_associated_proxy ("node")
  if not node then
    return nil, false
  end
  local props = node.properties
  local j = jacks [props [JACK_PROP] or ""]
  if j and allowedPlayback (j, props, node ["bound-id"]) then
    return j, true
  end
  return nil, (props [JACK_PROP] ~= nil or props [GEN_PROP] ~= nil) and
      props ["media.class"] == "Stream/Output/Audio"
end

local function isGuarded (si_target)
  return guardedJack (tonumber (si_target.properties ["node.id"]))
end

local function defaultLinkable (si_props, om)
  local default_nodes = Plugin.find ("default-nodes-api")
  if not default_nodes or not si_props ["media.type"] then
    return nil
  end
  local target_direction = cutils.getTargetDirection (si_props)
  local target_media_class = si_props ["media.type"] ..
      (target_direction == "input" and "/Sink" or "/Source")
  local ok, def_node_id = pcall (default_nodes.call, default_nodes,
      "get-default-node", target_media_class)
  if not ok or def_node_id == nil then
    return nil
  end
  return om:lookup {
    type = "SiLinkable",
    Constraint { "item.factory.name", "c", "si-audio-adapter", "si-node" },
    Constraint { "node.id", "=", tostring (def_node_id) },
  }
end

local function canLinkSafe (si_props, target)
  local ok, res = pcall (lutils.canLink, si_props, target)
  return ok and res == true
end

-- the default target, or the best one as linking/find-best-target.lua
-- picks it, leaving out the jack nodes behind a volume-law filter
local function alternativeTarget (si, si_props, om, source)
  om = om or objectManager ("session-item", source)
  if not om then
    return nil
  end
  local def = defaultLinkable (si_props, om)
  if def and not isGuarded (def) and canLinkSafe (si_props, def) and
      (lutils.checkPassthroughCompatibility (si, def)) then
    return def
  end
  local direction = cutils.getTargetDirection (si_props)
  local devices_om = objectManager ("device", source)
  local best, best_prio, best_plugged = nil, 0, 0
  for t in om:iterate {
    type = "SiLinkable",
    Constraint { "item.node.type", "=", "device" },
    Constraint { "item.node.direction", "=", direction },
    Constraint { "media.type", "=", si_props ["media.type"] },
  } do
    local tp = t.properties
    local tnode = t:get_associated_proxy ("node")
    local group = tnode and tnode.properties ["node.link-group"]
    if isGuarded (t) or (group and futils.is_filter_smart (direction, group)) or
        not canLinkSafe (si_props, t) or
        (devices_om and not lutils.haveAvailableRoutes (tp, devices_om)) or
        not (lutils.checkPassthroughCompatibility (si, t)) then
      goto next_target
    end
    do
      local prio = tonumber (tp ["priority.session"]) or 0
      local plugged = tonumber (tp ["item.plugged.usec"]) or 0
      if best == nil or prio > best_prio or
          (prio == best_prio and plugged > best_plugged) then
        best, best_prio, best_plugged = t, prio, plugged
      end
    end
    ::next_target::
  end
  return best
end

-- a target the stream names, or one stored for it: turned away here so
-- that the default or the best target is looked for instead
SimpleEventHook {
  name = "linking/asahi-headphone-law-defined-target",
  after = "linking/find-defined-target",
  before = { "linking/find-audio-group-target",
             "linking/find-filter-target",
             "linking/find-media-role-target",
             "linking/find-media-role-sink-target",
             "linking/find-default-target",
             "linking/find-best-target",
             "linking/get-filter-from-target",
             "linking/prepare-link" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local _, _, si, si_props, si_flags, target =
        lutils:unwrap_select_target_event (event)
    local j = target and isGuarded (target)
    if not j or playbackJack (si) == j then
      return
    end
    log:info (si, string.format ("... %s may not link to %s directly: " ..
        "it plays through its volume-law filter",
        tostring (si_props ["node.name"]), j.name))
    si_flags.has_defined_target = false
    si_flags.has_node_defined_target = false
    event:set_data ("target", nil)
  end
}:register ()

-- whatever target the other hooks picked
SimpleEventHook {
  name = "linking/asahi-headphone-law-target",
  after = { "linking/find-defined-target",
            "linking/asahi-headphone-law-defined-target",
            "linking/find-audio-group-target",
            "linking/find-filter-target",
            "linking/find-media-role-target",
            "linking/find-media-role-sink-target",
            "linking/find-default-target",
            "linking/find-best-target",
            "linking/get-filter-from-target" },
  before = "linking/prepare-link",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-target" },
    },
  },
  execute = function (event)
    local source, om, si, si_props, si_flags, target =
        lutils:unwrap_select_target_event (event)

    -- the filter's playback stream: its own jack node, nothing else
    local own, tagged = playbackJack (si)
    if own then
      if target and tonumber (target.properties ["node.id"]) ~= own.node_id then
        log:warning (si, "... the volume-law filter of " .. own.name ..
            " may only link to its jack, not to " ..
            tostring (target.properties ["node.name"]))
        event:set_data ("target", nil)
      end
      return
    end
    -- a stream with a volume-law filter's tags that is not its admitted
    -- playback (not admitted yet, of an earlier generation, or not
    -- WirePlumber's): no link at all
    if tagged then
      if target then
        log:warning (si, "... " .. tostring (si_props ["node.name"]) ..
            " carries a volume-law filter's tags but is not its playback " ..
            "stream; not linked")
        event:set_data ("target", nil)
      end
      return
    end

    local j = target and isGuarded (target)
    if not j then
      return
    end
    local alt = alternativeTarget (si, si_props, om, source)
    log:info (si, string.format ("... %s may not link to %s directly; %s",
        tostring (si_props ["node.name"]), j.name,
        alt and ("linking to " .. tostring (alt.properties ["node.name"])) or
        "no other target"))
    if alt then
      local _, can_passthrough = lutils.checkPassthroughCompatibility (si, alt)
      si_flags.can_passthrough = can_passthrough
    end
    event:set_data ("target", alt)
  end
}:register ()

-- jack nodes
SimpleEventHook {
  name = "node/asahi-headphone-law-jack-added",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { PATH_PROP, "is-present" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    local props = node.properties
    local name = props ["node.name"]
    local cpd = tonumber (props ["card.profile.device"])
    local device_id = tonumber (props ["device.id"])
    if not name or not cpd or not device_id then
      return
    end
    hideFromClients (node ["bound-id"])
    local old = jacks [name]
    if old then
      retire (old)
    end
    local j = {
      name = name, node_id = node ["bound-id"], obj = node.id,
      device_id = device_id, cpd = cpd, path = props [PATH_PROP],
    }
    jack_objs [node.id] = name
    -- a node that is in error already sends no further transition
    j.raw_error = not validState ((node:get_state ()))
    jacks [name] = j
    local source = event:get_source ()
    reconcile (j, source)
    evaluate (j, source)
  end
}:register ()

SimpleEventHook {
  name = "node/asahi-headphone-law-jack-removed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-removed" },
      Constraint { PATH_PROP, "is-present" },
    },
  },
  execute = function (event)
    -- the proxy may be gone: by the local id recorded at the addition
    local obj = event:get_subject ().id
    local j = jackByObj (obj)
    jack_objs [obj] = nil
    if j then
      retire (j)
      jacks [j.name] = nil
      -- the device may outlive its node: its route stays muted
      remute (j, event:get_source ())
    end
  end
}:register ()

-- the device of a jack node, when it comes after the node (cold boot)
SimpleEventHook {
  name = "device/asahi-headphone-law-device-added",
  after = "device/select-route",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-added" },
      Constraint { ROUTE_PROP, "is-present" },
    },
  },
  execute = function (event)
    local device = event:get_subject ()
    local id = device ["bound-id"]
    local source = event:get_source ()
    watchRoutes (device)
    for _, j in pairs (jacks) do
      if j.device_id == id then
        if j.legacy_dev_obj ~= nil and j.legacy_dev_obj ~= device.id then
          -- a replacement device reused the bound id: drop the old device's
          -- cached selection before reconciling
          j.legacy, j.legacy_dev_obj = nil, nil
        end
        reconcile (j, source, device)
      end
    end
    applyRoutePolicy (device)
  end
}:register ()

-- plug and unplug
SimpleEventHook {
  name = "device/asahi-headphone-law-plug",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-params-changed" },
      Constraint { "event.subject.param-id", "=", "EnumRoute" },
      Constraint { ROUTE_PROP, "is-present" },
    },
  },
  execute = function (event)
    local device = event:get_subject ()
    local id = device ["bound-id"]
    local source = event:get_source ()
    for _, j in pairs (jacks) do
      if j.device_id == id then
        reconcile (j, source, device)
      end
    end
  end
}:register ()

-- whatever sets any device's Route params: track the shared default-routes
-- flush timer across all devices, and enforce unity/mute on law devices
SimpleEventHook {
  name = "device/asahi-headphone-law-route-changed",
  after = "device/store-or-restore-routes",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "device-params-changed" },
      Constraint { "event.subject.param-id", "=", "Route" },
    },
  },
  execute = function (event)
    local device = event:get_subject ()
    noteRouteReport (device)
    if device.properties and device.properties [ROUTE_PROP] then
      local id = device ["bound-id"]
      local source = event:get_source ()
      for _, j in pairs (jacks) do
        if j.device_id == id and j.mig and (j.mig.plan or j.mig.need_device) then
          tryMigrate (j, source, device)
        end
      end
      applyRoutePolicy (device)
    end
  end
}:register ()

-- the route props as WirePlumber is about to apply them
SimpleEventHook {
  name = "device/asahi-headphone-law-route-props",
  after = { "device/apply-route-props", "device/asahi-apply-unplugged-route-props" },
  before = "device/apply-routes",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-routes" },
      Constraint { ROUTE_PROP, "is-present" },
    },
  },
  execute = function (event)
    local device = event:get_subject ()
    local selected_routes = event:get_data ("selected-routes")
    local dev_info = devinfo:get_device_info (device)
    if not selected_routes or not dev_info then
      return
    end

    -- the jack's routes among the selected ones
    local found = {}
    for device_id, route in pairs (selected_routes) do
      local selected = Json.Raw (route):parse ()
      local ri = devinfo.find_route_info (dev_info, selected, false)
      if ri and isLawRoute (device, ri) then
        table.insert (found, { device_id = device_id, ri = ri,
                               props = selected.props or {} })
      end
    end
    if #found == 0 then
      return
    end

    -- record what WirePlumber stored for each route before applying
    local source = event:get_source ()
    for _, f in ipairs (found) do
      noteLegacy (jackForRoute (device ["bound-id"], tonumber (f.device_id)),
          device, f.props, source)
    end
    watchRoutes (device)
    event:set_data ("asahi.headphones.selected", true)

    local new_selected_routes = {}
    for device_id, route in pairs (selected_routes) do
      new_selected_routes [device_id] = route
    end
    for _, f in ipairs (found) do
      local stored = {}
      for k, v in pairs (f.props) do
        stored [k] = type (v) == "table" and Json.Array (v) or v
      end
      local vols = routeVolumes (f.props, device, f.ri.index)
      stored.channelVolumes = Json.Array (vols)
      if stored.volume ~= nil then
        stored.volume = 1.0
      end
      local cpd = tonumber (f.device_id)
      -- always activate/re-apply the route muted: select-routes never puts
      -- an unmute in flight, so a later client switch-away before the
      -- follow-up hook can never trigger an overriding reselect. Once
      -- device/apply-routes completes, routes-applied (and Route reports)
      -- unmute through applyRoutePolicy only if the route is still active
      -- and the filter is ready.
      stored.mute = true
      commanded [commandKey (device, cpd)] = {
        index = f.ri.index, device = cpd, mute = true, channels = #vols,
        after_sync1 = false, settled = true,
      }

      log:info (device, string.format ("headphone route %s: applying unity, " ..
          "muted (unmuting after apply if ready)", f.ri.name))
      new_selected_routes [f.device_id] = Json.Object {
        index = f.ri.index,
        props = Json.Object (stored),
      }:to_string ()
    end
    event:set_data ("selected-routes", new_selected_routes)
  end
}:register ()

-- device/apply-routes has sent the muted selection and synced with the
-- server: wait one round trip for the Route cache refresh, then unmute via
-- applyRoutePolicy only if the headphone route is still active and ready
AsyncEventHook {
  name = "device/asahi-headphone-law-routes-applied",
  after = "device/apply-routes",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-routes" },
      Constraint { ROUTE_PROP, "is-present" },
    },
  },
  steps = {
    start = {
      next = "none",
      execute = function (event, transition)
        if not event:get_data ("asahi.headphones.selected") then
          transition:advance ()
          return
        end
        local device = event:get_subject ()
        local dev_id = device ["bound-id"]
        local source = event:get_source ()
        Core.sync (function ()
          if deviceById (dev_id, source) == device then
            for _, j in pairs (jacks) do
              if j.device_id == dev_id and j.mig and
                  (j.mig.plan or j.mig.need_device) then
                tryMigrate (j, source, device)
              end
            end
            applyRoutePolicy (device)
          end
          transition:advance ()
        end)
      end,
    },
  },
}:register ()

-- the filter's own nodes
SimpleEventHook {
  name = "node/asahi-headphone-law-filter-added",
  after = "node/asahi-restore-volume",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-added" },
      Constraint { GEN_PROP, "is-present" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    local j, role = filterEndpoint (node.properties)
    if not j then
      log:debug (node, "node of an earlier volume-law filter generation; ignored")
      return
    end
    addEndpoint (j, role, node, event:get_source ())
  end
}:register ()

SimpleEventHook {
  name = "node/asahi-headphone-law-filter-props",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-params-changed" },
      Constraint { "event.subject.param-id", "=", "Props" },
      Constraint { GEN_PROP, "is-present" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    local j, role = endpointByObj (node.id)
    if j then
      local vols, mute = propsFrom (node:iterate_params ("Props"))
      observe (j, role, vols, mute, event:get_source ())
    end
  end
}:register ()

SimpleEventHook {
  name = "node/asahi-headphone-law-filter-removed",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-removed" },
      Constraint { GEN_PROP, "is-present" },
    },
  },
  execute = function (event)
    -- the proxy may be gone: by the local id recorded at the addition
    local obj = event:get_subject ().id
    local source = event:get_source ()
    local j, role = endpointByObj (obj)
    endpoint_objs [obj] = nil
    if j then
      fail (j, roleText (role) .. " went away", source)
    end
    -- a node that waited for its owner
    for _, w in pairs (jacks) do
      if w.waiting and w.waiting [obj] then
        w.waiting [obj] = nil
        evaluate (w, source)
      end
    end
  end
}:register ()

-- a node of the filter, or the jack node, in the error state
SimpleEventHook {
  name = "node/asahi-headphone-law-node-state",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "node-state-changed" },
      Constraint { GEN_PROP, "is-present" },
    },
    EventInterest {
      Constraint { "event.type", "=", "node-state-changed" },
      Constraint { PATH_PROP, "is-present" },
    },
  },
  execute = function (event)
    local node = event:get_subject ()
    local source = event:get_source ()
    local new_state = event:get_properties () ["event.subject.new-state"]
    local j, role = endpointByObj (node.id)
    if j then
      if new_state == "error" then
        local _, err = node:get_state ()
        fail (j, roleText (role) .. " is in error: " .. tostring (err), source)
      else
        j [role].state_ok = validState (new_state)
        evaluate (j, source)
      end
      return
    end
    j = jackByObj (node.id)
    if j then
      j.raw_error = not validState (new_state)
      evaluate (j, source)
    end
  end
}:register ()

-- links to and from the filter's playback and the jack node
SimpleEventHook {
  name = "node/asahi-headphone-law-links",
  interests = {
    EventInterest {
      Constraint { "event.type", "c", "link-added", "link-removed" },
    },
  },
  execute = function (event)
    local link = event:get_subject ()
    local obj = link.id
    local in_id, out_id
    if event:get_properties () ["event.type"] == "link-removed" then
      -- the proxy may be gone: by the local id recorded at the addition,
      -- else by the properties the event took when it was made
      local rec = link_objs [obj]
      if rec then
        in_id, out_id = rec.in_id, rec.out_id
      else
        local ep = event:get_properties ()
        in_id = tonumber (ep ["link.input.node"])
        out_id = tonumber (ep ["link.output.node"])
      end
      link_objs [obj] = nil
      watched_links [obj] = nil
      purging [obj] = nil
    else
      local p = link.properties
      in_id = tonumber (p ["link.input.node"])
      out_id = tonumber (p ["link.output.node"])
      link_objs [obj] = { in_id = in_id, out_id = out_id }
    end
    local source = event:get_source ()
    for _, j in pairs (jacks) do
      if in_id == j.node_id or (j.pb and out_id == j.pb.id) then
        evaluate (j, source)
      end
    end
  end
}:register ()

-- a port of the filter's playback or of the jack node: a link may have
-- come before the port that says which channel it carries
SimpleEventHook {
  name = "node/asahi-headphone-law-ports",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "port-added" },
    },
  },
  execute = function (event)
    local node_id = tonumber (event:get_subject ().properties ["node.id"])
    if not node_id then
      return
    end
    local source = event:get_source ()
    for _, j in pairs (jacks) do
      if node_id == j.node_id or (j.pb and node_id == j.pb.id) then
        evaluate (j, source)
      end
    end
  end
}:register ()

-- the default metadata, and a new default: look again for direct links
SimpleEventHook {
  name = "node/asahi-headphone-law-defaults",
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "metadata-added" },
      Constraint { "metadata.name", "=", "default" },
    },
    EventInterest {
      Constraint { "event.type", "=", "metadata-changed" },
      Constraint { "metadata.name", "=", "default" },
      Constraint { "event.subject.key", "c", "default.audio.sink",
          "default.configured.audio.sink" },
    },
  },
  execute = function (event)
    local source = event:get_source ()
    for _, j in pairs (jacks) do
      evaluate (j, source)
    end
  end
}:register ()
