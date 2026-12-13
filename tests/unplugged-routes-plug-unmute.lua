-- SPDX-License-Identifier: MIT
-- A stored mute is not applied to the built-in jack's headphone route when it
-- is selected while something is plugged in (asahi-audio#65); everything else
-- the apply hook does is unchanged.
-- Run: lua tests/unplugged-routes-plug-unmute.lua conf/asahi-unplugged-routes.lua
local script = arg[1] or 'conf/asahi-unplugged-routes.lua'
local hooks, state_tbl, dev_info = {}, {}, nil

local function copy (v)
  if type (v) ~= 'table' then return v end
  if type (v.to_string) == 'function' then return v:to_string ().__json end
  local t = {}; for k, x in pairs (v) do t[k] = copy (x) end; return t
end
-- opaque "JSON": to_string() keeps the table, Raw():parse() copies it back
Json = {
  Object = function (t) return { to_string = function () return { __json = copy (t) } end } end,
  Array = function (t) return t end,
  Raw = function (v) return {
    parse = function () return copy (v.__json or v) end,
    is_object = function () return type (v) == 'table' end } end,
}
Log = { open_topic = function () return { info = function () end, notice = function () end } end }
package.preload['common-utils'] = function () return { parseParam = function (p) return p end, arrayContains = function () return false end } end
package.preload['device-info-cache'] = function () return {
  get_device_info = function () return dev_info end,
  find_route_info = function (di, sel) for _, ri in pairs (di.route_infos) do if ri.index == sel.index then return ri end end end,
} end
package.preload['asahi-headphone-utils'] = function () return { set_unplugged_provider = function () end } end
SimpleEventHook = function (def) hooks[def.name] = def; return { register = function () end, remove = function () end } end
EventInterest = function () end
Constraint = function () end
State = function () return { load = function () return state_tbl end, save_after_timeout = function () end } end
Settings = { subscribe = function () end, get_boolean = function () return true end }
GLib = { get_monotonic_time = function () return 0 end }
Properties = function () return {} end
dofile (script)
local apply = hooks['device/asahi-apply-unplugged-route-props']
assert (apply, 'apply hook not found')

local HP = { index = 2, name = '[Out] Headphones', direction = 'Output', available = 'yes' }
local SPK = { index = 1, name = '[Out] Speaker', direction = 'Output', available = 'yes' }
local function run (device_props, route_info, wp_props, stored)
  dev_info = { name = 'alsa_card.platform-sound', route_infos = { route_info } }
  for k in pairs (state_tbl) do state_tbl[k] = nil end
  if stored then state_tbl['alsa_card.platform-sound:output:' .. route_info.name] = { __json = stored } end
  local out
  local event = {
    get_subject = function () return { properties = device_props } end,
    get_data = function () return { ['0'] = { __json = { index = route_info.index, props = wp_props } } } end,
    set_data = function (_, _, v) out = v end,
  }
  apply.execute (event)
  return out['0'].__json.props
end

local fails = 0
local function check (name, got, want)
  local ok = got == want
  print ((ok and 'PASS ' or 'FAIL ') .. name .. ': mute=' .. tostring (got))
  if not ok then fails = fails + 1 end
end
local plain = {}
-- 1: WirePlumber's default-routes props, plugged in, muted -> unmuted, volume kept
local p = run (plain, HP, { mute = true, channelVolumes = { 0.2, 0.2 } })
check ('plugged, WirePlumber-stored mute', p.mute, false)
assert (p.channelVolumes[1] == 0.2, 'volume changed')
-- 2: props stored by this script for the unplugged route, now plugged in -> unmuted
p = run (plain, HP, { mute = false }, { mute = true, channelVolumes = { 0.3, 0.3 } })
check ('plugged, unplugged-stored mute', p.mute, false)
assert (p.channelVolumes[1] == 0.3, 'stored volume not applied')
-- 3: still unplugged: the stored mute is kept (the user's choice while unplugged)
local HPU = { index = 2, name = '[Out] Headphones', direction = 'Output', available = 'no' }
p = run (plain, HPU, { mute = false }, { mute = true })
check ('unplugged, stored mute kept', p.mute, true)
-- 4: a jack managed by asahi-headphone-law.lua is left alone
p = run ({ ['asahi.headphones.route'] = '[Out] Headphones' }, HP, { mute = true })
check ('law-managed jack untouched', p.mute, true)
-- 5: speaker route untouched
p = run (plain, SPK, { mute = true })
check ('speaker route untouched', p.mute, true)
-- 6: plugged, unmuted -> unchanged
p = run (plain, HP, { mute = false })
check ('plugged, not muted', p.mute, false)
-- 7: plugged, stored at zero volume -> the device default (0.125 when unset)
p = run (plain, HP, { mute = false, channelVolumes = { 0.0, 0.0 } })
check ('plugged, zero volume raised (mute)', p.mute, false)
assert (p.channelVolumes[1] == 0.125 and p.channelVolumes[2] == 0.125, 'zero volume not raised: ' .. tostring (p.channelVolumes[1]))
print ('PASS plugged, zero volume -> 0.125')
-- 8: zero volume uses the device's own default (J700-style 0.001)
p = run ({ ['device.routes.default-sink-volume'] = '0.001' }, HP, { mute = false, channelVolumes = { 0.0, 0.0 } })
assert (p.channelVolumes[1] == 0.001, 'device default not used')
print ('PASS plugged, zero volume -> device default 0.001')
-- 9: unplugged zero volume kept
p = run (plain, HPU, { mute = false }, { mute = false, channelVolumes = { 0.0, 0.0 } })
assert (p.channelVolumes[1] == 0.0, 'unplugged zero volume changed')
print ('PASS unplugged, zero volume kept')
if fails > 0 then os.exit (1) end
print ('all passed')
