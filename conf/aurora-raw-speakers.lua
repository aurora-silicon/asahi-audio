-- SPDX-License-Identifier: MIT
--
-- The raw speaker PCM is never a default node, and never a stream's
-- fallback target.
--
-- Before speakerguardd v2 owns a Mac's speakers (a fresh install before
-- aurora-speaker-upgrade, a Mac whose self-check refused, the legacy
-- opt-out), WirePlumber has a node for the speaker PCM itself: the UCM
-- "Speaker" device, or the node 99-aurora.conf names
-- alsa_output.platform-sound.RawSpeakers. Nothing but the kernel's floor
-- stands between it and the amps. With no other sink it became the default
-- sink at 100 %, and a stream with no target was linked to it; once chosen
-- it also stayed in WirePlumber's history of chosen sinks.
--
-- 99-aurora.conf sets aurora.speakers.raw = true on that node (and its
-- priorities to 0). For such a node:
--
-- * it is left out of the candidates for the default sink and the default
--   source (its monitor), even when it is the one chosen or the only one
--   left: with nothing else, there is no default;
-- * a stream that did not name it is not linked to it by WirePlumber's
--   fallback (the best target with no default): the stream waits, as it
--   does with no sink at all. A stream that names it (the legacy speaker
--   graph's output, or a stream the user moved there) is still linked.
--
-- speakerguardd v2's own nodes are not ALSA monitor nodes: no rule sets
-- the property on them, and its protect stage's input (which keeps the
-- RawSpeakers name) is Audio/Sink/Internal, never a candidate anyway.

log = Log.open_topic ("s-default-nodes")

lutils = require ("linking-utils")

RAW_PROP = "aurora.speakers.raw"

function isRawSpeakers (props)
  local v = props and props [RAW_PROP]
  return v == true or v == "true" or v == "1"
end

SimpleEventHook {
  name = "default-nodes/aurora-raw-speakers",
  before = { "default-nodes/find-selected-default-node",
             "default-nodes/find-stored-default-node",
             "default-nodes/find-best-default-node" },
  interests = {
    EventInterest {
      Constraint { "event.type", "=", "select-default-node" },
    },
  },
  execute = function (event)
    local available = event:get_data ("available-nodes")
    available = available and available:parse ()
    if not available then
      return
    end
    local kept, left_out = {}, {}
    for _, props in ipairs (available) do
      if isRawSpeakers (props) then
        table.insert (left_out, tostring (props ["node.name"]))
      else
        table.insert (kept, Json.Object (props))
      end
    end
    if #left_out == 0 then
      return
    end
    log:info ("the raw speaker PCM is never a default: leaving out " ..
        table.concat (left_out, ", "))
    event:set_data ("available-nodes", Json.Array (kept))
  end
}:register ()

SimpleEventHook {
  name = "linking/aurora-raw-speakers-target",
  after = { "linking/find-defined-target",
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
    local _, _, si, si_props, si_flags, target =
        lutils:unwrap_select_target_event (event)
    if not target or si_flags.has_defined_target then
      return
    end
    local tnode = target:get_associated_proxy ("node")
    if not tnode or not isRawSpeakers (tnode.properties) then
      return
    end
    log:info (si, "... " .. tostring (si_props ["node.name"]) ..
        " not linked to the raw speaker PCM " ..
        tostring (tnode.properties ["node.name"]) .. ": it did not name it")
    event:set_data ("target", nil)
  end
}:register ()
