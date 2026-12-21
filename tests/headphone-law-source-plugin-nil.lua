-- SPDX-License-Identifier: MIT
-- Exercise the real headphone-law hooks when Plugin.find("standard-event-source")
-- returns nil, when event:get_source() is non-standard or nil, and when object
-- managers are unavailable.
-- Run: lua tests/headphone-law-source-plugin-nil.lua conf/asahi-headphone-law.lua
local script = arg[1] or 'conf/asahi-headphone-law.lua'

local hooks, async_hooks = {}, {}
local clients_list, client_handlers = {}, {}
local settings_subs = {}
local settings_bool = { ['device.restore-routes'] = true }
local state_stores = {}
local filter_statuses = {}
local restore_applied = {}
local restore_enabled_val = false
local persisted = {}
local unloaded_modules = {}
local pending_syncs = {}
local pending_timers = {}
local next_timer_id = 0
local plugin_source = nil
local default_nodes_plugin = nil
local dev_info_map = {}
local own_bound_id = 1
local monotonic_us = 10000000
local have_routes_checked = 0
local clear_prio_calls = 0

local function copy (v)
  if type (v) ~= 'table' then return v end
  local out = {}
  for k, x in pairs (v) do out[k] = copy (x) end
  return out
end

Log = { open_topic = function ()
  local noop = function () end
  return { debug = noop, info = noop, notice = noop, warning = noop }
end }
EventInterest = function (o) return o end
Interest = function (o) return o end
Constraint = function (c) return c end
SimpleEventHook = function (o)
  o.register = function () hooks[o.name] = o end
  return o
end
AsyncEventHook = function (o)
  o.register = function () async_hooks[o.name] = o end
  return o
end

local function match_query (item, query)
  if query.type and item.type and item.type ~= query.type then
    return false
  end
  for _, c in ipairs (query) do
    if type (c) == 'table' then
      local key, op, want = c[1], c[2], c[3]
      local got = key == 'bound-id' and item['bound-id']
          or (key == 'id' and item.id)
          or (item.properties and item.properties[key])
      if op == '=' and tostring (got) ~= tostring (want) then
        return false
      elseif op == 'c' then
        local matched = false
        for i = 3, #c do
          if tostring (got) == tostring (c[i]) then matched = true; break end
        end
        if not matched then return false end
      end
    end
  end
  return true
end

local function make_om (items)
  return {
    activate = function () end,
    connect = function (_, sig, fn)
      if sig == 'object-added' then table.insert (client_handlers, fn) end
    end,
    iterate = function (_, query)
      local i = 0
      return function ()
        while true do
          i = i + 1
          local item = items[i]
          if not item then return nil end
          if not query or match_query (item, query) then return item end
        end
      end
    end,
    lookup = function (_, query)
      for _, item in ipairs (items) do
        if match_query (item, query) then return item end
      end
      return nil
    end,
  }
end

ObjectManager = function () return make_om (clients_list) end

Plugin = {
  find = function (name)
    if name == 'standard-event-source' then return plugin_source end
    if name == 'default-nodes-api' then return default_nodes_plugin end
    return nil
  end,
}

Core = {
  get_own_bound_id = function () return own_bound_id end,
  sync = function (fn) table.insert (pending_syncs, fn) end,
  timeout_add = function (ms, fn)
    next_timer_id = next_timer_id + 1
    local t = { id = next_timer_id, ms = ms, fn = fn, destroyed = false }
    t.destroy = function (self) self.destroyed = true end
    table.insert (pending_timers, t)
    return t
  end,
}

GLib = {
  get_monotonic_time = function () return monotonic_us end,
}

Settings = {
  get_boolean = function (k) return settings_bool[k] == true end,
  subscribe = function (k, fn) settings_subs[k] = fn end,
}

State = function (name)
  state_stores[name] = state_stores[name] or {}
  return {
    load = function () return copy (state_stores[name]) end,
    save = function (_, t) state_stores[name] = copy (t); return true end,
  }
end

-- Minimal JSON stub supporting both raw filter strings and structured tables.
local json_strings = {}
local next_json_id = 0

local function unwrap_json (v)
  if type (v) == 'table' and v.__json_val ~= nil then return copy (v.__json_val) end
  if type (v) == 'table' then
    local out = {}
    for k, x in pairs (v) do out[k] = unwrap_json (x) end
    return out
  end
  return v
end

Json = {
  Object = function (t)
    local val = unwrap_json (t)
    return {
      __json_val = val,
      to_string = function ()
        next_json_id = next_json_id + 1
        local tok = '__json_obj:' .. tostring (next_json_id)
        json_strings[tok] = copy (val)
        return tok
      end,
    }
  end,
  Array = function (t)
    return { __json_val = unwrap_json (t) }
  end,
  Raw = function (v)
    local parsed = type (v) == 'string' and json_strings[v]
        or (type (v) == 'table' and v.__json_val)
        or nil
    return {
      is_object = function () return type (parsed) == 'table' end,
      parse = function ()
        if parsed ~= nil then return copy (parsed) end
        return copy (v)
      end,
    }
  end,
}

Pod = {
  Array = function (t) return { __pod = 'array', values = copy (t) } end,
  Object = function (t) return { __pod = 'object', props = copy (t) } end,
}

local FILTER_JSON_STR = [[{
  "capture.props": { "node.name": "effect_input.headphone-law" },
  "playback.props": {
    "node.name": "effect_output.headphone-law",
    "node.dont-move": true,
    "node.dont-fallback": true,
    "target.object": "placeholder"
  }
}]]

local FILTER_GRAPH = {
  ['capture.props'] = { ['node.name'] = 'effect_input.headphone-law' },
  ['playback.props'] = {
    ['node.name'] = 'effect_output.headphone-law',
    ['node.dont-move'] = true,
    ['node.dont-fallback'] = true,
    ['target.object'] = 'placeholder',
  },
}

Conf = function (path)
  return {
    open = function () return nil end,
    get_section_as_json = function ()
      return {
        is_object = function () return true end,
        parse = function () return copy (FILTER_GRAPH) end,
        to_string = function () return FILTER_JSON_STR end,
      }
    end,
  }
end

LocalModule = function (name, args)
  local m = { name = name, args = args, unloaded = false }
  m.unload = function (self)
    self.unloaded = true
    table.insert (unloaded_modules, self)
  end
  return m
end

package.preload['common-utils'] = function ()
  return {
    get_object_manager = function (kind)
      error ('common-utils.get_object_manager(' .. tostring (kind) .. ') must not be called')
    end,
    get_default_metadata_object = function ()
      error ('common-utils.get_default_metadata_object must not be called')
    end,
    parseParam = function (p) return p end,
    parseBool = function (v) return v == 'true' or v == '1' or v == true end,
    arrayContains = function (a, value)
      for _, v in ipairs (a) do if v == value then return true end end
      return false
    end,
    getTargetDirection = function (props)
      return props['item.node.direction'] == 'output' and 'input' or 'output'
    end,
  }
end

local si_flags_map = {}
package.preload['linking-utils'] = function ()
  return {
    unwrap_select_target_event = function (self, event)
      local source = event:get_source ()
      local si = event:get_subject ()
      local target = event:get_data ('target')
      local om = source and source:call ('get-object-manager', 'session-item') or nil
      return source, om, si, si.properties, self:get_flags (si.id), target
    end,
    get_flags = function (_, id)
      si_flags_map[id] = si_flags_map[id] or {}
      return si_flags_map[id]
    end,
    lookupLink = function ()
      error ('linking-utils.lookupLink calls common-utils.get_object_manager and must not be called')
    end,
    clearPriorityMediaRoleLink = function ()
      clear_prio_calls = clear_prio_calls + 1
      if not plugin_source then
        error ('common-utils.lua:71: attempt to index a nil value (field source_plugin)')
      end
    end,
    findDefaultLinkable = function ()
      error ('linking-utils.findDefaultLinkable calls common-utils.get_object_manager and must not be called')
    end,
    canLink = function (si_props, target)
      return si_props['media.type'] == target.properties['media.type']
    end,
    haveAvailableRoutes = function (_, devices_om)
      assert (devices_om ~= nil, 'haveAvailableRoutes must receive non-nil devices_om')
      have_routes_checked = have_routes_checked + 1
      return true
    end,
    checkPassthroughCompatibility = function () return true, false end,
  }
end

package.preload['filter-utils'] = function ()
  return { is_filter_smart = function () return false end }
end

package.preload['device-info-cache'] = function ()
  return {
    get_device_info = function (_, dev) return dev_info_map[dev.id] end,
    find_route_info = function (di, sel)
      for _, ri in pairs (di.route_infos) do
        if ri.index == sel.index then return ri end
      end
    end,
  }
end

package.preload['asahi-headphone-utils'] = function ()
  return {
    set_filter_status = function (name, st) filter_statuses[name] = st end,
    restored = function (obj_id) return restore_applied[obj_id] end,
    restore_enabled = function () return restore_enabled_val end,
    persist_restored = function (key, vols, mute)
      persisted[key] = { vols = copy (vols), mute = mute }
      return true
    end,
    unplugged_record = function () return false, nil, false end,
  }
end

dofile (script)

local function expect (got, want, what)
  assert (got == want, what .. ': got "' .. tostring (got) .. '", want "' .. tostring (want) .. '"')
  print ('PASS ' .. what)
end

local function make_source (oms)
  local rescans = {}
  return {
    rescans = rescans,
    call = function (_, method, arg1)
      if method == 'get-object-manager' then return oms[arg1] end
      if method == 'schedule-rescan' then table.insert (rescans, arg1); return true end
      error ('unexpected source call: ' .. tostring (method))
    end,
  }
end

local function make_nonstandard_source ()
  return {
    call = function (_, method)
      error ('unsupported action ' .. tostring (method))
    end,
  }
end

local function make_props_obj (tbl)
  return setmetatable (copy (tbl), {
    __index = {
      get_boolean = function (self, k)
        local v = self[k]
        return v == true or v == 'true' or v == '1'
      end,
    },
  })
end

local function make_device (obj_id, bound_id, cpd, available, route_mute)
  local dev = {
    id = obj_id,
    ['bound-id'] = bound_id,
    properties = {
      ['device.name'] = 'alsa_card.platform-sound',
      ['asahi.headphones.route'] = '[Out] Headphones',
    },
    route_mute = route_mute,
    route_vols = { 1.0, 1.0 },
    route_commands = {},
    handlers = {},
  }
  dev.connect = function (self, sig, fn)
    self.handlers[sig] = self.handlers[sig] or {}
    table.insert (self.handlers[sig], fn)
  end
  dev.iterate_params = function (self, kind)
    local done = false
    return function ()
      if done then return nil end
      done = true
      if kind == 'EnumRoute' then
        return {
          direction = 'Output', name = '[Out] Headphones', index = 2,
          devices = { cpd }, available = available,
        }
      elseif kind == 'Route' then
        return {
          direction = 'Output', name = '[Out] Headphones', index = 2,
          device = cpd, save = false,
          props = { properties = { channelVolumes = self.route_vols, mute = self.route_mute } },
        }
      end
      return nil
    end
  end
  dev.set_param = function (self, kind, pod)
    if kind == 'Route' then
      local pr = pod.props.props.props
      self.route_mute = pr.mute
      table.insert (self.route_commands, {
        index = pod.props.index, device = pod.props.device, mute = pr.mute,
      })
    end
  end
  return dev
end

local function make_node (obj_id, bound_id, props, state_name)
  local node = {
    id = obj_id,
    ['bound-id'] = bound_id,
    properties = copy (props),
    state = state_name or 'running',
    vols = nil,
    mute = nil,
    written = {},
  }
  node.get_state = function (self) return self.state, nil end
  node.set_param = function (self, kind, pod)
    if kind == 'Props' then
      local vols = {}
      for i = 2, #pod.props.channelVolumes.values do
        table.insert (vols, pod.props.channelVolumes.values[i])
      end
      self.vols = vols
      self.mute = pod.props.mute
      table.insert (self.written, { vols = vols, mute = self.mute })
    end
  end
  node.iterate_params = function (self, kind)
    local done = false
    return function ()
      if done or kind ~= 'Props' or not self.vols then return nil end
      done = true
      return { channelVolumes = self.vols, mute = self.mute }
    end
  end
  node.enum_params = function (self, kind, cb)
    if kind == 'Props' and self.vols then
      cb ({ iterate = function () return self:iterate_params ('Props') end }, nil)
    end
  end
  return node
end

local function make_link (obj_id, out_node, in_node, out_port, in_port, st)
  local link = {
    id = obj_id,
    state = st or 'active',
    destroyed = false,
    handlers = {},
    properties = {
      ['link.output.node'] = tostring (out_node),
      ['link.input.node'] = tostring (in_node),
      ['link.output.port'] = out_port and tostring (out_port) or nil,
      ['link.input.port'] = in_port and tostring (in_port) or nil,
    },
  }
  link.request_destroy = function (self) self.destroyed = true end
  link.connect = function (self, sig, fn)
    self.handlers[sig] = self.handlers[sig] or {}
    table.insert (self.handlers[sig], fn)
  end
  return link
end

local function make_port (bound_id, node_id, channel)
  return {
    ['bound-id'] = bound_id,
    properties = { ['node.id'] = tostring (node_id), ['audio.channel'] = channel },
  }
end

local function flush_syncs ()
  while #pending_syncs > 0 do
    local fn = table.remove (pending_syncs, 1)
    fn ()
  end
end

local function reset ()
  for _, t in ipairs {
    jacks, jack_objs, endpoint_objs, link_objs, commanded, route_watch,
    watched_links, purging, state_table, filter_statuses, restore_applied,
    persisted, dev_info_map, si_flags_map,
  } do
    for k in pairs (t) do t[k] = nil end
  end
  for k in pairs (state_stores) do state_stores[k] = {} end
  for i = #clients_list, 1, -1 do clients_list[i] = nil end
  for i = #unloaded_modules, 1, -1 do unloaded_modules[i] = nil end
  for i = #pending_syncs, 1, -1 do pending_syncs[i] = nil end
  for i = #pending_timers, 1, -1 do pending_timers[i] = nil end
  shared_route_save.dirty = false
  shared_route_save.last = nil
  settings_bool['device.restore-routes'] = true
  restore_enabled_val = false
  plugin_source = nil
  default_nodes_plugin = nil
  have_routes_checked = 0
  clear_prio_calls = 0
  -- WirePlumber's own client (bound-id = 1) and filter-chain client (bound-id = 2) share pid 1234.
  table.insert (clients_list, {
    ['bound-id'] = 1,
    properties = { ['wireplumber.daemon'] = 'true', ['pipewire.sec.pid'] = '1234' },
    update_permissions = function () end,
  })
  table.insert (clients_list, {
    ['bound-id'] = 2,
    properties = { ['pipewire.sec.pid'] = '1234' },
    update_permissions = function () end,
  })
end

local JACK_NAME = 'alsa_output.platform-sound.HiFi__Headphones__sink'
local CAP_NAME = 'effect_input.headphone-law'
local PB_NAME = 'effect_output.headphone-law'

local h_jack_added = hooks['node/asahi-headphone-law-jack-added']
local h_jack_removed = hooks['node/asahi-headphone-law-jack-removed']
local h_dev_added = hooks['device/asahi-headphone-law-device-added']
local h_plug = hooks['device/asahi-headphone-law-plug']
local h_route_changed = hooks['device/asahi-headphone-law-route-changed']
local h_route_props = hooks['device/asahi-headphone-law-route-props']
local h_routes_applied = async_hooks['device/asahi-headphone-law-routes-applied']
local h_filter_added = hooks['node/asahi-headphone-law-filter-added']
local h_filter_props = hooks['node/asahi-headphone-law-filter-props']
local h_filter_removed = hooks['node/asahi-headphone-law-filter-removed']
local h_node_state = hooks['node/asahi-headphone-law-node-state']
local h_links = hooks['node/asahi-headphone-law-links']
local h_ports = hooks['node/asahi-headphone-law-ports']
local h_defaults = hooks['node/asahi-headphone-law-defaults']
local h_target = hooks['linking/asahi-headphone-law-target']
assert (h_jack_added and h_routes_applied and h_links and h_ports and h_target, 'all hooks registered')

-- 1. End-to-end bring-up, link/port verification, unmute, and routes-applied
--    AsyncEventHook all work with Plugin.find("standard-event-source") == nil
--    when event:get_source() supplies object managers.
reset ()
do
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME,
    ['card.profile.device'] = '2',
    ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local nodes, links, ports = { jack_node }, {}, {}
  local source = make_source {
    device = make_om { dev },
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
    ['session-item'] = make_om {},
  }

  h_jack_added.execute {
    get_subject = function () return jack_node end,
    get_source = function () return source end,
  }
  local j = jacks[JACK_NAME]
  expect (j ~= nil and j.module ~= nil, true, 'jack-added reconciles and loads filter via event source')
  expect (j.verdict, false, 'jack starts muted before filter is ready')

  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  table.insert (nodes, cap)
  table.insert (nodes, pb)

  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return source end }
  h_filter_added.execute { get_subject = function () return pb end, get_source = function () return source end }
  expect (source.rescans[1], 'linking', 'pb filter-added schedules linking rescan via event source')

  pb.vols, pb.mute = { 1.0, 1.0 }, false
  h_filter_props.execute { get_subject = function () return pb end, get_source = function () return source end }

  local l_fl = make_link (201, 21, 10, 301, 401, 'active')
  local l_fr = make_link (202, 21, 10, 302, 402, 'active')
  table.insert (links, l_fl)
  table.insert (links, l_fr)
  h_links.execute {
    get_subject = function () return l_fl end,
    get_properties = function () return { ['event.type'] = 'link-added' } end,
    get_source = function () return source end,
  }
  expect (j.verdict, false, 'stays muted until ports confirm channel mapping')

  table.insert (ports, make_port (301, 21, 'FL'))
  table.insert (ports, make_port (302, 21, 'FR'))
  table.insert (ports, make_port (401, 10, 'FL'))
  table.insert (ports, make_port (402, 10, 'FR'))
  h_ports.execute {
    get_subject = function () return ports[4] end,
    get_source = function () return source end,
  }
  expect (j.verdict, true, 'becomes ready via event source ports/links with Plugin.find == nil')
  expect (dev.route_mute, false, 'unmutes headphone route via event source device OM')

  -- routes-applied AsyncEventHook unmutes after Core.sync and advances transition.
  dev.route_mute = true
  local advanced = false
  h_routes_applied.steps.start.execute ({
    get_data = function (_, k) return k == 'asahi.headphones.selected' and true or nil end,
    get_subject = function () return dev end,
    get_source = function () return source end,
  }, { advance = function () advanced = true end })
  flush_syncs ()
  expect (advanced, true, 'routes-applied advances transition via event source')
  expect (dev.route_mute, false, 'routes-applied unmutes ready route via event source')
end

-- 2. Direct link purging (unlinkDirect + purgeDirectLinks) with Plugin.find == nil.
reset ()
do
  local dev = make_device (100, 7, 2, 'yes', false)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local rogue_node = make_node (150, 50, { ['node.name'] = 'app_stream', ['media.class'] = 'Stream/Output/Audio' })
  local rogue_link = make_link (250, 50, 10, 350, 401, 'active')
  local removed_silink = false
  local out_si = { id = 500, type = 'SiLinkable', properties = { ['node.id'] = '50' } }
  local in_si = { id = 501, type = 'SiLinkable', properties = { ['node.id'] = '10' } }
  local silink = {
    id = 502, type = 'SiLink',
    properties = make_props_obj {
      ['out.item.id'] = '500', ['in.item.id'] = '501',
      ['is.role.policy.link'] = true,
    },
    remove = function () removed_silink = true end,
  }
  si_flags_map[500] = { peer_id = 501 }

  local source = make_source {
    device = make_om { dev },
    node = make_om { jack_node, rogue_node },
    link = make_om { rogue_link },
    ['session-item'] = make_om { out_si, in_si, silink },
  }
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return source end }
  expect (removed_silink, true, 'unlinkDirect removes SiLink via event source without lutils.lookupLink')
  expect (si_flags_map[500].peer_id, nil, 'unlinkDirect clears peer_id flag')
  expect (clear_prio_calls, 1, 'unlinkDirect invokes clearPriorityMediaRoleLink safely under pcall')
  expect (source.rescans[1], 'linking', 'unlinkDirect schedules linking rescan via event source')

  -- 2b: session-item OM unavailable -> falls back to link:request_destroy().
  local rogue_link2 = make_link (251, 50, 10, 351, 401, 'active')
  local no_si_source = make_source {
    device = make_om { dev },
    node = make_om { jack_node, rogue_node },
    link = make_om { rogue_link2 },
  }
  h_links.execute {
    get_subject = function () return rogue_link2 end,
    get_properties = function () return { ['event.type'] = 'link-added' } end,
    get_source = function () return no_si_source end,
  }
  expect (rogue_link2.destroyed, true, 'unlinkDirect falls back to request_destroy when session-item OM is nil')

  -- 2c: link OM present, node OM nil -> destroys clearly unauthorized link,
  --     spares filter playback link, and stays fail-closed (verdict == false).
  local j = jacks[JACK_NAME]
  j.pb = { id = 21, obj = 103, channels = 2, positions = { 'FL', 'FR' }, confirmed = true, ok = true, state_ok = true, client = 2 }
  local pb_link = make_link (252, 21, 10, 301, 401, 'active')
  local rogue_link3 = make_link (253, 50, 10, 352, 402, 'active')
  local no_node_source = make_source {
    device = make_om { dev },
    link = make_om { pb_link, rogue_link3 },
  }
  h_defaults.execute { get_source = function () return no_node_source end }
  expect (rogue_link3.destroyed, true, 'purgeDirectLinks still destroys unauthorized link when node OM is nil')
  expect (pb_link.destroyed, false, 'purgeDirectLinks does not destroy filter playback link when node OM is nil')
  expect (j.verdict, false, 'evaluate stays fail-closed when node OM is nil')
end

-- 3. linking/asahi-headphone-law-target (alternativeTarget) with Plugin.find == nil.
reset ()
do
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local stream_node = { ['bound-id'] = 60, properties = { ['node.name'] = 'app', ['media.class'] = 'Stream/Output/Audio' } }
  local stream_si = {
    id = 600,
    properties = { ['node.name'] = 'app', ['media.type'] = 'Audio', ['item.node.direction'] = 'output' },
    get_associated_proxy = function () return stream_node end,
  }
  local jack_si = {
    id = 601, type = 'SiLinkable',
    properties = {
      ['node.id'] = '10', ['node.name'] = JACK_NAME, ['media.type'] = 'Audio',
      ['item.node.type'] = 'device', ['item.node.direction'] = 'input',
      ['item.factory.name'] = 'si-audio-adapter', ['priority.session'] = '1000',
    },
    get_associated_proxy = function () return jack_node end,
  }
  local usb_node = { ['bound-id'] = 70, properties = { ['node.name'] = 'alsa_output.usb-dac' } }
  local usb_si = {
    id = 602, type = 'SiLinkable',
    properties = {
      ['node.id'] = '70', ['node.name'] = 'alsa_output.usb-dac', ['media.type'] = 'Audio',
      ['item.node.type'] = 'device', ['item.node.direction'] = 'input',
      ['item.factory.name'] = 'si-audio-adapter', ['priority.session'] = '500',
      ['card.profile.device'] = '1', ['device.id'] = '7',
    },
    get_associated_proxy = function () return usb_node end,
  }
  local source = make_source {
    device = make_om { dev },
    node = make_om { jack_node },
    link = make_om {},
    ['session-item'] = make_om { jack_si, usb_si },
  }
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return source end }

  -- 3a: via default-nodes-api + session-item OM from event:get_source().
  default_nodes_plugin = {
    call = function (_, method, mc)
      assert (method == 'get-default-node' and mc == 'Audio/Sink')
      return 70
    end,
  }
  local data = { target = jack_si }
  h_target.execute {
    get_source = function () return source end,
    get_subject = function () return stream_si end,
    get_data = function (_, k) return data[k] end,
    set_data = function (_, k, v) data[k] = v end,
  }
  expect (data.target, usb_si, 'alternativeTarget redirects to default sink without lutils.findDefaultLinkable')

  -- 3b: default-nodes-api == nil -> iterates om and passes devices_om to haveAvailableRoutes.
  default_nodes_plugin = nil
  data.target = jack_si
  h_target.execute {
    get_source = function () return source end,
    get_subject = function () return stream_si end,
    get_data = function (_, k) return data[k] end,
    set_data = function (_, k, v) data[k] = v end,
  }
  expect (data.target, usb_si, 'alternativeTarget picks best sink via event source device OM')
  expect (have_routes_checked, 1, 'alternativeTarget passes devices_om to lutils.haveAvailableRoutes')

  -- 3c: nil source (om == nil) -> drops guarded target cleanly (fail-closed).
  data.target = jack_si
  h_target.execute {
    get_source = function () return nil end,
    get_subject = function () return stream_si end,
    get_data = function (_, k) return data[k] end,
    set_data = function (_, k, v) data[k] = v end,
  }
  expect (data.target, nil, 'alternativeTarget fails closed to nil when session-item OM is unavailable')
end

-- 4. Migration preserves cached j.legacy when device OM is unavailable, and
--    completes via noteLegacy's subject device even when source is nil.
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local source = make_source {
    device = make_om { dev },
    node = make_om { jack_node },
    link = make_om {},
  }
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return source end }
  local j = jacks[JACK_NAME]
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = tostring (j.gen),
  })
  restore_applied[cap.id] = { source = 'default', vols = { 0.015625, 0.015625 }, mute = false }
  -- Simulate a pending migration with cached legacy props while device OM is unavailable.
  j.legacy = { present = true, channelVolumes = { 0.25, 0.25 }, mute = false }
  j.legacy_dev_obj = dev.id
  j.cap = {
    id = 20, obj = 102, node = cap, client = 2, channels = 2, positions = {},
    intended = { vols = { 0.015625, 0.015625 }, mute = false },
    confirmed = false, ok = false, state_ok = true,
  }
  j.mig = {
    key = 'alsa_card.platform-sound:[Out] Headphones',
    expect = { vols = { 0.015625, 0.015625 }, mute = false },
  }
  -- Settings change with Plugin.find == nil must NOT wipe j.legacy or crash!
  settings_subs['device.restore-routes'] ()
  -- (Settings.subscribe itself intentionally clears j.legacy; re-seed to test
  --  observe -> tryMigrate when device OM is unavailable.)
  j.legacy = { present = true, channelVolumes = { 0.25, 0.25 }, mute = false }
  j.legacy_dev_obj = dev.id
  cap.vols, cap.mute = { 0.015625, 0.015625 }, false
  h_filter_props.execute {
    get_subject = function () return cap end,
    get_source = function () return nil end,
  }
  expect (j.legacy ~= nil and j.legacy.channelVolumes[1] == 0.25, true,
          'tryMigrate preserves j.legacy when device OM is unavailable')
  expect (j.mig ~= nil and j.mig.target == nil, true,
          'tryMigrate keeps migration pending when device OM is unavailable')

  -- select-routes delivers legacy props using event:get_subject() even with nil source!
  dev_info_map[dev.id] = {
    name = 'alsa_card.platform-sound',
    route_infos = { [2] = { index = 2, name = '[Out] Headphones', direction = 'Output' } },
  }
  local sel_data = {
    ['selected-routes'] = {
      ['2'] = Json.Object { index = 2, props = { channelVolumes = { 0.25, 0.25 }, mute = false } }:to_string (),
    },
  }
  h_route_props.execute {
    get_subject = function () return dev end,
    get_source = function () return nil end,
    get_data = function (_, k) return sel_data[k] end,
    set_data = function (_, k, v) sel_data[k] = v end,
  }
  expect (j.cap.intended.vols[1], 0.25, 'select-routes migrates legacy volume via subject device with nil source')
end

-- 5. Nil source, empty source, and non-standard source across every hook and
--    async callback: zero crashes, fail-closed, subject-driven hooks still work.
reset ()
do
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local no_src = function () return nil end
  local empty_src = function () return make_source {} end
  local weird_src = function () return make_nonstandard_source () end

  -- jack-added with nil source: registers jack cleanly without crashing.
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = no_src }
  expect (jacks[JACK_NAME] ~= nil and jacks[JACK_NAME].module == nil, true,
          'jack-added with nil source does not crash and defers filter load')

  -- device-added with nil source: reconciles using event:get_subject() directly!
  h_dev_added.execute { get_subject = function () return dev end, get_source = no_src }
  expect (jacks[JACK_NAME].module ~= nil, true,
          'device-added reconciles using subject device even when source is nil')

  local j = jacks[JACK_NAME]
  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  h_filter_added.execute { get_subject = function () return cap end, get_source = empty_src }
  h_filter_added.execute { get_subject = function () return pb end, get_source = weird_src }
  pb.vols, pb.mute = { 1.0, 1.0 }, false
  h_filter_props.execute { get_subject = function () return pb end, get_source = no_src }
  h_links.execute {
    get_subject = function () return make_link (210, 21, 10, 301, 401, 'active') end,
    get_properties = function () return { ['event.type'] = 'link-added' } end,
    get_source = no_src,
  }
  h_ports.execute { get_subject = function () return make_port (301, 21, 'FL') end, get_source = empty_src }
  h_defaults.execute { get_source = weird_src }
  h_node_state.execute {
    get_subject = function () return jack_node end,
    get_properties = function () return { ['event.subject.new-state'] = 'running' } end,
    get_source = no_src,
  }
  h_route_changed.execute { get_subject = function () return dev end, get_source = no_src }
  h_plug.execute { get_subject = function () return dev end, get_source = no_src }

  -- routes-applied with nil source must STILL call transition:advance() and keep route muted!
  local advanced = false
  h_routes_applied.steps.start.execute ({
    get_data = function (_, k) return k == 'asahi.headphones.selected' and true or nil end,
    get_subject = function () return dev end,
    get_source = no_src,
  }, { advance = function () advanced = true end })
  flush_syncs ()
  expect (advanced, true, 'routes-applied advances transition cleanly with nil source')
  expect (j.verdict, false, 'stays fail-closed (verdict=false) when all OMs are unavailable')
  expect (dev.route_mute, true, 'keeps jack muted when all OMs are unavailable')

  -- Confirm timeout callback (no source) fails filter cleanly without crashing.
  for _, t in ipairs (pending_timers) do
    if not t.destroyed then t.fn () end
  end
  expect (j.failed, true, 'confirm timer fails filter cleanly when Plugin.find == nil')

  -- filter-removed and jack-removed with nil source do not crash.
  h_filter_removed.execute { get_subject = function () return pb end, get_source = no_src }
  h_jack_removed.execute { get_subject = function () return jack_node end, get_source = no_src }
  expect (jacks[JACK_NAME], nil, 'jack-removed cleans up cleanly with nil source')
end

-- 6. Non-standard event source falls back to Plugin.find("standard-event-source")
--    and async callbacks (link state-changed, clients_om object-added) work via fallback.
reset ()
do
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  -- Remove filter client initially so endpoints enter j.waiting until clients_om fires.
  table.remove (clients_list, 2)

  local nodes, links, ports = { jack_node }, {}, {}
  plugin_source = make_source {
    device = make_om { dev },
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }

  -- Non-standard source whose :call errors falls back cleanly to plugin_source.
  h_jack_added.execute {
    get_subject = function () return jack_node end,
    get_source = function () return make_nonstandard_source () end,
  }
  local j = jacks[JACK_NAME]
  expect (j ~= nil and j.module ~= nil, true, 'non-standard source falls back to Plugin.find')

  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  pb.vols, pb.mute = { 1.0, 1.0 }, false
  table.insert (nodes, cap)
  table.insert (nodes, pb)

  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return nil end }
  h_filter_added.execute { get_subject = function () return pb end, get_source = function () return nil end }
  expect (j.cap, nil, 'filter sink waits while client is unknown')

  local l_fl = make_link (221, 21, 10, 301, 401, 'negotiating')
  local l_fr = make_link (222, 21, 10, 302, 402, 'active')
  table.insert (links, l_fl)
  table.insert (links, l_fr)
  table.insert (ports, make_port (301, 21, 'FL'))
  table.insert (ports, make_port (302, 21, 'FR'))
  table.insert (ports, make_port (401, 10, 'FL'))
  table.insert (ports, make_port (402, 10, 'FR'))

  -- Client arrives -> clients_om object-added calls admitWaiting -> evaluates via plugin_source.
  local filter_client = { ['bound-id'] = 2, properties = { ['pipewire.sec.pid'] = '1234' }, update_permissions = function () end }
  table.insert (clients_list, filter_client)
  client_handlers[1] (nil, filter_client)
  expect (j.cap ~= nil and j.pb ~= nil, true, 'clients_om object-added admits waiting endpoints')
  expect (j.verdict, false, 'stays muted while link is still negotiating')

  -- Link transitions to active -> watchLink state-changed callback evaluates and unmutes!
  l_fl.state = 'active'
  l_fl.handlers['state-changed'][1] (l_fl, 'negotiating', 'active')
  expect (j.verdict, true, 'link state-changed callback completes readiness via fallback source')
  expect (dev.route_mute, false, 'link state-changed unmutes route')
end

-- 7. Deferred device-manager availability at sink admission:
--    restore-enabled startup where subject-driven device-added loads the
--    filter, sink is admitted while device OM is unavailable, and saved legacy
--    route props must migrate once device lookup recovers (never unmuting at
--    first-use defaults beforehand).
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local route_key = 'alsa_card.platform-sound:output:[Out] Headphones'
  state_stores['default-routes'] = {
    [route_key] = Json.Object {
      channelVolumes = { 0.125, 0.125 },
      mute = true,
    }:to_string (),
  }

  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })

  -- Jack arrives with nil source, then device-added loads filter via subject.
  h_jack_added.execute {
    get_subject = function () return jack_node end,
    get_source = function () return nil end,
  }
  h_dev_added.execute {
    get_subject = function () return dev end,
    get_source = function () return nil end,
  }
  local j = jacks[JACK_NAME]
  expect (j ~= nil and j.module ~= nil, true,
          'deferred-mig: device-added loads filter via subject with nil source')

  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  restore_applied[cap.id] = { source = 'default', vols = { 0.015625, 0.015625 }, mute = nil }
  cap.vols, cap.mute = { 0.015625, 0.015625 }, false
  pb.vols, pb.mute = { 1.0, 1.0 }, false

  local l_fl = make_link (231, 21, 10, 301, 401, 'active')
  local l_fr = make_link (232, 21, 10, 302, 402, 'active')
  local nodes = { jack_node, cap, pb }
  local links = { l_fl, l_fr }
  local ports = {
    make_port (301, 21, 'FL'), make_port (302, 21, 'FR'),
    make_port (401, 10, 'FL'), make_port (402, 10, 'FR'),
  }
  -- Source has node/link/port OMs ready, but NO device OM yet.
  local source_no_dev = make_source {
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return source_no_dev end }
  h_filter_added.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  h_filter_props.execute { get_subject = function () return cap end, get_source = function () return source_no_dev end }
  h_filter_props.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  h_links.execute {
    get_subject = function () return l_fl end,
    get_properties = function () return { ['event.type'] = 'link-added' } end,
    get_source = function () return source_no_dev end,
  }
  h_ports.execute { get_subject = function () return ports[4] end, get_source = function () return source_no_dev end }

  expect (j.mig ~= nil, true,
          'deferred-mig: keeps migration pending while device OM is unavailable')
  expect (j.verdict, false,
          'deferred-mig: stays fail-closed muted while migration planning is deferred')
  expect (dev.route_mute, true,
          'deferred-mig: does not unmute at first-use defaults before device OM recovers')
  expect (persisted[CAP_NAME], nil,
          'deferred-mig: does not persist first-use defaults while deferred')

  -- Device OM recovers -> evaluate() retries deferred planMigration and migrates legacy state.
  local source_with_dev = make_source {
    device = make_om { dev },
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_defaults.execute { get_source = function () return source_with_dev end }
  expect (j.cap.intended.vols[1], 0.125,
          'deferred-mig: migrates saved legacy volume once device OM recovers')
  expect (j.cap.intended.mute, true,
          'deferred-mig: migrates saved legacy mute once device OM recovers')
  expect (persisted[CAP_NAME] ~= nil and persisted[CAP_NAME].vols[1] == 0.125 and
          persisted[CAP_NAME].mute == true, true,
          'deferred-mig: persists migrated legacy volume and mute')
  expect (j.mig, nil,
          'deferred-mig: clears migration state after migrated sink confirms')
  expect (j.verdict, true,
          'deferred-mig: becomes ready only after deferred migration completes')
  expect (dev.route_mute, false,
          'deferred-mig: unmutes headphone route after migrated state is confirmed')
end

-- 8. Deferred planning with an interrupted pending migration record in state_table,
--    and deferred planning resolved by select-routes/noteLegacy via subject device.
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local law_key = 'alsa_card.platform-sound:[Out] Headphones'
  state_table[law_key] = Json.Object {
    status = 'pending',
    expect = { channelVolumes = { 0.015625, 0.015625 }, mute = false },
    target = { channelVolumes = { 0.35, 0.35 }, mute = true },
  }:to_string ()

  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return nil end }
  h_dev_added.execute { get_subject = function () return dev end, get_source = function () return nil end }
  local j = jacks[JACK_NAME]
  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  restore_applied[cap.id] = { source = 'default', vols = { 0.015625, 0.015625 }, mute = nil }
  cap.vols, cap.mute = { 0.015625, 0.015625 }, false
  pb.vols, pb.mute = { 1.0, 1.0 }, false

  local l_fl = make_link (241, 21, 10, 301, 401, 'active')
  local l_fr = make_link (242, 21, 10, 302, 402, 'active')
  local nodes = { jack_node, cap, pb }
  local links = { l_fl, l_fr }
  local ports = {
    make_port (301, 21, 'FL'), make_port (302, 21, 'FR'),
    make_port (401, 10, 'FL'), make_port (402, 10, 'FR'),
  }
  local source_no_dev = make_source {
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return source_no_dev end }
  h_filter_added.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  h_filter_props.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  expect (j.mig ~= nil and j.verdict == false, true,
          'deferred-pending: keeps interrupted pending migration deferred until device OM recovers')

  -- Recover via Plugin.find("standard-event-source") fallback and trigger port-added with nil source.
  plugin_source = make_source {
    device = make_om { dev },
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_ports.execute { get_subject = function () return ports[4] end, get_source = function () return nil end }
  expect (j.cap.intended.vols[1], 0.35,
          'deferred-pending: resumes interrupted pending migration target on OM recovery')
  expect (j.cap.intended.mute, true,
          'deferred-pending: resumes interrupted pending migration mute on OM recovery')
  expect (persisted[CAP_NAME] ~= nil and persisted[CAP_NAME].vols[1] == 0.35 and
          persisted[CAP_NAME].mute == true, true,
          'deferred-pending: persists resumed pending migration state')
  expect (j.verdict, true,
          'deferred-pending: becomes ready after resumed migration completes')
  expect (dev.route_mute, false,
          'deferred-pending: unmutes route after resumed migration completes')
end

-- 8b. Deferred planning resolved by select-routes (noteLegacy) via subject device even with nil source.
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return nil end }
  h_dev_added.execute { get_subject = function () return dev end, get_source = function () return nil end }
  local j = jacks[JACK_NAME]
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = tostring (j.gen),
  })
  restore_applied[cap.id] = { source = 'default', vols = { 0.015625, 0.015625 }, mute = nil }
  cap.vols, cap.mute = { 0.015625, 0.015625 }, false
  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return nil end }
  expect (j.mig ~= nil, true, 'deferred-noteLegacy: planning is deferred when cap arrives with nil source')

  dev_info_map[dev.id] = {
    name = 'alsa_card.platform-sound',
    route_infos = { [2] = { index = 2, name = '[Out] Headphones', direction = 'Output' } },
  }
  local sel_data = {
    ['selected-routes'] = {
      ['2'] = Json.Object { index = 2, props = { channelVolumes = { 0.4, 0.4 }, mute = false } }:to_string (),
    },
  }
  h_route_props.execute {
    get_subject = function () return dev end,
    get_source = function () return nil end,
    get_data = function (_, k) return sel_data[k] end,
    set_data = function (_, k, v) sel_data[k] = v end,
  }
  expect (j.cap.intended.vols[1], 0.4,
          'deferred-noteLegacy: resolves deferred plan and migrates via subject device with nil source')
  expect (persisted[CAP_NAME] ~= nil and persisted[CAP_NAME].vols[1] == 0.4, true,
          'deferred-noteLegacy: persists migrated volume after sink confirms')
  expect (j.verdict, false,
          'deferred-noteLegacy: remains fail-closed muted while link/port OMs are still unavailable')
end

-- 9. Deferred planning with genuinely no saved route state transitions cleanly
--    to first-use defaults on recovery, and jack removal while deferred cleans up.
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return nil end }
  h_dev_added.execute { get_subject = function () return dev end, get_source = function () return nil end }
  local j = jacks[JACK_NAME]
  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  restore_applied[cap.id] = { source = 'default', vols = { 0.015625, 0.015625 }, mute = nil }
  cap.vols, cap.mute = { 0.015625, 0.015625 }, false
  pb.vols, pb.mute = { 1.0, 1.0 }, false

  local l_fl = make_link (251, 21, 10, 301, 401, 'active')
  local l_fr = make_link (252, 21, 10, 302, 402, 'active')
  local nodes = { jack_node, cap, pb }
  local links = { l_fl, l_fr }
  local ports = {
    make_port (301, 21, 'FL'), make_port (302, 21, 'FR'),
    make_port (401, 10, 'FL'), make_port (402, 10, 'FR'),
  }
  local source_no_dev = make_source {
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return source_no_dev end }
  h_filter_added.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  h_filter_props.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  expect (j.mig ~= nil and j.verdict == false and dev.route_mute == true, true,
          'deferred-first-use: stays muted until device OM confirms no saved route state')

  -- Recover via device-added with full source -> resolves to "done" and unmutes at first-use volume.
  local source_with_dev = make_source {
    device = make_om { dev },
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_dev_added.execute { get_subject = function () return dev end, get_source = function () return source_with_dev end }
  expect (j.mig, nil, 'deferred-first-use: clears migration after finding no saved route state')
  expect (state_table['alsa_card.platform-sound:[Out] Headphones'], 'done',
          'deferred-first-use: marks migration done when no saved route props exist')
  expect (j.cap.intended.vols[1], 0.015625,
          'deferred-first-use: keeps first-use default volume')
  expect (j.verdict, true, 'deferred-first-use: becomes ready once confirmed first-use')
  expect (dev.route_mute, false, 'deferred-first-use: unmutes route at first-use volume')
end

-- 9b. Jack removal while migration planning is deferred cleans up cleanly without crashing.
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return nil end }
  h_dev_added.execute { get_subject = function () return dev end, get_source = function () return nil end }
  local j = jacks[JACK_NAME]
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = tostring (j.gen),
  })
  restore_applied[cap.id] = { source = 'default', vols = { 0.015625, 0.015625 }, mute = nil }
  cap.vols, cap.mute = { 0.015625, 0.015625 }, false
  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return nil end }
  expect (j.mig ~= nil, true, 'deferred-remove: migration planning is deferred before removal')

  h_jack_removed.execute { get_subject = function () return jack_node end, get_source = function () return nil end }
  expect (jacks[JACK_NAME], nil, 'deferred-remove: jack entry removed cleanly')
  expect (j.mig, nil, 'deferred-remove: deferred migration state cleared on retire')
end

-- 9c. Deferred planning when migration is already "done" resolves cleanly and
--     unmutes via evaluate() once device OM recovers.
reset ()
do
  restore_enabled_val = true
  local dev = make_device (100, 7, 2, 'yes', true)
  local law_key = 'alsa_card.platform-sound:[Out] Headphones'
  state_table[law_key] = 'done'

  local jack_node = make_node (101, 10, {
    ['node.name'] = JACK_NAME, ['card.profile.device'] = '2', ['device.id'] = '7',
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  h_jack_added.execute { get_subject = function () return jack_node end, get_source = function () return nil end }
  h_dev_added.execute { get_subject = function () return dev end, get_source = function () return nil end }
  local j = jacks[JACK_NAME]
  local gen = tostring (j.gen)
  local cap = make_node (102, 20, {
    ['node.name'] = CAP_NAME, ['media.class'] = 'Audio/Sink',
    ['client.id'] = '2', ['audio.channels'] = '2',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  local pb = make_node (103, 21, {
    ['node.name'] = PB_NAME, ['media.class'] = 'Stream/Output/Audio',
    ['client.id'] = '2', ['audio.channels'] = '2', ['audio.position'] = 'FL,FR',
    ['asahi.headphones.jack'] = JACK_NAME, ['asahi.headphones.generation'] = gen,
  })
  restore_applied[cap.id] = { source = 'stored', vols = { 0.5, 0.5 }, mute = false }
  cap.vols, cap.mute = { 0.5, 0.5 }, false
  pb.vols, pb.mute = { 1.0, 1.0 }, false

  local l_fl = make_link (261, 21, 10, 301, 401, 'active')
  local l_fr = make_link (262, 21, 10, 302, 402, 'active')
  local nodes = { jack_node, cap, pb }
  local links = { l_fl, l_fr }
  local ports = {
    make_port (301, 21, 'FL'), make_port (302, 21, 'FR'),
    make_port (401, 10, 'FL'), make_port (402, 10, 'FR'),
  }
  local source_no_dev = make_source {
    node = make_om (nodes),
    link = make_om (links),
    port = make_om (ports),
  }
  h_filter_added.execute { get_subject = function () return cap end, get_source = function () return source_no_dev end }
  h_filter_added.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  h_filter_props.execute { get_subject = function () return pb end, get_source = function () return source_no_dev end }
  expect (j.mig ~= nil and j.verdict == false, true,
          'deferred-done: stays muted until device OM confirms migration status')

  -- Recover via route-changed (subject device + source with node/link/port OMs, still no device OM!).
  h_route_changed.execute { get_subject = function () return dev end, get_source = function () return source_no_dev end }
  expect (j.mig, nil, 'deferred-done: clears deferred plan once device confirms already done')
  expect (j.cap.intended.vols[1], 0.5, 'deferred-done: preserves stored sink volume')
  expect (j.verdict, true, 'deferred-done: becomes ready via route-changed subject device')
  expect (dev.route_mute, false, 'deferred-done: unmutes route via route-changed applyRoutePolicy')
end
