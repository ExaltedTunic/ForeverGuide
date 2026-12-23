-- TravelRouter: pure Lua multi-hop Azeroth transit solver.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- Subscribes to Data.travel (nodes + edges), Data.dungeons, and player state.

local _, FG = ...
local TravelRouter = {}

-- Pass D baseline instrumentation (default off): a probe may
-- install a counter table through SetPerfStats; the router then
-- increments its counters at the sites Pass D measures (solve
-- entries, Dijkstra runs, search kernel traffic, adjacency
-- builds, cache traffic, shortcut signature builds,
-- resource-effects list traffic).
-- With no table installed (the default, and always in the
-- client) the only cost is one nil check per site and no
-- behaviour changes: counters never feed a routing decision.
-- tools/perf_baseline.lua is the consumer.
local perfStats = nil

function TravelRouter.SetPerfStats(t)
  perfStats = t
end

function TravelRouter.PerfStats()
  return perfStats
end

local function perfInc(key)
  if perfStats then
    perfStats[key] = (perfStats[key] or 0) + 1
  end
end

local function perfAdd(key, n)
  if perfStats then
    perfStats[key] = (perfStats[key] or 0) + n
  end
end

-- Tuning coherence (corrective pass 8, P8-06): the selective,
-- collision-safe fingerprint of the tuning scalars this module
-- reads. Every router cache that used to key on the tuning
-- table's identity (the price generation, the middle route
-- signature, the shortcut tail memo) keys on this fingerprint
-- instead, so an in-place tuning change is visible to all of
-- them at once and a fresh table with equal content shares the
-- generation it should. The field list is the audit of tuning
-- reads in this file: 21 named scalar fields, plus the nested
-- shortcutCooldownSeconds entries in sorted spell order (the
-- cooldown table is the 22nd audited tuning field; it is a
-- table, not a scalar). Fields no router consumer reads are
-- excluded, so an irrelevant change does not invalidate.
-- clusterRadiusYards joined the list in corrective pass 9
-- (V5-F2): Stage F's partnerCastServesTraveller made it a
-- router pricing input (the together radius a partner-cast
-- portal must satisfy), and the audit follows the reads.
-- The fingerprint is an exact canonical serialization, never a
-- hash: equality is proof of equal content over the listed
-- fields. Numbers serialize at full precision (%.17g, the
-- repo's round-trip format): ordinary tostring conversion
-- does not distinguish every distinct representable value, so
-- a store-and-compare validation could detect a change whose
-- rebuilt fingerprint came out identical to the cached one
-- (increment 8.8).
local TUNING_FP_FIELDS = {
  "aspectCheetahSpeedYardsPerSecond", "boatDefaultSeconds",
  "classTeleportCastSeconds", "clusterRadiusYards",
  "dungeonEntrySeconds",
  "dynamicGroundSpeed", "flightBaseSeconds",
  "ghostWolfSpeedYardsPerSecond", "groundFactorIndoor",
  "groundFactorOpen", "groundSpeedYardsPerSecond",
  "hearthCastSeconds", "hearthSaveThresholdSeconds",
  "legExitYards", "lethalZoneExtraSecondsPerLevel",
  "lethalZoneLevelMargin", "lethalZonePenaltySeconds",
  "mapUnitYards", "mountSpeed100YardsPerSecond",
  "mountSpeed60YardsPerSecond", "travelFormSpeedYardsPerSecond",
}
local function fpScalar(v)
  if type(v) == "number" then return string.format("%.17g", v) end
  return tostring(v)
end

local function buildTuningFingerprint(tuning)
  local parts = {}
  for i = 1, #TUNING_FP_FIELDS do
    local f = TUNING_FP_FIELDS[i]
    parts[#parts + 1] = f .. "=" .. fpScalar(tuning[f])
  end
  local cds = tuning.shortcutCooldownSeconds
  if type(cds) == "table" then
    local ids = {}
    for k in pairs(cds) do ids[#ids + 1] = k end
    table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
    for i = 1, #ids do
      parts[#parts + 1] = "cd:" .. fpScalar(ids[i])
        .. "=" .. fpScalar(cds[ids[i]])
    end
  else
    parts[#parts + 1] = "cd:nil"
  end
  return table.concat(parts, "|")
end

-- The fingerprint is validated, not rebuilt, per consult
-- (the Eligibility store-and-compare precedent): a weak-keyed
-- memo holds the built string beside a copy of the fields it
-- serializes, and a consult pays only the field comparisons
-- unless a field actually changed, in which case the string
-- is rebuilt once. The validation is exact over the same
-- field list, so the coherence guarantee is identical to
-- rebuilding every time. Increment 8.8 (Path A): the scalar
-- comparisons are direct field accesses against an
-- array-aligned copy of the stored values (no field-name
-- indirection, no per-field map lookups), and the cooldown
-- entries validate in one pass that compares each live entry
-- against the stored copy and counts the live entries
-- against the stored count, which together are exact
-- membership equality (a changed value fails the comparison,
-- an added or removed key fails the count or the comparison).
local tuningFpCache = setmetatable({}, { __mode = "k" })
local function tuningFingerprint(tuning)
  if type(tuning) ~= "table" then return "nil-tuning" end
  local hit = tuningFpCache[tuning]
  if hit ~= nil then
    local v = hit.vals
    local equal = tuning.aspectCheetahSpeedYardsPerSecond == v[1]
      and tuning.boatDefaultSeconds == v[2]
      and tuning.classTeleportCastSeconds == v[3]
      and tuning.clusterRadiusYards == v[4]
      and tuning.dungeonEntrySeconds == v[5]
      and tuning.dynamicGroundSpeed == v[6]
      and tuning.flightBaseSeconds == v[7]
      and tuning.ghostWolfSpeedYardsPerSecond == v[8]
      and tuning.groundFactorIndoor == v[9]
      and tuning.groundFactorOpen == v[10]
      and tuning.groundSpeedYardsPerSecond == v[11]
      and tuning.hearthCastSeconds == v[12]
      and tuning.hearthSaveThresholdSeconds == v[13]
      and tuning.legExitYards == v[14]
      and tuning.lethalZoneExtraSecondsPerLevel == v[15]
      and tuning.lethalZoneLevelMargin == v[16]
      and tuning.lethalZonePenaltySeconds == v[17]
      and tuning.mapUnitYards == v[18]
      and tuning.mountSpeed100YardsPerSecond == v[19]
      and tuning.mountSpeed60YardsPerSecond == v[20]
      and tuning.travelFormSpeedYardsPerSecond == v[21]
    if equal then
      local cds = tuning.shortcutCooldownSeconds
      if hit.cds == nil then
        equal = type(cds) ~= "table"
      elseif type(cds) ~= "table" then
        equal = false
      else
        local stored = hit.cds
        local n = 0
        for k, val in pairs(cds) do
          n = n + 1
          if stored[k] ~= val then equal = false break end
        end
        if equal and n ~= hit.cdsCount then equal = false end
      end
    end
    if equal then return hit.fp end
  end
  local vals = {}
  for i = 1, #TUNING_FP_FIELDS do
    vals[i] = tuning[TUNING_FP_FIELDS[i]]
  end
  local cdsCopy, cdsCount = nil, 0
  if type(tuning.shortcutCooldownSeconds) == "table" then
    cdsCopy = {}
    for k, val in pairs(tuning.shortcutCooldownSeconds) do
      cdsCopy[k] = val
      cdsCount = cdsCount + 1
    end
  end
  local fp = buildTuningFingerprint(tuning)
  tuningFpCache[tuning] = { fp = fp, vals = vals, cds = cdsCopy,
    cdsCount = cdsCount }
  return fp
end

function TravelRouter.TuningFingerprint(tuning)
  return tuningFingerprint(tuning)
end

-- Step D3.1 fill trace (default off): a diagnostic may install
-- a trace table through SetFillTrace; the router then appends
-- one record per middle-cache signature build and per
-- single-source zone fill to trace.events, each stamped with
-- trace.caller (a label the diagnostic sets at its own module
-- seams, so a fill is attributed to the component whose call
-- triggered it). A fill record carries the fill's complete
-- governing identity (the cache signature string), the origin
-- zone, a content digest of the adjacency the fill ran over,
-- a content digest of every source tree the fill computed,
-- and the heap-push delta the fill's searches consumed (read
-- from the perf counter table when one is installed). The
-- digests exist so a diagnostic can prove whether two fills
-- computed identical trees, instead of inferring it from
-- counts. With no table installed (the default, and always
-- in the client) the only cost is one nil check at each of
-- the two sites and no behaviour changes: the trace never
-- feeds a routing decision. tools/perf_baseline.lua mode
-- d31trace is the consumer.
local fillTrace = nil

function TravelRouter.SetFillTrace(t)
  fillTrace = t
end

function TravelRouter.FillTrace()
  return fillTrace
end

local function traceDigestToken(h, tok)
  tok = tostring(tok)
  for i = 1, #tok do
    h = (h * 33 + string.byte(tok, i)) % 4294967296
  end
  return (h * 33 + 124) % 4294967296
end

local function traceAdjDigest(adj, nodeIds)
  local h = 5381
  for i = 1, #nodeIds do
    local nid = nodeIds[i]
    h = traceDigestToken(h, nid)
    local list = adj[nid]
    if list then
      for j = 1, #list do
        local e = list[j]
        h = traceDigestToken(h, e.to)
        h = traceDigestToken(h, string.format("%.17g", e.cost or 0))
        h = traceDigestToken(h, e.kind or "")
      end
    end
    h = traceDigestToken(h, ";")
  end
  return h
end

local function traceTreeDigest(tree, nodeIds)
  local h = 5381
  local dist = tree.dist or {}
  local prev = tree.prev or {}
  for i = 1, #nodeIds do
    local nid = nodeIds[i]
    local d = dist[nid]
    h = traceDigestToken(h,
      d == nil and "-" or string.format("%.17g", d))
    local p = prev[nid]
    if p == nil then
      h = traceDigestToken(h, "-")
    else
      h = traceDigestToken(h, tostring(p.node) .. ">"
        .. tostring(p.edge and p.edge.to) .. ">"
        .. string.format("%.17g", (p.edge and p.edge.cost) or 0))
    end
  end
  return h
end

-- Cached single-source Dijkstra store for the node-to-node middle
-- segment (fix pass 10, Wave 1). Keyed by a content signature:
-- data version, faction, the sorted flight-path node id list, plus
-- the travel graph, zones, and tuning table identities as guards
-- against synthetic graphs that share a version string. The zones
-- identity joined the signature in fix pass 42 (A1): the cached
-- adjacency prices same-zone node to node walks through the zone
-- dimensions, so a zones-only swap must not reuse walks priced
-- under the old dimensions. Each signature entry also holds strong
-- references to the travel, zones, and tuning tables it was built
-- from, the fp41 price cache discipline, so a live table identity
-- embedded in the signature can never be recycled by a different
-- table while the entry lives. Each signature
-- entry holds the gated node-to-node adjacency (built once per
-- signature, not per solve) and, per origin zone, one single-source
-- Dijkstra result per entry node in that zone. The live ground
-- segments (exact origin position to entry node, exit node to
-- exact destination) are never cached; the hearth variant's
-- result is never cached either, but since step D2.5 its
-- adjacency is assembled from this store's middle segment
-- plus live START, hearth, and DEST wiring, with the full
-- buildAdj graph retained as the toggle's reference side.
-- Fix pass 18 (perf P-1): the store is bounded. Each signature
-- entry costs roughly a megabyte of heap (the gated adjacency
-- plus per-zone Dijkstra results), and every newly learned
-- flight path creates a new signature, so the unbounded store
-- grew for a whole session. At most MIDDLE_CACHE_MAX_SIGNATURES
-- signatures are retained, oldest evicted first. The cache is a
-- pure memoization: eviction only ever forces a rebuild, never
-- changes a route.
local middleCacheStore = {}
local middleCacheOrder = {}
-- The scheduled-transit reverse-ride index (increment 9.8;
-- built and documented at transitReverseRides below) is
-- declared here so both router cache clears can drop it.
local reverseRideCache = setmetatable({}, { __mode = "k" })
-- Keep the active solo signature and two seats during a party transition.
local MIDDLE_CACHE_MAX_SIGNATURES = 3

local function middleCachePut(sig, entry)
  if middleCacheStore[sig] == nil then
    middleCacheOrder[#middleCacheOrder + 1] = sig
    while #middleCacheOrder > MIDDLE_CACHE_MAX_SIGNATURES do
      local oldest = table.remove(middleCacheOrder, 1)
      middleCacheStore[oldest] = nil
    end
  end
  middleCacheStore[sig] = entry
end

-- Test and probe surface (fix pass 18, perf P-1/P-2): how many
-- signatures are currently retained, and a full clear so a
-- cold measurement really is cold.
function TravelRouter.MiddleCacheSignatureCount()
  return #middleCacheOrder
end

function TravelRouter.ClearMiddleCache()
  middleCacheStore = {}
  middleCacheOrder = {}
  reverseRideCache = setmetatable({}, { __mode = "k" })
end

-- Class/mount-aware ground speed in yards/sec (fix pass 57;
-- mount tier corrected in corrective pass 4, P2; DR3-04).
-- Falls back to tuning.groundSpeedYardsPerSecond (7.0) when
-- dynamicGroundSpeed is disabled or player level is absent. In a
-- synced Duo, returns the minimum of both players' speeds so a
-- mounted seat never outruns an unmounted partner.
local function memberGroundSpeed(member, knownSpells, tuning)
  local base = (tuning and tuning.groundSpeedYardsPerSecond) or 7
  if tuning == nil or tuning.dynamicGroundSpeed ~= true
      or type(member) ~= "table" or type(member.level) ~= "number" then
    return base
  end
  local lvl = member.level
  local cls = member.class
  local speed = base
  -- Class travel forms are abilities the class holds by level
  -- alone; they were never the DR3-04 mechanism and are
  -- unchanged, except that the level-based riding tier below
  -- no longer overrides them for a traveller without riding.
  if cls == "Shaman" and lvl >= 20 then
    speed = tuning.ghostWolfSpeedYardsPerSecond or 9.8
  elseif cls == "Druid" and lvl >= 30 then
    speed = tuning.travelFormSpeedYardsPerSecond or 9.8
  elseif cls == "Hunter" and lvl >= 20 then
    speed = tuning.aspectCheetahSpeedYardsPerSecond or 9.1
  end
  -- The riding tier derives only from the known-spells table's
  -- contents (corrective pass 4, P2; DR3-04): Epic Riding
  -- (33391/34090) grants the 100% tier, Apprentice Riding
  -- (33388) the 60% tier. Level alone formerly
  -- granted both tiers, underpricing ground legs by 37.5% for
  -- a level 40+ traveller without mount capability; level is
  -- no evidence of capability, and where the spellbook was
  -- not captured the conservative tier is the unmounted one.
  -- This is a pricing change: affected ground legs reprice
  -- to the traveller's true speed; mounted prices do not move.
  if type(knownSpells) == "table" then
    if knownSpells[33391] or knownSpells[34090] then
      local s100 = tuning.mountSpeed100YardsPerSecond or 14.0
      if s100 > speed then speed = s100 end
    elseif knownSpells[33388] then
      local s60 = tuning.mountSpeed60YardsPerSecond or 11.2
      if s60 > speed then speed = s60 end
    end
  end
  return speed
end

function TravelRouter.EffectiveGroundSpeed(snapshot, tuning)
  local base = (tuning and tuning.groundSpeedYardsPerSecond) or 7
  if snapshot == nil or type(snapshot.player) ~= "table" then
    return base
  end
  local mySpeed = memberGroundSpeed(
    snapshot.player, snapshot.knownSpells, tuning)
  local partner = snapshot.partner
  if type(partner) == "table" and type(partner.level) == "number" then
    local pSpeed = memberGroundSpeed(partner, partner.knownSpells, tuning)
    if pSpeed < mySpeed then mySpeed = pSpeed end
  end
  return mySpeed
end

-- Class travel shortcuts (fix pass 57): Mage Portals (usable by both
-- players in Duo), Mage self-Teleports, Druid Teleport: Moonglade, and
-- Shaman Astral Recall. Owner's Duo rule: in a synced Duo, a class
-- shortcut is usable ONLY if the partner can use it too (any Mage
-- Portal, or a self-teleport spell known by BOTH players).
local CLASS_SHORTCUT_DEFS = {
  -- Group portals (usable by whole party in Duo)
  { spellId = 10059, kind = "portal", groupPortal = true, faction = "Alliance",
    zoneId = 1519, x = 39.8, y = 79.4, label = "Cast Portal: Stormwind" },
  { spellId = 11416, kind = "portal", groupPortal = true, faction = "Alliance",
    zoneId = 1537, x = 25.5, y = 7.1, label = "Cast Portal: Ironforge" },
  { spellId = 11419, kind = "portal", groupPortal = true, faction = "Alliance",
    zoneId = 1657, x = 40.5, y = 82.0, label = "Cast Portal: Darnassus" },
  { spellId = 11417, kind = "portal", groupPortal = true, faction = "Horde",
    zoneId = 1637, x = 38.7, y = 85.5, label = "Cast Portal: Orgrimmar" },
  { spellId = 11418, kind = "portal", groupPortal = true, faction = "Horde",
    zoneId = 1497, x = 84.2, y = 15.6, label = "Cast Portal: Undercity" },
  { spellId = 11420, kind = "portal", groupPortal = true, faction = "Horde",
    zoneId = 1638, x = 22.8, y = 13.8, label = "Cast Portal: Thunder Bluff" },
  -- Self-only teleports (Duo requires BOTH players to know the spell)
  { spellId = 3561, kind = "teleport", groupPortal = false, faction = "Alliance",
    zoneId = 1519, x = 39.8, y = 79.4, label = "Cast Teleport: Stormwind" },
  { spellId = 3562, kind = "teleport", groupPortal = false, faction = "Alliance",
    zoneId = 1537, x = 25.5, y = 7.1, label = "Cast Teleport: Ironforge" },
  { spellId = 3565, kind = "teleport", groupPortal = false, faction = "Alliance",
    zoneId = 1657, x = 40.5, y = 82.0, label = "Cast Teleport: Darnassus" },
  { spellId = 3567, kind = "teleport", groupPortal = false, faction = "Horde",
    zoneId = 1637, x = 38.7, y = 85.5, label = "Cast Teleport: Orgrimmar" },
  { spellId = 3563, kind = "teleport", groupPortal = false, faction = "Horde",
    zoneId = 1497, x = 84.2, y = 15.6, label = "Cast Teleport: Undercity" },
  { spellId = 3566, kind = "teleport", groupPortal = false, faction = "Horde",
    zoneId = 1638, x = 22.8, y = 13.8, label = "Cast Teleport: Thunder Bluff" },
  { spellId = 18960, kind = "teleport", groupPortal = false, faction = "Both",
    zoneId = 493, x = 56.2, y = 30.7, label = "Cast Teleport: Moonglade" },
}

-- The shortcut spell ids, canonical: the defs above plus
-- Astral Recall. ApiCompat reads cooldowns for exactly this
-- set, and the signature digest below ranges over it.
local SHORTCUT_SPELL_IDS = nil
local SHORTCUT_SPELL_SET = nil
local function shortcutSpellIds()
  if SHORTCUT_SPELL_IDS ~= nil then return SHORTCUT_SPELL_IDS end
  local ids = { 556 }
  local set = { [556] = true }
  for i = 1, #CLASS_SHORTCUT_DEFS do
    local sid = CLASS_SHORTCUT_DEFS[i].spellId
    ids[#ids + 1] = sid
    set[sid] = true
  end
  table.sort(ids)
  SHORTCUT_SPELL_IDS = ids
  SHORTCUT_SPELL_SET = set
  return ids
end

local function stripShortcutSpells(spells)
  if type(spells) ~= "table" then return nil end
  shortcutSpellIds()
  local out = nil
  for id, v in pairs(spells) do
    if v and not SHORTCUT_SPELL_SET[id] then
      if out == nil then out = {} end
      out[id] = v
    end
  end
  return out
end

-- The public accessor hands each caller its own copy (Pass 8
-- closure, census store S-07): the canonical list is a shared
-- module table, and returning it by reference let any caller
-- that wrote into the result corrupt every later reader (the
-- direct mutation experiment in the Pass 8 closure demonstrated
-- a second caller observing an overwritten entry and an
-- appended one). The list is small and every production caller
-- only iterates it, so a shallow copy per call is the cheapest
-- Area C ownership boundary. Internal router code keeps using
-- the canonical through shortcutSpellIds() above.
function TravelRouter.ShortcutSpellIds()
  local ids = shortcutSpellIds()
  local out = {}
  for i = 1, #ids do out[i] = ids[i] end
  return out
end

-- The modeled cooldown of a shortcut spell (Gemini pass B):
-- Tuning is the source when it carries the table; the literal
-- fallback mirrors Tuning's values for tuning-less callers.
-- Used only for hypothetical in-horizon recasts; the live
-- gate is the snapshot's read cooldown below.
function TravelRouter.ShortcutCooldownSeconds(spellId, tuning)
  local table_ = tuning and tuning.shortcutCooldownSeconds
  if type(table_) == "table" then
    if type(table_[spellId]) == "number" then
      return table_[spellId]
    end
    if type(table_.default) == "number" then
      return table_.default
    end
  end
  if spellId == 556 then return 1800 end
  return 3600
end

-- The travel capability contract (Gemini pass B, round 2):
-- cooldown-aware shortcut eligibility, not proven
-- castability. Four distinct states are kept apart:
--   (1) known spell: the seat's spellbook carries the spell;
--   (2) known cooldown readiness: the snapshot's
--       spellCooldownSeconds map (remaining seconds per
--       spell, read from the client by ApiCompat for the
--       local seat and carried by PartySync for the partner)
--       has an entry, and the spell is eligible only when
--       that entry reads ready;
--   (3) known usability: the snapshot's spellUsable map
--       (C_Spell.IsSpellUsable evidence, captured the same
--       way) has an entry, and the spell is eligible only
--       when that entry reads usable;
--   (4) unknown requirements: reagents, charges, power and
--       every other casting requirement the catalog does
--       not settle here. Nothing in this contract claims
--       them; eligibility is the strongest statement the
--       captured evidence supports.
-- Each captured dimension must affirm: a present map with
-- no entry for the spell is unknown in that dimension and
-- fails closed, the trust program's degraded-read
-- discipline. An absent map means that dimension was never
-- captured (the pre-contract snapshot shape: harness and
-- journey snapshots) and keeps the legacy pass for that
-- dimension, exactly as the hearth gate kept its legacy
-- shape until its capture landed.
local function spellCastable(spells, cooldowns, usable, spellId)
  if type(spells) ~= "table" or spells[spellId] ~= true then
    return false
  end
  if cooldowns ~= nil and cooldowns[spellId] ~= 0 then
    return false
  end
  if usable ~= nil and usable[spellId] ~= true then
    return false
  end
  return true
end

-- Which seat casts a shortcut the router is about to emit:
-- a group portal is cast by whoever can cast it (the local
-- seat preferred when both can, a deterministic choice), and
-- a self-teleport in Duo is cast by both seats, each their
-- own. The leg carries the answer so the UI (Pass C) arms the
-- right player's action without re-deriving eligibility.
local function shortcutCaster(snapshot, def)
  if def.groupPortal then
    local partner = snapshot.partner
    if spellCastable(snapshot.knownSpells,
        snapshot.spellCooldownSeconds, snapshot.spellUsable,
        def.spellId) then
      return "local"
    end
    if type(partner) == "table" and spellCastable(
        partner.knownSpells, partner.spellCooldownSeconds,
        partner.spellUsable, def.spellId) then
      return "partner"
    end
    return "local"
  end
  if type(snapshot.partner) == "table" then return "both" end
  return "local"
end

-- Whether either seat knows any canonical shortcut spell
-- (Pass D phase 2, step D2.2). ClassShortcutsFor can only
-- offer a spell a seat knows (its castability predicate
-- requires known), and Astral Recall requires 556 known, so
-- when no seat knows any canonical id the offered set is
-- empty by construction and the signature is a constant.
-- This membership test over the canonical id set is the
-- cheap identity both consumers below answer from instead
-- of enumerating the defs: a context with no relevant
-- shortcuts pays a handful of table lookups, not an
-- enumeration, per PriceLeg call.
local function anyShortcutKnown(snapshot)
  if type(snapshot) ~= "table" then return false end
  local ids = shortcutSpellIds()
  local function seatKnows(spells)
    if type(spells) ~= "table" then return false end
    for i = 1, #ids do
      if spells[ids[i]] == true then return true end
    end
    return false
  end
  if seatKnows(snapshot.knownSpells) then return true end
  local partner = snapshot.partner
  return type(partner) == "table"
    and seatKnows(partner.knownSpells)
end

function TravelRouter.ClassShortcutsFor(snapshot)
  perfInc("classShortcutsForCalls")
  if type(snapshot) ~= "table" then return {} end
  if not anyShortcutKnown(snapshot) then
    perfInc("classShortcutsCheapReturns")
    return {}
  end
  local mySpells = snapshot.knownSpells
  local myCds = snapshot.spellCooldownSeconds
  local myUsable = snapshot.spellUsable
  local partner = snapshot.partner
  local pSpells = type(partner) == "table" and partner.knownSpells or nil
  local pCds = type(partner) == "table"
    and partner.spellCooldownSeconds or nil
  local pUsable = type(partner) == "table"
    and partner.spellUsable or nil
  local isDuo = partner ~= nil
  if type(mySpells) ~= "table" and type(pSpells) ~= "table" then
    return {}
  end
  local faction = (snapshot.player and snapshot.player.faction)
    or snapshot.faction
  local out = {}
  local seenZone = {}
  for i = 1, #CLASS_SHORTCUT_DEFS do
    local def = CLASS_SHORTCUT_DEFS[i]
    if def.faction == "Both" or faction == nil or def.faction == faction then
      local usable = false
      if def.groupPortal then
        usable = spellCastable(mySpells, myCds, myUsable,
            def.spellId)
          or (isDuo and spellCastable(pSpells, pCds, pUsable,
            def.spellId))
      elseif isDuo then
        usable = spellCastable(mySpells, myCds, myUsable,
            def.spellId)
          and spellCastable(pSpells, pCds, pUsable, def.spellId)
      else
        usable = spellCastable(mySpells, myCds, myUsable,
          def.spellId)
      end
      -- A remote portal may be unusable from this leg's origin.
      -- Keep a self-cast alternative for the same destination.
      if usable and (not seenZone[def.zoneId]
          or (seenZone[def.zoneId] == "remote" and not def.groupPortal)) then
        seenZone[def.zoneId] = def.groupPortal
          and shortcutCaster(snapshot, def) == "partner" and "remote" or true
        out[#out + 1] = def
      end
    end
  end
  -- Shaman Astral Recall (556): routes to hearthstoneLocation when
  -- known and eligible (in Duo, only when BOTH players know
  -- Astral Recall, both are eligible, and they share the same
  -- bind landing). The joint landing contract (Gemini pass B
  -- round 2): the offer emits ONE landing, the local seat's
  -- bind coordinates, so the joint cast is only sound when
  -- the partner lands at the same place: same zone AND same
  -- coordinates. Two inns in one zone are different landings
  -- and the single-traveller solver cannot price both, so
  -- the joint offer is restricted to matching binds; a
  -- partner bind without coordinates fails closed.
  local astralKnown = spellCastable(mySpells, myCds, myUsable, 556)
  if isDuo then
    astralKnown = astralKnown
      and spellCastable(pSpells, pCds, pUsable, 556)
  end
  local hLoc = snapshot.hearthstoneLocation
  if astralKnown and type(hLoc) == "table" and hLoc.zoneId ~= nil
      and hLoc.x ~= nil and hLoc.y ~= nil then
    local partnerBindOk = true
    if isDuo then
      local ph = partner.hearthstoneLocation
      partnerBindOk = type(ph) == "table"
        and ph.zoneId == hLoc.zoneId
        and ph.x == hLoc.x and ph.y == hLoc.y
    end
    if partnerBindOk and not seenZone[hLoc.zoneId] then
      seenZone[hLoc.zoneId] = true
      out[#out + 1] = {
        spellId = 556, kind = "teleport", groupPortal = false,
        faction = "Both", zoneId = hLoc.zoneId, x = hLoc.x, y = hLoc.y,
        label = "Cast Astral Recall",
      }
    end
  end
  return out
end

-- Ground pricing, per-axis zone dimensions (fix pass 9 Wave B,
-- F07). Extended in fix pass 57 with optional speed override from
-- EffectiveGroundSpeed.
local function groundSeconds(zoneId, x1, y1, x2, y2, factor, tuning, dims, speed, faction)
  local xSpan = tuning.mapUnitYards * 100
  local ySpan = xSpan
  local rect = dims ~= nil and dims[zoneId] or nil
  if rect ~= nil then
    if rect.x_span ~= nil then xSpan = rect.x_span end
    if rect.y_span ~= nil then ySpan = rect.y_span end
  end
  local dxYards = (x2 - x1) / 100 * xSpan
  local dyYards = (y2 - y1) / 100 * ySpan
  local dist = math.sqrt(dxYards * dxYards + dyYards * dyYards)
  if rect and rect.walks and factor == tuning.groundFactorOpen then
    local seconds = FG.Terrain.Seconds(rect, faction, x1, y1, x2, y2,
      speed or tuning.groundSpeedYardsPerSecond or 7, dist)
    if seconds then return seconds end
  end
  local spd = speed or tuning.groundSpeedYardsPerSecond or 7
  return dist * factor / spd
end

-- Whether a group portal cast by the partner can move this
-- traveller (corrective pass 9, V5 Stage F; DR-R4-11
-- feasibility of the combined approach): a portal opens
-- where its caster stands, so the cast serves a traveller
-- in another place only when the partner is with the
-- traveller, same zone and within the model's together
-- radius (Tuning's cluster radius, the hub-membership
-- distance). Unknown position cannot establish co-location.
local function partnerCastServesTraveller(snapshot, fromPos,
    data, tuning)
  local p = snapshot ~= nil and snapshot.partner or nil
  if type(p) ~= "table" then return true end
  if p.zoneId == nil or p.x == nil or p.y == nil then
    return false
  end
  if fromPos == nil or p.zoneId ~= fromPos.zoneId then
    return false
  end
  local dims = data ~= nil and data.zones ~= nil
    and data.zones.zone_dimensions or nil
  local yards = groundSeconds(p.zoneId, p.x, p.y, fromPos.x,
    fromPos.y, 1, tuning or {}, dims, 1)
  local radius = (tuning and tuning.clusterRadiusYards)
    or 100
  return yards <= radius
end

-- The set of zones that are a dungeon's areas, from the
-- shipped-shape dungeons table (a bare id map, or the
-- wrapped { dungeons = map } shape): each dungeon's
-- area_id plus its instance_areas keys.
local function dungeonAreaSet(dungeons)
  local dmap = dungeons
  if dmap ~= nil and dmap.dungeons ~= nil then dmap = dmap.dungeons end
  local set = {}
  if type(dmap) == "table" then
    for _, dungeon in pairs(dmap) do
      if type(dungeon) == "table" then
        if dungeon.area_id ~= nil then set[dungeon.area_id] = true end
        local areas = dungeon.instance_areas
        if type(areas) == "table" then
          for zoneId in pairs(areas) do set[zoneId] = true end
        end
      end
    end
  end
  return set
end

-- The ground factor for a zone (corrective pass 4, P4;
-- DR3-08): a zone that is a dungeon's area prices with the
-- indoor factor the Planner and Eligibility read for the
-- same legs; every other zone prices with the open factor.
-- One factor source for in-instance ground, read by every
-- layer; the router formerly applied the open factor to
-- in-instance legs the Planner priced at the indoor one.
local function groundFactorFor(zoneId, areaSet, tuning)
  if zoneId ~= nil and areaSet ~= nil and areaSet[zoneId] then
    return tuning.groundFactorIndoor or 2.0
  end
  return tuning.groundFactorOpen or 1.3
end

local function edgeRequiresMet(edge, fromNode, toNode, flightPaths)
  local function met(list)
    if list == nil then return true end
    for i = 1, #list do
      local want = tonumber(list[i]) or list[i]
      if not flightPaths[want] then return false end
    end
    return true
  end
  return met(edge.requires) and met(fromNode.requires)
    and met(toNode.requires)
end

-- Shared flight pricing model, wago_geometry_v1.
-- This is the single definition of flight pricing for the compiled
-- data and the runtime router: tools/compile_data.py _flight_seconds
-- implements exactly this rule and emits the model name in the travel
-- manifest (model.flight_pricing). A flight edge with a recorded
-- cost_seconds costs that; the live ingest bakes that cost into
-- flight edges from wago TaxiPath geometry (the TaxiPath spline
-- length at 32 yards per second, the vmangos PLAYER_FLIGHT_SPEED).
-- Any other flight edge costs the flat flightBaseSeconds per leg:
-- the flat value survives only as the fallback for edges with no
-- recorded cost, which the fixture data and any unmatched edge still
-- need. Zone-local percentage coordinates are never subtracted
-- across zones: they are not comparable, and the old formula priced
-- every flight in a narrow 60 to 102 second band regardless of the
-- real route. The within-zone ground walks to and from the flight
-- masters are priced separately as ground legs, in the compiler
-- through its dock walks and here through the graph's ground edges.
-- Durations are geometry-derived and pending Capture calibration.
-- Tuning flightSecondsPer1000Yards is not read by this model.
local function flightCost(fromNode, toNode, edge, tuning)
  if edge.cost_seconds ~= nil then
    return edge.cost_seconds
  end
  return tuning.flightBaseSeconds
end

-- Node faction values arrive as Alliance, Horde, or Both in compiled
-- data, or as the QuestieDB short codes A, H, or AH in ingest-shaped
-- data. Normalize all of them to the long forms.
local function normalizeFaction(raw)
  if raw == "A" or raw == "Alliance" then return "Alliance" end
  if raw == "H" or raw == "Horde" then return "Horde" end
  if raw == "AH" or raw == "Both" then return "Both" end
  return nil
end

local function travellerFaction(snapshot, fromPos)
  local raw = nil
  if snapshot ~= nil and snapshot.player ~= nil then
    raw = snapshot.player.faction
  end
  if raw == nil and snapshot ~= nil then raw = snapshot.faction end
  if raw == nil and fromPos ~= nil then raw = fromPos.faction end
  return normalizeFaction(raw)
end

-- A node is usable when it carries no faction restriction, when it
-- is shared (Both), or when its faction matches the traveller's.
-- When the traveller's faction is unknown there is nothing to gate
-- on, so only an explicit match requirement is skipped, never
-- invented. Shipped live nodes carry faction since the travel
-- graph truth pass (the ingest emits a normalized faction per
-- node), so in live play this gates wherever a node is faction
-- restricted.
local function nodeAllowed(node, faction)
  if node == nil then return false end
  local nodeFaction = normalizeFaction(node.faction)
  if nodeFaction == nil or nodeFaction == "Both" then return true end
  if faction == nil then return true end
  return nodeFaction == faction
end

local function edgeAllowed(edge, faction)
  local edgeFaction = normalizeFaction(edge and edge.faction)
  if edgeFaction == nil or edgeFaction == "Both" then return true end
  if faction == nil then return true end
  return edgeFaction == faction
end

local function transitRideSeconds(edge, tuning)
  return edge.cost_seconds or tuning.boatDefaultSeconds
end

-- Scheduled transit pricing (corrective pass 9, V6; DR3-09):
-- a boat or zeppelin edge's recorded cost is the ride only,
-- but boarding a scheduled vehicle also costs the expected
-- wait for its next departure. The cycle is the one the
-- travel graph itself models: the vehicle must make the
-- return traversal to serve this departure again, so the
-- cycle is this edge's ride plus the reverse edge's ride
-- (the edge's own ride when the graph carries no reverse
-- edge, the out-and-back traversal of the same route). The
-- expected wait for a traveller arriving at a random point
-- in the cycle is half the cycle. The ride itself is
-- counted once, inside the total below, never twice.
local function scheduledTransitCost(edge, tuning, reverseRide)
  local ride = transitRideSeconds(edge, tuning)
  if ride == nil then return nil end
  local cycle = ride + (reverseRide or ride)
  return ride + cycle / 2
end

-- The reverse ride of every scheduled edge in a graph, by
-- directed node pair and kind, for scheduledTransitCost.
-- Increment 9.8: the index is built once per travel graph,
-- not once per solve (Stage A measured one build at 0.046 ms
-- and 1.31 KB, paid per SolveRoute call at the V6 tip: 3 to
-- 9 percent of a cold recompute across the counted
-- populations). A build's values depend only on the graph's
-- edges and tuning.boatDefaultSeconds, the one fallback
-- transitRideSeconds reads, so the pair (graph, default) is
-- a complete key; the graph side rides the same published
-- snapshot immutability the price generations and the
-- middle cache already key on. The cache is weak-keyed on
-- the graph and the stored index holds ride numbers only,
-- never a reference to the graph or its edges, so an index
-- lives exactly as long as its graph does; both router cache
-- clears also drop it, so a cold measurement stays cold.
-- Inside the index the keys are the node ids themselves, not
-- built strings, and a lookup for a kind the index never
-- carries answers nil without building any key (Stage A
-- measured the old per-edge string key at 0.26 ms per full
-- adjacency sweep).
local REVERSE_DEFAULT_NIL = {}

local function buildReverseRides(edges, tuning)
  local map = {}
  for i = 1, #edges do
    local e = edges[i]
    if e.kind == "boat" or e.kind == "zeppelin" then
      local byTo = map[e.from_node_id]
      if byTo == nil then
        byTo = {}
        map[e.from_node_id] = byTo
      end
      local byKind = byTo[e.to_node_id]
      if byKind == nil then
        byKind = {}
        byTo[e.to_node_id] = byKind
      end
      byKind[e.kind] = transitRideSeconds(e, tuning)
    end
  end
  return map
end

local function transitReverseRides(travel, edges, tuning)
  if travel == nil then
    return buildReverseRides(edges, tuning)
  end
  local default = tuning and tuning.boatDefaultSeconds
  local key = default
  if key == nil then key = REVERSE_DEFAULT_NIL end
  local entry = reverseRideCache[travel]
  if entry ~= nil and entry.defaultKey == key then
    return entry.map
  end
  local map = buildReverseRides(edges, tuning)
  reverseRideCache[travel] = { defaultKey = key, map = map }
  return map
end

local function reverseRideFor(map, edge)
  if map == nil then return nil end
  if edge.kind ~= "boat" and edge.kind ~= "zeppelin" then
    return nil
  end
  local byTo = map[edge.to_node_id]
  if byTo == nil then return nil end
  local byKind = byTo[edge.from_node_id]
  if byKind == nil then return nil end
  return byKind[edge.kind]
end

local function directEdgeCost(edge, fromNode, toNode, flightPaths, tuning,
    reverseRide)
  if not edgeRequiresMet(edge, fromNode, toNode, flightPaths) then
    return nil
  end
  if edge.kind == "flight" then
    return flightCost(fromNode, toNode, edge, tuning)
  elseif edge.kind == "boat" or edge.kind == "zeppelin" then
    return scheduledTransitCost(edge, tuning, reverseRide)
  end
  return edge.cost_seconds
end

-- Effective traveller level for overland lethality gating (minimum of
-- player and synced partner levels so a duo never routes a lower-level
-- member on foot through a high-level zone).
local function travellerLevel(snapshot)
  if type(snapshot) ~= "table" then return nil end
  local lvl = type(snapshot.player) == "table"
    and snapshot.player.level or nil
  local partner = snapshot.partner
  if type(partner) == "table" and type(partner.level) == "number" then
    if lvl == nil or partner.level < lvl then
      lvl = partner.level
    end
  end
  if type(lvl) == "number" then return lvl end
  return nil
end

-- Overland lethality penalty when crossing into or walking between hubs
-- inside a zone whose compiled zone_min_levels exceeds travellerLevel +
-- lethalZoneLevelMargin. Returns 0 when zone_min_levels or level is absent.
local function lethalZonePenalty(zoneId, zoneMinLevels, lvl, tuning)
  if zoneId == nil or zoneMinLevels == nil or lvl == nil or tuning == nil then
    return 0
  end
  local zMin = zoneMinLevels[zoneId]
  if zMin == nil then return 0 end
  local margin = tuning.lethalZoneLevelMargin
  if margin == nil or margin < 0 then return 0 end
  local excess = zMin - (lvl + margin)
  if excess <= 0 then return 0 end
  local base = tuning.lethalZonePenaltySeconds or 1800
  local perLvl = tuning.lethalZoneExtraSecondsPerLevel or 120
  return base + excess * perLvl
end

local function normalizeFlightSet(raw)
  local set = {}
  if raw ~= nil then
    for k, v in pairs(raw) do
      if v then set[tonumber(k) or k] = true end
    end
  end
  return set
end

local function sortedNodeIds(nodes)
  local keys = {}
  for k in pairs(nodes) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

local function zoneDisplayName(data, zid)
  local names = data and data.zones and data.zones.area_names
  if names ~= nil and names[zid] ~= nil then
    return names[zid]
  end
  return "Zone " .. tostring(zid)
end

local function nodeDisplayName(data, nid, node)
  if node ~= nil and node.name ~= nil then return node.name end
  return zoneDisplayName(data, node and node.zone_id)
end

local function edgeTitle(edge, fromNode, toNode, data)
  local kind = edge.kind or "transit"
  local prefix = "Travel"
  if kind == "flight" then prefix = "Fly"
  elseif kind == "boat" then prefix = "Take boat"
  elseif kind == "zeppelin" then prefix = "Take zeppelin"
  elseif kind == "portal" then prefix = "Take portal/tram"
  elseif kind == "zone_border" then prefix = "Cross zone border"
  end
  return string.format("%s from %s to %s",
    prefix,
    nodeDisplayName(data, edge.from_node_id, fromNode),
    nodeDisplayName(data, edge.to_node_id, toNode))
end

local function withoutHearth(snapshot, stripShortcuts)
  if snapshot == nil then return {} end
  local partner = snapshot.partner
  if stripShortcuts and type(partner) == "table" then
    -- Strip only shortcut spells from partner's spellbook so riding
    -- skills (33388, 33391, 34090) and non-shortcut spells remain
    -- intact on post-portal tail solves, while preventing any
    -- recursive portal/teleport recast.
    local pCopy = {}
    for k, v in pairs(partner) do pCopy[k] = v end
    pCopy.knownSpells = stripShortcutSpells(partner.knownSpells)
    pCopy.spellCooldownSeconds = nil
    pCopy.spellUsable = nil
    pCopy.hearthstoneLocation = nil
    partner = pCopy
  end
  local knownSpells
  if stripShortcuts then
    knownSpells = stripShortcutSpells(snapshot.knownSpells)
  else
    knownSpells = snapshot.knownSpells
  end
  return {
    player = snapshot.player,
    faction = snapshot.faction,
    flightPaths = snapshot.flightPaths,
    partner = partner,
    knownSpells = knownSpells,
    spellCooldownSeconds = not stripShortcuts
      and snapshot.spellCooldownSeconds or nil,
    spellUsable = not stripShortcuts
      and snapshot.spellUsable or nil,
    hearthstoneLocation = not stripShortcuts and snapshot.hearthstoneLocation or nil,
    _shortcutsStripped = stripShortcuts and true or nil,
  }
end

-- The shortcut tail's snapshot (corrective pass 9, V6;
-- DR3-10): the spellbook is stripped on both seats, so the
-- tail can never recast a shortcut, but the hearthstone
-- facts are restored, so the tail may hearth. The pre-fix
-- shape stripped both, which made portal-then-hearth
-- unpriceable while the mirror itinerary (hearth, then a
-- shortcut in PriceHearthLeg's full-snapshot tail) was
-- priced: the comparison set itself was asymmetric. The
-- partner's bind stays stripped with the partner's
-- spellbook: it is the landing of the partner's Astral
-- Recall, a shortcut fact, not the local hearthstone.
local function withoutShortcuts(snapshot)
  local out = withoutHearth(snapshot, true)
  if snapshot ~= nil then
    out.hearthstoneLocation = snapshot.hearthstoneLocation
    out.hearthAvailable = snapshot.hearthAvailable
    out.hearthCooldownSeconds = snapshot.hearthCooldownSeconds
  end
  return out
end

-- Resource effects (Gemini pass B round 2): the complete
-- account of the shortcut casts a priced itinerary consumes.
-- An effects list carries one entry per cast, in itinerary
-- order: { spellId, caster, dt }, where caster is the seat
-- that casts ("local", "partner", or "both" for a joint
-- self-teleport, relative to the snapshot the route was
-- priced against) and dt is the elapsed seconds from the
-- start of the priced unit to the cast. A route that spends
-- no shortcut carries nil, not an empty list. Round 1
-- returned a single spellId and silently dropped every
-- further cast (a Stormwind approach into an Ironforge
-- chain committed only the first); every pricing path now
-- propagates the full list or disables shortcuts outright
-- (see the call-site audit in docs/fix-gemini-pass-b.md).
local function fxShift(effects, dt)
  if effects == nil or dt == nil or dt == 0 then
    return effects
  end
  perfInc("fxListBuilds")
  perfAdd("fxEntriesCopied", #effects)
  local out = {}
  for i = 1, #effects do
    local e = effects[i]
    out[i] = { spellId = e.spellId, caster = e.caster,
      dt = e.dt + dt }
  end
  return out
end

local function fxJoin(a, b, bDt)
  if a == nil then return fxShift(b, bDt) end
  if b == nil then return a end
  perfInc("fxListBuilds")
  perfAdd("fxEntriesCopied", #a + #b)
  local out = {}
  for i = 1, #a do out[#out + 1] = a[i] end
  local shifted = fxShift(b, bDt)
  for i = 1, #shifted do out[#out + 1] = shifted[i] end
  return out
end

-- Cross-pass price cache and same-zone bound (fix pass 41).
-- PriceLeg is a pure function of its inputs: the endpoint
-- positions (and a destination dungeon id), the traveller
-- faction, the normalized flight-path set, and the contents of
-- the travel graph, zone table, dungeon table, and tuning
-- table it reads. The hearth never reaches it (withoutHearth
-- strips the snapshot first), and dungeon modes never reach it
-- either: SolveRoute reads the dungeon table only through the
-- destination's dungeonId. Fix pass 39 (R02) made Planner and
-- Eligibility consult PriceLeg for every distinct same-zone
-- pair once per pass, with only a per-pass memo bounding the
-- cost, so every recompute repaid a full router price per
-- pair. The cache below memoizes PriceLeg across passes, keyed
-- by everything the price reads:
--   generation: the travel, zones, dungeons, and tuning table
--     identities, held as strong references so a live table's
--     identity can never be recycled by a different table
--     while the generation lives. Bounded, oldest evicted
--     first, the middle cache's discipline; eviction only
--     forces a live reprice, never a different price.
--     Fix pass 42 (A3) and fix pass 57: the generation also
--     keys on manifest presence and data version (not the outer
--     data wrapper table identity, because Planner and
--     Eligibility construct fresh routerData view tables per
--     pass; keying on wrapper identity forced 0% cache hits
--     across warm recomputes while checking travel, zones,
--     dungeons, tuning, manifestPresent, and dataVersion covers
--     every field SolveRoute reads).
--     Gemini pass B: the per-leg key's shortcut component now
--     also carries the offered shortcuts' landing coordinates
--     and both seats' castability digests; before this pass it
--     carried only spell and zone, so a same-zone rebind (an
--     Astral Recall landing move) and a cooldown change both
--     left the key unchanged and the cache served prices the
--     current facts would not produce.
--     Pass D phase 2, step D2.3 splits the store by endpoint
--     provenance. A leg is TRANSIENT when either endpoint is,
--     coordinate for coordinate, a live seat position the
--     snapshot carries (the local seat on snapshot.player,
--     the partner seat on the partner record itself): the
--     moving player or partner origin. Every other leg is
--     REUSABLE: stable quest, objective, and travel
--     endpoints. Each class has its own bounded store per
--     generation (reusable at the 8192 cap below, transient
--     at 2048), so a moving origin's key churn can no longer
--     evict reusable prices: the Phase 1 movement specimen
--     filled the single store at about 199 puts per
--     recompute and full-cleared it seven times in 300
--     recomputes, discarding 57,351 entries, reusable ones
--     included. The pre-split discipline full-cleared the
--     whole store at the cap; each class now keeps two
--     insert-only segments and drops the older one whole
--     at its cap, oldest first at segment granularity
--     (the store comment below gives the measured reason
--     no entry is ever deleted individually).
--     Classification is exact-equality provenance only: no
--     coordinate rounding and no approximate endpoint
--     matching anywhere. A caller whose snapshot carries no
--     seat position classifies every leg reusable, the
--     pre-split shape. The class decides only which store a
--     price lives in, never what it is: both classes use the
--     identical key and serve identical values, unreachable
--     results cached as false included, and every material
--     pricing input invalidates through the key and the
--     generation exactly as before. A transient entry's
--     lifetime is its generation, further bounded by its
--     class cap; a reusable entry's lifetime is its
--     generation, bounded by its class cap. The
--     instrumentation keeps the loss classes apart:
--     priceCacheStaticEvictions and
--     priceCacheTransientEvictions (capacity pressure),
--     priceCacheTransientDisposals (transient entries
--     dropped when their generation is evicted),
--     priceCacheGenInvalidations and
--     priceCacheGenStaticLost (legitimate generation
--     turnover). ClearPriceCache, the explicit test and
--     probe reset, is deliberately outside every class: a
--     measurement reset fabricates no churn in the counters.
local priceCacheGens = {}
local PRICE_CACHE_MAX_GENERATIONS = 4
local PRICE_CACHE_MAX_ENTRIES = 8192
local PRICE_CACHE_TRANSIENT_MAX_ENTRIES = 2048

-- Shortcut-tail memo (step D3.2b). The D3.2a classification
-- measured the cold recompute's SolveRoute volume on
-- shortcut-capable shapes: of mage_ready's 4,483 calls,
-- every outer call is a distinct problem, but the 3,276
-- shortcut-tail solves (the recursive solve from a cast's
-- landing point under the shortcut-stripped snapshot) cover
-- only 1,438 distinct problems, and 692 of those problems
-- recur under two or more different outer solves. The tail
-- problem is small and completely keyable: the stripped
-- snapshot offers no shortcuts, so the tail reads only its
-- endpoints, the traveller faction, the effective ground
-- speed, the traveller level, the flight set, the data
-- tables, tuning, and (since corrective pass 9, V6;
-- DR3-10, when the tail may hearth) the hearth facts, all
-- of which the key below serializes. The memo below stores
-- tail routes under a content key serializing exactly
-- those inputs (exact values, no rounding), in the same
-- two-segment insert-only store shape as the price cache
-- (per-entry eviction is a measured dead end on long keys;
-- see the price cache note). It is consulted only from
-- SolveRoute's shortcut branch, only for snapshots that
-- are shortcut-stripped by construction, and it clears
-- with the price cache. The differential toggle restores
-- the direct recursive solve.
local TAIL_MEMO_SEGMENT_MAX = 4096
local tailMemoSegs = { { map = {}, count = 0 },
  { map = {}, count = 0 } }
local tailMemoEnabled = true
-- Flight-set signatures by raw flightPaths table identity
-- (weak keys, the D2.1 fingerprint precedent): snapshots
-- are immutable once built. Corrective pass 8 (P8-05): the
-- entry stores the normalized set itself and every consult
-- validates by exact membership comparison, so an in-place
-- membership change of ANY shape, same-count swaps included,
-- recomputes instead of serving stale.
local tailFlightSigCache = setmetatable({}, { __mode = "k" })

function TravelRouter.SetTailMemoEnabled(enabled)
  tailMemoEnabled = enabled and true or false
end

function TravelRouter.TailMemoEnabled()
  return tailMemoEnabled
end

function TravelRouter.TailMemoEntryCount()
  return tailMemoSegs[1].count + tailMemoSegs[2].count
end

local function tailMemoGet(key)
  local v = tailMemoSegs[2].map[key]
  if v == nil then v = tailMemoSegs[1].map[key] end
  return v
end

local function tailMemoPut(key, value)
  local cur = tailMemoSegs[2]
  if cur.map[key] ~= nil then
    cur.map[key] = value
    return
  end
  if cur.count >= TAIL_MEMO_SEGMENT_MAX then
    tailMemoSegs[1] = tailMemoSegs[2]
    tailMemoSegs[2] = { map = {}, count = 0 }
    cur = tailMemoSegs[2]
    perfInc("tailMemoRotations")
  end
  cur.map[key] = value
  cur.count = cur.count + 1
  perfInc("tailMemoStores")
end

-- One bounded store: two insert-only segments, active and
-- standby, each capped at half the class cap. A put of a
-- new key goes to the active segment; when the active
-- segment is full, the standby segment is dropped whole
-- (its entries counted as this class's evictions), the
-- active segment becomes the standby, and a fresh segment
-- opens. A lookup checks active, then standby. The
-- retained window is always the most recent one to two
-- segments of keys: oldest first out, at segment
-- granularity. No entry is ever deleted individually.
--
-- The no-individual-deletes rule is measured, not
-- aesthetic. The price keys are long and share a long
-- common substring (the flight-set signature), so their
-- sampled string hashes collide heavily; under
-- delete-and-insert churn a Lua 5.1 table's collision
-- chains lengthen with displaced nodes that nothing
-- short of a rehash heals. On this step's bench, hit
-- lookups on an 8,192-entry table of realistic keys
-- degraded from 8.6 us to 49.5 us after 54,000 eviction
-- cycles, and in the movement session a per-entry FIFO
-- store ran the recompute at 135-147 ms against the
-- pre-split 49 ms with identical consult, hit, and solve
-- counts, while a no-delete variant of the same split
-- ran at 63-67 ms. The pre-split discipline was fast for
-- the same reason this one is: its tables were
-- insert-only and dropped whole. Eviction here only
-- ever forces a live reprice, never a different price
-- (PriceLeg is a pure function of the inputs its key
-- enumerates).
local function newPriceStore()
  return { active = {}, standby = {}, activeCount = 0,
    standbyCount = 0, count = 0 }
end

local function priceStoreGet(store, key)
  local v = store.active[key]
  if v ~= nil then return v end
  return store.standby[key]
end

local function priceStorePut(store, key, value, cap, evictKey)
  if store.active[key] ~= nil then
    store.active[key] = value
    return
  end
  if store.standby[key] ~= nil then
    store.standby[key] = value
    return
  end
  local segCap = math.max(1, math.floor(cap / 2))
  if store.activeCount >= segCap then
    if store.standbyCount > 0 then
      perfAdd(evictKey, store.standbyCount)
      store.count = store.count - store.standbyCount
    end
    store.standby = store.active
    store.standbyCount = store.activeCount
    store.active = {}
    store.activeCount = 0
  end
  store.active[key] = value
  store.activeCount = store.activeCount + 1
  store.count = store.count + 1
end

-- Provenance classification (step D2.3), and the
-- differential-testing toggle (the D2.1/D2.2 toggle
-- precedent): with the split off, every leg classifies
-- reusable and lives in the one store, the pre-split
-- placement; prices are identical either way, because the
-- class never enters the key or the value.
local priceCacheSplitEnabled = true
function TravelRouter.SetPriceCacheSplitEnabled(enabled)
  priceCacheSplitEnabled = enabled and true or false
end
function TravelRouter.PriceCacheSplitEnabled()
  return priceCacheSplitEnabled
end

local function endpointIsLiveSeat(pos, snapshot)
  if pos == nil or snapshot == nil then return false end
  local seat = snapshot.player
  if seat ~= nil and seat.zoneId ~= nil
      and pos.zoneId == seat.zoneId and pos.x == seat.x
      and pos.y == seat.y then
    return true
  end
  local partner = snapshot.partner
  if type(partner) == "table" and partner.zoneId ~= nil
      and pos.zoneId == partner.zoneId and pos.x == partner.x
      and pos.y == partner.y then
    return true
  end
  return false
end

local function priceLegTransient(fromPos, toPos, snapshot)
  if not priceCacheSplitEnabled then return false end
  return endpointIsLiveSeat(fromPos, snapshot)
    or endpointIsLiveSeat(toPos, snapshot)
end

local function priceCacheGeneration(travel, zones, dungeons, tuning,
    data)
  local manifestPresent = data ~= nil and data.manifest ~= nil
  local dataVersion = ""
  if data ~= nil and data.manifest ~= nil
      and data.manifest.data_version ~= nil then
    dataVersion = tostring(data.manifest.data_version)
  elseif data ~= nil and data.dataVersion ~= nil then
    dataVersion = tostring(data.dataVersion)
  end
  local tuningFp = tuningFingerprint(tuning)
  for i = 1, #priceCacheGens do
    local gen = priceCacheGens[i]
    if gen.travel == travel and gen.zones == zones
        and gen.dungeons == dungeons and gen.tuningFp == tuningFp
        and gen.manifestPresent == manifestPresent
        and gen.dataVersion == dataVersion then
      return gen
    end
  end
  local gen = {
    travel = travel, zones = zones, dungeons = dungeons,
    tuning = tuning, tuningFp = tuningFp,
    manifestPresent = manifestPresent, dataVersion = dataVersion,
    static = newPriceStore(), transient = newPriceStore(),
    bounds = {},
    zoneNodes = nil,
  }
  priceCacheGens[#priceCacheGens + 1] = gen
  while #priceCacheGens > PRICE_CACHE_MAX_GENERATIONS do
    local evicted = table.remove(priceCacheGens, 1)
    perfInc("priceCacheGenInvalidations")
    perfAdd("priceCacheGenStaticLost", evicted.static.count)
    perfAdd("priceCacheTransientDisposals",
      evicted.transient.count)
  end
  return gen
end

local function priceCachePut(gen, transient, key, value)
  perfInc("priceCachePuts")
  if transient then
    perfInc("priceCacheTransientPuts")
    priceStorePut(gen.transient, key, value,
      PRICE_CACHE_TRANSIENT_MAX_ENTRIES,
      "priceCacheTransientEvictions")
  else
    perfInc("priceCacheStaticPuts")
    priceStorePut(gen.static, key, value,
      PRICE_CACHE_MAX_ENTRIES, "priceCacheStaticEvictions")
  end
end

local function flightSetSignature(flightSet)
  perfInc("flightSigBuilds")
  local keys = {}
  for k, v in pairs(flightSet) do
    if v then keys[#keys + 1] = tostring(k) end
  end
  table.sort(keys)
  return #keys .. ":" .. table.concat(keys, ",")
end

-- Test and probe surface (fix pass 41): how many generations
-- are currently retained, how many prices they hold, and a
-- full clear so a cold measurement really is cold (the fp18
-- rule for router caches).
function TravelRouter.PriceCacheGenerationCount()
  return #priceCacheGens
end

function TravelRouter.PriceCacheEntryCount()
  local n = 0
  for i = 1, #priceCacheGens do
    n = n + priceCacheGens[i].static.count
      + priceCacheGens[i].transient.count
  end
  return n
end

-- The retained entries by class (step D2.3): reusable
-- (static) first, transient second.
function TravelRouter.PriceCacheClassCounts()
  local s, t = 0, 0
  for i = 1, #priceCacheGens do
    s = s + priceCacheGens[i].static.count
    t = t + priceCacheGens[i].transient.count
  end
  return s, t
end

function TravelRouter.ClearPriceCache()
  reverseRideCache = setmetatable({}, { __mode = "k" })
  priceCacheGens = {}
  tailMemoSegs = { { map = {}, count = 0 },
    { map = {}, count = 0 } }
end

-- The cheapest usable travel-graph edge under the current
-- gates, or math.huge when no edge is usable, or false when a
-- usable edge has a negative cost (the bound below is not
-- stated for negative edges, so it stays off there). Computed
-- once per generation, faction, and flight set.
local function edgeCostFloor(gen, faction, flightSet, tuning)
  local nodes = gen.travel ~= nil and gen.travel.nodes or {}
  local edges = gen.travel ~= nil and gen.travel.edges or {}
  local reverseRides = transitReverseRides(gen.travel, edges, tuning)
  local floor = nil
  for i = 1, #edges do
    local edge = edges[i]
    local fn = nodes[edge.from_node_id]
    local tn = nodes[edge.to_node_id]
    if fn ~= nil and tn ~= nil
        and nodeAllowed(fn, faction) and nodeAllowed(tn, faction)
        and edgeAllowed(edge, faction) then
      local cost = directEdgeCost(edge, fn, tn, flightSet, tuning,
        reverseRideFor(reverseRides, edge))
      if cost ~= nil then
        if cost < 0 then return false end
        if floor == nil or cost < floor then floor = cost end
      end
    end
  end
  if floor == nil then return math.huge end
  return floor
end

-- Same-zone bound (fix pass 41): return the direct ground
-- price when the graph itinerary provably cannot beat it, or
-- nil when it might. Proof sketch. The graph total for a
-- same-zone pair is entryWalk + middle + exitWalk over the
-- middle adjacency (cachedMiddleRoute), the walks priced by
-- groundSeconds in this zone at the open factor. If the middle
-- path uses only the generated same-zone walk edges, the whole
-- itinerary is a chain of ground segments in one zone metric,
-- so by the triangle inequality it costs at least the direct
-- ground leg. If it uses at least one travel-graph edge, that
-- edge costs at least the gated floor C, every other segment
-- costs at least zero (walk costs are Euclidean lengths, and
-- the floor computation has already excluded negative edges),
-- the entry walk costs at least the cheapest walk from the
-- origin to any usable node in the zone, and the exit walk
-- likewise; so the total is at least minEntry + C + minExit.
-- When that bound reaches the direct ground price, the
-- itinerary cannot win (a tie goes to the ground leg in
-- SolveRoute), and PriceLeg returns the ground price without
-- running the solve.
local function sameZoneGroundBound(gen, faction, flightSet, boundKey,
    fromPos, toPos, tuning, dims, speed)
  local zoneId = fromPos.zoneId
  if gen.zoneNodes == nil then
    local byZone = {}
    local nodes = gen.travel ~= nil and gen.travel.nodes or {}
    for _, node in pairs(nodes) do
      if node.zone_id ~= nil and node.x ~= nil and node.y ~= nil then
        local list = byZone[node.zone_id]
        if list == nil then
          list = {}
          byZone[node.zone_id] = list
        end
        list[#list + 1] = node
      end
    end
    gen.zoneNodes = byZone
  end
  local factor = groundFactorFor(zoneId,
    dungeonAreaSet(gen.dungeons), tuning)
  local ground = groundSeconds(zoneId, fromPos.x, fromPos.y,
    toPos.x, toPos.y, factor, tuning, dims, speed, faction)
  local zoneList = gen.zoneNodes[zoneId]
  if zoneList == nil then
    -- No node with coordinates in the zone: the graph has no
    -- entry or exit here, so the ground leg is the only price.
    return ground
  end
  local floor = gen.bounds[boundKey]
  if floor == nil then
    floor = edgeCostFloor(gen, faction, flightSet, tuning)
    gen.bounds[boundKey] = floor
  end
  if floor == false then return nil end
  local minEntry = nil
  local minExit = nil
  for i = 1, #zoneList do
    local node = zoneList[i]
    if nodeAllowed(node, faction) then
      local entry = groundSeconds(zoneId, fromPos.x, fromPos.y,
        node.x, node.y, factor, tuning, dims, speed, faction)
      if minEntry == nil or entry < minEntry then minEntry = entry end
      local exit = groundSeconds(zoneId, node.x, node.y,
        toPos.x, toPos.y, factor, tuning, dims, speed, faction)
      if minExit == nil or exit < minExit then minExit = exit end
    end
  end
  if minEntry == nil then
    -- Nodes stand in the zone but none is usable by this
    -- traveller: no entry or exit, same as no nodes.
    return ground
  end
  if minEntry + floor + minExit >= ground then return ground end
  return nil
end

-- Select a reachable, source-backed entrance using the world travel graph.
function TravelRouter.DungeonEntranceRoute(from, dungeon, snapshot, data, tuning, priceOnly)
  local travelFacts = withoutHearth(snapshot)
  local best, entrance
  local dname = (dungeon and dungeon.name) or "dungeon"
  for _, point in ipairs(dungeon.entrances or {}) do
    local route = TravelRouter.SolveRoute(from, {
      zoneId = point.zoneId, x = point.x, y = point.y,
      label = "Enter " .. dname,
    }, travelFacts, data, tuning, priceOnly)
    if route.reachable and (not best or route.totalSeconds < best.totalSeconds) then
      best, entrance = route, point
    end
  end
  return best, entrance
end

function TravelRouter.DungeonExitRoute(from, to, dungeon, snapshot, data, tuning, priceOnly)
  local travelFacts = withoutHearth(snapshot)
  local best, entrance
  for _, point in ipairs(dungeon.entrances or {}) do
    local route = TravelRouter.SolveRoute(point, to, travelFacts, data, tuning, priceOnly)
    if route.reachable and (not best or route.totalSeconds < best.totalSeconds) then
      best, entrance = route, point
    end
  end
  local exitSeconds = tuning.dungeonEntrySeconds or 0
  if best then
    best.totalSeconds = best.totalSeconds + exitSeconds
    -- The walk out happens before the inner route's casts
    -- (Gemini pass B round 2): shift the inner route's
    -- effects by the exit time so the account stays in the
    -- caller's frame.
    best.effects = fxShift(best.effects, exitSeconds)
  end
  -- Hearth out of finished dungeon (fix pass 57): when the player's
  -- Hearthstone is available and off cooldown, compare hearthing
  -- straight from inside the dungeon against walking out and
  -- traveling. Wins when it beats walking out by hearthSaveThresholdSeconds
  -- or when walking out has no path.
  local hearthLoc = snapshot and snapshot.hearthstoneLocation
  if snapshot ~= nil and snapshot.hearthAvailable == true
      and snapshot.hearthCooldownSeconds == 0
      and hearthLoc ~= nil and hearthLoc.zoneId ~= nil
      and hearthLoc.x ~= nil and hearthLoc.y ~= nil
      and to ~= nil and to.zoneId ~= nil and to.x ~= nil and to.y ~= nil then
    local fromHearth = TravelRouter.SolveRoute(
      { zoneId = hearthLoc.zoneId, x = hearthLoc.x, y = hearthLoc.y },
      to, travelFacts, data, tuning, priceOnly)
    if fromHearth ~= nil and fromHearth.reachable then
      local hearthTotal = (tuning.hearthCastSeconds or 10) + fromHearth.totalSeconds
      local threshold = tuning.hearthSaveThresholdSeconds or 120
      if best == nil or best.totalSeconds - hearthTotal >= threshold then
        -- The hearth itself is not a shortcut effect; the
        -- post-hearth route's casts ride at the hearth cast
        -- offset (Gemini pass B round 2).
        local hFx = fxShift(fromHearth.effects,
          tuning.hearthCastSeconds or 10)
        if priceOnly then
          return { reachable = true, totalSeconds = hearthTotal,
            method = "hearth", effects = hFx,
            penaltySeconds = fromHearth.penaltySeconds or 0 }
        end
        local hLeg = {
          kind = "hearth",
          label = "Use Hearthstone to " .. zoneDisplayName(data, hearthLoc.zoneId),
          fromZoneId = from.zoneId,
          toZoneId = hearthLoc.zoneId, toX = hearthLoc.x, toY = hearthLoc.y,
          seconds = tuning.hearthCastSeconds or 10,
          penaltySeconds = 0,
        }
        local legs = { hLeg }
        for i = 1, #(fromHearth.legs or {}) do
          legs[#legs + 1] = fromHearth.legs[i]
        end
        return {
          reachable = true,
          method = "hearth",
          totalSeconds = hearthTotal,
          penaltySeconds = fromHearth.penaltySeconds or 0,
          effects = hFx,
          activeLegIndex = 1,
          activeLeg = hLeg,
          legs = legs,
          summary = hLeg.label,
        }
      end
    end
  end
  if not best then return end
  if priceOnly then
    best.method = "dungeon"
    return best
  end
  local dname = (dungeon and dungeon.name) or "dungeon"
  local leg = { kind = "dungeon", label = "Exit " .. dname,
    fromZoneId = from.zoneId, toZoneId = entrance.zoneId,
    toX = entrance.x, toY = entrance.y, seconds = exitSeconds }
  table.insert(best.legs, 1, leg)
  best.activeLeg, best.method, best.summary = leg, "dungeon", leg.label
  return best
end

-- Both the UI and the secure prompt use the NPC at the boarding node.
-- Display name for a flight node: the flight master's own name
-- when the record carries one, else the node's name (in shipped
-- data the zone or port name, a label of last resort), else nil.
-- An empty npc_name is truthy in Lua and must not win: it would
-- arm a target macro against an empty name (fix pass 28).
local function nodeTargetName(node)
  if node == nil then return nil end
  if node.npc_name ~= nil and node.npc_name ~= "" then
    return node.npc_name
  end
  if node.name ~= nil and node.name ~= "" then return node.name end
  return nil
end

function TravelRouter.FlightMaster(leg, data)
  local nodes = data and data.travel and data.travel.nodes
  if not nodes or not leg or leg.kind ~= "flight" then return end
  local name = nodeTargetName(nodes[leg.fromNodeId])
  if name then return name end
  for _, id in ipairs(sortedNodeIds(nodes)) do
    local node = nodes[id]
    if node.kind == "flight" and node.zone_id == leg.fromZoneId
        and node.x == leg.fromX and node.y == leg.fromY then
      name = nodeTargetName(node)
      if name then return name end
    end
  end
end

-- ---------------------------------------------------------------------------
-- Search kernels (Pass D phase 2, step D2.4).
--
-- Both router searches, the full-graph run behind the
-- hearth variant and the single-source runs that fill the
-- cached middle segment, used to extract the minimum by a
-- linear scan over every key on every settlement: O(V^2)
-- per search, with 121 to 188 single-source searches per
-- cold recompute (Phase 1 finding P2/G06). They now share
-- one kernel pair behind a toggle in the D2.1 to D2.3
-- differential style: a binary heap with lazy duplicate
-- entries (the default) and the original linear scan,
-- retained as the differential reference. The toggle's
-- final disposition: retained. It costs one boolean read
-- per search, and it is the reference every future search
-- change gets differenced against.
--
-- The semantics are Rowan's D2.4 table, and the two
-- kernels are step-for-step the same procedure: extraction
-- takes the exact (distance, nodeKey) lexicographic
-- minimum; relaxation replaces a predecessor only on a
-- strictly smaller distance, so equal cost retains the
-- existing predecessor; adjacency is traversed in array
-- order; relaxation into a settled node is skipped (the
-- visited guard is part of the semantics, and with a
-- negative edge it is what makes an improvement aimed at
-- a settled node a no-op in BOTH kernels); the full-route
-- search stops when the destination is extracted, the
-- single-source search exhausts the reachable nodes; no
-- cost is quantized and no comparison uses an epsilon.
-- In the heap kernel a stale entry (superseded by a
-- strictly smaller push for the same node, or left behind
-- by a settled node) is rejected before it can settle
-- anything: a node's distance only ever decreases, so its
-- live entry is always its smallest, pops arrive in
-- (distance, nodeKey) order, and the first live pop for a
-- node carries its current distance, which is exactly the
-- extraction the scan would make. The differential suite
-- (tools/test_gemini_pass_d24.lua) proves the outcomes
-- identical, distances, predecessors, and reconstructed
-- routes, over synthetic specimens and a seeded random
-- population; this is an extraction optimization only and
-- claims no shortest-path correctness for negative
-- weights beyond the preservation it demonstrates.
-- ---------------------------------------------------------------------------
local heapSearchEnabled = true
function TravelRouter.SetHeapSearchEnabled(enabled)
  heapSearchEnabled = enabled and true or false
end
function TravelRouter.HeapSearchEnabled()
  return heapSearchEnabled
end

-- ---------------------------------------------------------------------------
-- Pass D step D2.5: the hearth variant's adjacency is
-- assembled from the cached middle segment (the gated
-- node-to-node adjacency buildMiddleAdj builds once per
-- signature) plus the live START, hearth, and DEST wiring,
-- instead of a second full buildAdj graph per
-- hearth-usable solve. Step 0 measurement on the D2.4 tree
-- (fix log docs/fix-gemini-pass-d25.md): the warm hearth
-- premium over the no-hearth control was about 5.2 ms per
-- solve (harness medians 5.541 ms against 0.300 ms), and
-- buildAdj(true) was essentially all of it; about 97
-- percent of the build was the node-to-node part the
-- middle cache already holds (same-zone walk pairs about
-- 4.5 ms, travel edges about 1.2 ms, DEST wiring about
-- 0.15 ms), while the heap search itself was about
-- 0.02 ms. The assembled adjacency carries the same edge
-- records in the same per-node order as buildAdj(true),
-- so the search, the reconstruction, routeUsesHearth,
-- and the threshold comparison downstream are unchanged.
-- The full buildAdj graph remains available behind this
-- toggle as the differential reference; the differential
-- suite is tools/test_gemini_pass_d25.lua.
-- ---------------------------------------------------------------------------
local hearthSegmentEnabled = true
function TravelRouter.SetHearthSegmentEnabled(enabled)
  hearthSegmentEnabled = enabled and true or false
end
function TravelRouter.HearthSegmentEnabled()
  return hearthSegmentEnabled
end

-- ---------------------------------------------------------------------------
-- Pass D step D2.7: the same-zone walk pairs by zone index.
-- buildAdj and buildMiddleAdj both emitted the node-to-node
-- walk edges with an all-pairs loop over the sorted node
-- sequence: every node compared against every later node,
-- although only same-zone pairs can produce a walk edge.
-- The D2.5 decomposition priced that loop at about 4.5 ms
-- of a hearth graph build, the dominant share of the build.
-- The indexed traversal groups node positions by zone_id
-- (built from the same sorted sequence) and walks pairs
-- within each group only. The hard constraint is the
-- per-node adjacency ORDER: in the all-pairs loop a node's
-- walk edges are appended partner position ascending
-- (partners before it in the sequence during their own
-- outer iterations, then partners after it during its own),
-- and the indexed loop reproduces exactly that order,
-- because a bucket's positions are ascending and pairs are
-- visited in the same nested order within the bucket.
-- Edge order feeds equal-cost predecessor behavior (step
-- D2.4), so any reordering would be a routing change, not
-- an optimization. Ground-distance arithmetic is the same
-- groundSeconds call; emitted edge records are built by
-- one shared emitter. Nodes with a nil zone_id share a
-- sentinel bucket: the all-pairs loop pairs them (nil
-- equals nil), and the index must too. The all-pairs
-- traversal is retained behind this toggle as the
-- differential reference; the differential suite is
-- tools/test_gemini_pass_d27.lua.
-- ---------------------------------------------------------------------------
local zoneIndexEnabled = true
function TravelRouter.SetZoneIndexEnabled(enabled)
  zoneIndexEnabled = enabled and true or false
end
function TravelRouter.ZoneIndexEnabled()
  return zoneIndexEnabled
end

-- The linear reference kernel: the pre-D2.4 extraction,
-- verbatim in procedure. scanKeys is the caller's key
-- universe in scan order (the full-route caller passes
-- START, DEST, then the sorted node ids; the single-source
-- caller passes the sorted node ids). Counters accumulate
-- in locals and land once per run, so the scan's inner
-- loop carries no instrumentation call.
local function searchRunLinear(adj, source, stopAt, scanKeys)
  local dist = {}
  local prev = {}
  dist[source] = 0
  local visited = {}
  local scanSteps, settled, relaxations = 0, 0, 0
  while true do
    local bestNode = nil
    local bestDist = nil
    for _, key in ipairs(scanKeys) do
      scanSteps = scanSteps + 1
      if not visited[key] and dist[key] ~= nil then
        if bestDist == nil or dist[key] < bestDist
            or (dist[key] == bestDist and key < bestNode) then
          bestNode = key
          bestDist = dist[key]
        end
      end
    end
    if bestNode == nil or bestNode == stopAt then break end
    visited[bestNode] = true
    settled = settled + 1
    local outgoing = adj[bestNode] or {}
    for i = 1, #outgoing do
      local e = outgoing[i]
      if not visited[e.to] then
        local nd = bestDist + e.cost
        if dist[e.to] == nil or nd < dist[e.to] then
          dist[e.to] = nd
          prev[e.to] = { node = bestNode, edge = e }
          relaxations = relaxations + 1
        end
      end
    end
  end
  perfAdd("searchScanSteps", scanSteps)
  perfAdd("searchLinearSettled", settled)
  perfAdd("searchLinearRelaxations", relaxations)
  return dist, prev
end

-- The heap kernel: a binary heap of (distance, nodeKey)
-- entries in two parallel arrays, ordered by distance
-- then key, with lazy duplicates. Heap operations compare
-- only the stored pairs: no string serialization, no
-- route comparisons.
local function searchRunHeap(adj, source, stopAt)
  local dist = {}
  local prev = {}
  dist[source] = 0
  local visited = {}
  local hDist = { 0 }
  local hKey = { source }
  local n = 1
  local pushes, pops, stalePops, settled, relaxations = 1, 0, 0, 0, 0
  local maxSize = 1
  while n > 0 do
    local d = hDist[1]
    local k = hKey[1]
    if n == 1 then
      hDist[1] = nil
      hKey[1] = nil
      n = 0
    else
      hDist[1] = hDist[n]
      hKey[1] = hKey[n]
      hDist[n] = nil
      hKey[n] = nil
      n = n - 1
      local i = 1
      while true do
        local l = i * 2
        local r = l + 1
        local m = i
        if l <= n and (hDist[l] < hDist[m]
            or (hDist[l] == hDist[m] and hKey[l] < hKey[m])) then
          m = l
        end
        if r <= n and (hDist[r] < hDist[m]
            or (hDist[r] == hDist[m] and hKey[r] < hKey[m])) then
          m = r
        end
        if m == i then break end
        hDist[i], hDist[m] = hDist[m], hDist[i]
        hKey[i], hKey[m] = hKey[m], hKey[i]
        i = m
      end
    end
    pops = pops + 1
    if visited[k] or d ~= dist[k] then
      stalePops = stalePops + 1
    elseif k == stopAt then
      break
    else
      visited[k] = true
      settled = settled + 1
      local outgoing = adj[k] or {}
      for i = 1, #outgoing do
        local e = outgoing[i]
        if not visited[e.to] then
          local nd = d + e.cost
          if dist[e.to] == nil or nd < dist[e.to] then
            dist[e.to] = nd
            prev[e.to] = { node = k, edge = e }
            relaxations = relaxations + 1
            n = n + 1
            hDist[n] = nd
            hKey[n] = e.to
            pushes = pushes + 1
            if n > maxSize then maxSize = n end
            local c = n
            while c > 1 do
              local p = math.floor(c / 2)
              if hDist[c] < hDist[p]
                  or (hDist[c] == hDist[p] and hKey[c] < hKey[p]) then
                hDist[c], hDist[p] = hDist[p], hDist[c]
                hKey[c], hKey[p] = hKey[p], hKey[c]
                c = p
              else
                break
              end
            end
          end
        end
      end
    end
  end
  perfAdd("heapPushes", pushes)
  perfAdd("heapPops", pops)
  perfAdd("heapStalePops", stalePops)
  perfAdd("heapSettled", settled)
  perfAdd("heapRelaxations", relaxations)
  if perfStats and maxSize > (perfStats.heapMaxSize or 0) then
    perfStats.heapMaxSize = maxSize
  end
  return dist, prev
end

-- Test and probe surface (step D2.4): run one kernel
-- directly over a caller-built adjacency in the router's
-- own edge shape, so the differential suite compares the
-- kernels on equal inputs without reimplementing the
-- adjacency builders. Production code never calls this;
-- SolveRoute dispatches through the same two kernels
-- behind the toggle above.
function TravelRouter.SearchForTest(adj, source, stopAt, scanKeys,
    useHeap)
  if useHeap then
    return searchRunHeap(adj, source, stopAt)
  end
  return searchRunLinear(adj, source, stopAt, scanKeys)
end

-- One same-zone walk pair, both directions, in the edge
-- record shape buildAdj and buildMiddleAdj have always
-- emitted. Shared by both traversals below so the records
-- cannot drift apart. The penalty component of the walk
-- (the lethality addend inside a lethal zone, corrective
-- pass 4 P3; DR3-06) rides on the edge record separately
-- from its cost, so route accounting can report it as
-- what it is instead of as travel time; the cost itself
-- is unchanged and Dijkstra sees the identical figure.
local function emitWalkPair(adj, aId, a, bId, b, walk, penalty, reverse)
  -- Two services at the same point require no additional exposure.
  if penalty > 0 and a.x == b.x and a.y == b.y then walk, penalty, reverse = 0, 0, 0 end
  adj[aId][#adj[aId] + 1] = {
    to = bId, cost = walk, kind = "ground", penalty = penalty or 0,
    fromPos = { zoneId = a.zone_id, x = a.x, y = a.y },
    toPos = { zoneId = b.zone_id, x = b.x, y = b.y },
    label = "Walk to " .. tostring(bId),
  }
  adj[bId][#adj[bId] + 1] = {
    to = aId, cost = reverse or walk, kind = "ground", penalty = penalty or 0,
    fromPos = { zoneId = b.zone_id, x = b.x, y = b.y },
    toPos = { zoneId = a.zone_id, x = a.x, y = a.y },
    label = "Walk to " .. tostring(aId),
  }
end

-- The pre-D2.7 traversal, verbatim in procedure: every node
-- against every later node in the sorted sequence, the
-- zone equality tested per pair. Retained as the
-- differential reference behind the toggle. Candidate and
-- emitted counts accumulate in locals and land once per
-- build, the D2.4 counter discipline.
local function emitWalkPairsAllPairs(adj, nodeIds, nodes, faction,
    factor, tuning, zoneDims, effSpeed, zoneMinLevels, travLvl,
    factorFor)
  local candidates, emitted = 0, 0
  for i = 1, #nodeIds do
    local aId = nodeIds[i]
    local a = nodes[aId]
    if a.x ~= nil and a.y ~= nil and nodeAllowed(a, faction) then
      local lethalWalk = lethalZonePenalty(
        a.zone_id, zoneMinLevels, travLvl, tuning)
      local pairFactor = factor
      if factorFor ~= nil then pairFactor = factorFor(a.zone_id) end
      for j = i + 1, #nodeIds do
        candidates = candidates + 1
        local bId = nodeIds[j]
        local b = nodes[bId]
        if a.zone_id == b.zone_id and b.x ~= nil and b.y ~= nil
            and nodeAllowed(b, faction) then
          local walk = groundSeconds(a.zone_id, a.x, a.y, b.x, b.y,
            pairFactor, tuning, zoneDims, effSpeed, faction) + lethalWalk
          local rect = zoneDims and zoneDims[a.zone_id]
          local reverse = rect and rect.walks and groundSeconds(a.zone_id, b.x, b.y,
            a.x, a.y, pairFactor, tuning, zoneDims, effSpeed, faction) + lethalWalk
          emitWalkPair(adj, aId, a, bId, b, walk, lethalWalk, reverse)
          emitted = emitted + 2
        end
      end
    end
  end
  perfAdd("walkPairCandidates", candidates)
  perfAdd("walkEdgesEmitted", emitted)
end

-- The zone-indexed traversal (step D2.7). Buckets hold
-- positions in the sorted node sequence, ascending; pairs
-- are visited in the same nested order within a bucket, so
-- each node's walk edges append in exactly the all-pairs
-- order (see the toggle block above). A nil zone_id shares
-- the sentinel bucket, pairing nil-zone nodes exactly as
-- the all-pairs zone equality does; any other zone value,
-- false included, is its own bucket key.
local NIL_ZONE_BUCKET = {}
local function emitWalkPairsIndexed(adj, nodeIds, nodes, faction,
    factor, tuning, zoneDims, effSpeed, zoneMinLevels, travLvl,
    factorFor)
  local buckets = {}
  local bucketOrder = {}
  for i = 1, #nodeIds do
    local node = nodes[nodeIds[i]]
    local key = NIL_ZONE_BUCKET
    if node ~= nil and node.zone_id ~= nil then
      key = node.zone_id
    end
    local bucket = buckets[key]
    if bucket == nil then
      bucket = {}
      buckets[key] = bucket
      bucketOrder[#bucketOrder + 1] = bucket
    end
    bucket[#bucket + 1] = i
  end
  local candidates, emitted = 0, 0
  for _, bucket in ipairs(bucketOrder) do
    for p = 1, #bucket do
      local i = bucket[p]
      local aId = nodeIds[i]
      local a = nodes[aId]
      if a.x ~= nil and a.y ~= nil and nodeAllowed(a, faction) then
        local lethalWalk = lethalZonePenalty(
          a.zone_id, zoneMinLevels, travLvl, tuning)
        local pairFactor = factor
        if factorFor ~= nil then pairFactor = factorFor(a.zone_id) end
        for q = p + 1, #bucket do
          candidates = candidates + 1
          local bId = nodeIds[bucket[q]]
          local b = nodes[bId]
          if b.x ~= nil and b.y ~= nil
              and nodeAllowed(b, faction) then
            local walk = groundSeconds(a.zone_id, a.x, a.y,
              b.x, b.y, pairFactor, tuning, zoneDims, effSpeed, faction)
              + lethalWalk
            local rect = zoneDims and zoneDims[a.zone_id]
            local reverse = rect and rect.walks and groundSeconds(a.zone_id, b.x, b.y,
              a.x, a.y, pairFactor, tuning, zoneDims, effSpeed, faction) + lethalWalk
            emitWalkPair(adj, aId, a, bId, b, walk, lethalWalk, reverse)
            emitted = emitted + 2
          end
        end
      end
    end
  end
  perfAdd("walkPairCandidates", candidates)
  perfAdd("walkEdgesEmitted", emitted)
end

local function emitWalkPairs(adj, nodeIds, nodes, faction, factor,
    tuning, zoneDims, effSpeed, zoneMinLevels, travLvl, factorFor)
  if zoneIndexEnabled then
    emitWalkPairsIndexed(adj, nodeIds, nodes, faction, factor,
      tuning, zoneDims, effSpeed, zoneMinLevels, travLvl, factorFor)
  else
    emitWalkPairsAllPairs(adj, nodeIds, nodes, faction, factor,
      tuning, zoneDims, effSpeed, zoneMinLevels, travLvl, factorFor)
  end
end

-- Test and probe surface (step D2.7): build the walk-pair
-- adjacency over a caller-supplied node set in one
-- traversal mode, so the differential suite compares the
-- two constructions' complete outputs (per-node lists,
-- order, and edge records) without reimplementing either.
-- Production code never calls this; buildAdj and
-- buildMiddleAdj dispatch through emitWalkPairs behind the
-- toggle above.
function TravelRouter.WalkAdjacencyForTest(nodes, faction, factor,
    tuning, zoneDims, effSpeed, zoneMinLevels, travLvl, useIndex)
  local nodeIds = sortedNodeIds(nodes)
  local adj = {}
  for i = 1, #nodeIds do adj[nodeIds[i]] = {} end
  if useIndex then
    emitWalkPairsIndexed(adj, nodeIds, nodes, faction, factor,
      tuning, zoneDims, effSpeed, zoneMinLevels, travLvl)
  else
    emitWalkPairsAllPairs(adj, nodeIds, nodes, faction, factor,
      tuning, zoneDims, effSpeed, zoneMinLevels, travLvl)
  end
  return adj
end

--- Compute a multi-hop route from `fromPos` ({ zoneId, x, y }) to
--- `toPos` ({ zoneId, x, y, dungeonId, label }).
-- The memoized tail solve (step D3.2b): serves a repeated
-- shortcut-tail problem from the memo, or solves and stores
-- it. The key serializes the tail's complete governing
-- inputs at exact values: the endpoints (with the
-- destination's dungeon id, and its label on the
-- materialized shape, where labels reach the legs), the
-- traveller faction, the effective ground speed, the
-- traveller level, the flight-set signature, the data
-- version and table identities, and the tuning fingerprint
-- (corrective pass 8, P8-06: content, not table identity). priceOnly is part of the key: the two shapes
-- materialize differently and never serve each other. A
-- stored false is a nil route (the dungeon delegation can
-- return nil), translated back on the way out. The guard
-- keeps the memo honest at its one call site: only a
-- snapshot that is shortcut-stripped by construction (no
-- spellbook, no cooldown capture, no hearthstone) has the
-- small read set the key covers; anything else solves
-- directly.
-- The tail flight signature (corrective pass 8, P8-05): the
-- canonical signature is the exact sorted membership
-- serialization flightSetSignature produces, never a count or
-- a hash. The per-table memo validates by exact membership
-- comparison against the stored normalized set on every
-- consult, so a same-count in-place membership swap recomputes
-- instead of serving the stale signature. Retention: the memo
-- is weak-keyed on the flightPaths table, so an entry lives
-- exactly as long as its table is reachable (snapshots are
-- minted per build and released with them); the stored value
-- is one string plus one set copy per live table.
local function tailFlightSignature(rawFlightPaths)
  if rawFlightPaths == nil then
    return flightSetSignature(normalizeFlightSet(nil))
  end
  local normalized = normalizeFlightSet(rawFlightPaths)
  local hit = tailFlightSigCache[rawFlightPaths]
  if hit ~= nil then
    local equal = true
    for k in pairs(normalized) do
      if not hit.set[k] then equal = false break end
    end
    if equal then
      for k in pairs(hit.set) do
        if not normalized[k] then equal = false break end
      end
    end
    if equal then return hit.sig end
  end
  local sig = flightSetSignature(normalized)
  tailFlightSigCache[rawFlightPaths] = { set = normalized, sig = sig }
  return sig
end

local function num17(v)
  if v == nil then return "nil" end
  return string.format("%.17g", v)
end

-- Output isolation (corrective pass 8, P8-02 and P8-03): the
-- canonical results the tail memo and the price cache store are
-- module-private. Every return across the module boundary is a
-- caller-owned copy: route legs are flat scalar records, so a
-- per-leg shallow copy plus a shallow route copy establishes
-- isolation; effects entries are flat, so the same shape serves
-- them. Copying an outer table while sharing nested tables
-- would not establish isolation and is not done anywhere here.
local function copyRoute(route)
  if type(route) ~= "table" then return route end
  local out = {}
  for k, v in pairs(route) do out[k] = v end
  if type(route.legs) == "table" then
    local legs = {}
    for i = 1, #route.legs do
      local leg = route.legs[i]
      if type(leg) == "table" then
        local c = {}
        for k, v in pairs(leg) do c[k] = v end
        legs[i] = c
      else
        legs[i] = leg
      end
    end
    out.legs = legs
    if route.activeLeg ~= nil then
      local idx = route.activeLegIndex
      if idx == nil or legs[idx] == nil
          or not rawequal(route.legs[idx], route.activeLeg) then
        idx = nil
        for i = 1, #route.legs do
          if rawequal(route.legs[i], route.activeLeg) then
            idx = i break
          end
        end
      end
      if idx ~= nil then out.activeLeg = legs[idx] end
    end
  end
  return out
end

local function copyEffects(effects)
  if type(effects) ~= "table" then return effects end
  local out = {}
  for i = 1, #effects do
    local e = effects[i]
    if type(e) == "table" then
      local c = {}
      for k, v in pairs(e) do c[k] = v end
      out[i] = c
    else
      out[i] = e
    end
  end
  return out
end

-- Whether a priced route spends the Hearthstone: its
-- method is the hearth (the compact price-only shape the
-- dungeon exit returns carries no legs), or one of its
-- legs is the hearth cast. SolveRoute's shortcut branch
-- reads this on a tail to tell a stone-using composite
-- from a stone-free one (corrective pass 9, V6-F1).
local function tailUsesHearth(route)
  if route == nil then return false end
  if route.method == "hearth" then return true end
  local legs = route.legs
  if legs ~= nil then
    for i = 1, #legs do
      if legs[i].kind == "hearth" then return true end
    end
  end
  return false
end

local function solveTailMemoized(landingPos, destPos,
    stripped, data, tuning, priceOnly)
  if not tailMemoEnabled
      or (stripped.knownSpells ~= nil and not stripped._shortcutsStripped)
      or stripped.spellCooldownSeconds ~= nil then
    return TravelRouter.SolveRoute(landingPos, destPos,
      stripped, data, tuning, priceOnly)
  end
  -- The tail may now hearth (DR3-10), so the memo key
  -- carries the hearth facts the tail price reads: bind
  -- coordinates, availability, and the read cooldown (keeping
  -- nil distinct from 0 because hearthUsable requires == 0).
  local hearthKey = "H-"
  if stripped.hearthstoneLocation ~= nil then
    local h = stripped.hearthstoneLocation
    hearthKey = "H" .. num17(h.zoneId) .. "," .. num17(h.x)
      .. "," .. num17(h.y) .. ","
      .. tostring(stripped.hearthAvailable == true) .. ","
      .. num17(stripped.hearthCooldownSeconds)
  end
  local dataVersion = ""
  if data ~= nil and data.manifest ~= nil
      and data.manifest.data_version ~= nil then
    dataVersion = tostring(data.manifest.data_version)
  elseif data ~= nil and data.dataVersion ~= nil then
    dataVersion = tostring(data.dataVersion)
  end
  local travelTbl = data ~= nil and (data.travel or data.travelGraph) or nil
  local zonesTbl = data ~= nil and data.zones or nil
  local dungeonsTbl = data ~= nil and data.dungeons or nil
  local key = num17(landingPos.zoneId) .. ","
    .. num17(landingPos.x) .. "," .. num17(landingPos.y)
    .. ">" .. num17(destPos.zoneId) .. ","
    .. num17(destPos.x) .. "," .. num17(destPos.y)
    .. "," .. tostring(destPos.dungeonId)
    .. (priceOnly and "|P"
      or ("|F|" .. tostring(destPos.label)))
    .. "|" .. tostring(travellerFaction(stripped,
      landingPos))
    .. "|" .. num17(TravelRouter.EffectiveGroundSpeed(
      stripped, tuning))
    .. "|" .. tostring(travellerLevel(stripped))
    .. "|" .. tailFlightSignature(stripped.flightPaths)
    .. "|" .. dataVersion
    .. "|" .. tostring(travelTbl)
    .. "|" .. tostring(zonesTbl)
    .. "|" .. tostring(dungeonsTbl)
    .. "|" .. (data ~= nil and data.manifest ~= nil
      and "M" or "-")
    .. "|" .. hearthKey
    .. "|" .. tuningFingerprint(tuning)
  local hit = tailMemoGet(key)
  if hit ~= nil then
    perfInc("tailMemoHits")
    local cached = hit.route
    if cached == false then return nil end
    return copyRoute(cached)
  end
  perfInc("tailMemoMisses")
  local route = TravelRouter.SolveRoute(landingPos, destPos,
    stripped, data, tuning, priceOnly)
  tailMemoPut(key, {
    route = route or false,
    travel = travelTbl,
    zones = zonesTbl,
    dungeons = dungeonsTbl,
  })
  if route == nil then return route end
  return copyRoute(route)
end

function TravelRouter.SolveRoute(fromPos, toPos, snapshot, data, tuning, priceOnly, previous)
  perfInc("solveRouteCalls")
  if fromPos == nil or toPos == nil or tuning == nil then
    return { reachable = false, reason = "missing endpoint or tuning", legs = {} }
  end
  if fromPos.zoneId == nil or fromPos.x == nil or fromPos.y == nil then
    return { reachable = false, reason = "missing origin coordinates", legs = {} }
  end

  local destPos = {
    zoneId = toPos.zoneId,
    x = toPos.x,
    y = toPos.y,
    label = toPos.label or "Destination",
    dungeonId = toPos.dungeonId,
  }
  local dungeonEntryNote = nil
  if destPos.dungeonId ~= nil and data ~= nil and data.dungeons ~= nil then
    local dmap = data.dungeons.dungeons or data.dungeons
    local dungeon = dmap[destPos.dungeonId]
    if dungeon ~= nil then
      -- The entry note and the parent-zone rewrite belong only to
      -- a destination that actually enters the instance (fix pass
      -- 24, F03): the destination zone is the dungeon's own zone
      -- (its area_id, or the numeric suffix of the dungeon id), or
      -- no zone was given at all. A destination in any other zone
      -- is a person or place outside the instance (a quest giver
      -- in a city, for example), and it keeps its own zone and
      -- coordinates untouched.
      local dungeonZone = dungeon.area_id
        or tonumber(tostring(destPos.dungeonId):match("(%d+)$"))
      local inside = destPos.zoneId == nil or destPos.zoneId == dungeonZone
        or (dungeon.instance_areas or {})[destPos.zoneId] == true
      local startsInside = fromPos.zoneId == dungeonZone
        or (dungeon.instance_areas or {})[fromPos.zoneId] == true
      if startsInside and not inside then
        if dungeon.entrances then
          local outside = { zoneId = destPos.zoneId, x = destPos.x, y = destPos.y,
            label = destPos.label }
          local route = TravelRouter.DungeonExitRoute(fromPos, outside, dungeon,
            snapshot, data, tuning, priceOnly)
          if route then return route end
          return { reachable = false,
            reason = "dungeon exit unreachable", legs = {} }
        elseif data.manifest then
          return { reachable = false,
            reason = "dungeon exit unreachable", legs = {} }
        end
      elseif inside and not startsInside and fromPos.zoneId ~= destPos.zoneId then
        if dungeon.entrances then
          local route, entrance = TravelRouter.DungeonEntranceRoute(fromPos, dungeon,
            snapshot, data, tuning, priceOnly)
          if route then
            local seconds = tuning.dungeonEntrySeconds or 0
            route.totalSeconds = route.totalSeconds + seconds
            if route.method == "ground" then route.method = "dungeon" end
            if not priceOnly then
              local dname = dungeon.name or tostring(destPos.dungeonId)
              local leg = {
                kind = "dungeon", label = "Enter " .. dname,
                fromZoneId = entrance.zoneId, fromX = entrance.x, fromY = entrance.y,
                toZoneId = dungeonZone, seconds = seconds,
              }
              route.legs[#route.legs + 1] = leg
            end
            return route
          end
          return { reachable = false,
            reason = "dungeon entrance unreachable", legs = {} }
        elseif not data.manifest and dungeon.parent_zone then
          -- Pre-entrance fixture records.
          dungeonEntryNote = "Enter " .. (dungeon.name or destPos.dungeonId)
          destPos.zoneId = dungeon.parent_zone
          destPos.x, destPos.y = destPos.x or 50, destPos.y or 50
        elseif data.manifest then
          return { reachable = false,
            reason = "dungeon entrance unreachable", legs = {} }
        end
      end
    end
  end

  if destPos.zoneId == nil or destPos.x == nil or destPos.y == nil then
    return { reachable = false, reason = "missing destination coordinates", legs = {} }
  end

  local factor = tuning.groundFactorOpen
  -- Per-zone ground factor (corrective pass 4, P4; DR3-08):
  -- legs inside a dungeon's areas price at the indoor
  -- factor, the same value the Planner applies to them.
  local dungeonAreas = dungeonAreaSet(
    data ~= nil and data.dungeons or nil)
  local factorFor = function(zoneId)
    return groundFactorFor(zoneId, dungeonAreas, tuning)
  end
  local effSpeed = TravelRouter.EffectiveGroundSpeed(snapshot, tuning)
  local zoneDims = data ~= nil and data.zones ~= nil
    and data.zones.zone_dimensions or nil
  local zoneMinLevels = data ~= nil and data.zones ~= nil
    and data.zones.zone_min_levels or nil
  local travLvl = travellerLevel(snapshot)
  -- Same-zone trips (fix pass 39, R02): the direct ground leg is
  -- only a candidate, not the answer. The shipped graph carries
  -- intra-zone flight edges (Feathermoon to Thalanaar, both zone
  -- 357: 145 s by air against 765.7 s on the ground), so the
  -- graph itinerary below is priced as well and the cheaper of
  -- the two wins, the same itinerary the directions would walk.
  -- The ground candidate is kept here and compared where the
  -- graph route is settled, in both the priceOnly return and
  -- the materialized return.
  local sameZoneGroundLeg = nil
  local faction = travellerFaction(snapshot, fromPos)
  local sameZoneGroundSecs = nil
  if fromPos.zoneId == destPos.zoneId then
    sameZoneGroundSecs = groundSeconds(fromPos.zoneId, fromPos.x,
      fromPos.y, destPos.x, destPos.y, factorFor(fromPos.zoneId),
      tuning, zoneDims, effSpeed, faction)
    sameZoneGroundLeg = {
      kind = "ground",
      fromZoneId = fromPos.zoneId,
      fromX = fromPos.x,
      fromY = fromPos.y,
      toZoneId = destPos.zoneId,
      toX = destPos.x,
      toY = destPos.y,
      seconds = sameZoneGroundSecs,
      penaltySeconds = 0,
      label = dungeonEntryNote or destPos.label,
    }
  end
  local function sameZoneGroundRoute()
    return {
      reachable = true,
      method = "ground",
      totalSeconds = sameZoneGroundSecs,
      penaltySeconds = 0,
      activeLegIndex = 1,
      activeLeg = sameZoneGroundLeg,
      legs = { sameZoneGroundLeg },
      summary = sameZoneGroundLeg.label,
    }
  end

  local travel = (data and (data.travel or data.travelGraph)) or {}
  local nodes = travel.nodes or {}
  local edges = travel.edges or {}
  local transitReverse = transitReverseRides(travel, edges, tuning)
  local flightPaths = normalizeFlightSet(snapshot and snapshot.flightPaths)
  local nodeIds
  local function allNodeIds()
    if not nodeIds then nodeIds = sortedNodeIds(nodes) end
    return nodeIds
  end
  local START = "__START__"
  local DEST = "__DEST__"

  -- Hearth availability, plan 2.7: available and off cooldown, with a
  -- known bind point. Whether the stone is USED is the hearth
  -- gate's decision below, and the gate compares against the best
  -- non-hearth alternative, the same alternative the Planner's leg
  -- pricing compares against (corrective pass 4, P1; DR-R3-02).
  -- The router formerly never offered the stone when the traveller
  -- stood in the bind zone, and never on a purely same-zone trip,
  -- while the Planner priced both shapes: the two layers published
  -- different routes for identical facts, and the same-zone half
  -- of the divergence survived only because Init composed a
  -- same-zone hearth route itself when the step already said
  -- "hearth". Eligibility is availability only now; the gate
  -- decides.
  local hearthLoc = snapshot and snapshot.hearthstoneLocation
  local hearthUsable = snapshot ~= nil and snapshot.hearthAvailable == true
    and snapshot.hearthCooldownSeconds == 0
    and hearthLoc ~= nil and hearthLoc.zoneId ~= nil
    and hearthLoc.x ~= nil and hearthLoc.y ~= nil

  -- Price an exposed walk away from a landing just like the other
  -- overland approaches. A border crossing already paid on entry and
  -- a transfer or a hand-in at the landing requires no such walk.
  local exitRisk = fromPos.zoneId ~= destPos.zoneId and
    lethalZonePenalty(destPos.zoneId, zoneMinLevels, travLvl, tuning) or 0
  local landingYards = 200
  local function landingPenalty(node, walk)
    if exitRisk == 0 or walk * effSpeed <= landingYards then return 0 end
    if node.kind == "flight" or node.kind == "boat"
        or node.kind == "zeppelin" or node.kind == "portal" then
      return exitRisk
    end
    return 0
  end

  local function buildAdj(includeHearth)
    perfInc("buildAdjCalls")
    if includeHearth then perfInc("buildAdjHearthCalls") end
    local adj = {}
    adj[START] = {}
    for _, nid in ipairs(allNodeIds()) do
      local node = nodes[nid]
      if nodeAllowed(node, faction)
          and node.zone_id == fromPos.zoneId and node.x ~= nil and node.y ~= nil then
        local walk = groundSeconds(node.zone_id, fromPos.x, fromPos.y,
          node.x, node.y, factorFor(node.zone_id), tuning, zoneDims,
          effSpeed, faction)
        adj[START][#adj[START] + 1] = {
          to = nid,
          cost = walk,
          kind = "ground",
          fromPos = fromPos,
          toPos = { zoneId = node.zone_id, x = node.x, y = node.y },
          label = "Head to " .. nodeDisplayName(data, nid, node),
        }
      end
    end

    if includeHearth and hearthUsable then
      local hearthCast = tuning.hearthCastSeconds or 10
      if hearthLoc.zoneId == destPos.zoneId then
        local walk = groundSeconds(hearthLoc.zoneId, hearthLoc.x,
          hearthLoc.y, destPos.x, destPos.y, factorFor(hearthLoc.zoneId),
          tuning, zoneDims, effSpeed, faction)
        adj[START][#adj[START] + 1] = {
          to = DEST,
          cost = hearthCast + walk,
          kind = "hearth",
          fromPos = fromPos,
          toPos = destPos,
          label = "Use Hearthstone to " .. zoneDisplayName(data, hearthLoc.zoneId),
        }
      end
      for _, nid in ipairs(allNodeIds()) do
        local node = nodes[nid]
        if nodeAllowed(node, faction)
            and node.zone_id == hearthLoc.zoneId and node.x ~= nil and node.y ~= nil then
          local walk = groundSeconds(hearthLoc.zoneId, hearthLoc.x,
            hearthLoc.y, node.x, node.y, factorFor(hearthLoc.zoneId),
            tuning, zoneDims, effSpeed, faction)
          adj[START][#adj[START] + 1] = {
            to = nid,
            cost = hearthCast + walk,
            kind = "hearth",
            fromPos = fromPos,
            toPos = { zoneId = node.zone_id, x = node.x, y = node.y },
            label = "Hearth to " .. zoneDisplayName(data, hearthLoc.zoneId),
          }
        end
      end
    end

    for _, nid in ipairs(allNodeIds()) do
      adj[nid] = adj[nid] or {}
      local node = nodes[nid]
      if nodeAllowed(node, faction)
          and node.zone_id == destPos.zoneId and node.x ~= nil and node.y ~= nil then
        local walk = groundSeconds(node.zone_id, node.x, node.y,
          destPos.x, destPos.y, factorFor(node.zone_id), tuning,
          zoneDims, effSpeed, faction)
        local risk = landingPenalty(node, walk)
        adj[nid][#adj[nid] + 1] = {
          to = DEST,
          cost = walk + risk, penalty = risk,
          kind = "ground",
          fromPos = { zoneId = node.zone_id, x = node.x, y = node.y },
          toPos = destPos,
          label = dungeonEntryNote or destPos.label,
        }
      end
    end

    for i = 1, #edges do
      local edge = edges[i]
      local fn = nodes[edge.from_node_id]
      local tn = nodes[edge.to_node_id]
      if fn ~= nil and tn ~= nil
          and nodeAllowed(fn, faction) and nodeAllowed(tn, faction)
          and edgeAllowed(edge, faction) then
        local cost = directEdgeCost(edge, fn, tn, flightPaths, tuning,
          reverseRideFor(transitReverse, edge))
        if cost ~= nil and fn.x ~= nil and fn.y ~= nil and tn.x ~= nil and tn.y ~= nil then
          local penalty = 0
          if edge.kind == "zone_border" then
            penalty = lethalZonePenalty(
              tn.zone_id, zoneMinLevels, travLvl, tuning)
            cost = cost + penalty
          end
          local list = adj[edge.from_node_id]
          list[#list + 1] = {
            to = edge.to_node_id,
            cost = cost,
            penalty = penalty,
            kind = edge.kind or "transit",
            fromPos = { zoneId = fn.zone_id, x = fn.x, y = fn.y },
            toPos = { zoneId = tn.zone_id, x = tn.x, y = tn.y },
            label = edgeTitle(edge, fn, tn, data),
          }
        end
      end
    end

    -- Same-zone walk between different transit hubs (boat
    -- to flight master): the shared emitter behind the
    -- step D2.7 toggle (zone-indexed, all-pairs reference).
    emitWalkPairs(adj, allNodeIds(), nodes, faction, factor,
      tuning, zoneDims, effSpeed, zoneMinLevels, travLvl, factorFor)
    return adj
  end

  -- Full-graph search (the hearth variant's live run):
  -- extraction over START, DEST, and every node id, with
  -- termination when DEST is extracted. The kernel pair
  -- and its semantics are documented at searchRunLinear /
  -- searchRunHeap above (step D2.4); the scan key list is
  -- built only on the linear side of the toggle.
  local function runDijkstra(adj)
    perfInc("runDijkstraCalls")
    if heapSearchEnabled then
      return searchRunHeap(adj, START, DEST)
    end
    local allKeys = { START, DEST }
    for _, nid in ipairs(allNodeIds()) do allKeys[#allKeys + 1] = nid end
    return searchRunLinear(adj, START, DEST, allKeys)
  end

  local function routeUsesHearth(prev)
    local cur = DEST
    while cur ~= START do
      local step = prev[cur]
      if step == nil then return false end
      if step.edge.kind == "hearth" then return true end
      cur = step.node
    end
    return false
  end

  -- The offline all-pairs TravelPairs table path was removed in
  -- fix pass 10, Wave 1: with the cached single-source Dijkstra
  -- below, the table path was slower under partial flight-path
  -- sets and cost 6.2 MB of source (about 16 MB heap). All solves
  -- now run on the cached middle segment plus live ground ends
  -- and the live hearth variant.

  -- Node-to-node middle adjacency: exactly the node-to-node part
  -- of buildAdj (gated travel edges in edges array order, then
  -- same-zone walks in node id order), with no START or DEST
  -- wiring. Built once per cache signature.
  local function buildMiddleAdj()
    perfInc("buildMiddleAdjCalls")
    local adj = {}
    for _, nid in ipairs(allNodeIds()) do adj[nid] = {} end
    for i = 1, #edges do
      local edge = edges[i]
      local fn = nodes[edge.from_node_id]
      local tn = nodes[edge.to_node_id]
      if fn ~= nil and tn ~= nil
          and nodeAllowed(fn, faction) and nodeAllowed(tn, faction)
          and edgeAllowed(edge, faction) then
        local cost = directEdgeCost(edge, fn, tn, flightPaths, tuning,
          reverseRideFor(transitReverse, edge))
        if cost ~= nil and fn.x ~= nil and fn.y ~= nil
            and tn.x ~= nil and tn.y ~= nil then
          local penalty = 0
          if edge.kind == "zone_border" then
            penalty = lethalZonePenalty(
              tn.zone_id, zoneMinLevels, travLvl, tuning)
            cost = cost + penalty
          end
          local list = adj[edge.from_node_id]
          list[#list + 1] = {
            to = edge.to_node_id,
            cost = cost,
            penalty = penalty,
            kind = edge.kind or "transit",
            fromPos = { zoneId = fn.zone_id, x = fn.x, y = fn.y },
            toPos = { zoneId = tn.zone_id, x = tn.x, y = tn.y },
            label = edgeTitle(edge, fn, tn, data),
          }
        end
      end
    end
    emitWalkPairs(adj, allNodeIds(), nodes, faction, factor,
      tuning, zoneDims, effSpeed, zoneMinLevels, travLvl, factorFor)
    return adj
  end

  -- Single-source search over the middle adjacency,
  -- exhausting the reachable nodes. Tie parity with
  -- runDijkstra is a hard gate, and it is structural now:
  -- both callers dispatch to the same kernel pair (step
  -- D2.4), whose extraction order is the exact (distance,
  -- nodeKey) order and whose relaxation happens only on
  -- strict improvement, exactly as the pre-D2.4 scans did.
  local function runSingleSource(adj, source)
    perfInc("runSingleSourceCalls")
    if heapSearchEnabled then
      return searchRunHeap(adj, source, nil)
    end
    return searchRunLinear(adj, source, nil, allNodeIds())
  end

  -- This solve's middle-segment signature entry: the gated
  -- node-to-node adjacency (built once per signature) plus
  -- its per-zone single-source fills. Factored out of
  -- cachedMiddleRoute in step D2.5: the hearth variant's
  -- assembled adjacency reads the same entry, and the
  -- stash below lets the hearth branch reach it without a
  -- second signature computation per solve.
  local solveMiddleEntry = nil
  local function middleEntry()
    local fpKeys = {}
    for k in pairs(flightPaths) do fpKeys[#fpKeys + 1] = tostring(k) end
    table.sort(fpKeys)
    local dataVersion = ""
    if data ~= nil and data.manifest ~= nil
        and data.manifest.data_version ~= nil then
      dataVersion = tostring(data.manifest.data_version)
    elseif data ~= nil and data.dataVersion ~= nil then
      dataVersion = tostring(data.dataVersion)
    end
    local zonesTable = data ~= nil and data.zones or nil
    local dungeonsTable = data ~= nil and data.dungeons or nil
    local speedKey = string.format("%.2f", effSpeed)
    local lvlKey = (zoneMinLevels ~= nil and travLvl ~= nil)
      and tostring(travLvl) or ""
    -- The dungeons table identity is a signature component
    -- (corrective pass 4 closure): buildMiddleAdj prices its
    -- walk pairs through factorFor, which reads the dungeon
    -- area set, so the cached adjacency depends on the table
    -- exactly as it depends on the travel, zones, and tuning
    -- tables recorded beside it. The price cache generation
    -- and the shortcut tail memo already key the same
    -- identity; before the closure the middle signature did
    -- not, and a solve under a new dungeon classification
    -- could serve adjacency priced under the old one.
    local sig = dataVersion .. "|" .. tostring(faction) .. "|"
      .. speedKey .. "|" .. lvlKey .. "|"
      .. table.concat(fpKeys, ",") .. "|" .. tostring(travel)
      .. "|" .. tuningFingerprint(tuning) .. "|" .. tostring(zonesTable)
      .. "|" .. tostring(dungeonsTable)
    local sigEntry = middleCacheStore[sig]
    if sigEntry == nil then
      perfInc("middleSigBuilds")
      local byZone = {}
      for _, id in ipairs(allNodeIds()) do
        local node = nodes[id]
        if node.zone_id and nodeAllowed(node, faction) and node.x and node.y then
          local ids = byZone[node.zone_id] or {}
          ids[#ids + 1] = id
          byZone[node.zone_id] = ids
        end
      end
      sigEntry = { adj = nil, zones = {}, byZone = byZone,
        travelTable = travel, zonesTable = zonesTable,
        dungeonsTable = dungeonsTable,
        tuningTable = tuning, sig = sig }
      middleCachePut(sig, sigEntry)
    end
    if sigEntry.adj == nil then
      sigEntry.adj = buildMiddleAdj()
      if fillTrace ~= nil then
        sigEntry.adjDigest = traceAdjDigest(sigEntry.adj, allNodeIds())
        fillTrace.events[#fillTrace.events + 1] = {
          kind = "sigbuild", sig = sig,
          adjDigest = sigEntry.adjDigest,
          caller = fillTrace.caller,
        }
      end
    end
    solveMiddleEntry = sigEntry
    return sigEntry
  end

  -- Best non-hearth route through the cached middle segment, or
  -- nil when no entry-to-exit path exists. The ground segments at
  -- both ends are priced live from the exact endpoint positions,
  -- exactly as buildAdj wires START and DEST. Candidate ranking
  -- mirrors the full-graph Dijkstra: the winner exit is the one
  -- the full run would settle DEST from (smallest full distance
  -- to the exit node, ties by node key), and the total is the
  -- leg-by-leg sum in path order, the same accumulation the full
  -- run produces along its prev chain.
  local function cachedMiddleRoute()
    perfInc("middleRouteCalls")
    local sigEntry = middleEntry()
    local zone = sigEntry.zones[fromPos.zoneId]
    if zone == nil then
      perfInc("middleZoneFills")
      local tracePushes = nil
      if fillTrace ~= nil and perfStats ~= nil then
        tracePushes = perfStats.heapPushes or 0
      end
      zone = {}
      for _, nid in ipairs(sigEntry.byZone[fromPos.zoneId] or {}) do
        local d, p = runSingleSource(sigEntry.adj, nid)
        zone[nid] = { dist = d, prev = p }
      end
      sigEntry.zones[fromPos.zoneId] = zone
      if fillTrace ~= nil then
        if sigEntry.adjDigest == nil then
          sigEntry.adjDigest = traceAdjDigest(sigEntry.adj, allNodeIds())
        end
        local ids = sigEntry.byZone[fromPos.zoneId] or {}
        local trees = {}
        for i = 1, #ids do
          trees[i] = { src = ids[i],
            digest = traceTreeDigest(zone[ids[i]], allNodeIds()) }
        end
        fillTrace.events[#fillTrace.events + 1] = {
          kind = "fill", sig = sigEntry.sig, zone = fromPos.zoneId,
          adjDigest = sigEntry.adjDigest, caller = fillTrace.caller,
          trees = trees,
          heapPushes = tracePushes ~= nil and perfStats ~= nil
            and ((perfStats.heapPushes or 0) - tracePushes) or nil,
        }
      end
    end
    local entries = {}
    for _, nid in ipairs(sigEntry.byZone[fromPos.zoneId] or {}) do
      local node = nodes[nid]
      entries[#entries + 1] = { id = nid, walk = groundSeconds(
        node.zone_id, fromPos.x, fromPos.y, node.x, node.y,
        factorFor(node.zone_id), tuning, zoneDims, effSpeed, faction) }
    end
    local exits = {}
    for _, nid in ipairs(sigEntry.byZone[destPos.zoneId] or {}) do
      local node = nodes[nid]
      local walk = groundSeconds(
        node.zone_id, node.x, node.y, destPos.x, destPos.y,
        factorFor(node.zone_id), tuning, zoneDims, effSpeed, faction)
      local risk = landingPenalty(node, walk)
      exits[#exits + 1] = { id = nid, walk = walk + risk, penalty = risk }
    end
    if #entries == 0 or #exits == 0 then return nil end
    local distFull = {}
    for j = 1, #exits do
      local bestFull = nil
      for i = 1, #entries do
        local d = zone[entries[i].id].dist[exits[j].id]
        if d ~= nil then
          local full = entries[i].walk + d
          if bestFull == nil or full < bestFull then bestFull = full end
        end
      end
      distFull[exits[j].id] = bestFull
    end
    local best = nil
    for i = 1, #entries do
      for j = 1, #exits do
        local d = zone[entries[i].id].dist[exits[j].id]
        if d ~= nil then
          local total = entries[i].walk + d + exits[j].walk
          if best == nil or total < best.total
              or (total == best.total
                and (distFull[exits[j].id] < best.distFull
                  or (distFull[exits[j].id] == best.distFull
                    and exits[j].id < best.exitId))) then
            best = { total = total, distFull = distFull[exits[j].id],
              entryId = entries[i].id, exitId = exits[j].id,
              entryWalk = entries[i].walk, exitWalk = exits[j].walk,
              exitPenalty = exits[j].penalty }
          end
        end
      end
    end
    if best == nil then return nil end
    if priceOnly and not hearthUsable then
      local cur = best.exitId
      local prevMap = zone[best.entryId].prev
      local method = "ground"
      local edges = {}
      while cur ~= best.entryId do
        local step = prevMap[cur]
        if not step then return nil end
        edges[#edges + 1] = step.edge
        cur = step.node
      end
      local total = best.entryWalk
      local penalty = best.exitPenalty
      for i = #edges, 1, -1 do
        local edge = edges[i]
        total = total + edge.cost
        penalty = penalty + (edge.penalty or 0)
        -- A border crossing is ground travel for method
        -- purposes (corrective pass 4, P3; DR3-06): the
        -- internal edge kind never surfaces as a method.
        if method == "ground" and edge.kind ~= "ground"
            and edge.kind ~= "zone_border" then
          method = edge.kind
        end
      end
      return nil, total + best.exitWalk, method, penalty
    end
    local entryNode = nodes[best.entryId]
    local exitNode = nodes[best.exitId]
    local legs = {}
    legs[#legs + 1] = {
      kind = "ground",
      fromZoneId = fromPos.zoneId, fromX = fromPos.x, fromY = fromPos.y,
      toZoneId = entryNode.zone_id, toX = entryNode.x, toY = entryNode.y,
      seconds = best.entryWalk,
      penaltySeconds = 0,
      label = "Head to " .. nodeDisplayName(data, best.entryId, entryNode),
    }
    local midLegs = {}
    local midPenalty = best.exitPenalty
    local cur = best.exitId
    local prevMap = zone[best.entryId].prev
    while cur ~= best.entryId do
      local step = prevMap[cur]
      if step == nil then return nil end
      local e = step.edge
      midPenalty = midPenalty + (e.penalty or 0)
      table.insert(midLegs, 1, {
        kind = e.kind,
        fromNodeId = step.node,
        fromZoneId = e.fromPos.zoneId, fromX = e.fromPos.x,
        fromY = e.fromPos.y,
        toZoneId = e.toPos.zoneId, toX = e.toPos.x, toY = e.toPos.y,
        seconds = e.cost,
        penaltySeconds = e.penalty or 0,
        label = e.label,
      })
      cur = step.node
    end
    for i = 1, #midLegs do legs[#legs + 1] = midLegs[i] end
    legs[#legs + 1] = {
      kind = "ground",
      fromZoneId = exitNode.zone_id, fromX = exitNode.x,
      fromY = exitNode.y,
      toZoneId = destPos.zoneId, toX = destPos.x, toY = destPos.y,
      seconds = best.exitWalk,
      penaltySeconds = best.exitPenalty,
      label = dungeonEntryNote or destPos.label,
    }
    local total = 0
    for i = 1, #legs do total = total + legs[i].seconds end
    return legs, total, nil, midPenalty
  end

  -- The hearth variant's adjacency, assembled (step D2.5)
  -- from the cached middle segment instead of a second full
  -- buildAdj. The caller guarantees hearthUsable, so the
  -- hearth wiring below is buildAdj's hearth block with its
  -- gate already satisfied, and the START ground wiring is
  -- buildAdj's first block, statement for statement. The
  -- node-to-node lists are the middle adjacency's own: shared
  -- by reference where buildAdj wires no DEST edge, and
  -- copied with the DEST edge prepended where it does (its
  -- DEST wiring runs before the travel edges, so the edge
  -- leads the list). The assembled graph carries the same
  -- edge records in the same per-node order as
  -- buildAdj(true); the search, routeUsesHearth, the
  -- reconstruction, and the threshold comparison downstream
  -- cannot tell the two graphs apart, which the D2.5
  -- differential suite demonstrates over its population.
  local function buildHearthAdj(sigEntry)
    perfInc("buildHearthAdjCalls")
    local adj = {}
    adj[START] = {}
    for _, nid in ipairs(allNodeIds()) do
      local node = nodes[nid]
      if nodeAllowed(node, faction)
          and node.zone_id == fromPos.zoneId and node.x ~= nil and node.y ~= nil then
        local walk = groundSeconds(node.zone_id, fromPos.x, fromPos.y,
          node.x, node.y, factorFor(node.zone_id), tuning, zoneDims,
          effSpeed, faction)
        adj[START][#adj[START] + 1] = {
          to = nid,
          cost = walk,
          kind = "ground",
          fromPos = fromPos,
          toPos = { zoneId = node.zone_id, x = node.x, y = node.y },
          label = "Head to " .. nodeDisplayName(data, nid, node),
        }
      end
    end

    local hearthCast = tuning.hearthCastSeconds or 10
    if hearthLoc.zoneId == destPos.zoneId then
      local walk = groundSeconds(hearthLoc.zoneId, hearthLoc.x,
        hearthLoc.y, destPos.x, destPos.y, factorFor(hearthLoc.zoneId),
        tuning, zoneDims, effSpeed, faction)
      adj[START][#adj[START] + 1] = {
        to = DEST,
        cost = hearthCast + walk,
        kind = "hearth",
        fromPos = fromPos,
        toPos = destPos,
        label = "Use Hearthstone to " .. zoneDisplayName(data, hearthLoc.zoneId),
      }
    end
    for _, nid in ipairs(allNodeIds()) do
      local node = nodes[nid]
      if nodeAllowed(node, faction)
          and node.zone_id == hearthLoc.zoneId and node.x ~= nil and node.y ~= nil then
        local walk = groundSeconds(hearthLoc.zoneId, hearthLoc.x,
          hearthLoc.y, node.x, node.y, factorFor(hearthLoc.zoneId),
          tuning, zoneDims, effSpeed, faction)
        adj[START][#adj[START] + 1] = {
          to = nid,
          cost = hearthCast + walk,
          kind = "hearth",
          fromPos = fromPos,
          toPos = { zoneId = node.zone_id, x = node.x, y = node.y },
          label = "Hearth to " .. zoneDisplayName(data, hearthLoc.zoneId),
        }
      end
    end

    local middle = sigEntry.adj
    for _, nid in ipairs(allNodeIds()) do
      local node = nodes[nid]
      local base = middle[nid] or {}
      if nodeAllowed(node, faction)
          and node.zone_id == destPos.zoneId and node.x ~= nil and node.y ~= nil then
        local walk = groundSeconds(node.zone_id, node.x, node.y,
          destPos.x, destPos.y, factorFor(node.zone_id), tuning,
          zoneDims, effSpeed, faction)
        local risk = landingPenalty(node, walk)
        local list = {
          {
            to = DEST,
            cost = walk + risk, penalty = risk,
            kind = "ground",
            fromPos = { zoneId = node.zone_id, x = node.x, y = node.y },
            toPos = destPos,
            label = dungeonEntryNote or destPos.label,
          },
        }
        for i = 1, #base do list[#list + 1] = base[i] end
        adj[nid] = list
      else
        adj[nid] = base
      end
    end
    return adj
  end

  -- Hearth saving threshold, plan 2.7: the hearth route is offered
  -- only when it saves at least Tuning.hearthSaveThresholdSeconds
  -- against the best non-hearth route, or when no non-hearth route
  -- exists at all (the Planner legSeconds rule). The non-hearth
  -- side comes from the cached middle segment; the hearth side
  -- stays live and uncached, priced per solve on the assembled
  -- adjacency (step D2.5; the full buildAdj graph is the
  -- toggle's reference side), and the two are compared exactly
  -- as the two full Dijkstra runs were.
  -- Class travel shortcuts (fix pass 57): evaluate eligible Mage
  -- Portals, self-Teleports, Druid Teleport: Moonglade, and Shaman
  -- Astral Recall (enforcing Duo partner eligibility via
  -- ClassShortcutsFor). Reuses cached routes from the landing point
  -- so multi-hop Portal -> Fly works with zero extra Dijkstra rebuilds.
  local shortcuts = TravelRouter.ClassShortcutsFor(snapshot)
  local bestShortcutRoute = nil
  -- A shortcut whose tail spends the Hearthstone (the tail
  -- has been hearth-capable since DR3-10) is a STONE-USING
  -- candidate, held apart from the stone-free winner
  -- (corrective pass 9, V6-F1): the hearth-saving policy
  -- decides a stone spend once, at the whole-itinerary
  -- level, so the composite enters the selection only
  -- through the same threshold gate as the direct hearth
  -- route, tested against the best stone-free alternative
  -- (the fold after the gate below). What competes for
  -- bestShortcutRoute, and what the gate's alternative
  -- reads, is the candidate's stone-free counterpart: the
  -- same tail solved under the fully stripped snapshot.
  -- The alternative is therefore stone-free by
  -- construction, the same price PriceLeg reports for the
  -- leg, and the two layers make one stone decision.
  local bestHearthShortcutRoute = nil
  if #shortcuts > 0 then
    local castSec = tuning.classTeleportCastSeconds or 10
    local stripped = withoutShortcuts(snapshot)
    local fullyStripped = withoutHearth(snapshot, true)
    -- The route record for one shortcut candidate (the
    -- cast plus its tail), in the price-only or
    -- materialized shape.
    local function shortcutRoute(sc, tail, scTotal)
      -- The cast itself is the first effect; the tail
      -- is shortcut-stripped today, so its effects are
      -- nil, but the join keeps the account complete
      -- if that ever changes (Gemini pass B round 2).
      -- The price-only shape carries the caster on the
      -- effect: round 1's bare spellId lost WHOSE
      -- cooldown the price spent.
      local scFx = fxJoin({
        { spellId = sc.spellId,
          caster = shortcutCaster(snapshot, sc), dt = 0 },
      }, tail.effects, castSec)
      if priceOnly then
        return {
          reachable = true, totalSeconds = scTotal,
          method = sc.kind, spellId = sc.spellId,
          effects = scFx,
          penaltySeconds = tail.penaltySeconds or 0,
        }
      end
      -- The leg contract (Gemini pass B): a shortcut
      -- leg names its spell and its caster, so the UI
      -- can arm the right player's cast in Pass C
      -- without re-deriving eligibility.
      local scLeg = {
        kind = sc.kind,
        spellId = sc.spellId,
        caster = shortcutCaster(snapshot, sc),
        fromZoneId = fromPos.zoneId, fromX = fromPos.x,
        fromY = fromPos.y,
        toZoneId = sc.zoneId, toX = sc.x, toY = sc.y,
        seconds = castSec,
        label = sc.label,
      }
      local scLegs = { scLeg }
      for j = 1, #(tail.legs or {}) do
        scLegs[#scLegs + 1] = tail.legs[j]
      end
      return {
        reachable = true,
        method = sc.kind,
        spellId = sc.spellId,
        effects = scFx,
        totalSeconds = scTotal,
        penaltySeconds = tail.penaltySeconds or 0,
        activeLegIndex = 1,
        activeLeg = scLeg,
        legs = scLegs,
        summary = scLeg.label,
      }
    end
    for i = 1, #shortcuts do
      local sc = shortcuts[i]
      -- A group portal cast by the partner moves this
      -- traveller only when the partner is with the
      -- traveller (Stage F feasibility, above): priced
      -- for a traveller standing somewhere else, the cast
      -- would publish an arrival nobody can execute.
      local scOk = true
      if sc.groupPortal
          and shortcutCaster(snapshot, sc) == "partner"
          and not partnerCastServesTraveller(snapshot,
            fromPos, data, tuning) then
        scOk = false
      end
      if scOk and (sc.zoneId ~= fromPos.zoneId
          or sameZoneGroundSecs == nil
          or sameZoneGroundSecs > castSec + 30) then
        local landing = { zoneId = sc.zoneId, x = sc.x,
          y = sc.y }
        local tail = solveTailMemoized(
          landing, destPos, stripped, data, tuning, priceOnly)
        if tail ~= nil and tail.reachable and tail.totalSeconds ~= nil then
          if tailUsesHearth(tail) then
            local scTotal = castSec + tail.totalSeconds
            if bestHearthShortcutRoute == nil
                or scTotal < bestHearthShortcutRoute.totalSeconds then
              bestHearthShortcutRoute = shortcutRoute(sc,
                tail, scTotal)
            end
            local freeTail = solveTailMemoized(
              landing, destPos, fullyStripped, data, tuning,
              priceOnly)
            if freeTail ~= nil and freeTail.reachable
                and freeTail.totalSeconds ~= nil then
              local freeTotal = castSec + freeTail.totalSeconds
              if bestShortcutRoute == nil
                  or freeTotal < bestShortcutRoute.totalSeconds then
                bestShortcutRoute = shortcutRoute(sc,
                  freeTail, freeTotal)
              end
            end
          else
            local scTotal = castSec + tail.totalSeconds
            if bestShortcutRoute == nil
                or scTotal < bestShortcutRoute.totalSeconds then
              bestShortcutRoute = shortcutRoute(sc, tail,
                scTotal)
            end
          end
        end
      end
    end
  end

  local cachedLegs, cachedTotal, cachedMethod, cachedPenalty =
    cachedMiddleRoute()
  if priceOnly and not hearthUsable then
    local bestP = nil
    if sameZoneGroundLeg ~= nil
        and (cachedTotal == nil or sameZoneGroundSecs <= cachedTotal) then
      bestP = { reachable = true, totalSeconds = sameZoneGroundSecs,
        method = "ground", penaltySeconds = 0 }
    elseif cachedTotal ~= nil then
      bestP = { reachable = true, totalSeconds = cachedTotal,
        method = cachedMethod, penaltySeconds = cachedPenalty or 0 }
    end
    if bestShortcutRoute ~= nil
        and (bestP == nil or bestShortcutRoute.totalSeconds < bestP.totalSeconds) then
      return bestShortcutRoute
    end
    return bestP or { reachable = false, totalSeconds = nil, method = nil }
  end
  local dist, prev = nil, nil
  local useCached = cachedLegs ~= nil
  -- The best stone-free alternative, computed in the gate
  -- block below and read again by the composite fold after
  -- it (corrective pass 9, V6-F1).
  local alternative = nil
  if hearthUsable then
    -- The threshold compares against the best non-hearth
    -- alternative (corrective pass 4, P1 (A); DR-R3-02): the
    -- graph total, the same-zone ground leg when the trip is
    -- same-zone, or the best shortcut route, whichever is
    -- cheapest. The gate formerly compared against the graph
    -- total alone and compared shortcuts only afterwards, so
    -- a stone the Planner's pricing refused (its saving
    -- against the shortcut-inclusive direct price did not
    -- clear the threshold) was spent here whenever it cleared
    -- the threshold against the graph alone: the same hearth
    -- decision computed two ways at two layers. This is a
    -- policy-selection change only; every price entering the
    -- comparison is computed exactly as before. Since
    -- V6-F1 the shortcut side of the alternative is the
    -- stone-free winner by construction: a stone-using
    -- composite no longer understates the alternative it is
    -- itself gated against.
    alternative = cachedTotal
    if sameZoneGroundLeg ~= nil
        and (alternative == nil
          or sameZoneGroundSecs < alternative) then
      alternative = sameZoneGroundSecs
    end
    if bestShortcutRoute ~= nil
        and (alternative == nil
          or bestShortcutRoute.totalSeconds < alternative) then
      alternative = bestShortcutRoute.totalSeconds
    end
    -- Increment 9.8: when a cached middle route exists and
    -- the alternative already sits within one cast of the
    -- threshold, the hearth run's outcome is decided before
    -- it starts: a hearth-using path costs at least the cast
    -- (every other segment is non-negative), so its saving
    -- against the alternative cannot reach the threshold,
    -- and the no-cached-route fallback below cannot apply
    -- either. The run is skipped; selection and tie-breaking
    -- are untouched, because this declines to compute a
    -- result the gate would discard.
    local gateHopeless = cachedTotal ~= nil
      and alternative ~= nil
      and alternative - (tuning.hearthCastSeconds or 0)
        < (tuning.hearthSaveThresholdSeconds or 0)
    if not gateHopeless then
      perfInc("hearthDijkstraRuns")
      local hDist, hPrev
      if hearthSegmentEnabled then
        hDist, hPrev = runDijkstra(buildHearthAdj(
          solveMiddleEntry or middleEntry()))
      else
        hDist, hPrev = runDijkstra(buildAdj(true))
      end
      if hDist[DEST] ~= nil and routeUsesHearth(hPrev) then
        local threshold = tuning.hearthSaveThresholdSeconds or 0
        if alternative == nil
            or alternative - hDist[DEST] >= threshold then
          dist, prev = hDist, hPrev
          useCached = false
        end
      elseif cachedTotal == nil and hDist[DEST] ~= nil then
        dist, prev = hDist, hPrev
        useCached = false
      end
    end
  end

  -- The stone-using composite's own gate (corrective pass
  -- 9, V6-F1): it enters the selection only when it saves
  -- at least the threshold against the same stone-free
  -- alternative the direct hearth route was just tested
  -- against, or when no stone-free route exists. A
  -- composite is the direct hearth route plus one cast, so
  -- when the direct route cleared its gate the composite
  -- can still win only by pricing cheaper than every
  -- selected route below, and when the direct route was
  -- refused the composite's smaller saving is refused with
  -- it: the bypass this fold closes is the selection the
  -- pre-V6-F1 code made on price alone.
  if bestHearthShortcutRoute ~= nil then
    local threshold = tuning.hearthSaveThresholdSeconds or 0
    if alternative == nil
        or alternative - bestHearthShortcutRoute.totalSeconds
          >= threshold then
      if bestShortcutRoute == nil
          or bestHearthShortcutRoute.totalSeconds
            < bestShortcutRoute.totalSeconds then
        bestShortcutRoute = bestHearthShortcutRoute
      end
    end
  end

  if not useCached and dist == nil then
    if sameZoneGroundLeg ~= nil then
      local gr = sameZoneGroundRoute()
      if bestShortcutRoute ~= nil
          and bestShortcutRoute.totalSeconds < gr.totalSeconds then
        return bestShortcutRoute
      end
      return gr
    end
    if bestShortcutRoute ~= nil then
      return bestShortcutRoute
    end
    return {
      reachable = false,
      reason = "no transit path between zones",
      legs = {},
    }
  end

  local legs = {}
  local totalSeconds = cachedTotal
  local routePenalty = cachedPenalty or 0
  if useCached then
    legs = cachedLegs
  else
    totalSeconds = dist[DEST]
    routePenalty = 0
    local cur = DEST
    while cur ~= START do
      local step = prev[cur]
      if step == nil then break end
      local e = step.edge
      routePenalty = routePenalty + (e.penalty or 0)
      table.insert(legs, 1, {
        kind = e.kind,
        fromNodeId = step.node,
        fromZoneId = e.fromPos.zoneId,
        fromX = e.fromPos.x,
        fromY = e.fromPos.y,
        toZoneId = e.toPos.zoneId,
        toX = e.toPos.x,
        toY = e.toPos.y,
        seconds = e.cost,
        penaltySeconds = e.penalty or 0,
        label = e.label,
      })
      cur = step.node
    end
  end

  -- Same-zone contest settled (fix pass 39, R02): the graph
  -- itinerary stands only when it beats the direct ground leg.
  -- During navigation, keep a direct walk to the same goal when
  -- backtracking to a newly available taxi saves only a few seconds.
  -- Fresh solves and price-only calls still return the minimum.
  local prior = previous and previous.legs and #previous.legs == 1 and previous.legs[1]
  local keepWalk = prior and prior.kind == "ground" and sameZoneGroundLeg
    and prior.toZoneId == destPos.zoneId and prior.toX == destPos.x and prior.toY == destPos.y
    and legs[1] and legs[1].kind == "ground" and legs[2] and legs[2].kind == "flight"
    and totalSeconds and sameZoneGroundSecs - totalSeconds < (tuning.turnInReturnSweepMinSavingsSeconds or 10)
    and (legs[1].toX - fromPos.x) * (destPos.x - fromPos.x)
      + (legs[1].toY - fromPos.y) * (destPos.y - fromPos.y) < 0
  if sameZoneGroundLeg ~= nil and totalSeconds ~= nil
      and (sameZoneGroundSecs <= totalSeconds or keepWalk) then
    local gr = sameZoneGroundRoute()
    if bestShortcutRoute ~= nil
        and bestShortcutRoute.totalSeconds < gr.totalSeconds then
      return bestShortcutRoute
    end
    return gr
  end

  if bestShortcutRoute ~= nil and (totalSeconds == nil
      or bestShortcutRoute.totalSeconds < totalSeconds) then
    return bestShortcutRoute
  end

  -- A border crossing is ground travel for method purposes
  -- (corrective pass 4, P3; DR3-06): the internal edge kind
  -- "zone_border" never surfaces as a published method.
  local primaryMethod = "ground"
  for i = 1, #legs do
    if legs[i].kind ~= "ground" and legs[i].kind ~= "zone_border" then
      primaryMethod = legs[i].kind
      break
    end
  end

  return {
    reachable = true,
    method = primaryMethod,
    totalSeconds = totalSeconds,
    penaltySeconds = routePenalty,
    activeLegIndex = 1,
    activeLeg = legs[1],
    legs = legs,
    summary = (legs[1] and legs[1].label) or destPos.label,
  }
end

function TravelRouter.FlightSetSignature(flightSet)
  return flightSetSignature(flightSet)
end

-- One seat's eligibility digest over the canonical shortcut
-- spell list: "-" not known, "K" known with no cooldown
-- capture (the pre-contract shape), "R" known and ready, "C"
-- known and cooling, "U" known but the captured map has no
-- entry (unknown, fails closed). The PriceLeg key must cover
-- every material pricing input (Gemini pass B): the offered
-- set alone cannot distinguish a spell that is absent because
-- it is unknown from one that is absent because it is spent,
-- and the two states price the same today but diverge the
-- moment either fact changes. Round 2 folds the usability
-- dimension in when a spellUsable map was captured: a
-- captured unusable reads "D" and overrides, and a ready
-- spell whose usability entry is missing downgrades to
-- "U". The fold applies only when the map is present, so
-- snapshots without usability capture keep the round 1 key
-- shape exactly.
local function seatCastSig(spells, cooldowns, usable)
  local ids = shortcutSpellIds()
  local chars = {}
  for i = 1, #ids do
    local id = ids[i]
    local ch
    if type(spells) ~= "table" or spells[id] ~= true then
      ch = "-"
    elseif cooldowns == nil then
      ch = "K"
    elseif cooldowns[id] == 0 then
      ch = "R"
    elseif type(cooldowns[id]) == "number" and cooldowns[id] > 0 then
      ch = "C"
    else
      ch = "U"
    end
    if usable ~= nil and ch ~= "-" then
      if usable[id] == false then
        ch = "D"
      elseif usable[id] == nil and (ch == "R" or ch == "K") then
        ch = "U"
      end
    end
    chars[i] = ch
  end
  return table.concat(chars)
end

-- Whether the offered set contains a group portal whose
-- caster resolves to the partner (corrective pass 9,
-- V5-F2): exactly the candidates SolveRoute's shortcut
-- loop gates on partnerCastServesTraveller. When no such
-- candidate is offered, the partner's position cannot
-- change any price this snapshot produces, and no
-- feasibility component belongs in a cache key.
local function partnerPortalOffered(snapshot, sc)
  if sc == nil then
    if not anyShortcutKnown(snapshot) then return false end
    sc = TravelRouter.ClassShortcutsFor(snapshot)
  end
  for i = 1, #sc do
    if sc[i].groupPortal
        and shortcutCaster(snapshot, sc[i]) == "partner" then
      return true
    end
  end
  return false
end

-- Returns the signature string and the number of shortcuts
-- offered, so PriceLeg's same-zone ground bound can test the
-- offered set without re-deriving it. The offered entries
-- carry their landing coordinates (Gemini pass B): Astral
-- Recall lands on the bind, so a same-zone rebind changes
-- the landing and must change the key, or the cache serves
-- the pre-rebind price. The third return is the
-- partnerPortalOffered flag above (V5-F2): a capability
-- fact, like the count, that PriceLeg's key must know
-- before it can decide whether the partner's position is
-- a pricing input for this snapshot at all.
local function shortcutSignature(snapshot)
  if snapshot == nil then return "", 0, false end
  perfInc("shortcutSigBuilds")
  if not anyShortcutKnown(snapshot) then
    -- The cheap constant identity (Pass D2.2): no seat knows
    -- a canonical shortcut, so the offered list is empty and
    -- every seatCastSig char is "-" (its not-known branch).
    -- The string is byte-identical to the enumerated shape
    -- for this snapshot class; only the work differs.
    perfInc("shortcutSigCheap")
    local dashes = string.rep("-", #shortcutSpellIds())
    local p = snapshot.partner
    if type(p) == "table" then
      return dashes .. "|" .. dashes, 0, false
    end
    return dashes, 0, false
  end
  perfInc("shortcutSigEnumerated")
  local sc = TravelRouter.ClassShortcutsFor(snapshot)
  local parts = {}
  for i = 1, #sc do
    parts[#parts + 1] = tostring(sc[i].spellId) .. ":"
      .. tostring(sc[i].zoneId) .. "@"
      .. tostring(sc[i].x) .. "," .. tostring(sc[i].y)
  end
  parts[#parts + 1] = seatCastSig(snapshot.knownSpells,
    snapshot.spellCooldownSeconds, snapshot.spellUsable)
  local p = snapshot.partner
  if type(p) == "table" then
    parts[#parts + 1] = seatCastSig(p.knownSpells,
      p.spellCooldownSeconds, p.spellUsable)
  end
  return table.concat(parts, "|"), #sc,
    partnerPortalOffered(snapshot, sc)
end

-- The signature PriceLeg keys on, exported for the Planner's
-- identity layer (Pass D2.2): the Planner computes it once
-- per equivalent capability state over the view snapshot it
-- is about to hand PriceLeg and attaches it as _scSig /
-- _scCount (the _fpSig precedent), so PriceLeg itself builds
-- nothing on that path. The function is the same one
-- PriceLeg falls back to for every other caller.
function TravelRouter.ShortcutSignature(snapshot)
  return shortcutSignature(snapshot)
end

--- The router's view of a data table (Gemini pass B, G04):
--- the one construction every caller shares (Planner,
--- Eligibility, TownStop, and Init's direct solves through
--- FG.Data itself). It carries the manifest and the data
--- version beside the graph tables: the manifest is the
--- router's live-data discriminator (an entrance-less dungeon
--- fails closed with it and takes the pre-entrance fixture
--- fallback without it), and the pair keys the price and
--- middle-route cache generations, so a view without them
--- maintains a second, divergent cache for the same data.
function TravelRouter.RouterData(data)
  if type(data) ~= "table" then return nil end
  return {
    travel = data.travel or data.travelGraph or {},
    travelPairs = data.travelPairs,
    zones = data.zones,
    dungeons = data.dungeons,
    manifest = data.manifest,
    dataVersion = data.dataVersion,
  }
end

--- Price one leg with the router's own reachability
--- (fix pass 9 Wave B, F04), extended in fix pass 57 with dynamic
--- ground speed and Duo-safe class travel shortcuts.
function TravelRouter.PriceLeg(fromPos, toPos, snapshot, data, tuning)
  perfInc("priceLegCalls")
  if fromPos == nil or toPos == nil or tuning == nil then
    return nil, nil
  end
  if fromPos.zoneId == nil or toPos.zoneId == nil then
    return nil, nil
  end
  if fromPos.x == nil or fromPos.y == nil
      or toPos.x == nil or toPos.y == nil then
    return nil, nil
  end
  local gen = priceCacheGeneration(
    data ~= nil and (data.travel or data.travelGraph) or nil,
    data ~= nil and data.zones or nil,
    data ~= nil and data.dungeons or nil, tuning, data)
  local faction = travellerFaction(snapshot, fromPos)
  local flightSet = (snapshot ~= nil and snapshot._flightSet)
    or normalizeFlightSet(snapshot and snapshot.flightPaths)
  local fpSig = (snapshot ~= nil and snapshot._fpSig)
    or flightSetSignature(flightSet)
  local effSpeed = TravelRouter.EffectiveGroundSpeed(snapshot, tuning)
  local spdKey = tostring(effSpeed)
  -- A caller that already holds the snapshot's capability
  -- identity (the Planner's D2.1 interval layer, Pass D2.2)
  -- attaches it as _scSig / _scCount (and _scPP, the
  -- partner-portal offered flag, since corrective pass 9
  -- V5-F2) and PriceLeg builds
  -- nothing; every other caller builds the same values
  -- here. The attached string is the identical key
  -- material: the price cache cannot tell the paths apart.
  -- An attachment without _scPP (a caller that predates
  -- the flag) derives the flag here, so the key below
  -- stays exact on that path too.
  local scSig, scCount, scPP
  if snapshot ~= nil and snapshot._scSig ~= nil then
    scSig, scCount = snapshot._scSig, snapshot._scCount or 0
    scPP = snapshot._scPP
    if scPP == nil then scPP = partnerPortalOffered(snapshot) end
    perfInc("shortcutSigAttached")
  else
    scSig, scCount, scPP = shortcutSignature(snapshot)
  end
  local zoneMinLevels = data ~= nil and data.zones ~= nil
    and data.zones.zone_min_levels or nil
  local travLvl = zoneMinLevels ~= nil and travellerLevel(snapshot) or nil
  local lvlKey = travLvl ~= nil and tostring(travLvl) or ""
  local key = tostring(faction) .. "|" .. spdKey .. "|" .. lvlKey .. "|"
    .. scSig .. "|" .. fpSig .. "|"
    .. tostring(fromPos.zoneId) .. "," .. tostring(fromPos.x) .. ","
    .. tostring(fromPos.y) .. "|" .. tostring(toPos.zoneId) .. ","
    .. tostring(toPos.x) .. "," .. tostring(toPos.y) .. "|"
    .. tostring(toPos.dungeonId)
  if scPP then
    -- Portal feasibility identity (corrective pass 9,
    -- V5-F2): a partner-cast portal is offered, so the
    -- partner's recorded position is a pricing input for
    -- this leg through partnerCastServesTraveller, and the
    -- capability identity above does not carry it. The key
    -- gains the derived feasibility bit for this call,
    -- computed from the live snapshot: served or refused.
    -- Raw coordinates stay out of the key, so movement
    -- that does not flip feasibility still hits; movement
    -- that flips it (across the zone or the together
    -- radius) cannot serve the other side's price. When
    -- no partner-cast portal is offered the bit is absent
    -- and the key is byte-identical to the pre-F2 shape.
    key = key .. "|PP"
      .. (partnerCastServesTraveller(snapshot, fromPos,
        data, tuning) and "S" or "X")
  end
  local transient = priceLegTransient(fromPos, toPos, snapshot)
  local store = transient and gen.transient or gen.static
  local hit = priceStoreGet(store, key)
  if hit ~= nil then
    perfInc("priceLegHits")
    perfInc(transient and "priceCacheTransientHits"
      or "priceCacheStaticHits")
    if hit == false then return nil, nil end
    return hit[1], hit[2], copyEffects(hit[3]), hit[4]
  end
  perfInc("priceLegMisses")
  if fromPos.zoneId == toPos.zoneId and toPos.dungeonId == nil
      and scCount == 0 then
    local dims = data ~= nil and data.zones ~= nil
      and data.zones.zone_dimensions or nil
    local ground = sameZoneGroundBound(gen, faction, flightSet,
      tostring(faction) .. "|" .. spdKey .. "|" .. fpSig,
      fromPos, toPos, tuning, dims, effSpeed)
    if ground ~= nil then
      perfInc("priceLegBoundServes")
      priceCachePut(gen, transient, key, { ground, "ground", nil, 0 })
      return ground, "ground", nil, 0
    end
  end
  local route = TravelRouter.SolveRoute(fromPos, toPos,
    withoutHearth(snapshot), data, tuning, true)
  if route == nil or not route.reachable then
    priceCachePut(gen, transient, key, false)
    return nil, nil
  end
  -- The third return is the route's resource effects: every
  -- shortcut cast the price spends, in order (Gemini pass B
  -- round 2). Round 1 returned the single opening spellId
  -- and dropped the rest; the Planner's in-horizon recast
  -- discipline now keys on the full account. The route's
  -- spellId field itself is unchanged for the leg contract.
  -- The fourth return is the route's lethality penalty
  -- component (corrective pass 4, P3; DR3-06), accounted
  -- separately from the travel seconds it rides inside.
  priceCachePut(gen, transient, key, { route.totalSeconds,
    route.method, route.effects, route.penaltySeconds or 0 })
  return route.totalSeconds, route.method, copyEffects(route.effects),
    route.penaltySeconds or 0
end

--- Multi-hop Hearth-then-Travel pricing helper for Planner.legSeconds
--- (fix pass 57): prices casting Hearthstone to snapshot.hearthstoneLocation
--- and continuing to toPos via the cached travel graph (supporting both
--- same-zone hearth and cross-zone Hearth-to-Capital -> Fly/Boat).
function TravelRouter.PriceHearthLeg(toPos, snapshot, data, tuning)
  if toPos == nil or snapshot == nil or tuning == nil then return nil end
  if snapshot.hearthAvailable ~= true or snapshot.hearthCooldownSeconds ~= 0 then
    return nil
  end
  local h = snapshot.hearthstoneLocation
  if h == nil or h.zoneId == nil or h.x == nil or h.y == nil then
    return nil
  end
  if toPos.zoneId == nil or toPos.x == nil or toPos.y == nil then
    return nil
  end
  local tail, _, tailFx, tailPenalty = TravelRouter.PriceLeg(
    { zoneId = h.zoneId, x = h.x, y = h.y },
    toPos, snapshot, data, tuning)
  if tail == nil then return nil end
  -- The second return is the tail's resource effects,
  -- shifted past the hearth cast (Gemini pass B round 2):
  -- round 1 discarded the inner PriceLeg's spend entirely,
  -- so a shortcut spent after hearthing was invisible to
  -- the caller. The hearth itself is not an effect. The
  -- third return is the tail's lethality penalty component
  -- (corrective pass 4, P3; DR3-06); the cast carries none.
  return (tuning.hearthCastSeconds or 10) + tail,
    fxShift(tailFx, tuning.hearthCastSeconds or 10),
    tailPenalty or 0
end

-- Within about 6 yards of a leg destination (fix pass 48,
-- Opus intake D7): the old test compared raw map-coordinate
-- deltas against 0.36 (a 0.6 map-unit radius) while its
-- comments claimed 6 yards. Map units are not yards: the
-- radius was 6 yards only at the fallback span, and in real
-- zones it ranged from about 3 yards (zone 1537) to about 61
-- yards (The Barrens), so a leg could advance up to 61 yards
-- early there. The distance goes through the canonical yard
-- conversion; when that helper is unavailable the raw test
-- remains as the fallback.
local function withinSixYards(zoneId, x1, y1, x2, y2)
  if FG ~= nil and FG.Distance ~= nil and FG.Distance.Yards ~= nil
      and FG.Data ~= nil and FG.Data.zones ~= nil then
    local yards = FG.Distance.Yards(zoneId, x1, y1, x2, y2,
      FG.Data.zones.zone_dimensions, FG.Tuning)
    if yards ~= nil then return yards <= 6 end
  end
  local dx = x1 - x2
  local dy = y1 - y2
  return (dx * dx + dy * dy) <= 0.36
end

--- Advance `route` against current `playerPos` and return active waypoint.
function TravelRouter.ActiveWaypoint(route, playerPos)
  if route == nil or not route.reachable or not route.legs or #route.legs == 0 then
    return nil
  end
  local idx = route.activeLegIndex or 1
  if playerPos ~= nil and playerPos.zoneId ~= nil then
    -- If player already crossed into a later leg's origin zone, advance there.
    if route.legs[idx].fromZoneId ~= playerPos.zoneId then
      for k = idx + 1, #route.legs do
        if route.legs[k].fromZoneId == playerPos.zoneId then
          idx = k
          break
        end
      end
    end
    while idx < #route.legs do
      local leg = route.legs[idx]
      local nextLeg = route.legs[idx + 1]
      if leg.kind ~= "ground" and playerPos.zoneId == leg.toZoneId
          and leg.fromZoneId ~= leg.toZoneId then
        idx = idx + 1
      elseif leg.kind ~= "ground" and leg.fromZoneId == leg.toZoneId
          and playerPos.zoneId == leg.toZoneId
          and leg.toX ~= nil and leg.toY ~= nil
          and playerPos.x ~= nil and playerPos.y ~= nil then
        -- Intra-zone non-ground leg (fix pass 39, R03): the
        -- player standing at the origin is already in the
        -- destination zone, so zone arrival alone would skip
        -- the leg before it is travelled. Mirror the ground
        -- rule below: advance only within ~6 yards of the
        -- leg destination.
        if withinSixYards(leg.toZoneId, playerPos.x, playerPos.y,
            leg.toX, leg.toY) then
          idx = idx + 1
        else
          break
        end
      elseif leg.kind == "ground" and leg.toZoneId == playerPos.zoneId
          and nextLeg ~= nil and leg.toX ~= nil and leg.toY ~= nil
          and playerPos.x ~= nil and playerPos.y ~= nil then
        if withinSixYards(leg.toZoneId, playerPos.x, playerPos.y,
            leg.toX, leg.toY) then
          idx = idx + 1
        else
          break
        end
      else
        break
      end
    end
  end
  route.activeLegIndex = idx
  route.activeLeg = route.legs[idx]
  -- The summary follows the active leg (fix pass 9, F14): the
  -- guide card prints route.summary, and BuildRoute froze it on
  -- the first leg, so the card kept naming leg 1 after the arrow
  -- advanced. Updating it here keeps every summary reader on the
  -- current leg; the arrow reads the returned waypoint, unchanged.
  route.summary = route.activeLeg.label or route.summary
  local active = route.activeLeg
  return {
    zoneId = active.toZoneId,
    x = active.toX,
    y = active.toY,
    label = active.label,
    kind = active.kind,
    legIndex = idx,
    totalLegs = #route.legs,
  }
end

-- Yard distance between two points in one zone, through the
-- canonical conversion; the raw fallback scales map units
-- the way withinSixYards' fallback does (0.6 map units read
-- as 6 yards, so one map unit reads as 10 yards).
local function yardsFrom(zoneId, x1, y1, x2, y2, tuning)
  if FG ~= nil and FG.Distance ~= nil and FG.Distance.Yards ~= nil
      and FG.Data ~= nil and FG.Data.zones ~= nil then
    local yards = FG.Distance.Yards(zoneId, x1, y1, x2, y2,
      FG.Data.zones.zone_dimensions, tuning or FG.Tuning)
    if yards ~= nil then return yards end
  end
  local dx = x1 - x2
  local dy = y1 - y2
  return math.sqrt(dx * dx + dy * dy) * 10
end

--- Structural fingerprint of a solved route (yoyo ordering
-- pass, deep review R7): per leg, in order, the transport
-- kind, the origin zone, the destination zone, and the
-- destination endpoint. Nothing about the player is in it:
-- the identity must survive ordinary movement, or every
-- re-solve would look like a new route and no leg could
-- ever be held.
function TravelRouter.RouteIdentity(route)
  if route == nil or route.legs == nil then return nil end
  local parts = {}
  for i, leg in ipairs(route.legs) do
    parts[i] = tostring(leg.kind) .. ":"
      .. tostring(leg.fromZoneId) .. ">"
      .. tostring(leg.toZoneId) .. "@"
      .. tostring(leg.toX) .. "," .. tostring(leg.toY)
  end
  return table.concat(parts, "|")
end

--- Stateful leg stability across re-solves (yoyo ordering
-- pass, deep review R7). publishDerived re-solves the route
-- on every recompute and ActiveWaypoint re-derives the leg
-- memorylessly against the six-yard entry ring, so a player
-- standing a few yards either side of the ring saw the card
-- alternate legs on every recompute. When the re-solved
-- route is structurally identical to the previously
-- published route and the fresh derivation lands BEHIND the
-- published leg, keep the published leg unless the retreat
-- is genuine: the player has left the crossed leg's
-- destination zone, or is beyond the wider exit ring
-- (Tuning legExitYards) around that destination. Advances
-- and same-leg derivations are accepted untouched, and a
-- route whose identity changed is never held.
function TravelRouter.StabilizeActiveLeg(route, prevRoute,
    playerPos, tuning)
  if route == nil or prevRoute == nil then return end
  if not route.reachable or not prevRoute.reachable then
    return
  end
  local prevIdx = prevRoute.activeLegIndex or 1
  local idx = route.activeLegIndex or 1
  if idx >= prevIdx then return end
  if TravelRouter.RouteIdentity(route)
      ~= TravelRouter.RouteIdentity(prevRoute) then
    return
  end
  local crossed = route.legs[prevIdx - 1]
  if crossed == nil or route.legs[prevIdx] == nil then return end
  local exitYards = (tuning and tuning.legExitYards) or 20
  local genuine = false
  if playerPos == nil or playerPos.zoneId == nil
      or crossed.toZoneId == nil
      or playerPos.zoneId ~= crossed.toZoneId
      or crossed.toX == nil or crossed.toY == nil
      or playerPos.x == nil or playerPos.y == nil then
    genuine = true
  else
    local yards = yardsFrom(crossed.toZoneId, playerPos.x,
      playerPos.y, crossed.toX, crossed.toY, tuning)
    if yards == nil or yards > exitYards then
      genuine = true
    end
  end
  if genuine then return end
  route.activeLegIndex = prevIdx
  route.activeLeg = route.legs[prevIdx]
  route.summary = route.activeLeg.label or route.summary
end

-- Advisory forecasts never mutate a snapshot or the committed plan.
-- Preserve the published prefix, then finish up to two independent
-- pickups in either order. Require a usable single objective and an
-- explicit hand-in. No speculative chain or unknown acquisition.
local function visitOrders(steps,data)
  local prefix, jobs, seen = {}, {}, {}
  for i=1,math.min(#steps,5) do
    local a = steps[i]
    if not a.stepKind or a.zoneDrop or a.dungeonId or not a.zoneId
        or not a.x or not a.y or a.pickupUnverified then return end
    prefix[#prefix+1]=a
    if a.questId and seen[a.questId] then return end
    if a.questId then seen[a.questId]=true end
    if a.stepKind=="Accept" and #jobs<2 then
      local q=data.quests and data.quests[a.questId]
      local o=q and #(q.objectives or {})==1 and q.objectives[1]
      if o and not q.dungeon_id and not q.exclusive_group_id and not q.is_group
          and q.giver_kind=="npc" and q.giver_x==a.x and q.giver_y==a.y
          and (q.giver_zone_id or q.zone_id)==a.zoneId and not o.source_quest_id
          and not o.dungeon_id and o.x and o.y and (o.zone_id or q.zone_id)
          and q.turnin_x and q.turnin_y and (q.turnin_zone_id or q.zone_id) then
        jobs[#jobs+1]={
          {zoneId=o.zone_id or q.zone_id,x=o.x,y=o.y},
          {zoneId=q.turnin_zone_id or q.zone_id,x=q.turnin_x,y=q.turnin_y},
        }
      end
    end
  end
  local function order(reverse)
    local path={unpack(prefix)}
    for i=1,#jobs do
      for _,stop in ipairs(jobs[reverse and #jobs-i+1 or i]) do
        local prev=path[#path]
        if prev.zoneId~=stop.zoneId or prev.x~=stop.x or prev.y~=stop.y then
          path[#path+1]=stop
        end
      end
    end
    return path
  end
  return {order(false), #jobs==2 and order(true) or nil}
end

-- Compare both resources on the same ordered stops. Advance the
-- cooldown independently after a cast and on a no-cast branch. Only
-- travel consumes time here. Unmeasured combat gives no free refresh.
local function visitPrice(path,snapshot,paths,home,delay,data,tuning)
  local cd=snapshot.hearthCooldownSeconds
  if type(cd)~="number" or not (cd>=0 and cd<math.huge)
      or (cd==0 and not snapshot.hearthAvailable) then return end
  local view={player=snapshot.player,flightPaths=paths,knownSpells=snapshot.knownSpells,
    hearthAvailable=false,hearthCooldownSeconds=3600}
  local function leg(a,b)
    if a.zoneId==b.zoneId and a.x==b.x and a.y==b.y then return 0 end
    local seconds,_,fx,risk=TravelRouter.PriceLeg(a,b,view,data,tuning)
    if seconds and not fx and (risk or 0)==0 then return seconds end
  end
  local from=snapshot.player
  local direct,tail={},{}
  for i,to in ipairs(path) do
    direct[i],tail[i]=leg(from,to),leg(home,to)
    if not direct[i] or not tail[i] then return end
    from=to
  end
  local function best(i,left)
    if i>#path then return 0 end
    local walk=direct[i]
    local cost=walk+best(i+1,math.max(0,left-walk))
    local cast=(tuning.hearthCastSeconds or 10)+tail[i]
    if left==0 and walk-cast>=(tuning.hearthSaveThresholdSeconds or 120) then
      cost=math.min(cost,cast+best(i+1,math.max(0,3600-tail[i])))
    end
    return cost
  end
  return delay+best(1,math.max(0,cd-delay))
end

local function visitSavings(snapshot,steps,data,tuning,home,alternative,paths,delay)
  if snapshot.partner or snapshot.hearthWasRead==false or not home or not home.zoneId
      or not home.x or not home.y or not alternative or #steps==0 then return end
  for _,id in ipairs(TravelRouter.ShortcutSpellIds()) do
    if snapshot.knownSpells and snapshot.knownSpells[id] then return end
  end
  local orders=visitOrders(steps,data)
  if not orders then return end
  local saved=math.huge
  for _,path in ipairs(orders) do
    local base=visitPrice(path,snapshot,snapshot.flightPaths,home,0,data,tuning)
    local candidate=visitPrice(path,snapshot,paths,alternative,delay,data,tuning)
    if not base or not candidate then return end
    saved=math.min(saved,base-candidate)
  end
  return saved
end

function TravelRouter.BindVisitSavings(snapshot,steps,bind,inn,data,tuning)
  return visitSavings(snapshot,steps,data,tuning,bind,inn,snapshot.flightPaths,0) or 0
end

function TravelRouter.FlightVisitSavings(snapshot,steps,node,data,tuning)
  local p=snapshot.player
  if snapshot.partner or not snapshot.hearthWasRead or not node or node.kind~="flight"
      or node.zone_id~=p.zoneId or not p.x or not p.y or not node.x or not node.y
      or (node.faction and node.faction~="" and node.faction~="Both" and node.faction~=p.faction)
      or #(node.requires or {})~=1 or not snapshot.flightPaths then return end
  local id=node.requires[1]
  local known=normalizeFlightSet(snapshot.flightPaths)
  if known[tonumber(id) or id] then return end
  local learned={}
  for k,v in pairs(known) do learned[k]=v end
  learned[tonumber(id) or id]=true
  -- Return to the original departure point after learning. Never
  -- credit a flight on the way to the master who teaches it.
  local there={zoneId=node.zone_id,x=node.x,y=node.y}
  local view={player=p,flightPaths=known,hearthAvailable=false,knownSpells=snapshot.knownSpells}
  local function walk(a,b)
    local time,mode,fx,risk=TravelRouter.PriceLeg(a,b,view,data,tuning)
    if mode=="ground" and not fx and (risk or 0)==0 then return time end
  end
  local out,back=walk(p,there),walk(there,p)
  if not out or not back then return end
  local h=snapshot.hearthstoneLocation
  local gain=visitSavings(snapshot,steps,data,tuning,h,h,learned,out+back)
  if gain and gain>0 then return math.floor(gain) end
end

if type(FG) == "table" then
  FG.TravelRouter = TravelRouter
end

return TravelRouter
