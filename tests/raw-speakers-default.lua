-- SPDX-License-Identifier: MIT
-- Run the real raw-speaker hooks on WirePlumber's select-default-node and
-- select-target events, and check the 99-aurora.conf rule that marks the node.
-- Run: lua tests/raw-speakers-default.lua conf/aurora-raw-speakers.lua conf/wireplumber.conf
local hooks = {}
local logged = {}
Log = { open_topic = function ()
  local function rec (_, a, b) table.insert (logged, tostring (b or a)) end
  return { info = rec, debug = rec }
end }
EventInterest = function (o) return o end
Constraint = function (c) return c end
SimpleEventHook = function (o)
  o.register = function () hooks[o.name] = o end
  return o
end
local function wrap (value) return { parse = function () return value end } end
Json = {
  Object = function (props) return props end,
  Array = function (list) return wrap (list) end,
}
package.loaded['linking-utils'] = {
  unwrap_select_target_event = function (_, event)
    return nil, nil, event.si, event.si_props, event.si_flags, event.data.target
  end,
}
dofile (arg[1] or 'conf/aurora-raw-speakers.lua')

local function expect (got, want, what)
  assert (got == want, what .. ': got "' .. tostring (got) .. '", want "' .. tostring (want) .. '"')
  print ('PASS ' .. what)
end

-- 99-aurora.conf: the speaker PCM's rule sets the marker and priority 0.
do
  local f = assert (io.open (arg[2] or 'conf/wireplumber.conf'))
  local conf = f:read ('a')
  f:close ()
  -- the one rule matching only the speaker PCM's path that sets the marker
  -- (the legacy RawSpeakers naming rule matches the same path)
  local rule
  for body in conf:gmatch ('{%s*matches = %[%s*{ api%.alsa%.path = "~hw:Apple%[JK%]%[0%-9%]%[0%-9%]%[0%-9%]%[a%-z%]%?,1" }%s*%]%s*actions = {%s*update%-props = {(.-)}') do
    if body:find ('aurora%.speakers%.raw') then
      assert (not rule, 'two rules set aurora.speakers.raw')
      rule = body
    end
  end
  assert (rule, 'no rule for the speaker PCM sets aurora.speakers.raw')
  for _, want in ipairs { 'aurora%.speakers%.raw = true', 'priority%.session = 0', 'priority%.driver = 0' } do
    assert (rule:find (want), 'speaker PCM rule lacks ' .. want)
  end
  print ('PASS the speaker PCM rule marks the node, priorities 0')
  -- the script is loaded and required in the main profile
  assert (conf:find ('name = default%-nodes/aurora%-raw%-speakers%.lua, type = script/lua'))
  assert (conf:find ('hooks%.aurora%.raw%-speakers = required'))
  print ('PASS the hook is a required component')
end

local dhook = hooks['default-nodes/aurora-raw-speakers']
assert (dhook, 'no default-nodes hook')
for _, name in ipairs { 'find-selected-default-node', 'find-stored-default-node',
                        'find-best-default-node' } do
  local found = false
  for _, before in ipairs (dhook.before) do found = found or before == 'default-nodes/' .. name end
  assert (found, 'not before ' .. name)
end
-- every default-node type (a sink's monitor is a source candidate too)
expect (#dhook.interests, 1, 'one interest')
for _, c in ipairs (dhook.interests[1]) do
  assert (c[1] ~= 'default-node.type', 'the hook must see sources too')
end
print ('PASS ahead of every picking hook, for every default type')

-- WirePlumber hands props over as strings
local RAW_UCM = { ['node.name'] = 'alsa_output.platform-sound.HiFi__Speaker__sink',
                  ['media.class'] = 'Audio/Sink', ['aurora.speakers.raw'] = 'true',
                  ['priority.session'] = '0' }
local RAW_NAMED = { ['node.name'] = 'alsa_output.platform-sound.RawSpeakers',
                    ['media.class'] = 'Audio/Sink', ['aurora.speakers.raw'] = 'true' }
local VOICING = { ['node.name'] = 'sgv2.voicing.j616', ['media.class'] = 'Audio/Sink',
                  ['priority.session'] = '1000', ['sgv2.machine'] = 'j616' }
local HDMI = { ['node.name'] = 'alsa_output.platform-audio-controller-1.HiFi__HDMI1__sink',
               ['media.class'] = 'Audio/Sink', ['priority.session'] = '1009' }

local function select (...)
  local data = { ['available-nodes'] = Json.Array ({...}) }
  dhook.execute {
    get_data = function (_, key) return data[key] end,
    set_data = function (_, key, value) data[key] = value end,
  }
  local names = {}
  for _, props in ipairs (data['available-nodes']:parse ()) do
    table.insert (names, props['node.name'])
  end
  return table.concat (names, ' ')
end

expect (select (RAW_NAMED), '', 'the raw speaker node alone: no candidate, no default')
expect (select (RAW_UCM, HDMI), HDMI['node.name'], 'the UCM raw speaker node is left out')
expect (select (RAW_NAMED, VOICING), VOICING['node.name'], 'raw beside the voicing: only the voicing')
expect (select (VOICING, HDMI), VOICING['node.name'] .. ' ' .. HDMI['node.name'],
        'other sinks untouched')
expect (select (), '', 'no nodes')

-- select-target
local thook = hooks['linking/aurora-raw-speakers-target']
assert (thook, 'no linking hook')
expect (thook.before, 'linking/prepare-link', 'before prepare-link')
for _, name in ipairs { 'find-defined-target', 'find-default-target', 'find-best-target',
                        'get-filter-from-target' } do
  local found = false
  for _, after in ipairs (thook.after) do found = found or after == 'linking/' .. name end
  assert (found, 'not after ' .. name)
end
print ('PASS linking hook runs after every target picker')

local function target_of (props)
  return { get_associated_proxy = function (_, kind)
    assert (kind == 'node')
    return { properties = props }
  end }
end

local function link (target_props, defined)
  local ev = {
    si = {}, si_props = { ['node.name'] = 'firefox', ['media.class'] = 'Stream/Output/Audio' },
    si_flags = { has_defined_target = defined },
    data = { target = target_props and target_of (target_props) or nil },
  }
  ev.set_data = function (self, key, value) self.data[key] = value end
  thook.execute (ev)
  local t = ev.data.target
  return t and t:get_associated_proxy ('node').properties['node.name'] or nil
end

expect (link (RAW_NAMED, false), nil, 'fallback to the raw speaker node is dropped')
expect (link (RAW_UCM, false), nil, 'fallback to the UCM raw speaker node is dropped')
expect (link (RAW_NAMED, true), RAW_NAMED['node.name'],
        'a stream that names the raw node (legacy graph output) keeps it')
expect (link (VOICING, false), VOICING['node.name'], 'the voicing is kept')
expect (link (nil, false), nil, 'no target stays no target')

-- the property's accepted spellings
expect (isRawSpeakers ({ ['aurora.speakers.raw'] = true }), true, 'boolean true')
expect (isRawSpeakers ({ ['aurora.speakers.raw'] = 'false' }), false, '"false" is not raw')
expect (isRawSpeakers ({}), false, 'unset is not raw')
expect (isRawSpeakers (nil), false, 'nil props')
