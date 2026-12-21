-- Distance: the one canonical same-zone distance, in yards.
-- Pure Lua, no WoW API calls. A leg inside zone Z converts each
-- axis separately, dx_yards = dx / 100 * Z.x_span and
-- dy_yards = dy / 100 * Z.y_span, from
-- data.zones.zone_dimensions[Z] (yards per full 0..100 axis);
-- the distance is the Euclidean length of the converted vector.
-- This is the same per-axis math Planner.groundSeconds and
-- TravelRouter already use for costing. A zone with no dims
-- entry, or a missing span field, falls back per axis to a span
-- of Tuning.mapUnitYards * 100, which reproduces the old flat
-- scale exactly.

local _, FG = ...
local Distance = {}

-- Distance.Yards(zoneId, x1, y1, x2, y2, dims, tuning)
-- dims is the zone_dimensions table itself (dims[zoneId] is the
-- zone's { x_span, y_span } record), or nil. tuning supplies
-- mapUnitYards for the fallback spans and may be nil.
function Distance.Yards(zoneId, x1, y1, x2, y2, dims, tuning)
  if type(x1) ~= "number" or type(y1) ~= "number"
      or type(x2) ~= "number" or type(y2) ~= "number" then
    return nil
  end
  local unitYards = 10
  if type(tuning) == "table"
      and type(tuning.mapUnitYards) == "number" then
    unitYards = tuning.mapUnitYards
  end
  local xSpan = unitYards * 100
  local ySpan = xSpan
  local rect = nil
  if type(dims) == "table" and zoneId ~= nil then
    rect = dims[zoneId]
  end
  if type(rect) == "table" then
    if type(rect.x_span) == "number" then xSpan = rect.x_span end
    if type(rect.y_span) == "number" then ySpan = rect.y_span end
  end
  local dxYards = (x2 - x1) / 100 * xSpan
  local dyYards = (y2 - y1) / 100 * ySpan
  return math.sqrt(dxYards * dxYards + dyYards * dyYards)
end

if type(FG) == "table" then
  FG.Distance = Distance
end

return Distance
