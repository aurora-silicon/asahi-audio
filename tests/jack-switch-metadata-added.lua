-- SPDX-License-Identifier: MIT
-- Exercise the real jack-switch hooks when Plugin.find("standard-event-source")
-- returns nil or object managers are unavailable.
-- Run: lua tests/jack-switch-metadata-added.lua conf/asahi-jack-switch.lua
local script = arg[1] or 'conf/asahi-jack-switch.lua'
local hooks, subscribers, nodes_list, filter_statuses = {}, {}, {}, {}
local plugin_source = nil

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
Plugin = {
  find = function (name)
    return name == 'standard-event-source' and plugin_source or nil
  end,
}

local function match_query (item, query)
  for _, c in ipairs (query) do
    if type (c) == 'table' then
      local key, op, want = c[1], c[2], c[3]
      local got = key == 'bound-id' and item['bound-id']
          or (key == 'metadata.name' and item.name)
          or (item.properties and item.properties[key])
      if op == '=' and tostring (got) ~= tostring (want) then return false end
    end
  end
  return true
end

local function make_om (items)
  return {
    activate = function () end,
    iterate = function ()
      local i = 0
      return function () i = i + 1; return items[i] end
    end,
    lookup = function (_, query)
      for _, item in ipairs (items) do
        if match_query (item, query) then return item end
      end
      return nil
    end,
  }
end

ObjectManager = function () return make_om (nodes_list) end

local function wrap (value) return { parse = function () return value end } end
Json = {
  Raw = function (text)
    local name = type (text) == 'string' and text:match ('"name"%s*:%s*"([^"]*)"') or nil
    return {
      is_object = function () return type (text) == 'string' and text:match ('^%s*{') ~= nil end,
      parse = function () return { name = name } end,
    }
  end,
  Object = function (props)
    return setmetatable ({
      to_string = function () return '{ "name": "' .. tostring (props.name) .. '" }' end,
    }, { __index = props })
  end,
  Array = function (list) return wrap (list) end,
}

package.preload['common-utils'] = function ()
  return {
    get_object_manager = function () error ('common-utils.get_object_manager must not be called') end,
    get_default_metadata_object = function () error ('common-utils.get_default_metadata_object must not be called') end,
    parseParam = function (p) return p end,
    arrayContains = function (a, value)
      for _, v in ipairs (a) do if v == value then return true end end
      return false
    end,
  }
end
package.preload['asahi-headphone-utils'] = function ()
  return {
    filter_status = function (name) return filter_statuses[name] end,
    filter_ready = function () return false end,
    subscribe = function (fn) table.insert (subscribers, fn) end,
  }
end
package.preload['linking-utils'] = function ()
  return {
    unwrap_select_target_event = function (_, event)
      return event:get_source (), nil, event.si, event.si_props, event.si_flags, event.data.target
    end,
  }
end

dofile (script)

local function expect (got, want, what)
  assert (got == want, what .. ': got "' .. tostring (got) .. '", want "' .. tostring (want) .. '"')
  print ('PASS ' .. what)
end

local function make_metadata (initial)
  local store, sets = {}, {}
  for k, v in pairs (initial or {}) do store[k] = v end
  return {
    name = 'default', sets = sets, store = store,
    find = function (_, subject, key) assert (subject == 0); return store[key] end,
    set = function (_, subject, key, mtype, value)
      assert (subject == 0 and mtype == 'Spa:String:JSON')
      store[key] = value
      table.insert (sets, { key = key, value = value })
    end,
  }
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

local function make_jack (name, device_id, cpd, extra)
  local props = {
    ['node.name'] = name, ['media.class'] = 'Audio/Sink',
    ['device.id'] = tostring (device_id), ['card.profile.device'] = tostring (cpd),
    ['asahi.jack.switch-on-plug'] = 'true',
  }
  for k, v in pairs (extra or {}) do props[k] = v end
  return { id = 100, ['bound-id'] = 10, properties = props }
end

local function make_device (bound_id, cpd, available)
  return {
    ['bound-id'] = bound_id,
    iterate_params = function (_, kind)
      local done = false
      return function ()
        if done or kind ~= 'EnumRoute' then return nil end
        done = true
        return { direction = 'Output', devices = { cpd }, available = available }
      end
    end,
  }
end

local function reset ()
  for _, t in ipairs { plugged, pending, node_names, filter_statuses } do
    for k in pairs (t) do t[k] = nil end
  end
  for i = #nodes_list, 1, -1 do nodes_list[i] = nil end
  plugin_source = nil
end

local JACK = 'alsa_output.platform-sound.HiFi__Headphones__sink'
local SPEAKERS = { ['node.name'] = 'sgv2.voicing.j316', ['media.class'] = 'Audio/Sink', ['sgv2.machine'] = 'j316' }
local USB = { ['node.name'] = 'alsa_output.usb-dac', ['media.class'] = 'Audio/Sink' }

local meta_hook = hooks['default-nodes/asahi-jack-switch-metadata-added']
local node_added_hook = hooks['default-nodes/asahi-jack-switch-node-added']
local device_added_hook = hooks['default-nodes/asahi-jack-switch-device-added']
local routes_hook = hooks['default-nodes/asahi-jack-switch-routes']
local target_added_hook = hooks['default-nodes/asahi-jack-switch-target-added']
local skip_hook = hooks['default-nodes/asahi-skip-volume-law-jack']
local no_speakers_hook = hooks['linking/asahi-jack-plugged-no-speakers']
assert (meta_hook and meta_hook.after == 'default-nodes/metadata-added', 'metadata-added hook ordering')

-- 1. metadata-added via subject and source works with Plugin.find == nil.
for _, use_subject in ipairs { true, false } do
  reset ()
  local jack = make_jack (JACK, 7, 2)
  local dev = make_device (7, 2, 'yes')
  local metadata = make_metadata { ['default.configured.audio.sink'] = '{ "name": "sgv2.voicing.j316" }' }
  table.insert (nodes_list, jack)
  local source = make_source { metadata = make_om { metadata }, device = make_om { dev }, node = make_om { jack } }
  meta_hook.execute {
    get_source = function () return source end,
    get_subject = function () return use_subject and metadata or nil end,
  }
  local label = use_subject and 'via subject' or 'via source fallback'
  expect (#metadata.sets, 1, 'metadata-added ' .. label .. ' sets default once')
  expect (metadata.sets[1].value, '{ "name": "' .. JACK .. '" }', 'metadata-added ' .. label .. ' selects jack')
  expect (plugged[JACK], true, 'metadata-added ' .. label .. ' marks jack plugged')
  expect (pending[JACK], nil, 'metadata-added ' .. label .. ' clears pending')
end

-- 2. Cold-boot law-filter jack: plug -> metadata-added -> filter ready, all with Plugin.find == nil.
reset ()
do
  local filter_name = 'effect_input.headphone-law'
  local jack = make_jack (JACK, 7, 2, {
    ['asahi.jack.default-node'] = filter_name,
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local dev = make_device (7, 2, 'yes')
  local metadata = make_metadata { ['default.configured.audio.sink'] = '{ "name": "sgv2.voicing.j714" }' }
  table.insert (nodes_list, jack)

  node_added_hook.execute {
    get_subject = function () return jack end,
    get_source = function () return make_source { device = make_om { dev }, node = make_om { jack } } end,
  }
  expect (pending[JACK].configured, false, 'pending records configured = false before metadata')

  local source = make_source { metadata = make_om { metadata }, device = make_om { dev }, node = make_om { jack } }
  meta_hook.execute { get_source = function () return source end, get_subject = function () return metadata end }
  expect (pending[JACK].configured, 'sgv2.voicing.j714', 'metadata-added records restored default')
  expect (#metadata.sets, 0, 'law-filter switch waits until filter is ready')

  -- While law jack is plugged, select-default-node and select-target drop built-in speakers via event source.
  local data = { ['available-nodes'] = Json.Array { SPEAKERS, USB } }
  skip_hook.execute {
    get_properties = function () return { ['default-node.type'] = 'audio.sink' } end,
    get_data = function (_, k) return data[k] end,
    set_data = function (_, k, v) data[k] = v end,
    get_source = function () return source end,
  }
  local kept = data['available-nodes']:parse ()
  expect (#kept == 1 and kept[1]['node.name'] or '', USB['node.name'],
          'select-default-node skips built-in speakers via event source')

  local ev = {
    si = {}, si_props = { ['node.name'] = 'app', ['media.class'] = 'Stream/Output/Audio' },
    si_flags = { has_defined_target = false },
    data = { target = { get_associated_proxy = function () return { properties = SPEAKERS } end } },
    get_source = function () return source end,
    set_data = function (self, k, v) self.data[k] = v end,
  }
  no_speakers_hook.execute (ev)
  expect (ev.data.target, nil, 'select-target drops built-in speakers via event source')

  -- Filter node arrives and becomes ready.
  local filter_node = { ['bound-id'] = 42, properties = { ['node.name'] = filter_name, ['asahi.headphones.generation'] = '3' } }
  filter_statuses[filter_name] = { ready = true, capture_id = 42, gen = 3 }
  local ready_source = make_source { metadata = make_om { metadata }, device = make_om { dev }, node = make_om { jack, filter_node } }
  target_added_hook.execute { get_subject = function () return filter_node end, get_source = function () return ready_source end }
  expect (#metadata.sets, 1, 'selects ready filter sink once available')
  expect (metadata.sets[1].value, '{ "name": "' .. filter_name .. '" }', 'switches to law filter sink')
end

-- 3. Nil source and unavailable object managers never throw and preserve pending state.
reset ()
do
  local jack = make_jack (JACK, 7, 2)
  local dev = make_device (7, 2, 'yes')
  table.insert (nodes_list, jack)
  pending[JACK] = { target = JACK, key = 'default.configured.audio.sink', configured = 'sgv2.voicing.j316', law = false }
  local empty_source = make_source {}
  local no_fn = function () return nil end

  meta_hook.execute { get_source = no_fn, get_subject = no_fn }
  meta_hook.execute { get_source = function () return empty_source end, get_subject = no_fn }
  node_added_hook.execute { get_subject = function () return jack end, get_source = no_fn }
  device_added_hook.execute { get_subject = function () return dev end, get_source = no_fn }
  routes_hook.execute { get_subject = function () return dev end, get_source = function () return empty_source end }
  target_added_hook.execute { get_subject = function () return jack end, get_source = no_fn }
  target_added_hook.execute { get_subject = function () return jack end, get_source = function () return empty_source end }
  subscribers[1] (JACK, { ready = true })
  skip_hook.execute {
    get_properties = function () return { ['default-node.type'] = 'audio.sink' } end,
    get_data = function () return Json.Array { SPEAKERS } end,
    set_data = function () end,
    get_source = no_fn,
  }
  no_speakers_hook.execute {
    si = {}, si_props = { ['media.class'] = 'Stream/Output/Audio' },
    si_flags = { has_defined_target = false },
    data = { target = { get_associated_proxy = function () return { properties = SPEAKERS } end } },
    get_source = function () return empty_source end,
    set_data = function () end,
  }
  assert (pending[JACK] ~= nil, 'pending selection preserved when device OM is unavailable')
  -- Once device OM is available and jack is unplugged, settle clears pending.
  settle (JACK, make_source { device = make_om { make_device (7, 2, 'no') } })
  expect (pending[JACK], nil, 'unplugged jack clears pending when device OM is available')
  print ('PASS nil source and unavailable object managers return cleanly')
end

-- 4. User choice made after the plug is preserved when hutils.subscribe settles via Plugin.find.
reset ()
do
  local filter_name = 'effect_input.headphone-law'
  local jack = make_jack (JACK, 7, 2, {
    ['asahi.jack.default-node'] = filter_name,
    ['asahi.headphones.filter-path'] = '/tmp/law.json',
  })
  local dev = make_device (7, 2, 'yes')
  local metadata = make_metadata { ['default.configured.audio.sink'] = '{ "name": "sgv2.voicing.j714" }' }
  table.insert (nodes_list, jack)
  local source = make_source { metadata = make_om { metadata }, device = make_om { dev }, node = make_om { jack } }
  meta_hook.execute { get_source = function () return source end, get_subject = function () return metadata end }

  metadata.store['default.configured.audio.sink'] = '{ "name": "bluez_output.user_choice" }'
  local filter_node = { ['bound-id'] = 42, properties = { ['node.name'] = filter_name, ['asahi.headphones.generation'] = '4' } }
  filter_statuses[filter_name] = { ready = true, capture_id = 42, gen = 4 }
  plugin_source = make_source { metadata = make_om { metadata }, device = make_om { dev }, node = make_om { jack, filter_node } }

  subscribers[1] (filter_name, filter_statuses[filter_name])
  expect (metadata.store['default.configured.audio.sink'], '{ "name": "bluez_output.user_choice" }',
          'keeps default chosen by hand after plug')
  expect (#metadata.sets, 0, 'does not overwrite user choice')
  expect (plugged[JACK], true, 'plug counts as handled once given up for user choice')
  expect (pending[JACK], nil, 'pending cleared once given up for user choice')
  expect (plugin_source.rescans[1], 'default-nodes', 'subscriber schedules default-nodes rescan')
end
