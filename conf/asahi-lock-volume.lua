local config = ... or {}

-- Hold the speaker route of a macaudio card at unity and unmuted: the
-- speaker graph (or speakerguardd v2) applies the volume. The headphone
-- route of a jack behind a volume-law filter is held by
-- asahi-headphone-law.lua, which also mutes it while the filter is not
-- ready.

seen_devices = {}

function parseParam(param, id)
  local route = param:parse()
  if route.pod_type == "Object" and route.object_id == id then
    return route.properties
  else
    return nil
  end
end

function handleDevice(device)
  local profile = nil

  for p in device:iterate_params("Profile") do
    profile = parseParam(p, "Profile")
  end
  if profile == nil or profile.name ~= "HiFi" then
    return
  end

  for p in device:iterate_params("Route") do
    local route = parseParam(p, "Route")
    if not route or route.direction ~= "Output" or not route.props or
        (route.description ~= "Speakers" and route.description ~= "Speaker") then
      goto skip_route
    end

    -- every channel at unity, unmuted; write as many channels as the route
    -- has (at least two), so that no channel keeps an old attenuation
    local pr = route.props.properties
    local vols = type(pr.channelVolumes) == "table" and pr.channelVolumes or {}
    local locked = #vols > 0 and pr.mute ~= true
    for _, v in ipairs(vols) do
      -- only a finite value at unity counts (NaN fails every comparison)
      local unity = type(v) == "number" and v == v and math.abs(v - 1.0) < 1e-4
      if not unity then
        locked = false
      end
    end
    if not locked then
      local unity = { "Spa:Float" }
      for _ = 1, math.max(#vols, 2) do
        table.insert(unity, 1.0)
      end
      local props = {
        "Spa:Pod:Object:Param:Props", "Route",
        mute = false,
        channelVolumes = Pod.Array(unity)
      }
      local param = Pod.Object {
        "Spa:Pod:Object:Param:Route", "Route",
        index = route.index,
        device = route.device,
        props = Pod.Object(props),
      }
      Log.debug(param, "Forcing Speaker route props: " .. tostring(device))
      device:set_param("Route", param)
    end
    ::skip_route::
  end
end

om = ObjectManager {
  Interest {
    type = "device",
    Constraint { "alsa.driver_name", "equals", "snd_soc_macaudio", type = "pw" },
  }
}

om:connect("objects-changed", function (om)
  local new_seen_devices = {}
  for device in om:iterate() do
    if not seen_devices[device["bound-id"]] then
      seen_devices[device["bound-id"]] = true
      device:connect("params-changed", handleDevice)
      handleDevice(device)
    end
    new_seen_devices[device["bound-id"]] = true
  end
  seen_devices = new_seen_devices
end)

om:activate()
