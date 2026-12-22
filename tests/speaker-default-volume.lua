-- SPDX-License-Identifier: MIT
-- Built-in Mac speaker Audio/Sink nodes with nothing stored start audible at a
-- usable default volume instead of 40 %; a stored zero or mute stays silent.
-- Run: lua tests/speaker-default-volume.lua conf/aurora-speaker-default.lua
local script = arg[1] or 'conf/aurora-speaker-default.lua'
local hooks, state_tbl = {}, {}
local settings_bool = { ['node.stream.restore-props'] = true }
local settings_float = { ['device.routes.default-sink-volume'] = 0.125 }
local rule_overrides = {}

local function copy (v)
  if type (v) ~= 'table' then return v end
  local t = {}; for k, x in pairs (v) do t[k] = copy (x) end; return t
end

Json = {
  Array = function (t) return t end,
  Raw = function (v) return {
    is_object = function () return type (v) == 'table' end,
    parse = function () return copy (v) end,
  } end,
}
Conf = { get_section_as_json = function () return {} end }
JsonUtils = {
  match_rules_update_properties = function (_, props)
    local out = copy (props)
    local ov = rule_overrides[out['node.name']]
    if ov then for k, v in pairs (ov) do out[k] = v end end
    return out
  end,
}
Pod = {
  Array = function (t) return { __pod = 'array', values = copy (t) } end,
  Object = function (t) return { __pod = 'object', props = copy (t) } end,
}
Log = { open_topic = function () return { info = function () end, notice = function () end } end }
package.preload['common-utils'] = function ()
  return { parseParam = function (p) return p end }
end
SimpleEventHook = function (def)
  hooks[def.name] = def
  return { register = function () end }
end
EventInterest = function (o) return o end
Constraint = function (c) return c end
State = function () return { load = function () return state_tbl end } end
Settings = {
  get_boolean = function (k) return settings_bool[k] end,
  get_float = function (k) return settings_float[k] end,
}

dofile (script)

local add_hook = hooks['node/aurora-speaker-default']
local track_hook = hooks['node/aurora-speaker-default-track']
assert (add_hook, 'add hook not found')
assert (track_hook, 'track hook not found')
assert (add_hook.after == 'node/restore-stream', 'must run after node/restore-stream')

local function make_node (props, format_channels, live_props)
  local sent = nil
  local node = {
    properties = copy (props),
    set_param = function (_, name, pod)
      assert (name == 'Props', 'unexpected param ' .. tostring (name))
      sent = pod.props
    end,
    iterate_params = function (_, kind)
      local used = false
      return function ()
        if used then return nil end
        used = true
        if kind == 'Format' and format_channels then
          return { parse = function () return { properties = { channels = format_channels } } end }
        elseif kind == 'Props' and live_props then
          return live_props
        end
        return nil
      end
    end,
  }
  return node, function () return sent end
end

local function clear_state ()
  for k in pairs (state_tbl) do state_tbl[k] = nil end
  for k in pairs (last_known) do last_known[k] = nil end
  for k in pairs (rule_overrides) do rule_overrides[k] = nil end
  settings_bool['node.stream.restore-props'] = true
  settings_float['device.routes.default-sink-volume'] = 0.125
end

local function fire_add (node)
  add_hook.execute { get_subject = function () return node end }
end

local function fire_change (node)
  track_hook.execute { get_subject = function () return node end }
end

local function check_vols (pod, count, expected, label, mute)
  assert (pod ~= nil, label .. ': expected set_param')
  assert (pod.channelVolumes ~= nil, label .. ': missing channelVolumes')
  local vals = pod.channelVolumes.values
  assert (vals[1] == 'Spa:Float', label .. ': missing Spa:Float tag')
  assert (#vals - 1 == count, label .. ': expected ' .. count .. ' channels, got ' .. (#vals - 1))
  for i = 2, #vals do
    assert (math.abs (vals[i] - expected) < 1e-6,
        label .. ': ch ' .. (i - 1) .. ' got ' .. tostring (vals[i]) .. ', want ' .. tostring (expected))
  end
  assert (pod.mute == (mute or false), label .. ': got mute=' .. tostring (pod.mute))
  print ('PASS ' .. label)
end

local J713_PROPS = {
  ['media.class'] = 'Audio/Sink',
  ['media.name'] = 'MacBook Air Speakers',
  ['node.name'] = 'sgv2.voicing.j713',
  ['audio.channels'] = '12',
  ['state.default-volume'] = '0.064',
}
local J473_PROPS = {
  ['media.class'] = 'Audio/Sink',
  ['media.name'] = 'Mac mini Speakers',
  ['node.name'] = 'sgv2.voicing.j473',
  ['audio.channels'] = '1',
  ['state.default-volume'] = '0.064',
}

-- 1: fresh sgv2.voicing (nothing stored) -> 0.125 (50 % cubic) on 12 ch, unmuted
clear_state ()
local n, got = make_node (J713_PROPS)
fire_add (n)
check_vols (got (), 12, 0.125, 'fresh sgv2.voicing.j713 -> 0.125 x12 unmuted')

-- 2: stored 0.00 MUTED on J713 -> untouched
clear_state ()
state_tbl['Audio/Sink:media.name:MacBook Air Speakers'] = {
  mute = true, volume = 1.0,
  channelVolumes = { 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 },
}
n, got = make_node (J713_PROPS)
fire_add (n)
assert (got () == nil, 'stored 0.00 muted must stay as it is')
print ('PASS stored 0.00 muted J713 untouched')

-- 3: stored 0.00 unmuted on mono J473 -> untouched
clear_state ()
state_tbl['Audio/Sink:media.name:Mac mini Speakers'] = {
  mute = false, volume = 1.0, channelVolumes = { 0.0 },
}
n, got = make_node (J473_PROPS)
fire_add (n)
assert (got () == nil, 'stored 0.00 unmuted must stay as it is')
print ('PASS stored 0.00 mono J473 untouched')

-- 4: stored mute=true with positive volume (incl. 100 %) -> preserved muted
clear_state ()
state_tbl['Audio/Sink:media.name:MacBook Air Speakers'] = {
  mute = true, volume = 1.0, channelVolumes = { 1.0, 1.0 },
}
n, got = make_node (J713_PROPS)
fire_add (n)
assert (got () == nil, 'deliberate mute at positive volume must stay muted')
print ('PASS stored mute at 100 % preserved muted')

-- 4b: stored mute=true with missing channelVolumes -> default 0.125, still muted
clear_state ()
state_tbl['Audio/Sink:media.name:MacBook Air Speakers'] = {
  mute = true, volume = 1.0,
}
n, got = make_node (J713_PROPS)
fire_add (n)
check_vols (got (), 12, 0.125, 'stored mute with missing channelVolumes -> 0.125 x12 muted', true)

-- 5: stored valid positive unmuted volume -> untouched
clear_state ()
state_tbl['Audio/Sink:media.name:MacBook Air Speakers'] = {
  mute = false, volume = 1.0, channelVolumes = { 0.027, 0.027 },
}
n, got = make_node (J713_PROPS)
fire_add (n)
assert (got () == nil, 'valid positive unmuted volume should not be touched')
print ('PASS stored positive unmuted volume untouched')

-- 4c: unusable stored channelVolumes -> default 0.125, unmuted
clear_state ()
state_tbl['Audio/Sink:media.name:Mac mini Speakers'] = {
  mute = false, volume = 1.0, channelVolumes = { 0 / 0 },
}
n, got = make_node (J473_PROPS)
fire_add (n)
check_vols (got (), 1, 0.125, 'unusable channelVolumes -> 0.125 x1 unmuted')

-- 6: stored scalar master volume 0.0 -> 1.0, muted: usable again, not loud
clear_state ()
state_tbl['Audio/Sink:media.name:Mac mini Speakers'] = {
  mute = false, volume = 0.0, channelVolumes = { 0.216 },
}
n, got = make_node (J473_PROPS)
fire_add (n)
assert (got () ~= nil and got ().volume == 1.0, 'zero scalar master volume not reset')
assert (got ().channelVolumes == nil, 'positive channelVolumes should stay')
assert (got ().mute == true, 'a stored volume of 0 must stay silent')
print ('PASS zero scalar master volume -> 1.0 muted')

-- 6b: unusable scalar master volume -> 1.0, the stored mute state kept
for _, m in ipairs ({ false, true }) do
  clear_state ()
  state_tbl['Audio/Sink:media.name:Mac mini Speakers'] = {
    mute = m, volume = -1.0, channelVolumes = { 0.216 },
  }
  n, got = make_node (J473_PROPS)
  fire_add (n)
  assert (got ().volume == 1.0 and got ().mute == m, 'unusable master, mute ' .. tostring (m))
end
print ('PASS unusable scalar master volume -> 1.0, mute kept')

-- 7: custom device.routes.default-sink-volume setting is followed
clear_state ()
settings_float['device.routes.default-sink-volume'] = 0.216
n, got = make_node (J473_PROPS)
fire_add (n)
check_vols (got (), 1, 0.216, 'custom default-sink-volume 0.216 followed')

-- 8: legacy audio_effect convolver keeps higher state.default-volume (0.343)
clear_state ()
local LEGACY_PROPS = {
  ['media.class'] = 'Audio/Sink',
  ['media.name'] = 'MacBook Air Speakers',
  ['node.name'] = 'audio_effect.j313-convolver',
  ['audio.channels'] = '2',
  ['state.default-volume'] = '0.343',
}
n, got = make_node (LEGACY_PROPS)
fire_add (n)
check_vols (got (), 2, 0.343, 'legacy convolver keeps state.default-volume 0.343')

-- 9: internal sgv2 streams and non-speaker nodes are never touched
clear_state ()
for _, bad in ipairs ({
  { ['media.class'] = 'Stream/Output/Audio', ['node.name'] = 'sgv2.voicing.j713.out' },
  { ['media.class'] = 'Audio/Sink', ['node.name'] = 'sgv2.voicing.j713.out' },
  { ['media.class'] = 'Audio/Sink/Internal', ['node.name'] = 'sgv2.speaker.j713' },
  { ['media.class'] = 'Audio/Sink/Internal', ['node.name'] = 'sgv2.hold.j713' },
  { ['media.class'] = 'Audio/Sink', ['node.name'] = 'alsa_output.platform-sound.HiFi__Headphones__sink', ['device.routes'] = '1' },
  { ['media.class'] = 'Audio/Sink', ['node.name'] = 'audio_effect.j700-convolver', ['asahi.restore-props'] = 'true' },
}) do
  n, got = make_node (bad)
  fire_add (n)
  assert (got () == nil, 'unexpected set_param on ' .. tostring (bad['node.name']))
end
print ('PASS internal, routed, and asahi.restore-props nodes untouched')

-- 10: stream.rules state.restore-props = false opt-out is respected
clear_state ()
rule_overrides['sgv2.voicing.j713'] = { ['state.restore-props'] = 'false' }
n, got = make_node (J713_PROPS)
fire_add (n)
assert (got () == nil, 'state.restore-props=false opt-out was ignored')
print ('PASS stream.rules state.restore-props=false opt-out respected')

-- 11: node.stream.restore-props = false ignores stored state and applies default
clear_state ()
settings_bool['node.stream.restore-props'] = false
state_tbl['Audio/Sink:media.name:Mac mini Speakers'] = {
  mute = false, volume = 1.0, channelVolumes = { 0.8 },
}
n, got = make_node (J473_PROPS)
fire_add (n)
check_vols (got (), 1, 0.125, 'restore-props=false uses default 0.125')

-- 12: live session mute/volume change is never overridden, and rapid recreate uses tracked state
clear_state ()
state_tbl['Audio/Sink:media.name:MacBook Air Speakers'] = {
  mute = true, volume = 1.0, channelVolumes = { 0.0, 0.0 },
}
local n_live, got_live = make_node (J713_PROPS, nil, {
  mute = true, volume = 1.0, channelVolumes = { 0.0, 0.0 },
})
fire_change (n_live)
assert (got_live () == nil, 'live session mute must never be overridden')
-- Now user sets 0.35 unmuted; disk still has stale 0.00 muted before flush
local n_raised, got_raised = make_node (J713_PROPS, nil, {
  mute = false, volume = 1.0, channelVolumes = { 0.042875, 0.042875 },
})
fire_change (n_raised)
assert (got_raised () == nil, 'live session volume change must not call set_param')
-- Node is recreated immediately (e.g. spatial toggle) before disk flush
n, got = make_node (J713_PROPS)
fire_add (n)
assert (got () == nil, 'recreated node should see tracked 0.35, not stale disk 0.00 muted')
print ('PASS live session mute untouched and tracked volume beats stale disk state')

-- 13: Format param fallback when audio.channels is absent
clear_state ()
local NO_CH_PROPS = {
  ['media.class'] = 'Audio/Sink',
  ['media.name'] = 'MacBook Pro Speakers',
  ['node.name'] = 'sgv2.voicing.j616',
  ['state.default-volume'] = '0.064',
}
n, got = make_node (NO_CH_PROPS, 6)
fire_add (n)
check_vols (got (), 6, 0.125, 'Format param fallback gives 6 channels')

print ('all passed')
