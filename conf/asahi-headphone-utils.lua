-- SPDX-License-Identifier: MIT
--
-- State that asahi-restore-volume.lua, asahi-headphone-law.lua and
-- asahi-jack-switch.lua share.
--
-- WirePlumber runs all its Lua scripts in one Lua state, and require ()
-- gives every script the same table for a module from scripts/lib (the
-- linking scripts share their per-item flags through linking-utils.lua the
-- same way). This table lives in the daemon only: no PipeWire client can
-- read or change it.

local hutils = {
  -- set by asahi-restore-volume.lua
  restore = {
    -- node local object id (WpObject id, which unlike the bound id stays
    --   valid after the proxy is gone and is never reused) -> { key,
    --   source = "stored" | "adopted" | "default", vols, mute (boolean, or
    --   nil if none was written) }: what the restore wrote to the node when
    --   it appeared ("stored" and "adopted" also for a record that holds a
    --   mute but no usable volume)
    applied = {},
    -- function (key) -> the record stored for a node name now (the
    -- in-memory state, which reaches the disk later), or nil
    lookup = nil,
    -- function () -> whether node volumes are restored at all
    enabled = nil,
    -- function (key, vols, mute) -> true once that record for the node
    -- name is written to the disk
    persist = nil,
  },
  -- set by asahi-unplugged-routes.lua
  unplugged = {
    -- function (key) -> the props it stores for an unavailable route now
    --   (the JSON string of its in-memory state, which reaches the disk up
    --   to a second later), or nil
    lookup = nil,
    -- function () -> whether it stores and applies route props at all
    --   (it follows device.restore-routes)
    active = nil,
    -- function () -> whether a change is still waiting to be written to
    --   its state file
    pending = nil,
  },
  -- set by asahi-headphone-law.lua: filter sink node.name ->
  --   { ready, gen, capture_id, jack }
  filters = {},
  listeners = {},
}

function hutils.set_restore_provider (lookup, enabled, persist)
  hutils.restore.lookup = lookup
  hutils.restore.enabled = enabled
  hutils.restore.persist = persist
end

function hutils.set_unplugged_provider (lookup, active, pending)
  hutils.unplugged.lookup = lookup
  hutils.unplugged.active = active
  hutils.unplugged.pending = pending
end

-- the props asahi-unplugged-routes.lua holds in memory for a route key:
-- (true, value or nil) while it is loaded and active, or false when it is
-- not there (the caller must read its state file instead); the third value
-- tells whether a change still waits for the disk
function hutils.unplugged_record (key)
  local u = hutils.unplugged
  if not u.lookup or not u.active then
    return false, nil, false
  end
  local ok, active = pcall (u.active)
  if not ok or active ~= true then
    return false, nil, false
  end
  local ok2, value = pcall (u.lookup, key)
  if not ok2 then
    return false, nil, false
  end
  local pending = false
  if u.pending then
    local ok3, p = pcall (u.pending)
    pending = ok3 and p == true
  end
  return true, value, pending
end

function hutils.note_restored (obj_id, record)
  hutils.restore.applied [obj_id] = record
end

function hutils.forget_restored (obj_id)
  hutils.restore.applied [obj_id] = nil
end

function hutils.restored (obj_id)
  return hutils.restore.applied [obj_id]
end

-- store a node's volume and mute as asahi-restore-volume.lua does, and
-- write them to the disk now; false if that is not possible
function hutils.persist_restored (key, vols, mute)
  local persist = hutils.restore.persist
  if not persist or not key then
    return false
  end
  local ok, res = pcall (persist, key, vols, mute)
  if not ok then
    Log.warning ("asahi-headphone-utils: persist failed: " .. tostring (res))
    return false
  end
  return res == true
end

function hutils.stored_record (key)
  local lookup = hutils.restore.lookup
  return lookup and key and lookup (key) or nil
end

function hutils.restore_enabled ()
  local enabled = hutils.restore.enabled
  return enabled ~= nil and enabled () == true
end

function hutils.filter_status (name)
  return name and hutils.filters [name] or nil
end

-- a filter sink is healthy when it is the current generation of its filter
-- and its jack's route is open
function hutils.filter_ready (name, gen)
  local s = hutils.filter_status (name)
  return s ~= nil and s.ready == true and (gen == nil or s.gen == gen)
end

function hutils.set_filter_status (name, status)
  local old = hutils.filters [name]
  hutils.filters [name] = status
  if old and status and old.ready == status.ready and old.gen == status.gen and
      old.capture_id == status.capture_id then
    return
  end
  for _, fn in ipairs (hutils.listeners) do
    local ok, err = pcall (fn, name, status)
    if not ok then
      Log.warning ("asahi-headphone-utils: listener failed: " .. tostring (err))
    end
  end
end

function hutils.subscribe (fn)
  table.insert (hutils.listeners, fn)
end

return hutils
