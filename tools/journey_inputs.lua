-- Explicit, offline-only observations. The planner and the journey
-- clock read the same data. Leave the generated world unchanged so
-- the next run can use a different profile.
local Inputs = {}

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function positive(n)
  return type(n) == "number" and n > 0 and n < math.huge
end

local function integer(n)
  return positive(n) and n == math.floor(n)
end

local function each(values)
  assert(values == nil or type(values) == "table", "expected observation map")
  return pairs(values or {})
end

function Inputs.riding(state)
  local options, level = state.observations or {}, state.player.level
  local known = {}
  if options.ridingLevel and level >= options.ridingLevel then known[33388] = true end
  if options.epicRidingLevel and level >= options.epicRidingLevel then known[33391] = true end
  return known
end

function Inputs.inventory(options)
  local counts = {}
  for id, n in each(options and options.inventory) do
    assert(type(id) == "string" and id:match("^[1-9]%d*$") and integer(tonumber(id))
      and integer(n), "expected positive item ID and count")
    counts[tonumber(id)] = n
  end
  return counts
end

-- Reserve a stack at acceptance. It cannot also fund another quest,
-- combat XP, or a second purchase. Partial stacks reduce remaining work.
function Inputs.reserve(counts, o)
  local id = o.target_item_id
  if o.kind ~= "collect" or not counts or not counts[id] or not positive(o.count) then return 0 end
  local n = math.min(counts[id], o.count)
  counts[id] = counts[id] - n
  if counts[id] == 0 then counts[id] = nil end
  return n
end

local function updateObjectives(view, options)
  view.quests = copy(view.quests)
  local function edit(key)
    assert(type(key) == "string", "expected quest:index")
    local id, index = key:match("^([1-9]%d*):([1-9]%d*)$")
    id, index = tonumber(id), tonumber(index)
    local q = view.quests[id]
    local o = q and (q.objectives or {})[index]
    assert(o and o.kind == "collect" and o.target_item_id and not o.source_quest_id
      and o.verb ~= "buy", "expected a collection objective at quest:index")
    q = copy(q)
    view.quests[id] = q
    q.objectives = copy(q.objectives)
    o = copy(o)
    q.objectives[index] = o
    return o, q
  end
  for key, value in each(options.dropPct) do
    local o = edit(key)
    assert(o.target_npc_id and o.mob_min_level and o.mob_max_level
      and positive(value) and value <= 100 and o.count * 100 / value <= 100000,
      "expected a bounded NPC drop percentage")
    o.drop_pct = value
  end
  for key, index in each(options.alternateSources) do
    local o, q = edit(key)
    local item = view.itemSources[o.target_item_id]
    local point = integer(index) and item and item.drop_points and item.drop_points[index]
    local supported = point and (view.zones.zone_dimensions[point.zone_id]
      or view.zones.zone_continents[point.zone_id])
    assert(supported and not q.dungeon_id
      and not o.dungeon_id and not (options.dropPct or {})[key],
      "expected a supported outdoor item source without a conflicting drop rate")
    for xp in pairs(options.dropXp or {}) do
      assert(xp:sub(1, #key+1) ~= key .. ":", "drop XP belongs to the original source")
    end
    o.zone_id, o.x, o.y = point.zone_id, point.x, point.y
    q.has_objective_coords = true
    -- A drop point contains no evidence about the new mob or its XP.
    o.target_npc_id, o.target_npc_name, o.drop_pct = nil, nil, nil
    o.mob_min_level, o.mob_max_level = nil, nil
  end
end

local function updateRides(view, values)
  local travel = copy(view.travel)
  travel.edges = copy(travel.edges)
  local seen = {}
  for i, edge in ipairs(travel.edges) do
    if edge.kind == "flight" or edge.kind == "boat" or edge.kind == "zeppelin" then
      local id = edge.from_node_id .. ">" .. edge.to_node_id
      if values[id] ~= nil then
        assert(not seen[id] and positive(values[id]), "expected one positive ride duration")
        travel.edges[i] = copy(edge)
        travel.edges[i].cost_seconds = values[id]
        seen[id] = true
      end
    end
  end
  for key in each(values) do assert(seen[key], "unknown directed ride") end
  view.travel = travel
end

function Inputs.world(data, options)
  if not options then return data end
  for _, key in ipairs({"ridingLevel", "epicRidingLevel"}) do
    local n = options[key]
    assert(n == nil or (integer(n) and n <= 60), "expected riding level 1..60")
  end
  assert(not options.epicRidingLevel or not options.ridingLevel
    or options.epicRidingLevel >= options.ridingLevel, "riding tiers out of order")
  if options.rideSeconds == nil and options.dropPct == nil and options.alternateSources == nil then
    return data
  end
  local view = copy(data)
  if options.dropPct ~= nil or options.alternateSources ~= nil then updateObjectives(view, options) end
  if options.rideSeconds ~= nil then
    assert(type(options.rideSeconds) == "table", "expected ride map")
    updateRides(view, options.rideSeconds)
  end
  return view
end

return Inputs
