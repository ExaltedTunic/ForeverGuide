-- Regions: the shared regional identity of corrective
-- pass 9, family V3 (DR-R2-09); U3 consumes the same
-- identity later. A region is a pure function of the
-- shipped data: a normalized top-level zone that carries
-- a continent is its own region, except that two zones
-- which are each other's ONLY border neighbour form one
-- region whose identity is the smaller zone id (rule R
-- of docs/pass9-v3-u3-design.md, accepted against the
-- shipped data at data version 1ccb83946574 on the
-- evidence of the census in docs/pass9-v3-u3-census.md).
-- The rule is accepted against that data, not as a
-- universal theorem: the census reruns whenever the
-- travel graph or the zone normalization data changes,
-- and any additional unification beyond rule R requires
-- review.
--
-- Adjacency comes from zone_border edges only. Portal,
-- flight, boat and zeppelin edges never create
-- adjacency: they are priced transport, not shared
-- ground. A zone whose normalized top level carries no
-- continent has no region (RegionOf returns nil), and a
-- nil region is not an identity: it never compares
-- equal to anything, not even another nil. Callers must
-- treat regionless positions as carrying no regional
-- identity at all.
--
-- The merge test enforces the neighbour's continent
-- membership and equality explicitly (Rowan's
-- qualification C on the design): the census script
-- checked only the candidate zone's continent and
-- relied on the shipped graph containing no
-- cross-continent border pair; the production
-- derivation does not rely on that incidental property.
--
-- Cache contract (the design's cache qualification):
-- the derived map is memoized on the data table under a
-- weak key, following the Pass 8 memo pattern. Weak
-- data identity is sufficient only under the addon's
-- immutable-data ownership contract: shipped data
-- tables are never mutated in place, and a data change
-- arrives as a new table. The stored map's content does
-- not itself validate mutated inputs: a caller that
-- mutates a data table in place and re-reads through
-- the same table identity gets the map derived from the
-- table's earlier content. Test harnesses that mutate
-- synthetic data present a fresh table per variant, the
-- discipline the existing harnesses already follow.
--
-- Pure Lua: no WoW API calls, no file or os access, no
-- randomness, no mutation of the input data.

local _, FG = ...
local Regions = {}

local mapCache = setmetatable({}, { __mode = "k" })

local function normalizeWith(subToParent, id)
  local seen, cur = {}, id
  while subToParent[cur] ~= nil and not seen[cur] do
    seen[cur] = true
    cur = subToParent[cur]
  end
  return cur
end

local function buildMap(data)
  local zones = (data and data.zones) or {}
  local subToParent = zones.subzone_to_parent or {}
  local continents = zones.zone_continents or {}
  local graph = (data and (data.travel or data.travelGraph)) or {}
  local nodes = graph.nodes or {}
  local edges = graph.edges or {}

  -- Border adjacency over normalized zones. Only
  -- zone_border edges contribute; every other edge kind
  -- is transport and is ignored here by construction.
  local neigh = {}
  local function addNeighbour(a, b)
    local s = neigh[a]
    if s == nil then
      s = {}
      neigh[a] = s
    end
    s[b] = true
  end
  for _, e in ipairs(edges) do
    if e.kind == "zone_border" then
      local na, nb = nodes[e.from_node_id], nodes[e.to_node_id]
      if na ~= nil and nb ~= nil
          and na.zone_id ~= nil and nb.zone_id ~= nil then
        local za = normalizeWith(subToParent, na.zone_id)
        local zb = normalizeWith(subToParent, nb.zone_id)
        if za ~= zb then
          addNeighbour(za, zb)
          addNeighbour(zb, za)
        end
      end
    end
  end
  local degree = {}
  for z, s in pairs(neigh) do
    local n = 0
    for _ in pairs(s) do n = n + 1 end
    degree[z] = n
  end

  -- The continent-carrying top-level zones, discovered
  -- from the same universe the census used: area names,
  -- continent rows, zone dimensions, travel node zones
  -- and the normalization map itself, each folded
  -- through normalization.
  local universe = {}
  for id in pairs(zones.area_names or {}) do universe[id] = true end
  for id in pairs(continents) do universe[id] = true end
  for id in pairs(zones.zone_dimensions or {}) do
    universe[id] = true
  end
  for _, n in pairs(nodes) do
    if n.zone_id ~= nil then universe[n.zone_id] = true end
  end
  for id, p in pairs(subToParent) do
    universe[id] = true
    universe[p] = true
  end
  local byTop = {}
  for id in pairs(universe) do
    local top = normalizeWith(subToParent, id)
    if continents[top] ~= nil then byTop[top] = top end
  end

  -- Rule R's single unification: a mutual sole-neighbour
  -- border pair merges under the smaller id, with the
  -- neighbour's continent membership and equality
  -- enforced on both seats (qualification C). Mutual
  -- sole-neighbour pairs are disjoint by construction (a
  -- degree-1 zone has exactly one neighbour), so the
  -- iteration order cannot matter.
  for z in pairs(byTop) do
    if degree[z] == 1 then
      local only = nil
      for k in pairs(neigh[z]) do only = k end
      if only ~= nil and degree[only] == 1
          and continents[only] ~= nil
          and continents[only] == continents[z] then
        local id = math.min(z, only)
        byTop[z] = id
        byTop[only] = id
      end
    end
  end

  return {
    subToParent = subToParent,
    continents = continents,
    byTop = byTop,
  }
end

local function mapFor(data)
  if type(data) ~= "table" then return nil end
  local m = mapCache[data]
  if m == nil then
    m = buildMap(data)
    mapCache[data] = m
  end
  return m
end

-- The region identity of a zone id under the given
-- data, or nil when the position is regionless: an
-- unknown id, or a zone whose normalized top level
-- carries no continent.
function Regions.RegionOf(zoneId, data)
  if zoneId == nil then return nil end
  local map = mapFor(data)
  if map == nil then return nil end
  local top = normalizeWith(map.subToParent, zoneId)
  if map.continents[top] == nil then return nil end
  return map.byTop[top] or top
end

-- The normalized top-level zone id of a zone id under
-- the given data (the fold State and the Planner apply
-- before any regional question is asked).
function Regions.Normalize(zoneId, data)
  if zoneId == nil then return nil end
  local map = mapFor(data)
  if map == nil then return nil end
  return normalizeWith(map.subToParent, zoneId)
end

-- The full partition over the continent-carrying
-- top-level zones (region identity per zone), for
-- specimens and diagnostics. Returns a fresh table on
-- every call; mutating it affects nothing.
function Regions.Partition(data)
  local map = mapFor(data)
  local out = {}
  if map ~= nil then
    for z, r in pairs(map.byTop) do out[z] = r end
  end
  return out
end

FG.Regions = Regions
return Regions
