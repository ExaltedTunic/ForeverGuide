-- Planner: picks the committed horizon from a frontier.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- Contract: plan Sections 1.5, 2.6 Steps 1 to 5, 2.7, and Step 6 minimum
-- ordering. Requires Eligibility.lua loaded first for bridge values.
--
-- Plan(snapshot, frontier, data, tuning) returns a CommittedHorizon, or
-- nil plus a named error when the snapshot is stale or inputs are missing.
-- Cluster scoring is the R-B formula with the O-19 time discount: the
-- denominator adds each unlocked chain's time at the same hop weights as
-- its XP. Since fix pass 54 the formula is aggregated over the best
-- short horizon slice of the cluster (at most 1 + horizonMaxNextSteps
-- facts, rate ranked), not over the cluster's whole mass. stateVersion
-- is never a hash input.

local _, FG = ...
local Planner = {}

-- Pass D baseline instrumentation (default off): a probe may
-- install a counter table through SetPerfStats; the leg pricing
-- helpers then count same-zone fast-path versus router traffic,
-- router memo behaviour, and the Pass B resource-state traffic
-- (cooldown map copies and serializations, spent-map copies,
-- effects list traffic, pricing memo behaviour). With no table
-- installed (the default, and always in the client) the only
-- cost is one nil check per site and no behaviour changes:
-- counters never feed a planning decision. Plan itself takes
-- no counter locals, so its register and upvalue counts are
-- untouched; the one Plan-nested consumer (the ordering
-- polish's priceStep) reaches the counters through the Planner
-- table, which Plan already carries as an upvalue.
-- tools/perf_baseline.lua is the consumer.
local perfStats = nil
-- Forward declaration (corrective pass 8, P8-04): the D21
-- diagnostics state lives further down this file; its teardown
-- hook is installed there and invoked from SetPerfStats(nil).
local d21ClearHook = nil

function Planner.SetPerfStats(t)
  perfStats = t
  if t == nil and d21ClearHook ~= nil then d21ClearHook() end
end

function Planner.PerfStats()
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

Planner.perfInc = perfInc
Planner.perfAdd = perfAdd

-- Evaluation trace (Pass D phase 3, step D3.2, default off):
-- a measurement surface in the same discipline as the
-- counters above and the router's fill trace (step D3.1). A
-- consumer (tools/perf_baseline.lua mode d32class, the D3.2
-- suite) installs a trace table through SetEvalTrace; the
-- pricing seams then append one record per candidate
-- evaluation (approach legs through legFromPos, chains
-- through priceLegChain, direct leg pricings through
-- legSeconds), one per greedy scan with its winner, one per
-- take outcome, and one per polish step pricing, while Plan
-- maintains the trace's phase and position fields as it
-- moves from candidate construction through the pre-pass and
-- the greedy loop to the ordering polish. The records are
-- observations only: nothing in the planner reads them, no
-- planning decision consumes them, and with no table
-- installed (the default, and always in the client) each
-- hook costs one field read and a nil check. Plan's body
-- and its nested closures reach the trace through the
-- Planner table, which Plan already carries as an upvalue,
-- so the register discipline recorded in Pass B is
-- untouched; the module-level seams read the file local.
local evalTrace = nil

function Planner.SetEvalTrace(t)
  evalTrace = t
  Planner.evalTrace = t
end

function Planner.EvalTrace()
  return evalTrace
end

local function getEligibility()
  if type(FG) == "table" and FG.Eligibility ~= nil then
    return FG.Eligibility
  end
  return _G.Eligibility
end

-- Frontier reuse (Pass D phase 2, step D2.6): the canonical
-- rebuild in Plan may keep the incoming frontier when
-- Eligibility proves the original and canonical snapshots
-- equivalent on every input BuildFrontier reads. The check
-- fails closed: a missing predicate, the differential
-- toggle off, or any governing difference rebuilds exactly
-- as before.
local function frontierReusable(eligibility, original,
    canonical, data)
  if eligibility == nil
      or type(eligibility.FrontierInputsEquivalent)
        ~= "function" then
    return false
  end
  if type(eligibility.FrontierReuseEnabled) == "function"
      and not eligibility.FrontierReuseEnabled() then
    return false
  end
  return eligibility.FrontierInputsEquivalent(original,
    canonical, data) == true
end

-- The authoritative seat projection (Corrective Program
-- Pass 1; docs/fix-corrective-pass-1.md). Every consumer that
-- needs one seat's facts in the other shape builds it here:
-- Planner's canonical swap and partner pricing snapshot, and
-- Init's partner frontier. Before this pass each consumer
-- kept its own field list and the lists disagreed: the swap
-- constructions dropped professions, reputations, spell
-- cooldowns and usability (DR-R1-01, DR3-01, DR4-01, DR4-02),
-- Init's pseudo-snapshot hardcoded the partner's hearth
-- unavailable and dropped her spell maps (DR4-03), and
-- completion-history confidence existed in no reconstruction
-- at all (DR-R4-12).
--
-- Absence rules, one per field family, matching the record
-- contract PartySync maintains:
-- - set-like fields (completed quests, log, flight paths,
--   modes, intent, skips, pins, professions, reputations,
--   known spells) project as empty tables when absent;
-- - completeness and confidence flags (professionsComplete,
--   knownSpellsComplete, completedHistoryPartial) project as
--   strict booleans (== true): absent reads as not complete
--   or not partial, never as the affirmative;
-- - captured-state maps and tri-states
--   (spellCooldownSeconds, spellUsable, hearthAvailable,
--   hearthCooldownSeconds) project with nil preserved: nil
--   means the dimension was never captured, which consumers
--   distinguish from a captured empty map or a captured
--   false (TravelRouter's legacy knowledge-only rule keys on
--   exactly that distinction).
-- Leader fields (leaderName, leaderDungeonModes) are not
-- seat facts: they are duo-level resolution results, so the
-- record projection takes them as explicit parameters from
-- the caller that resolved them, and the snapshot projection
-- never invents them.
local function seatRecordFromSnapshot(snapshot, leaderName,
    leaderModes, nameOverride)
  local player = snapshot.player or {}
  return {
    name = nameOverride or player.name,
    level = player.level,
    class = player.class,
    faction = player.faction,
    race = player.race,
    zoneId = player.zoneId,
    x = player.x,
    y = player.y,
    xp = player.xp,
    xpMax = player.xpMax,
    restedXp = player.restedXp,
    completedQuests = snapshot.completedQuests or {},
    questLog = snapshot.questLog or {},
    flightPaths = snapshot.flightPaths or {},
    dungeonModes = snapshot.dungeonModes or {},
    runIntent = snapshot.runIntent or {},
    skippedStops = snapshot.skippedStops or {},
    pinnedStops = snapshot.pinnedStops or {},
    hearthAvailable = snapshot.hearthAvailable,
    hearthCooldownSeconds = snapshot.hearthCooldownSeconds,
    hearthstoneLocation = snapshot.hearthstoneLocation,
    professions = snapshot.professions or {},
    professionsComplete = snapshot.professionsComplete == true,
    reputations = snapshot.reputations or {},
    knownSpells = snapshot.knownSpells or {},
    knownSpellsComplete = snapshot.knownSpellsComplete == true,
    spellCooldownSeconds = snapshot.spellCooldownSeconds,
    spellUsable = snapshot.spellUsable,
    completedHistoryPartial =
      snapshot.completedHistoryPartial == true,
    leaderName = leaderName,
    leaderDungeonModes = leaderModes,
  }
end

-- The snapshot-shaped projection of one seat record. The
-- identity fields (level, class, faction, race) fall back to
-- fallbackPlayer when the record does not carry them, the
-- rule the canonical constructions always applied; position,
-- XP and every fact field project raw, nil included.
-- nameOverride supplies the display name a caller resolved
-- (the canonical constructions default a nameless partner to
-- "Partner"); without it the record's own name is used.
local function projectSeatSnapshot(record, fallbackPlayer,
    nameOverride)
  local fb = fallbackPlayer or {}
  return {
    player = {
      name = nameOverride or record.name,
      level = record.level or fb.level,
      class = record.class or fb.class,
      faction = record.faction or fb.faction,
      race = record.race or fb.race,
      zoneId = record.zoneId,
      x = record.x,
      y = record.y,
      xp = record.xp,
      xpMax = record.xpMax,
      restedXp = record.restedXp,
    },
    completedQuests = record.completedQuests or {},
    questLog = record.questLog or {},
    flightPaths = record.flightPaths or {},
    dungeonModes = record.dungeonModes or {},
    runIntent = record.runIntent or {},
    skippedStops = record.skippedStops or {},
    pinnedStops = record.pinnedStops or {},
    hearthAvailable = record.hearthAvailable,
    hearthCooldownSeconds = record.hearthCooldownSeconds,
    hearthstoneLocation = record.hearthstoneLocation,
    professions = record.professions or {},
    professionsComplete = record.professionsComplete == true,
    reputations = record.reputations or {},
    knownSpells = record.knownSpells or {},
    knownSpellsComplete = record.knownSpellsComplete == true,
    spellCooldownSeconds = record.spellCooldownSeconds,
    spellUsable = record.spellUsable,
    completedHistoryPartial =
      record.completedHistoryPartial == true,
  }
end

Planner.SeatRecordFromSnapshot = seatRecordFromSnapshot
Planner.ProjectSeat = projectSeatSnapshot

local edgeIndexCache = setmetatable({}, { __mode = "k" })

-- Branch and bound hub pick (live recompute optimization pass,
-- Wave 3 lever 3, Part B). Enabled by default; the differential
-- test toggles it to prove the optimized and exact planners emit
-- identical horizons. The stats count clusters whose exact score
-- was skipped by an admissible bound during a hub pick, and
-- clusters scored exactly, across all Plan calls since the last
-- reset.
local branchBoundEnabled = true
local branchBoundStats = { skipped = 0, exact = 0, boundPicks = 0 }
function Planner.SetBranchBoundEnabled(enabled)
  branchBoundEnabled = enabled and true or false
end
function Planner.BranchBoundEnabled()
  return branchBoundEnabled
end
function Planner.BranchBoundStats()
  return { skipped = branchBoundStats.skipped,
    exact = branchBoundStats.exact,
    boundPicks = branchBoundStats.boundPicks }
end
function Planner.ResetBranchBoundStats()
  branchBoundStats = { skipped = 0, exact = 0, boundPicks = 0 }
end

-- Ordering polish (fix pass 42, cluster O, item O1): after the
-- greedy horizon is built, the movable steps are reordered to the
-- cheapest travel order of the SAME selected set, priced with the
-- take() pricing model. Enabled by default; the test toggle turns
-- it off to prove the unpolished planner output is unchanged.
local orderingPolishEnabled = true
function Planner.SetOrderingPolishEnabled(enabled)
  orderingPolishEnabled = enabled and true or false
end
function Planner.OrderingPolishEnabled()
  return orderingPolishEnabled
end

local function isImmutableData(data)
  if data == nil then return false end
  if data.immutableData then return true end
  return data.manifest ~= nil and data.manifest.immutable_data == true
end

local function sortedKeys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

local function copySet(t)
  local out = {}
  if t then
    for k, v in pairs(t) do out[k] = v end
  end
  return out
end

-- JSON-decoded snapshots carry string keys ("900001") where the Core
-- expects numbers. Normalize a set table so numeric-looking keys become
-- numbers; anything else passes through unchanged.
local function numberKeys(t)
  local out = {}
  if t then
    for k, v in pairs(t) do out[tonumber(k) or k] = v end
  end
  return out
end

-- Normalized completed sets, cached per source table. numberKeys is
-- O(completed) and Plan runs it on every call, which is about 1.5 ms
-- of the roughly 2.5 ms bloated-probe average at 5,000 entries (W4-2
-- F1). The cache is weak-keyed on the snapshot's completedQuests
-- table, so an entry evaporates when its snapshot does, and it
-- returns the same normalized table for the same source table. No
-- caller mutates the normalized set (Plan only reads it), and every
-- fresh snapshot carries a fresh table, so a cached entry can never
-- serve a different completed set. String keys ("900001") and number
-- keys still match exactly as numberKeys does; the cache only skips
-- rebuilding an identical table.
local completedSetCache = setmetatable({}, { __mode = "k" })
local function cachedNumberKeys(t)
  if t == nil then return {} end
  local cached = completedSetCache[t]
  if cached ~= nil then return cached end
  local out = numberKeys(t)
  completedSetCache[t] = out
  return out
end

local VALID_DUNGEON_MODES = { Off = true, Pickup = true, Running = true }

-- Unknown dungeon mode strings are rejected with a named error instead
-- of passing eligibility and failing later at planning time. Keys are
-- visited in sorted order so the reported mode is deterministic.
local function validateModes(modes)
  if modes == nil then return nil end
  local ids = sortedKeys(modes)
  for _, dungeonId in ipairs(ids) do
    local mode = modes[dungeonId]
    if not VALID_DUNGEON_MODES[mode] then
      return "unknown dungeon mode " .. tostring(mode)
        .. " for dungeon " .. tostring(dungeonId)
    end
  end
  return nil
end

local function resolveData(data)
  local quests = data.quests or data
  local prereqs = data.prereqs or {}
  local dungeons = data.dungeons or {}
  if dungeons.dungeons then dungeons = dungeons.dungeons end
  local travel = data.travel or data.travelGraph or {}
  local manifest = data.manifest or {}
  return quests, prereqs, dungeons, travel, manifest
end

local function questField(quest, prereqs, qid, field)
  if quest[field] ~= nil then return quest[field] end
  if prereqs[field] and prereqs[field][qid] ~= nil then
    return prereqs[field][qid]
  end
  return nil
end

local flightNodesByZoneCache = setmetatable({}, { __mode = "k" })

local function flightNodesInZone(nodes, zoneId)
  if type(nodes) ~= "table" or zoneId == nil then return nil end
  local byZone = flightNodesByZoneCache[nodes]
  if byZone == nil then
    byZone = {}
    for nid, node in pairs(nodes) do
      if type(node) == "table" and node.kind == "flight"
          and node.zone_id ~= nil and node.x ~= nil and node.y ~= nil then
        local list = byZone[node.zone_id]
        if list == nil then
          list = {}
          byZone[node.zone_id] = list
        end
        list[#list + 1] = { id = nid, node = node }
      end
    end
    for _, list in pairs(byZone) do
      table.sort(list, function(a, b) return tostring(a.id) < tostring(b.id) end)
    end
    flightNodesByZoneCache[nodes] = byZone
  end
  return byZone[zoneId]
end

local function hasCombatObjective(quest)
  local objectives = quest and quest.objectives
  if objectives == nil then return false end
  for i = 1, #objectives do
    local kind = objectives[i].kind
    if kind == "kill" or kind == "collect" then
      return true
    end
  end
  return false
end

-- Scaled combat/pickup safety window (fix pass 57): never above +3
-- unpinned. Each member uses +2 at levels 1-4 and +3 from level 5.
local function combatWindowFor(level, hasPartner, tuning)
  local Elig = getEligibility()
  if Elig ~= nil and type(Elig.CombatWindowFor) == "function" then
    return Elig.CombatWindowFor(level, hasPartner, tuning)
  end
  local lowCutoff = (tuning and tuning.combatWindowLowCutoff) or 4
  local lowMax = (tuning and tuning.combatWindowLowMax) or 2
  local highMax = (tuning and tuning.combatWindowMax) or 3
  local lvl = level or 1
  return (lvl <= lowCutoff) and lowMax or highMax
end

-- Level window for one member (fix pass 57, superseding fix pass 9 +5):
-- a combat-bearing quest passes when its quest_level is within the
-- scaled safety window above that member's level, or when already in log.
local function windowPassesFor(quest, memberLevel, inLog, hasPartner, tuning)
  if inLog then return true end
  if not hasCombatObjective(quest) then return true end
  local cap = combatWindowFor(memberLevel, hasPartner, tuning)
  return (quest.quest_level or quest.level or 1)
    <= (memberLevel or 1) + cap
end

-- Orange-quest combat completion-time multiplier (fix pass 57): makes
-- green/yellow quests naturally out-rate +2/+3 orange camps until ding.
local function combatDifficultyMultiplier(quest, effLevel, hasPartner, tuning)
  if not hasCombatObjective(quest) then return 1.0 end
  local qLevel = quest.quest_level or quest.level or 1
  local gap = qLevel - (effLevel or 1)
  if gap < 2 then return 1.0 end
  local mults = hasPartner
    and (tuning and tuning.duoCombatDifficultyMultipliers)
    or (tuning and tuning.combatDifficultyMultipliers)
  if type(mults) ~= "table" then return 1.0 end
  return mults[gap] or mults[3] or 1.0
end

-- Curated core class milestone quests (fix pass 57): Warlock demons
-- and mount, Hunter Tame Beast, Shaman totems, Druid forms, Warrior
-- stances and Whirlwind, Paladin Redemption/mount, Rogue poisons.
-- Checked only on class-restricted quests so generic quests never match.
local CLASS_MILESTONE_IDS = {
  [30] = true, [63] = true, [96] = true, [100] = true, [220] = true,
  [272] = true, [1103] = true, [1470] = true, [1471] = true, [1472] = true,
  [1473] = true, [1474] = true, [1478] = true, [1485] = true, [1499] = true,
  [1501] = true, [1504] = true, [1505] = true, [1506] = true, [1507] = true,
  [1512] = true, [1513] = true, [1516] = true, [1517] = true, [1518] = true,
  [1519] = true, [1520] = true, [1521] = true, [1522] = true, [1523] = true,
  [1524] = true, [1525] = true, [1526] = true, [1527] = true, [1528] = true,
  [1529] = true, [1530] = true, [1531] = true, [1532] = true, [1534] = true,
  [1535] = true, [1536] = true, [1598] = true, [1639] = true, [1640] = true,
  [1641] = true, [1642] = true, [1643] = true, [1644] = true, [1645] = true,
  [1646] = true, [1647] = true, [1648] = true, [1665] = true, [1683] = true,
  [1684] = true, [1685] = true, [1688] = true, [1689] = true, [1698] = true,
  [1712] = true, [1713] = true, [1716] = true, [1717] = true, [1718] = true,
  [1738] = true, [1739] = true, [1758] = true, [1778] = true, [1779] = true,
  [1780] = true, [1781] = true, [1783] = true, [1784] = true, [1785] = true,
  [1786] = true, [1787] = true, [1788] = true, [1795] = true, [1801] = true,
  [1802] = true, [1803] = true, [1804] = true, [1805] = true, [2359] = true,
  [2360] = true, [2478] = true, [2983] = true, [2984] = true, [2985] = true,
  [2986] = true, [2997] = true, [2998] = true, [2999] = true, [3000] = true,
  [3631] = true, [3681] = true, [4487] = true, [4488] = true, [4489] = true,
  [4490] = true, [5929] = true, [5930] = true, [5931] = true, [5932] = true,
  [6001] = true, [6002] = true, [6061] = true, [6062] = true, [6063] = true,
  [6064] = true, [6082] = true, [6083] = true, [6084] = true, [6085] = true,
  [6087] = true, [6088] = true, [6101] = true, [6102] = true,
}

local CLASS_MILESTONE_PATTERNS = {
  "Taming the Beast", "The Stolen Tome", "Piercing the Veil",
  "Vile Familiars", "Surena Caledon", "The Binding",
  "Creature of the Void", "Call of Earth", "Call of Fire",
  "Call of Water", "Call of Air", "Body and Heart",
  "Great Bear Spirit", "Trial of the Sea Lion", "Tome of Divinity",
  "Klaven's Tower", "Mission: Possible", "Veteran Uzzek",
  "The Islander", "Bartleby", "Vorlus Vilehoof", "Elanaria",
  "Cyclonian", "Summon Felsteed", "Summon Warhorse",
}

local function isClassMilestoneQuest(qid, quest)
  if quest == nil then return false end
  if quest.class_id == nil and quest.class_ids == nil then
    return false
  end
  if CLASS_MILESTONE_IDS[qid] then return true end
  local name = quest.name
  if type(name) == "string" then
    for i = 1, #CLASS_MILESTONE_PATTERNS do
      if string.find(name, CLASS_MILESTONE_PATTERNS[i], 1, true) ~= nil then
        return true
      end
    end
  end
  return false
end

-- Ground pricing, per-axis zone dimensions (fix pass 9 Wave B, F07),
-- extended with dynamic class/mount ground speed (fix pass 57).
local function groundSeconds(zoneId, x1, y1, x2, y2, factor, tuning, dims, speed)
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
  return dist * factor / (speed or tuning.groundSpeedYardsPerSecond)
end

-- A requires entry names a discovered flight path, matched against
-- snapshot.flightPaths. Entries and keys compare by number when they
-- look numeric, so JSON string keys and Lua number keys match. An
-- entry naming nothing discovered fails closed: the edge is
-- unavailable, never assumed. Checked on the edge and on both
-- endpoint nodes, for every edge kind.
-- Faction gating, mirroring TravelRouter.normalizeFaction,
-- nodeAllowed, and edgeAllowed exactly (fix pass 9 Wave B, F04):
-- node and edge faction values arrive as Alliance, Horde, or Both
-- in compiled data, or as the QuestieDB short codes A, H, or AH
-- in ingest-shaped data, normalized here to the long forms. A
-- node or edge is usable when it carries no faction restriction,
-- when it is shared (Both), or when its faction matches the
-- traveller's; an unknown traveller faction gates nothing. The
-- endpoint node test is what refuses the Orgrimmar to Grom'gol
-- zeppelin for Alliance: the edge itself carries no faction, but
-- both endpoint nodes are Horde.
local function normalizeFaction(raw)
  if raw == "A" or raw == "Alliance" then return "Alliance" end
  if raw == "H" or raw == "Horde" then return "Horde" end
  if raw == "AH" or raw == "Both" then return "Both" end
  return nil
end

local function travellerFaction(ctx)
  local snap = ctx.snapshot or {}
  local raw = nil
  if snap.player ~= nil then raw = snap.player.faction end
  if raw == nil then raw = snap.faction end
  return normalizeFaction(raw)
end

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

local function edgeRequiresMet(edge, fromNode, toNode, ctx)
  local function met(list)
    if list == nil then return true end
    for i = 1, #list do
      local want = tonumber(list[i]) or list[i]
      if not ctx.flightPaths[want] then return false end
    end
    return true
  end
  local faction = travellerFaction(ctx)
  return met(edge.requires) and met(fromNode.requires)
    and met(toNode.requires)
    and nodeAllowed(fromNode, faction) and nodeAllowed(toNode, faction)
    and edgeAllowed(edge, faction)
end

-- Flight cost under the shared model wago_geometry_v1, aligned
-- with the single definition in TravelRouter.lua flightCost (and
-- tools/compile_data.py _flight_seconds): a recorded edge
-- cost_seconds wins (the live ingest bakes it from wago TaxiPath
-- geometry at 32 yards per second); any other flight edge costs
-- the flat flightBaseSeconds per leg, the fallback for costless
-- edges. Zone-local percentage coordinates are never subtracted
-- across zones: they are not comparable, and the old formula priced
-- every flight in a narrow 60 to 102 second band regardless of the
-- real route.
local function flightSeconds(fromNode, toNode, tuning, edge)
  if edge ~= nil and edge.cost_seconds ~= nil then
    return edge.cost_seconds
  end
  return tuning.flightBaseSeconds
end

local function getTravelRouter()
  if type(FG) == "table" and FG.TravelRouter ~= nil then
    return FG.TravelRouter
  end
  return _G.TravelRouter
end

local function effectiveGroundSpeed(ctx)
  if ctx.effSpeedSnap == ctx.snapshot and ctx.effSpeed ~= nil then
    return ctx.effSpeed
  end
  local tuning = ctx.tuning
  local router = getTravelRouter()
  local speed = tuning.groundSpeedYardsPerSecond
  if router ~= nil and type(router.EffectiveGroundSpeed) == "function" then
    speed = router.EffectiveGroundSpeed(ctx.snapshot, tuning)
  end
  ctx.effSpeedSnap = ctx.snapshot
  ctx.effSpeed = speed
  return speed
end

-- Shortcut cooldown view (Gemini pass B): the cooldown facts
-- a hypothetical leg price must see. The snapshot's read map
-- is the present; the horizon's own spends move it forward:
-- a spell spent at modeled elapsed S reads as still cooling
-- until S plus its modeled cooldown, exactly the Hearthstone's
-- spent-bit discipline made time-aware (Rowan's condition:
-- a recast is priced only when the horizon's own modeled
-- elapsed time genuinely covers the cooldown). Elapsed here
-- accumulates travel seconds only, a lower bound on the real
-- elapsed time, so the rule errs toward refusing a recast the
-- real clock might have allowed, never toward pricing one it
-- would refuse. The overlay is per seat: ctx.shortcutSpentAt
-- is the active seat's spend map (enterPartnerCtx swaps it
-- with the hearth bit), ctx.partnerShortcutSpentAt the other
-- seat's, and neither seat's spends ever touch the other
-- seat's map.
local function overlaySpentCooldowns(spells, real, spentAt, elapsed,
    tuning)
  if spentAt == nil or next(spentAt) == nil then return real end
  local router = getTravelRouter()
  perfInc("cooldownMapCopies")
  local out = {}
  if type(real) == "table" then
    for k, v in pairs(real) do
      out[k] = v
      perfInc("cooldownMapCopyEntries")
    end
  elseif type(spells) == "table" then
    -- Pre-contract seat (no captured map): known spells read
    -- ready, the legacy rule, before the spends overlay them.
    for k, v in pairs(spells) do
      if v == true then
        out[k] = 0
        perfInc("cooldownMapCopyEntries")
      end
    end
  end
  for spellId, at in pairs(spentAt) do
    local cd = 3600
    if router ~= nil
        and type(router.ShortcutCooldownSeconds) == "function" then
      cd = router.ShortcutCooldownSeconds(spellId, tuning)
    end
    -- The remaining time is measured back from the spend's
    -- transition time (at + cd), the same expression that
    -- delimits the capability intervals (seatBreaks): in
    -- double precision cd - (elapsed - at) can disagree
    -- with that boundary within an ulp of it, in both
    -- directions (a spend reading still cooling at the
    -- boundary its interval has already opened, or reading
    -- expired an ulp before it), while (at + cd) - elapsed
    -- is positive exactly when elapsed < at + cd, so the
    -- overlay, the derived signature, and the interval
    -- boundaries share one transition predicate (Pass D
    -- phase 2, step D2.3 part 1).
    local remaining = (at + cd) - elapsed
    if remaining > 0 and (out[spellId] == nil
        or remaining > out[spellId]) then
      out[spellId] = remaining
    end
  end
  return out
end

-- Pricing-state identity (Pass D phase 2, step D2.1). The
-- baseline measured the defect this removes: every
-- routerLegSeconds consult built the cooldown view (map
-- copies), serialized both seats' view maps into the memo
-- key, and only then consulted the memo, so even a memo hit
-- paid the construction the memo exists to avoid (per mage
-- recompute: 1,971 view builds, 2,194 key serializations).
-- The identity layer separates the two states Rowan's design
-- names. The EXACT resource state (both seats' spend maps
-- plus the modeled elapsed time) is preserved exactly where
-- exactness is load-bearing: resource transitions and the
-- ordering polish's memoization keep keying on it, through
-- content fingerprints computed once per distinct spend map
-- (spentMapFingerprint below). The DERIVED capability state
-- (which canonical shortcut spells each seat can cast right
-- now, with landings and ownership, all snapshot-constant
-- within a Plan) is what a single leg's price actually
-- depends on: the router reads the cooldown maps only
-- through its castability predicate (an entry reads ready
-- exactly when it is zero, or when no map was captured), so
-- two exact states with the same capability signature price
-- every leg identically and may share leg-memo entries. They
-- may NOT share itinerary prices, and nothing here keys an
-- itinerary on capability: the chain and polish paths keep
-- their exact-state accounting untouched.
--
-- Capability changes only at modeled readiness transitions:
-- a spent spell becomes castable again when the horizon
-- clock reaches its spend time plus its modeled cooldown,
-- and a spend (a new spend map table) changes the state
-- immediately. Between transitions the capability signature
-- is constant, so per (seat snapshot, spend map) the layer
-- records the sorted transition times once and derives each
-- interval's signature once, directly per spell, with the
-- overlay's own arithmetic. The overlay view itself is
-- built lazily, once per interval, only when a caller
-- actually prices through the router with it; a leg-memo
-- hit never builds one. Elapsed time is never quantized:
-- intervals are delimited by the true transition times, and
-- a consult at any elapsed time reads the interval that
-- contains it. Every cache lives on the Plan's ctx, so its
-- lifetime is exactly the snapshot and tuning lifetime it
-- is scoped to. The toggle exists for differential testing
-- (the branch-bound toggle is the precedent): off, the view
-- construction and memo key are the pre-D2.1 shapes.
local identityLayerEnabled = true
function Planner.SetIdentityLayerEnabled(enabled)
  identityLayerEnabled = enabled and true or false
end
function Planner.IdentityLayerEnabled()
  return identityLayerEnabled
end

-- The derived capability signature of one seat from a built
-- view: one char per canonical shortcut spell, "1" when the
-- router's castability predicate passes for that seat. This
-- mirrors TravelRouter's spellCastable exactly (known, the
-- view entry zero or no view captured, the usability entry
-- true or no usability captured); the D2.1 suite pins the
-- mirror against the overlay arithmetic over elapsed sweeps.
local function seatCapSig(spells, viewCds, usable)
  local router = getTravelRouter()
  if router == nil or type(router.ShortcutSpellIds) ~= "function" then
    return ""
  end
  local ids = router.ShortcutSpellIds()
  local chars = {}
  for i = 1, #ids do
    local id = ids[i]
    local ok = type(spells) == "table" and spells[id] == true
      and (viewCds == nil or viewCds[id] == 0)
      and (usable == nil or usable[id] == true)
    chars[i] = ok and "1" or "0"
  end
  return table.concat(chars)
end

-- The same signature evaluated directly at one modeled
-- elapsed time, without building the overlay map: per
-- canonical spell, the overlay's value arithmetic (the read
-- map's entry as the base, a spend's remaining time raising
-- it while positive) restricted to that spell, read through
-- the castability predicate. An entry absent from a captured
-- map never reads ready, before or after a spend expires;
-- with no map captured, a known spell's base reads ready.
local function seatCapSigAt(seatSnap, spentMap, elapsed, tuning)
  local spells = seatSnap.knownSpells
  local real = seatSnap.spellCooldownSeconds
  local usable = seatSnap.spellUsable
  local router = getTravelRouter()
  if router == nil or type(router.ShortcutSpellIds) ~= "function" then
    return ""
  end
  local ids = router.ShortcutSpellIds()
  local chars = {}
  for i = 1, #ids do
    local id = ids[i]
    local ok = false
    if type(spells) == "table" and spells[id] == true
        and (usable == nil or usable[id] == true) then
      local value = nil
      local hasValue = false
      if type(real) == "table" then
        if real[id] ~= nil then
          value = real[id]
          hasValue = true
        end
      else
        value = 0
        hasValue = true
      end
      if type(spentMap) == "table" and spentMap[id] ~= nil then
        local cd = 3600
        if type(router.ShortcutCooldownSeconds) == "function" then
          cd = router.ShortcutCooldownSeconds(id, tuning)
        end
        -- Measured back from the transition time, exactly
        -- as in overlaySpentCooldowns (the D2.3 part 1
        -- consistent transition predicate).
        local remaining = (spentMap[id] + cd) - elapsed
        if remaining > 0 and (not hasValue or remaining > value) then
          value = remaining
          hasValue = true
        end
      end
      ok = hasValue and value == 0
    end
    chars[i] = ok and "1" or "0"
  end
  return table.concat(chars)
end

-- The derived capability pair for a root-oriented pair of
-- spend maps at one modeled elapsed time (the polish's
-- branch states are root-oriented), as "local|partner" with
-- "-" when there is no partner seat. Used by the D2.1
-- fragmentation instrumentation and the suite.
local function capabilityPairSig(snap, spentLocal, spentPartner,
    elapsed, tuning)
  local l = ""
  if type(snap) == "table" then
    l = seatCapSigAt(snap, spentLocal, elapsed, tuning)
  end
  local p = "-"
  if type(snap) == "table" and type(snap.partner) == "table" then
    p = seatCapSigAt(snap.partner, spentPartner, elapsed, tuning)
  end
  return l .. "|" .. p
end
Planner.capabilityPairSig = capabilityPairSig

-- Fragmentation instrumentation (Pass D2.1): record one
-- exact-state key and its capability reduction per consult
-- stream; the counters report DISTINCT counts within the
-- installed stats table's lifetime, so a run can state how
-- many distinct exact resource states reduce to how many
-- distinct capability states. No-op without a stats table.
-- The seen-key sets live in a side table keyed by the stats
-- table itself: the stats table carries numbers only (its
-- consumers average and diff every value in it). Each set is
-- capped (D21_SET_CAP): the scopes the counts serve (one
-- recompute of a scenario) stay far below the cap and read
-- exactly, while a session-long scope (the movement
-- session's 300 recomputes under one stats table) saturates
-- at the cap instead of retaining every distinct key; a
-- saturated count is a floor, not an exact count.
local D21_SET_CAP = 4096
local d21SeenSets = setmetatable({}, { __mode = "k" })
-- Saturation short-circuit: once both of a stream's sets are
-- full for the current stats table, call sites stop building
-- keys for that stream (the counts are floors from then on).
-- A different stats table reopens both streams.
local d21OpenStats = nil
local d21Open = { Leg = true, Step = true }
local function d21StreamOpen(stream)
  if perfStats == nil then return false end
  if d21OpenStats ~= perfStats then return true end
  return d21Open[stream]
end
Planner.d21StreamOpen = d21StreamOpen

local function noteD21State(stream, exactKey, capKey)
  if perfStats == nil then return end
  if d21OpenStats ~= perfStats then
    d21OpenStats = perfStats
    d21Open.Leg = true
    d21Open.Step = true
  end
  local sets = d21SeenSets[perfStats]
  if sets == nil then
    sets = {}
    d21SeenSets[perfStats] = sets
  end
  local eName = "exact_" .. stream
  local eSet = sets[eName]
  if eSet == nil then
    eSet = {}
    sets[eName] = eSet
    sets[eName .. "#n"] = 0
  end
  if eSet[exactKey] == nil and sets[eName .. "#n"] < D21_SET_CAP then
    eSet[exactKey] = true
    sets[eName .. "#n"] = sets[eName .. "#n"] + 1
    perfInc("d21Exact" .. stream .. "States")
  end
  local cName = "cap_" .. stream
  local cSet = sets[cName]
  if cSet == nil then
    cSet = {}
    sets[cName] = cSet
    sets[cName .. "#n"] = 0
  end
  if cSet[capKey] == nil and sets[cName .. "#n"] < D21_SET_CAP then
    cSet[capKey] = true
    sets[cName .. "#n"] = sets[cName .. "#n"] + 1
    perfInc("d21Cap" .. stream .. "States")
  end
  if sets[eName .. "#n"] >= D21_SET_CAP then
    d21Open[stream] = false
  end
end
Planner.noteD21State = noteD21State

-- D21 teardown (corrective pass 8, P8-04; DR-R6-04): clearing
-- the perf stats must release the diagnostics state the stats
-- table owns: the seen sets AND the strong open-stats
-- reference, not only the perfStats upvalue. A teardown that
-- leaves a strong reference to the torn-down table has not
-- torn it down. Reopening afterwards counts from zero.
d21ClearHook = function()
  d21SeenSets = setmetatable({}, { __mode = "k" })
  d21OpenStats = nil
  d21Open = { Leg = true, Step = true }
end

-- Retained D21 diagnostic entries across every stats table
-- the seen store still holds (the pass 8 retention criterion:
-- zero after teardown).
function Planner.D21SeenEntryCount()
  local n = 0
  for _, sets in pairs(d21SeenSets) do
    for key, v in pairs(sets) do
      if type(key) == "string" and key:sub(-2) == "#n"
          and type(v) == "number" then
        n = n + v
      end
    end
  end
  return n
end

-- Per (seat snapshot, spend map) state for the identity
-- layer, cached on the Plan's ctx. Spend maps are immutable
-- (spentMapWith and fxApply mint fresh tables), so a spend
-- map table is its own exact-state identity for the life of
-- the Plan; the seat snapshot table keys the seat.
local NIL_SPENT_KEY = {}

local function seatStateFor(ctx, seatSnap, spentMap)
  local cache = ctx.cdSeatStates
  if cache == nil then
    cache = {}
    ctx.cdSeatStates = cache
  end
  local perSeat = cache[seatSnap]
  if perSeat == nil then
    perSeat = {}
    cache[seatSnap] = perSeat
  end
  local key = spentMap
  if key == nil then key = NIL_SPENT_KEY end
  local st = perSeat[key]
  if st == nil then
    st = { breaks = nil, intervals = {} }
    perSeat[key] = st
  end
  return st
end

-- The sorted modeled times at which this seat's capability
-- can change under this spend map: one per spend, at its
-- spend time plus its modeled cooldown. (A spend whose spell
-- cannot read ready in this horizon adds a harmless extra
-- boundary; the signature is still derived from the
-- arithmetic on each side of it.)
local function seatBreaks(ctx, st, spentMap)
  if st.breaks ~= nil then return st.breaks end
  local breaks = {}
  if type(spentMap) == "table" then
    local router = getTravelRouter()
    local seen = {}
    for spellId, at in pairs(spentMap) do
      local cd = 3600
      if router ~= nil
          and type(router.ShortcutCooldownSeconds) == "function" then
        cd = router.ShortcutCooldownSeconds(spellId, ctx.tuning)
      end
      local b = at + cd
      if b > 0 and seen[b] == nil then
        seen[b] = true
        breaks[#breaks + 1] = b
      end
    end
    table.sort(breaks)
  end
  st.breaks = breaks
  return breaks
end

-- The interval record containing a modeled elapsed time:
-- intervals are delimited by the transition times, interval
-- k covers [breaks[k], breaks[k + 1]) with breaks[0] read as
-- 0, and a transition time itself belongs to the interval it
-- opens (at the exact time, the spend's remaining reads
-- zero and the spell is castable again). The signature is
-- derived once, at the interval's opening time; the overlay
-- view is NOT built here.
local function seatInterval(ctx, st, seatSnap, spentMap, elapsed)
  local breaks = seatBreaks(ctx, st, spentMap)
  local idx = 1
  while idx <= #breaks and breaks[idx] <= elapsed do
    idx = idx + 1
  end
  local iv = st.intervals[idx]
  if iv == nil then
    local rep = 0
    if idx > 1 then rep = breaks[idx - 1] end
    iv = { rep = rep, view = nil, viewBuilt = false,
      partnerView = nil,
      cap = seatCapSigAt(seatSnap, spentMap, rep, ctx.tuning) }
    st.intervals[idx] = iv
  end
  return iv
end

-- The overlay view for an interval, built once at the
-- interval's opening time. Within the interval no spell's
-- entry changes its readable state (zero, positive, or
-- absent are exactly what the router reads, and transitions
-- are the interval boundaries), so one construction serves
-- every consult in the interval.
local function seatIntervalView(ctx, iv, seatSnap, spentMap)
  if not iv.viewBuilt then
    perfInc("cooldownViewBuilds")
    iv.view = overlaySpentCooldowns(seatSnap.knownSpells,
      seatSnap.spellCooldownSeconds, spentMap, iv.rep, ctx.tuning)
    iv.viewBuilt = true
  end
  return iv.view
end

-- The capability signatures and interval records for the
-- ctx's current shortcut state, without building any view.
local function cooldownCaps(ctx, snap)
  local elapsed = ctx.shortcutElapsed or 0
  local localState = seatStateFor(ctx, snap, ctx.shortcutSpentAt)
  local localIv = seatInterval(ctx, localState, snap,
    ctx.shortcutSpentAt, elapsed)
  local partner = snap.partner
  local pIv = nil
  local partnerCap = nil
  if type(partner) == "table" then
    local pState = seatStateFor(ctx, partner,
      ctx.partnerShortcutSpentAt)
    pIv = seatInterval(ctx, pState, partner,
      ctx.partnerShortcutSpentAt, elapsed)
    partnerCap = pIv.cap
  end
  return localIv.cap, partnerCap, localIv, pIv
end

-- The views for interval records already resolved by
-- cooldownCaps, building each seat's overlay once per
-- interval and reusing the partner snapshot copy the same
-- way.
local function materializeViews(ctx, snap, localIv, pIv)
  local viewCds = seatIntervalView(ctx, localIv, snap,
    ctx.shortcutSpentAt)
  local partner = snap.partner
  local partnerView = partner
  if type(partner) == "table" and pIv ~= nil then
    local pCds = seatIntervalView(ctx, pIv, partner,
      ctx.partnerShortcutSpentAt)
    if pCds ~= partner.spellCooldownSeconds then
      if pIv.partnerView == nil then
        local pv = {}
        for k, v in pairs(partner) do pv[k] = v end
        pv.spellCooldownSeconds = pCds
        pIv.partnerView = pv
      end
      partnerView = pIv.partnerView
    end
  end
  return viewCds, partnerView
end

local function shortcutCooldownView(ctx, snap)
  if not identityLayerEnabled then
    perfInc("cooldownViewBuilds")
    local elapsed = ctx.shortcutElapsed or 0
    local localCds = overlaySpentCooldowns(snap.knownSpells,
      snap.spellCooldownSeconds, ctx.shortcutSpentAt, elapsed,
      ctx.tuning)
    local partner = snap.partner
    local partnerView = partner
    if type(partner) == "table" then
      local pCds = overlaySpentCooldowns(partner.knownSpells,
        partner.spellCooldownSeconds, ctx.partnerShortcutSpentAt,
        elapsed, ctx.tuning)
      if pCds ~= partner.spellCooldownSeconds then
        partnerView = {}
        for k, v in pairs(partner) do partnerView[k] = v end
        partnerView.spellCooldownSeconds = pCds
      end
    end
    local partnerCap = nil
    if type(partner) == "table" then
      partnerCap = seatCapSig(partner.knownSpells,
        partnerView.spellCooldownSeconds, partner.spellUsable)
    end
    return localCds, partnerView,
      seatCapSig(snap.knownSpells, localCds, snap.spellUsable),
      partnerCap
  end
  local capLocal, capPartner, localIv, pIv = cooldownCaps(ctx, snap)
  local viewCds, partnerView = materializeViews(ctx, snap,
    localIv, pIv)
  return viewCds, partnerView, capLocal, capPartner
end
Planner.shortcutCooldownView = shortcutCooldownView

-- The snapshot a dungeon entrance or exit price must see
-- (Gemini pass B round 3): the same resource-aware view
-- routerLegSeconds builds for ordinary legs, so a dungeon
-- route prices against the horizon's hypothetical shortcut
-- spends exactly as an ordinary leg does. Round 2 proved a
-- dungeon route's spend reaches a later ordinary leg; the
-- reverse direction read the raw snapshot here, so an
-- ordinary leg's spend never reached a dungeon route and
-- the route priced through a spell the horizon had already
-- spent. With no spends outstanding the overlay returns
-- the snapshot's own maps and the snapshot passes through
-- unchanged, so dungeon pricing without hypothetical
-- spends is byte-identical to before.
local function dungeonRouteSnapshot(ctx)
  local snap = ctx.snapshot
  if type(snap) ~= "table" then return snap end
  local viewCds, viewPartner = shortcutCooldownView(ctx, snap)
  if viewCds == snap.spellCooldownSeconds
      and viewPartner == snap.partner then
    return snap
  end
  local out = {}
  for k, v in pairs(snap) do out[k] = v end
  out.spellCooldownSeconds = viewCds
  out.partner = viewPartner
  return out
end
Planner.dungeonRouteSnapshot = dungeonRouteSnapshot

-- Content key for a cooldown or spend map: the canonical
-- serialization the exact-state fingerprint caches (below)
-- and the bypassed memo key uses. Content, not table
-- identity, because equal states arrive as distinct tables.
local function cooldownMapKey(cds)
  if type(cds) ~= "table" then return "-" end
  perfInc("cooldownMapKeyBuilds")
  local ids = {}
  for k in pairs(cds) do ids[#ids + 1] = k end
  perfAdd("cooldownMapKeyEntries", #ids)
  table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
  local parts = {}
  for i = 1, #ids do
    parts[i] = tostring(ids[i]) .. "=" .. tostring(cds[ids[i]])
  end
  return table.concat(parts, ";")
end

-- The exact-state fingerprint of a spend map (Pass D2.1):
-- the cooldownMapKey serialization, computed once per
-- distinct map and cached against the map table itself.
-- Spend maps are immutable (spentMapWith and fxApply mint
-- fresh tables and nothing mutates one in place), so the
-- serialization is a pure function of the table and the
-- cache can never go stale; weak keys let dead branch states
-- be collected. Consumers that keyed on the serialization
-- per consult (the polish's priceStep memo, the equivalence
-- diagnostic's digests) now pay it once per distinct state
-- instead of once per consult, with byte-identical keys.
local spentMapFingerprints = setmetatable({}, { __mode = "k" })
local function spentMapFingerprint(map)
  if type(map) ~= "table" then return "-" end
  local fp = spentMapFingerprints[map]
  if fp == nil then
    fp = cooldownMapKey(map)
    spentMapFingerprints[map] = fp
  end
  return fp
end

-- A spent-map copy with one more spend recorded. The MOST
-- RECENT cast wins (Gemini pass B round 2): round 1 kept the
-- first spend permanently, so after a valid recast the
-- timestamp never advanced and a third cast was permitted
-- against the first cast's long-expired cooldown. A recast
-- the view permits is a real modeled cast, and the cooldown
-- restarts from it.
local function spentMapWith(base, spellId, at)
  if spellId == nil then return base end
  perfInc("spentMapCopies")
  local out = {}
  if type(base) == "table" then
    for k, v in pairs(base) do out[k] = v end
  end
  out[spellId] = at
  return out
end

-- Register discipline (Gemini pass B): Planner.Plan sits at
-- the Lua register ceiling (185 of 200 slots, 43 of 60
-- upvalues), and every new file-scope name its body or its
-- nested closures reference costs an upvalue the ceiling
-- does not have. The two helpers Plan's subtree needs, and
-- the router-data constructor below, therefore ride on the
-- Planner table, which Plan already carries as an upvalue;
-- module-level callers keep using the locals directly.
Planner.spellSpentWith = spentMapWith
Planner.spellMapKey = spentMapFingerprint

-- Resource-effects helpers (Gemini pass B round 2), on the
-- Planner table under the same register discipline. An
-- effects list carries one entry per shortcut cast a priced
-- unit consumes: { spellId, caster, dt }, caster relative
-- to the snapshot the unit was priced against ("local",
-- "partner", or "both"), dt the elapsed seconds from that
-- unit's start to the cast. fxShift moves a list into a
-- later frame; fxJoin concatenates with the second list
-- shifted; fxApply stamps a list into the two seat maps at
-- a base elapsed, translating seats when the pricing
-- snapshot's orientation is swapped relative to the maps
-- (partner-context pricing): with swapped set, an effect
-- cast by the snapshot's "local" lands on the partner map
-- and vice versa; "both" always lands on both.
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
Planner.fxShift = fxShift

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
Planner.fxJoin = fxJoin

-- The eval trace's content digest of an effects list: one
-- "spellId/caster/dt" token per cast, in itinerary order.
-- Two evaluations carry the same digest only when they spend
-- the same spells, cast by the same seats, at the same
-- modeled offsets (step D3.2 classification identity).
local function fxDigest(effects)
  if effects == nil then return "-" end
  local parts = {}
  for i = 1, #effects do
    local e = effects[i]
    parts[#parts + 1] = tostring(e.spellId) .. "/"
      .. tostring(e.caster) .. "/" .. tostring(e.dt)
  end
  return table.concat(parts, ";")
end
Planner.fxDigest = fxDigest

local function fxApply(mapLocal, mapPartner, effects,
    baseElapsed, swapped)
  if effects == nil then return mapLocal, mapPartner end
  perfInc("fxApplyCalls")
  perfAdd("fxApplyCasts", #effects)
  local l, p = mapLocal, mapPartner
  for i = 1, #effects do
    local e = effects[i]
    local at = (baseElapsed or 0) + (e.dt or 0)
    local toLocal = e.caster == "both"
      or (e.caster == "local" and not swapped)
      or (e.caster == "partner" and swapped)
    local toPartner = e.caster == "both"
      or (e.caster == "partner" and not swapped)
      or (e.caster == "local" and swapped)
    if toLocal then l = spentMapWith(l, e.spellId, at) end
    if toPartner then p = spentMapWith(p, e.spellId, at) end
  end
  return l, p
end
Planner.fxApply = fxApply

-- The router's data view for a planner ctx (Gemini pass B,
-- G04): the router's own constructor when it answers, the
-- pre-pass view shape when it does not.
local function routerDataFor(data)
  local router = getTravelRouter()
  if router ~= nil and type(router.RouterData) == "function" then
    local view = router.RouterData(data)
    if view ~= nil then return view end
  end
  return {
    travel = data.travel or data.travelGraph or {},
    travelPairs = data.travelPairs,
    zones = data.zones,
    dungeons = data.dungeons,
  }
end
Planner.routerDataFor = routerDataFor

-- The router shortcut signature for one interval pair
-- (Pass D phase 2, step D2.2): the router-boundary half of
-- the D2.1 identity layer. PriceLeg keys its price cache on
-- TravelRouter.ShortcutSignature of the view snapshot, and
-- that signature is a function of exactly the state the
-- interval pair already pins: both seats' view maps (the
-- interval records' own tables), the snapshot-constant
-- known-spell and usability maps, the faction, and the
-- hearth bind Astral Recall lands on. Within a Plan all of
-- those are fixed once the two interval records are, so the
-- signature is computed once per (local interval, partner
-- interval) pair, cached on the local interval record, and
-- attached to the view snapshot PriceLeg receives (_scSig /
-- _scCount / _scPP, the _fpSig precedent). The third value
-- says whether a partner-cast group portal is offered
-- (corrective pass 9, V5-F2); it is a capability fact, not
-- a position fact, so the pair lifetime still holds. This
-- extends the D2.1
-- layer rather than adding a second cache: the interval
-- records are its lifetime, and with the layer off no
-- signature is attached and PriceLeg builds its own exactly
-- as before. It is a pricing identity only: nothing here is
-- an observation of the live client, and the richer
-- material signature (snapshotTravelSig) is computed from
-- the raw snapshot on its own path, untouched.
local NIL_IV_KEY = {}

local function intervalRouterSig(localIv, pIv, routerSnap)
  if localIv == nil then return nil end
  local byPartner = localIv.routerSigs
  if byPartner == nil then
    byPartner = {}
    localIv.routerSigs = byPartner
  end
  local key = pIv
  if key == nil then key = NIL_IV_KEY end
  local entry = byPartner[key]
  if entry == nil then
    local router = getTravelRouter()
    if router == nil
        or type(router.ShortcutSignature) ~= "function" then
      return nil
    end
    local sig, count, pp = router.ShortcutSignature(routerSnap)
    entry = { sig, count, pp }
    byPartner[key] = entry
    perfInc("routerSigPairBuilds")
  end
  return entry[1], entry[2], entry[3]
end

-- Cross-zone leg pricing through the router (fix pass 9 Wave B,
-- F04), extended in fix pass 57 with dynamic ground speed and
-- Duo-safe class travel shortcuts.
-- Shallow copy of a resource-effects list and its flat
-- entries (corrective pass 8, P8-03 downstream boundary).
local function copyEffectsList(effects)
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

local function routerLegSeconds(ctx, from, to)
  local router = getTravelRouter()
  if router == nil or ctx.routerData == nil then return nil, nil end
  local snap = ctx.snapshot or {}
  -- The memo is consulted on identities alone (Pass D2.1):
  -- with the identity layer on, the key carries the two
  -- seats' derived capability signatures for the current
  -- interval, and the overlay views are materialized only
  -- on a miss, below. With it off, the pre-D2.1 shape: fresh
  -- views first, their full serializations in the key.
  local viewCds, viewPartner = nil, nil
  local capLocal, capPartner, localIv, pIv = nil, nil, nil, nil
  if identityLayerEnabled then
    capLocal, capPartner, localIv, pIv = cooldownCaps(ctx, snap)
  else
    viewCds, viewPartner, capLocal, capPartner =
      shortcutCooldownView(ctx, snap)
  end
  local key
  if identityLayerEnabled then
    -- The part of the key before the coordinates is constant
    -- for a given seat, its flight set and both intervals. Use
    -- the exact same string on a hit or miss.
    local prefix = localIv.legPrefix
    if not prefix or localIv.prefixPartner ~= pIv
        or localIv.prefixFlights ~= ctx.flightPaths then
      prefix = tostring(ctx.flightPaths) .. "|" .. (travellerFaction(ctx) or "") .. "|"
        .. tostring(effectiveGroundSpeed(ctx)) .. "|"
        .. tostring(snap.knownSpells) .. "|" .. tostring(snap.partner)
        .. "|" .. (capLocal or "") .. "|" .. (capPartner or "-") .. "|"
      localIv.legPrefix, localIv.prefixPartner = prefix, pIv
      localIv.prefixFlights = ctx.flightPaths
    end
    key = prefix .. tostring(from.zoneId) .. "," .. tostring(from.x) .. ","
      .. tostring(from.y) .. "|" .. tostring(to.zoneId) .. ","
      .. tostring(to.x) .. "," .. tostring(to.y)
  else
    local faction = travellerFaction(ctx) or ""
    local effSpeed = effectiveGroundSpeed(ctx)
    key = tostring(ctx.flightPaths) .. "|" .. faction .. "|"
      .. tostring(effSpeed) .. "|"
      .. tostring(snap.knownSpells) .. "|" .. tostring(snap.partner)
      .. "|" .. cooldownMapKey(viewCds) .. "|"
      .. cooldownMapKey(viewPartner ~= nil
        and viewPartner.spellCooldownSeconds or nil) .. "|"
      .. tostring(from.zoneId) .. "," .. tostring(from.x) .. ","
      .. tostring(from.y) .. "|" .. tostring(to.zoneId) .. ","
      .. tostring(to.x) .. "," .. tostring(to.y)
  end
  if d21StreamOpen("Leg") then
    noteD21State("Leg",
      spentMapFingerprint(ctx.shortcutSpentAt) .. "|"
        .. spentMapFingerprint(ctx.partnerShortcutSpentAt) .. "@"
        .. tostring(ctx.shortcutElapsed or 0),
      (capLocal or "") .. "|" .. (capPartner or "-"))
  end
  perfInc("routerLegCalls")
  local memo = ctx.legMemo
  if memo ~= nil then
    local hit = memo[key]
    if hit ~= nil then
      perfInc("routerLegMemoHits")
      if hit == false then return nil, nil end
      -- Memo boundary isolation (corrective pass 8, P8-03):
      -- the memo owns its stored effects list; every hit hands
      -- the caller its own copy, so no consumer's write can
      -- reach the canonical entry or another consumer.
      return hit[1], hit[2], copyEffectsList(hit[3]), hit[4]
    end
  end
  -- A cooldown interval belongs to one seat snapshot in this
  -- plan. Reuse its read-only pricing view while both intervals
  -- and the traveller's flight set match. Endpoints still go to
  -- PriceLeg on every miss, including portal reach checks.
  local routerSnap = localIv and localIv.legView
  if not routerSnap or localIv.legPartner ~= pIv
      or routerSnap._flightSet ~= ctx.flightPaths then
    if identityLayerEnabled then
      viewCds, viewPartner = materializeViews(ctx, snap,
        localIv, pIv)
    end
    local fpSig = nil
    if router.FlightSetSignature ~= nil and ctx.flightPaths ~= nil then
      local sigCache = ctx.fpSigCache
      if sigCache == nil then
        sigCache = {}
        ctx.fpSigCache = sigCache
      end
      fpSig = sigCache[ctx.flightPaths]
      if fpSig == nil then
        fpSig = router.FlightSetSignature(ctx.flightPaths)
        sigCache[ctx.flightPaths] = fpSig
      end
    end
    routerSnap = {
      player = snap.player,
      partner = viewPartner,
      faction = snap.faction,
      flightPaths = ctx.flightPaths,
      _flightSet = ctx.flightPaths,
      _fpSig = fpSig,
      knownSpells = snap.knownSpells,
      spellCooldownSeconds = viewCds,
      spellUsable = snap.spellUsable,
      hearthstoneLocation = snap.hearthstoneLocation,
    }
    if identityLayerEnabled then
      local scSig, scCount, scPP = intervalRouterSig(localIv,
        pIv, routerSnap)
      if scSig ~= nil then
        routerSnap._scSig = scSig
        routerSnap._scCount = scCount
        routerSnap._scPP = scPP
      end
    end
    if localIv then
      localIv.legView, localIv.legPartner = routerSnap, pIv
    end
  end
  -- Price coordinates only. Do not pass a faction fallback or
  -- ask the router to apply a dungeon entrance a second time.
  if from.faction ~= nil or from.dungeonId ~= nil then
    from = { zoneId = from.zoneId, x = from.x, y = from.y }
  end
  if to.dungeonId ~= nil or to.label ~= nil then
    to = { zoneId = to.zoneId, x = to.x, y = to.y }
  end
  local secs, method, effects, penalty = router.PriceLeg(
    from, to, routerSnap, ctx.routerData, ctx.tuning)
  if memo ~= nil then
    if secs == nil then
      memo[key] = false
    else
      memo[key] = { secs, method, copyEffectsList(effects), penalty }
    end
  end
  return secs, method, effects, penalty
end

local function insideDungeonArea(dungeon, instanceArea, zoneId)
  return dungeon ~= nil and (instanceArea == zoneId
    or (dungeon.instance_areas or {})[zoneId] == true)
end

-- Hearth spend time model (corrective pass 9, V6; DR3-11):
-- the hearth spend carries the modeled elapsed time it was
-- spent at (ctx.hearthSpentAt, and ctx.partnerHearthSpentAt
-- for the other seat), beside the boolean the branch
-- machinery threads. A spend reads as spent only while the
-- horizon's modeled clock (ctx.shortcutElapsed, the same
-- clock shortcut cooldowns recover on) is inside the
-- stone's 3,600 s cooldown; once the modeled elapsed
-- covers it, the stone is priceable again inside the same
-- horizon. A spend with no timestamp (a branch state or a
-- forced closure, which set the boolean alone) reads as
-- spent for as long as the boolean stands: recovery is
-- only ever granted on a proven timestamp, never assumed.
-- This is intra-horizon resource modeling only: it reads
-- and writes no commitment-layer state, and the horizon's
-- plannedTravelSig, Hysteresis, and price epochs are
-- untouched by it.
local HEARTH_COOLDOWN_SECONDS = 3600
local function hearthSpentNow(ctx)
  if not ctx.hearthSpent then return false end
  if ctx.hearthSpentAt ~= nil then
    return (ctx.shortcutElapsed or 0)
      < ctx.hearthSpentAt + HEARTH_COOLDOWN_SECONDS
  end
  return true
end

local function markHearthSpent(ctx)
  ctx.hearthSpent = true
  ctx.hearthSpentAt = ctx.shortcutElapsed or 0
end

-- A transit leg must reach a node and leave one. Count even
-- unusable nodes and price the ride at zero. If the two shortest
-- walks already cost the direct walk, transit cannot improve it.
-- The hearth still competes below.
-- The same endpoint occurs on many candidate legs. Cache only
-- the squared distance within this plan. Verify the zone's node
-- list and both coordinates before reuse, even on a reverse leg.
local function nearestWalkSquared(nodes, point, ctx)
  local x, y = point.x, point.y
  local cache = ctx.walkDistances
  if not cache then cache = {} ctx.walkDistances = cache end
  local hit = cache[x]
  if hit and hit[1] == nodes and hit[2] == y then return hit[3] end
  local t = ctx.tuning
  local rect = ctx.zoneDims and ctx.zoneDims[point.zoneId]
  local xs = rect and rect.x_span or t.mapUnitYards * 100
  local ys = rect and rect.y_span or t.mapUnitYards * 100
  local best = math.huge
  for i = 1, #nodes do
    local n = nodes[i]
    local nx, ny = n.x, n.y
    if not nx or not ny then return nil end
    local dx, dy = (nx - x) / 100 * xs, (ny - y) / 100 * ys
    local d = dx * dx + dy * dy
    if d < best then best = d end
  end
  -- An x collision replaces the old entry. A NaN cannot be a key.
  if hit then
    hit[1], hit[2], hit[3] = nodes, y, best
  elseif x == x then
    cache[x] = { nodes, y, best }
  end
  return best
end

local function walkWins(nodes, from, to, direct, ctx, speed)
  if not nodes or speed <= 0 then return false end
  local entry = nearestWalkSquared(nodes, from, ctx)
  local exit = nearestWalkSquared(nodes, to, ctx)
  if not entry or not exit then return false end
  local t = ctx.tuning
  -- Use the same arithmetic as groundSeconds for each walk.
  return math.sqrt(entry) * t.groundFactorOpen / speed
    + math.sqrt(exit) * t.groundFactorOpen / speed >= direct
end

local function legSecondsImpl(from, to, quest, ctx, isApproach)
  if to.zoneId == nil then return nil end
  local dungeon = quest and ctx.dungeons[quest.dungeon_id]
  local instanceArea = dungeon and (dungeon.area_id or quest.zone_id)
  local inside = insideDungeonArea(dungeon, instanceArea, to.zoneId)
  local tuning = ctx.tuning
  local effSpeed = effectiveGroundSpeed(ctx)
  local factor = tuning.groundFactorOpen
  if inside then factor = tuning.groundFactorIndoor end
  local direct = nil
  local directMethod = nil
  -- The resource effects the winning price spends (Gemini
  -- pass B round 2): the third return, tracked alongside
  -- directMethod so every reassignment of the winner clears
  -- or sets it with the method it belongs to. Effects are
  -- in this leg's own frame (dt from the leg's start) and
  -- relative to ctx.snapshot's seats.
  local directFx = nil
  -- The lethality penalty component of the winning price
  -- (corrective pass 4, P3; DR3-06), tracked alongside
  -- directFx so every reassignment of the winner sets it
  -- with the price it belongs to. It is accounting only:
  -- the combined figures every comparison reads are
  -- unchanged.
  local directPen = 0
  local entranceFailed = false
  local exitFailed = false
  if inside and from.zoneId == to.zoneId and (to.x == nil or to.y == nil) then
    return 0, "manual"
  end
  -- Zone-drop endpoints (Council Pass 5 step 3): a coordless
  -- endpoint marked with the dungeon whose area holds the dropper
  -- prices like the manual dungeon case, but with no mode gate:
  -- the quest is an outdoor quest whose item drops inside, so
  -- there is no run to arm. Entry is the entrance route plus the
  -- entry constant, a traveller already inside pays zero, and a
  -- coordless origin marked the same way prices its way out
  -- through the exit route. Unmarked coordless endpoints keep
  -- the missing data verdict below.
  local dropTo = nil
  if (to.x == nil or to.y == nil) and to.dungeonId ~= nil then
    dropTo = ctx.dungeons[to.dungeonId]
  end
  local dropFrom = nil
  if (from.x == nil or from.y == nil) and from.dungeonId ~= nil then
    dropFrom = ctx.dungeons[from.dungeonId]
  end
  if dropTo ~= nil then
    if from.zoneId == to.zoneId
        or insideDungeonArea(dropTo, dropTo.area_id, from.zoneId) then
      return 0, "manual"
    end
    local router = getTravelRouter()
    if dropTo.entrances and router
        and from.x ~= nil and from.y ~= nil then
      local priced = router.DungeonEntranceRoute(from, dropTo,
        dungeonRouteSnapshot(ctx), ctx.routerData, tuning, true)
      if priced then
        return priced.totalSeconds
          + (tuning.dungeonEntrySeconds or 0), "dungeon",
          priced.effects, priced.penaltySeconds or 0
      end
    end
    return nil, "dungeon"
  end
  if dropFrom ~= nil then
    local router = getTravelRouter()
    if dropFrom.entrances and router then
      local exitSnap = dungeonRouteSnapshot(ctx)
      if hearthSpentNow(ctx) and exitSnap.hearthAvailable then
        local closed = {}
        for k, v in pairs(exitSnap) do closed[k] = v end
        closed.hearthAvailable = false
        exitSnap = closed
      end
      local route = router.DungeonExitRoute(from, to, dropFrom,
        exitSnap, ctx.routerData, tuning, true)
      if route then
        local exitMethod = (route.method == "hearth") and "hearth"
          or "dungeon"
        return route.totalSeconds, exitMethod, route.effects,
          route.penaltySeconds or 0
      end
    end
    return nil, "dungeon-exit"
  end
  if not inside and (to.x == nil or to.y == nil) then
    return nil
  elseif from.zoneId == to.zoneId then
    if from.x == nil or from.y == nil then return nil end
    direct = groundSeconds(from.zoneId, from.x, from.y, to.x, to.y,
      factor, tuning, ctx.zoneDims, effSpeed)
    directMethod = "ground"
    if not inside then
      perfInc("legSameZoneCalls")
      local needRouter = ctx.hasNegEdge or ctx.hasClassShortcuts
        or (ctx.zoneMultiNode == nil) or ctx.zoneMultiNode[from.zoneId]
      if needRouter and ctx.walkNodes
          and walkWins(ctx.walkNodes[from.zoneId], from, to, direct, ctx, effSpeed) then
        needRouter = false
        perfInc("legSameZoneWalkBound")
      end
      if needRouter then
        perfInc("legSameZoneRouterConsults")
      else
        perfInc("legSameZoneFastPath")
      end
      if needRouter then
        local router = getTravelRouter()
        if router ~= nil and ctx.routerData ~= nil then
          local rSecs, rMethod, rFx, rPen = routerLegSeconds(ctx,
            from, to)
          if rSecs ~= nil and rSecs < direct then
            direct, directMethod, directFx = rSecs, rMethod, rFx
            directPen = rPen or 0
          end
        end
      end
    end
  elseif inside then
    local mode = (ctx.jointModes or ctx.modes)[quest.dungeon_id]
      or "Off"
    local intent = (ctx.snapshot.runIntent or {})[quest.dungeon_id]
    local entryOk = false
    if isApproach then
      entryOk = mode == "Running" or intent == true
    else
      entryOk = mode == "Running" or mode == "Pickup"
    end
    if entryOk then
      local router = getTravelRouter()
      if dungeon.entrances and router and from.x ~= nil and from.y ~= nil then
        local priced = router.DungeonEntranceRoute(from, dungeon,
          dungeonRouteSnapshot(ctx), ctx.routerData, tuning, true)
        if priced then
          direct = priced.totalSeconds + tuning.dungeonEntrySeconds
          directFx = priced.effects
          directPen = priced.penaltySeconds or 0
        else
          entranceFailed = true
        end
      elseif not dungeon.area_id then
        direct = tuning.dungeonEntrySeconds
      elseif not dungeon.entrances then
        entranceFailed = true
      end
      if direct ~= nil then directMethod = "dungeon" end
    end
  elseif insideDungeonArea(dungeon, instanceArea, from.zoneId) and dungeon.entrances
      and getTravelRouter() then
    local exitSnap = dungeonRouteSnapshot(ctx)
    if hearthSpentNow(ctx) and exitSnap.hearthAvailable then
      local closed = {}
      for k, v in pairs(exitSnap) do closed[k] = v end
      closed.hearthAvailable = false
      exitSnap = closed
    end
    local route = getTravelRouter().DungeonExitRoute(from, to, dungeon, exitSnap,
      ctx.routerData, tuning, true)
    if route then
      local exitMethod = (route.method == "hearth") and "hearth" or "dungeon"
      direct, directMethod, directFx = route.totalSeconds,
        exitMethod, route.effects
      directPen = route.penaltySeconds or 0
    else
      exitFailed = true
    end
  else
    local router = getTravelRouter()
    if router ~= nil and ctx.routerData ~= nil
        and from.x ~= nil and from.y ~= nil then
      direct, directMethod, directFx, directPen =
        routerLegSeconds(ctx, from, to)
      directPen = directPen or 0
    else
      local nodes = ctx.travel.nodes or {}
      local byFrom = ctx.edgeIndex and ctx.edgeIndex[from.zoneId]
      local pairEdges = byFrom and byFrom[to.zoneId]
      if pairEdges ~= nil then
        for i = 1, #pairEdges do
          local edge = pairEdges[i]
          local fromNode = nodes[edge.from_node_id]
          local toNode = nodes[edge.to_node_id]
          if fromNode ~= nil and toNode ~= nil
              and edgeRequiresMet(edge, fromNode, toNode, ctx) then
            local edgeCost = nil
            if edge.kind == "flight" then
              edgeCost = flightSeconds(fromNode, toNode, tuning, edge)
            elseif edge.kind == "boat" or edge.kind == "zeppelin" then
              -- Scheduled transit (corrective pass 9, V6;
              -- DR3-09): the same half-cycle expected wait
              -- the router charges in directEdgeCost, from
              -- the same modeled cycle (this ride plus the
              -- reverse edge's ride, or the ride itself when
              -- the graph carries no reverse edge), so the
              -- fallback comparison prices the boat the same
              -- way the router does.
              local ride = edge.cost_seconds
                or tuning.boatDefaultSeconds
              local reverseRide = nil
              local back = ctx.edgeIndex
                and ctx.edgeIndex[to.zoneId]
                and ctx.edgeIndex[to.zoneId][from.zoneId]
              if back ~= nil then
                for j = 1, #back do
                  local rev = back[j]
                  if rev.kind == edge.kind
                      and rev.from_node_id == edge.to_node_id
                      and rev.to_node_id == edge.from_node_id then
                    reverseRide = rev.cost_seconds
                      or tuning.boatDefaultSeconds
                    break
                  end
                end
              end
              edgeCost = ride + (ride + (reverseRide or ride)) / 2
            else
              edgeCost = edge.cost_seconds
            end
            if edgeCost ~= nil then
              local total = edgeCost
              if fromNode.x ~= nil and fromNode.y ~= nil then
                total = total + groundSeconds(from.zoneId, from.x, from.y,
                  fromNode.x, fromNode.y, tuning.groundFactorOpen, tuning,
                  ctx.zoneDims, effSpeed)
              end
              if toNode.x ~= nil and toNode.y ~= nil then
                total = total + groundSeconds(to.zoneId, toNode.x, toNode.y,
                  to.x, to.y, tuning.groundFactorOpen, tuning, ctx.zoneDims,
                  effSpeed)
              end
              if direct == nil or total < direct then
                direct = total
                directMethod = edge.kind
                directFx = nil
              end
            end
          end
        end
      end
    end
  end
  local viaHearth = nil
  local viaHearthFx = nil
  local viaHearthPen = 0
  local snap = ctx.snapshot
  if not hearthSpentNow(ctx)
      and snap.hearthAvailable == true
      and snap.hearthCooldownSeconds == 0
      and snap.hearthstoneLocation ~= nil
      and snap.hearthstoneLocation.zoneId ~= nil
      and snap.hearthstoneLocation.x ~= nil
      and snap.hearthstoneLocation.y ~= nil then
    local hearth = snap.hearthstoneLocation
    if hearth.zoneId == to.zoneId and to.x ~= nil and to.y ~= nil then
      local ground = groundSeconds(to.zoneId, hearth.x, hearth.y,
        to.x, to.y, factor, tuning, ctx.zoneDims, effSpeed)
      viaHearth = tuning.hearthCastSeconds + ground
      -- The inn can be next to a flight master, even in the goal zone.
      -- The routed tail is priced only when it can change the
      -- leg's outcome (planner audit remediation): with no
      -- negative edge in the graph every leg price is
      -- non-negative, so the tail cannot undercut a zero-length
      -- ground walk, and over a direct price it cannot be
      -- selected unless it beats that price by the save
      -- threshold the selection below applies, which a tail of
      -- zero or more cannot do once the direct price is within
      -- the threshold of the cast alone. A graph carrying a
      -- negative edge keeps the unconditional pricing.
      local tailMatters = ground > 0 and not ctx.hasNegEdge
      if tailMatters and direct ~= nil
          and (directMethod == "hearth"
            or direct - tuning.hearthCastSeconds
              < (tuning.hearthSaveThresholdSeconds or 120)
                + ((from.zoneId == to.zoneId
                    and ctx.hasCrossZoneHearthCandidate)
                  and (tuning.hearthOpportunityCostSeconds or 120)
                  or 0)) then
        tailMatters = false
      end
      if tailMatters and not inside and (ctx.hasClassShortcuts
          or not ctx.zoneMultiNode or ctx.zoneMultiNode[to.zoneId]) then
        local tail, _, fx, penalty = routerLegSeconds(ctx, hearth, to)
        if tail and tail + tuning.hearthCastSeconds < viaHearth then
          viaHearth = tail + tuning.hearthCastSeconds
          viaHearthFx = fxShift(fx, tuning.hearthCastSeconds)
          viaHearthPen = penalty or 0
        end
      end
    elseif not inside and to.x ~= nil and to.y ~= nil then
      -- Multi-hop Hearth-then-Fly/Boat (fix pass 57): skip when direct
      -- is already cheaper than cast + threshold OR when the traveller
      -- is already standing close to their Hearthstone in the same zone
      -- (by triangle inequality, hearthing home cannot save threshold).
      local minNeeded = (tuning.hearthSaveThresholdSeconds or 120)
        + (tuning.hearthCastSeconds or 10)
      if from.zoneId == to.zoneId and ctx.hasCrossZoneHearthCandidate then
        minNeeded = minNeeded + (tuning.hearthOpportunityCostSeconds or 120)
      end
      local nearHearth = false
      if direct ~= nil and from.zoneId == hearth.zoneId
          and from.x ~= nil and from.y ~= nil then
        local walkToHearth = groundSeconds(from.zoneId, from.x, from.y,
          hearth.x, hearth.y, tuning.groundFactorOpen, tuning,
          ctx.zoneDims, effSpeed)
        if walkToHearth < minNeeded then
          nearHearth = true
        end
      end
      if not nearHearth and (direct == nil or direct >= minNeeded) then
        local tail, _, tailFx, tailPen = routerLegSeconds(ctx,
          { zoneId = hearth.zoneId, x = hearth.x, y = hearth.y }, to)
        if tail ~= nil then
          viaHearth = (tuning.hearthCastSeconds or 10) + tail
          viaHearthPen = tailPen or 0
          -- The hearth leg's tail can itself spend shortcuts;
          -- the leg spends both resources, and the caller
          -- commits both. The tail's effects shift past the
          -- hearth cast into this leg's frame; the hearth
          -- itself is not an effect.
          viaHearthFx = fxShift(tailFx,
            tuning.hearthCastSeconds or 10)
        end
      end
    end
  end
  if direct ~= nil then
    if viaHearth ~= nil and directMethod ~= "hearth" then
      local hearthThresh = tuning.hearthSaveThresholdSeconds or 120
      -- Opportunity-cost guard (fix pass 57): do not burn a 60-min
      -- Hearthstone cooldown on a short same-zone walk when cross-zone
      -- travel candidates exist in this plan.
      if from.zoneId == to.zoneId and ctx.hasCrossZoneHearthCandidate then
        hearthThresh = hearthThresh
          + (tuning.hearthOpportunityCostSeconds or 120)
      end
      if direct - viaHearth >= hearthThresh then
        return viaHearth, "hearth", viaHearthFx, viaHearthPen
      end
    end
    return direct, directMethod, directFx, directPen
  end
  if viaHearth ~= nil then
    return viaHearth, "hearth", viaHearthFx, viaHearthPen
  end
  if entranceFailed then return nil, "dungeon" end
  if exitFailed then return nil, "dungeon-exit" end
  return nil, nil
end

-- The legSeconds seam the rest of the file calls (step
-- D3.2): with the eval trace installed, a DIRECT pricing
-- (one not already covered by a legFromPos or priceLegChain
-- record) appends its classification record: endpoints, the
-- pricing state's exact spend fingerprints and modeled
-- elapsed, the derived capability pair in the ctx's current
-- orientation, and the result. Covered calls pass through
-- untouched, so each evaluation is recorded exactly once,
-- at its outermost Planner seam.
local function legSeconds(from, to, quest, ctx, isApproach)
  local et = evalTrace
  if et == nil or et.openLeg ~= nil
      or (et.chainDepth or 0) > 0 then
    return legSecondsImpl(from, to, quest, ctx, isApproach)
  end
  local trec = {
    kind = "leg", site = et.legSite or et.phase,
    phase = et.phase, position = et.position,
    fromZ = from.zoneId, fromX = from.x, fromY = from.y,
    toZ = to.zoneId, toX = to.x, toY = to.y,
    toDun = to.dungeonId, quest = tostring(quest),
    approach = isApproach and 1 or 0,
    hs = ctx.hearthSpent and 1 or 0,
    exact = spentMapFingerprint(ctx.shortcutSpentAt) .. "|"
      .. spentMapFingerprint(ctx.partnerShortcutSpentAt)
      .. "@" .. tostring(ctx.shortcutElapsed or 0),
    cap = capabilityPairSig(ctx.snapshot, ctx.shortcutSpentAt,
      ctx.partnerShortcutSpentAt, ctx.shortcutElapsed or 0,
      ctx.tuning),
  }
  et.records[#et.records + 1] = trec
  local s, m, fx, pen = legSecondsImpl(from, to, quest, ctx,
    isApproach)
  trec.secs, trec.method, trec.fx = s, m, fxDigest(fx)
  return s, m, fx, pen
end

local function noPathReason(method)
  if method == "dungeon" then return "dungeon entrance unreachable" end
  if method == "dungeon-exit" then return "dungeon exit unreachable" end
  return "no travel path to objective"
end

local function splitLeg(from, to, quest, ctx, isApproach,
    priceVariant, prices)
  -- Only the solo collection search supplies this table. No spell
  -- state or dungeon transitions there. Cache both options, never
  -- the decision to spend, which belongs to the chain below.
  local row
  if prices then
    row = prices[from]
    if not row then
      row = {}
      prices[from] = row
    end
    local hit = row[to]
    if hit then return hit[1], hit[2], nil, nil, hit[3], hit[4] end
    priceVariant = true
  end
  local savedSpent = ctx.hearthSpent
  local savedSpentAt = ctx.hearthSpentAt
  ctx.hearthSpent = true
  ctx.hearthSpentAt = ctx.shortcutElapsed or 0
  local direct, _, directFx, directPen = legSeconds(from, to,
    quest, ctx, isApproach)
  local hearth = nil
  local hearthFx = nil
  local hearthPen = nil
  local snap = ctx.snapshot
  -- The hearth variant is priced whenever the snapshot's
  -- stone facts allow it, even when the stone stands spent
  -- at this point (corrective pass 9, V6; DR3-11): whether
  -- a branch may TAKE the variant is the caller's decision,
  -- made on the branch's own arrival time against the
  -- spend timestamp, not on the entry boolean. The chain
  -- DP below is that caller; the detour caller reads only
  -- the direct return.
  -- Increment 9.8 narrows WHEN the variant is priced, never
  -- what it costs: a caller passes priceVariant=false only
  -- where the variant's result cannot be consumed and
  -- cannot influence anything later. The chain DP passes
  -- false at its final point when no surviving branch can
  -- take the variant there (no unused branch, and the used
  -- branch's arrival does not cover the recovery boundary):
  -- the transitions cannot consume it, and the shared
  -- overlay stamps an unconsumed variant feeds are
  -- chain-local state the loop discards after the final
  -- point. At any earlier point the variant is still priced
  -- even when unconsumable, because those overlay stamps
  -- can change later points' prices. The detour caller
  -- passes false unconditionally: it reads only the direct
  -- return, and the variant call's only other effects are
  -- cache fills, which change no result.
  if priceVariant ~= false
      and snap.hearthAvailable == true
      and snap.hearthCooldownSeconds == 0
      and snap.hearthstoneLocation ~= nil
      and (snap.hearthstoneLocation.zoneId == to.zoneId
        or from.zoneId ~= to.zoneId) then
    ctx.hearthSpent = false
    ctx.hearthSpentAt = nil
    local leg, method, fx, pen = legSeconds(from, to, quest,
      ctx, isApproach)
    if method == "hearth" then
      hearth, hearthFx, hearthPen = leg, fx, pen
    end
  end
  ctx.hearthSpent = savedSpent
  ctx.hearthSpentAt = savedSpentAt
  -- The third return is the resource effects the direct
  -- price spends (Gemini pass B round 2), so a chain can
  -- carry the full account forward. The fourth is the
  -- hearth variant's own account (round 3): round 2 read
  -- only two values from the hearth-open call, so whatever
  -- the winning variant spent was dropped here and never
  -- reached the chain's spend maps.
  if row and not directFx and not hearthFx then
    row[to] = { direct, hearth, directPen, hearthPen }
  end
  return direct, hearth, directFx, hearthFx, directPen,
    hearthPen
end

local function priceLegChainImpl(points, from, quest, ctx, prices)
  local savedSpent = ctx.hearthSpent
  local savedSpentAt = ctx.hearthSpentAt
  local savedShortcutSpent = ctx.shortcutSpentAt
  local savedPartnerShortcutSpent = ctx.partnerShortcutSpentAt
  local savedElapsed = ctx.shortcutElapsed or 0
  -- The two DP branches are the stone's states, read on the
  -- modeled clock (corrective pass 9, V6; DR3-11): the
  -- unused branch exists when the stone is priceable at the
  -- chain's start (never spent, or spent at a timestamp the
  -- start elapsed already covers); the used branch carries
  -- the modeled elapsed its stone was spent at, and may
  -- spend again at a point whose arrival covers the
  -- cooldown from that timestamp. A used branch with no
  -- timestamp (a legacy boolean spend) may never spend
  -- again inside the chain: recovery is granted only on a
  -- proven timestamp.
  local stoneSpent = hearthSpentNow(ctx)
  local bestUnused = nil
  local bestUsed = nil
  local usedSpendAt = nil
  if stoneSpent then
    bestUsed = 0
    usedSpendAt = savedSpentAt
  else
    bestUnused = 0
  end
  local penUnused = bestUnused ~= nil and 0 or nil
  local penUsed = bestUsed ~= nil and 0 or nil
  -- Shortcut spends inside the chain (Gemini pass B, round 2
  -- effects; round 3 branch accounts): the PRICING overlay
  -- stays shared and conservative. The direct price at each
  -- point is shared by both hearth branches of the DP, so
  -- every cast it spends is spent for the rest of the chain
  -- in both, and the hearth variant's casts join it (round
  -- 3): the chain-local spent maps (one per seat, in the
  -- pricing snapshot's orientation) overlay both for the
  -- following points at the chain's own modeled elapsed
  -- offset. A branch therefore prices later points without
  -- a spell either variant may have spent: conservative,
  -- never an unexecutable price. The COMMITTED account is
  -- per branch, though (round 3): fxUnused and fxUsed track
  -- the effects of the exact path each DP state represents,
  -- extended by the transition that produced the successor
  -- state under the same tie discipline as the costs (a
  -- hearth candidate replaces the from-used direct
  -- candidate only when strictly cheaper, account and all),
  -- and the third return is the WINNING branch's list.
  -- Round 2 carried one list for both branches, so a spell
  -- the direct price spent was committed even when the
  -- winning branch took the hearth variant and never cast
  -- it, and a winning variant's own spend had no list to
  -- land in. Round 1 returned only the first spell spent
  -- and dropped the rest of the account.
  local chainSpent = savedShortcutSpent
  local chainPartnerSpent = savedPartnerShortcutSpent
  local fxUnused = nil
  local fxUsed = nil
  -- Per-branch lethality penalty accounts (corrective pass
  -- 4, P3; DR3-06), extended under the same tie discipline
  -- as the fx accounts: the fourth return is the winning
  -- branch's accounted penalty. They initialize with the
  -- spent shape below.
  local pos = from
  for i = 1, #points do
    ctx.shortcutSpentAt = chainSpent
    ctx.partnerShortcutSpentAt = chainPartnerSpent
    local acc = bestUnused
    if bestUsed ~= nil and (acc == nil or bestUsed < acc) then
      acc = bestUsed
    end
    ctx.shortcutElapsed = savedElapsed + (acc or 0)
    -- Increment 9.8: the variant is priced at this point
    -- unless no surviving branch can take it here and this
    -- is the chain's final point (see splitLeg).
    local canUseHearth = bestUnused ~= nil
      or (bestUsed ~= nil and usedSpendAt ~= nil
        and savedElapsed + bestUsed
          >= usedSpendAt + HEARTH_COOLDOWN_SECONDS)
    local direct, hearth, directFx, hearthFx, directPen,
      hearthPen = splitLeg(pos, points[i], quest, ctx, false,
        canUseHearth or i < #points, prices)
    local nextUnused = nil
    local nextUsed = nil
    local nextFxUnused = nil
    local nextFxUsed = nil
    local nextPenUnused = nil
    local nextPenUsed = nil
    local nextUsedSpendAt = usedSpendAt
    if bestUnused ~= nil and direct ~= nil then
      nextUnused = bestUnused + direct
      nextFxUnused = fxJoin(fxUnused, directFx, bestUnused)
      nextPenUnused = (penUnused or 0) + (directPen or 0)
    end
    if bestUsed ~= nil and direct ~= nil then
      nextUsed = bestUsed + direct
      nextFxUsed = fxJoin(fxUsed, directFx, bestUsed)
      nextPenUsed = (penUsed or 0) + (directPen or 0)
    end
    if bestUnused ~= nil and hearth ~= nil then
      local cand = bestUnused + hearth
      if nextUsed == nil or cand < nextUsed then
        nextUsed = cand
        nextFxUsed = fxJoin(fxUnused, hearthFx, bestUnused)
        nextPenUsed = (penUnused or 0) + (hearthPen or 0)
        nextUsedSpendAt = savedElapsed + bestUnused
      end
    end
    -- Recovery transition (DR3-11): the used branch may
    -- spend the stone again at a point whose own arrival,
    -- on the chain's modeled clock, covers the cooldown
    -- from the branch's spend timestamp.
    if bestUsed ~= nil and hearth ~= nil
        and usedSpendAt ~= nil
        and savedElapsed + bestUsed
          >= usedSpendAt + HEARTH_COOLDOWN_SECONDS then
      local cand = bestUsed + hearth
      if nextUsed == nil or cand < nextUsed then
        nextUsed = cand
        nextFxUsed = fxJoin(fxUsed, hearthFx, bestUsed)
        nextPenUsed = (penUsed or 0) + (hearthPen or 0)
        nextUsedSpendAt = savedElapsed + bestUsed
      end
    end
    if nextUnused == nil and nextUsed == nil then
      ctx.hearthSpent = savedSpent
      ctx.hearthSpentAt = savedSpentAt
      ctx.shortcutSpentAt = savedShortcutSpent
      ctx.partnerShortcutSpentAt = savedPartnerShortcutSpent
      ctx.shortcutElapsed = savedElapsed
      return nil
    end
    -- Overlay stamps (composition item 2, Rowan's
    -- invariant): the shared overlay must not make a spell
    -- available earlier than any surviving branch's actual
    -- resource history permits. The direct leg is traversed
    -- by both branches, which reach this point at different
    -- modeled times, so its casts are stamped at the
    -- LATEST surviving branch arrival; the hearth variant's
    -- casts occur only on the fresh-hearth branch, which
    -- departs from the unused branch's arrival. Stamping
    -- either list at the cheaper branch's arrival (acc)
    -- understates the cast time for the other branch by
    -- the branch gap, and a later hearth replacement
    -- inherits the understated stamp while its committed
    -- account carries the true one, so a following leg
    -- could price a recast the winning branch's cooldown
    -- still forbids.
    local latestArrival = acc or 0
    if bestUnused ~= nil and bestUnused > latestArrival then
      latestArrival = bestUnused
    end
    if bestUsed ~= nil and bestUsed > latestArrival then
      latestArrival = bestUsed
    end
    if direct ~= nil and directFx ~= nil then
      chainSpent, chainPartnerSpent = fxApply(chainSpent,
        chainPartnerSpent, directFx,
        savedElapsed + latestArrival, false)
    end
    if hearth ~= nil and hearthFx ~= nil then
      -- The hearth variant's casts are stamped at the
      -- latest surviving branch arrival (DR3-11): the
      -- variant may now be taken by the used branch on a
      -- recovery transition as well as by the unused
      -- branch, and the shared overlay must not stamp its
      -- casts earlier than the branch that took it.
      chainSpent, chainPartnerSpent = fxApply(chainSpent,
        chainPartnerSpent, hearthFx,
        savedElapsed + latestArrival, false)
    end
    fxUnused = nextFxUnused
    fxUsed = nextFxUsed
    penUnused = nextPenUnused
    penUsed = nextPenUsed
    bestUnused = nextUnused
    bestUsed = nextUsed
    usedSpendAt = nextUsedSpendAt
    pos = points[i]
  end
  ctx.hearthSpent = savedSpent
  ctx.hearthSpentAt = savedSpentAt
  ctx.shortcutSpentAt = savedShortcutSpent
  ctx.partnerShortcutSpentAt = savedPartnerShortcutSpent
  ctx.shortcutElapsed = savedElapsed
  if bestUnused ~= nil
      and (bestUsed == nil or bestUnused <= bestUsed) then
    return bestUnused, false, fxUnused, penUnused or 0
  end
  return bestUsed, true, fxUsed, penUsed or 0
end

-- The priceLegChain seam (step D3.2): with the eval trace
-- installed, appends the chain evaluation's classification
-- record (point sequence digest, origin, the pricing state
-- at entry, the result) and holds the trace's chain depth
-- for the span, so the legSeconds seam does not record the
-- chain's own legs a second time.
local function priceLegChain(points, from, quest, ctx, prices)
  local et = evalTrace
  if et == nil then
    return priceLegChainImpl(points, from, quest, ctx, prices)
  end
  local pd = {}
  for i = 1, #points do
    pd[#pd + 1] = tostring(points[i].zoneId) .. ","
      .. tostring(points[i].x) .. "," .. tostring(points[i].y)
  end
  local trec = {
    kind = "chain", phase = et.phase, position = et.position,
    -- A chain can already be in the partner pricing context.
    partnerPrice = (ctx.callerView and ctx.callerView.partnerPricingSnap
      and ctx.snapshot == ctx.callerView.partnerPricingSnap) and 1 or 0,
    fromZ = from.zoneId, fromX = from.x, fromY = from.y,
    points = table.concat(pd, ";"), quest = tostring(quest),
    hs = ctx.hearthSpent and 1 or 0,
    phs = ctx.partnerHearthSpent and 1 or 0,
    exact = spentMapFingerprint(ctx.shortcutSpentAt) .. "|"
      .. spentMapFingerprint(ctx.partnerShortcutSpentAt)
      .. "@" .. tostring(ctx.shortcutElapsed or 0),
    cap = capabilityPairSig(ctx.snapshot, ctx.shortcutSpentAt,
      ctx.partnerShortcutSpentAt, ctx.shortcutElapsed or 0,
      ctx.tuning),
  }
  et.records[#et.records + 1] = trec
  et.chainDepth = (et.chainDepth or 0) + 1
  local total, used, fx, pen = priceLegChainImpl(points,
    from, quest, ctx, prices)
  et.chainDepth = et.chainDepth - 1
  trec.total, trec.used = total, used and 1 or 0
  trec.fx = fxDigest(fx)
  return total, used, fx, pen
end

local function chainCanUseHearth(points, ctx)
  local snap = ctx.snapshot
  if snap.hearthAvailable ~= true
      or snap.hearthCooldownSeconds ~= 0 then
    return false
  end
  local stone = snap.hearthstoneLocation
  if stone == nil or stone.zoneId == nil then return false end
  local prevZone = nil
  for i = 1, #points do
    if points[i].zoneId == stone.zoneId then return true end
    if prevZone ~= nil and points[i].zoneId ~= prevZone then
      return true
    end
    prevZone = points[i].zoneId
  end
  return false
end

-- Each variant restores the resource state it found. Pass the
-- chain explicitly so repeated prices need no per-call closure.
local function chainWith(points, fromPoint, quest, ctx, spent, fx, legSecs)
  local savedSpent = ctx.hearthSpent
  local savedSpentAt = ctx.hearthSpentAt
  local savedShortcutSpent = ctx.shortcutSpentAt
  local savedPartnerShortcutSpent = ctx.partnerShortcutSpentAt
  -- The chain prices with the approach variant's shortcut
  -- spends applied. Join the approach effects to all chain
  -- effects on the same clock before returning to the chooser.
  ctx.hearthSpent = spent
  -- A fresh approach hearth spend enters the chain with
  -- its timestamp: the approach cast happens at the
  -- chain's entry elapsed (DR3-11). A pre-existing spend
  -- keeps the timestamp it already carries.
  if spent and not savedSpent then
    ctx.hearthSpentAt = ctx.shortcutElapsed or 0
  end
  ctx.shortcutSpentAt, ctx.partnerShortcutSpentAt =
    fxApply(savedShortcutSpent, savedPartnerShortcutSpent,
      fx, ctx.shortcutElapsed or 0, false)
  -- The chain prices on the itinerary's own clock (Gemini
  -- pass B round 3): the approach leg's duration elapses
  -- before the chain's first point, so the modeled elapsed
  -- advances by the leg before pricing, the same offset
  -- the commit below applies to the chain's effects when
  -- it shifts them by legSecs. Round 2 priced the chain at
  -- the approach's start time while stamping its casts at
  -- their post-approach times: one clock for pricing,
  -- another for the account, and a cooldown expiring
  -- during the approach read as still cooling to the
  -- chain.
  local savedElapsed = ctx.shortcutElapsed or 0
  ctx.shortcutElapsed = savedElapsed + (legSecs or 0)
  local total, used, chainFx, chainPen = priceLegChain(
    points, fromPoint, quest, ctx)
  ctx.shortcutElapsed = savedElapsed
  ctx.hearthSpent = savedSpent
  ctx.hearthSpentAt = savedSpentAt
  ctx.shortcutSpentAt = savedShortcutSpent
  ctx.partnerShortcutSpentAt = savedPartnerShortcutSpent
  return total, used, fxJoin(fx, chainFx, legSecs or 0),
    chainPen or 0
end

-- Choose between the approach leg as priced and its non-hearth
-- alternative, pricing the remaining chain under each (fix pass 5,
-- New 2). The approach leg is the first leg of the itinerary, so
-- the same greedy trap applies there: a cheap hearth on the
-- approach must not displace a legal route that takes the boat to
-- the giver and saves the hearth for a later leg that has no other
-- path. legA/methodA is the approach as priced; legB/methodB is
-- the same leg with the hearth closed (nil when the caller did not
-- price one, which is fine when the approach did not spend the
-- hearth). Returns the chosen leg, its method, the chain total,
-- and whether the chain itself spent the hearth, or nil when
-- neither variant prices a chain. The cheaper itinerary total
-- wins; a tie keeps the hearth unspent when one variant does.
-- The ETA shape is unchanged: the caller still publishes
-- approach plus completion plus remaining travel. The sixth
-- return is the chosen variant's OWN approach effects (fxA or
-- fxB unjoined): under the chronology convention (corrective
-- pass 3, G1) only the immediate action's effects may be
-- committed by the caller; the fifth return stays the full
-- joined itinerary effects for pricing and trace consumers.
local function chooseApproachAndChain(legA, methodA, legB, methodB,
    points, fromPoint, quest, ctx, fxA, fxB, penA, penB)
  local savedSpent = ctx.hearthSpent
  local totalA = nil
  local usedA = false
  local fxUsedA = nil
  local penChainA = nil
  if legA ~= nil then
    totalA, usedA, fxUsedA, penChainA = chainWith(points, fromPoint, quest, ctx,
      savedSpent or methodA == "hearth", fxA, legA)
  end
  -- The chainCanUseHearth skip below is sound only while the
  -- hearth threshold is positive (fix pass 5, W3-M4): with
  -- threshold 0 an approach tie is possible, and the tie rule
  -- picks the variant that keeps the hearth unspent.
  local thresholdPositive = false
  if ctx.tuning ~= nil
      and (ctx.tuning.hearthSaveThresholdSeconds or 0) > 0 then
    thresholdPositive = true
  end
  if methodA ~= "hearth" or savedSpent or legB == nil
      or (thresholdPositive and not chainCanUseHearth(points, ctx)) then
    if totalA == nil then return nil end
    return legA, methodA, totalA, usedA, fxUsedA, fxA,
      (penA or 0) + (penChainA or 0)
  end
  local totalB, usedB, fxUsedB, penChainB = chainWith(points, fromPoint, quest, ctx,
    savedSpent, fxB, legB)
  if totalA == nil and totalB == nil then return nil end
  if totalA ~= nil and totalB == nil then
    return legA, methodA, totalA, usedA, fxUsedA, fxA,
      (penA or 0) + (penChainA or 0)
  end
  if totalB ~= nil and totalA == nil then
    return legB, methodB, totalB, usedB, fxUsedB, fxB,
      (penB or 0) + (penChainB or 0)
  end
  -- Compare whole itineraries, approach leg plus chain: the
  -- non-hearth approach is usually the dearer leg, so comparing
  -- chain totals alone would pick it whenever the chain it frees
  -- the hearth for is cheaper, even when the approach costs far
  -- more than the chain saves.
  local costA = legA + totalA
  local costB = legB + totalB
  if costB < costA or (costB == costA and not usedB) then
    return legB, methodB, totalB, usedB, fxUsedB, fxB,
      (penB or 0) + (penChainB or 0)
  end
  return legA, methodA, totalA, usedA, fxUsedA, fxA,
    (penA or 0) + (penChainA or 0)
end

-- Frontier itinerary choice (Gemini pass B): the approach
-- leg the caller priced, its non-hearth alternative when it
-- spent the stone, and the chain choice between them, with
-- the shortcut spells both variants spend threaded into the
-- chooser. Packaged as one module-level call because the
-- fact-build loops that use it sit at Planner.Plan's
-- register ceiling: the variant locals and the wider call
-- live here instead. The approach's spell is re-derived
-- from the same legSeconds inputs the caller priced with;
-- legSeconds is a deterministic function of the ctx state,
-- which the chain-point building between the two calls does
-- not mutate, and the router memo makes the reprice cheap.
local function frontierItinerary(travel, travelMethod, from,
    dest, quest, ctx, points)
  -- The fxA re-derivation below is a repeat pricing of the
  -- leg the caller just priced; the eval trace names it so
  -- the classification can count it as its own site (step
  -- D3.2).
  local savedSite = nil
  if evalTrace ~= nil then
    savedSite = evalTrace.legSite
    evalTrace.legSite = "frontierItinerary"
  end
  local _, _, fxA, penA = legSeconds(from, dest, quest, ctx,
    true)
  if evalTrace ~= nil then evalTrace.legSite = savedSite end
  local legB, methodB, fxB, penB = nil, nil, nil, nil
  if travelMethod == "hearth" and not hearthSpentNow(ctx) then
    local savedSpent = ctx.hearthSpent
    local savedSpentAt = ctx.hearthSpentAt
    ctx.hearthSpent = true
    ctx.hearthSpentAt = ctx.shortcutElapsed or 0
    legB, methodB, fxB, penB = legSeconds(from, dest, quest,
      ctx, true)
    ctx.hearthSpent = savedSpent
    ctx.hearthSpentAt = savedSpentAt
  end
  return chooseApproachAndChain(travel, travelMethod, legB,
    methodB, points, dest, quest, ctx, fxA, fxB, penA, penB)
end
Planner.frontierItinerary = frontierItinerary

-- Deferred second-seat chain evaluation (corrective pass 9,
-- V5-D1; design docs/pass9-v5d1-design.md, Rowan's
-- authorization with binding amendments). Fact construction
-- prices a shared fact's partner approach exactly but, when
-- the fact carries a remaining chain, records the chain fold
-- as a deferred evaluation on the fact instead of running
-- frontierItinerary for it. Until resolution the fact is
-- EXPLICITLY unresolved: fact.chainDeferred is true and
-- fact._deferredPartnerChain holds the record, so the
-- canonical travel and remaining values it carries (lower
-- bounds of the joint values: her chosen approach is never
-- cheaper than her bare approach, because the alternative
-- the fold considers removes an option, and her chain is
-- non-negative) are never indistinguishable from exact
-- prices. Resolution runs the identical fold the eager
-- construction ran, under the identical partial context
-- swap (her flight paths and her pricing snapshot; the
-- canonical projected hearth fields, the standing
-- construction-site approximation the Stage F fix log
-- records), and reproduces every consequential field of
-- the eager construction result, including the
-- classification downgrade on chain failure.
-- Lifecycle contract (Rowan's resolver amendment): a fact
-- resolves at most once during a Plan (the record is
-- cleared before the fold runs, so no gate can fold it
-- twice); the original construction context is restored
-- after resolution (the swap below restores both fields it
-- exchanges, and the fold's own pricing restores the
-- resource fields it touches, the module-wide discipline);
-- no unresolved fact reaches a decision boundary requiring
-- an exact value (the four gates in scoreClustersAndHub
-- and runGreedySelection, plus the dungeon-Accept verdict
-- gate, resolve first); and a deferred record never
-- escapes the planning computation: it is a field on a
-- Plan-local fact, discarded with the fact by the sweeps
-- or by the Plan's end, and is never retained state across
-- recomputes. No cache is involved.
local function resolveDeferredPartnerChain(fact, ctx)
  local d = fact._deferredPartnerChain
  if d == nil then return true end
  fact._deferredPartnerChain = nil
  fact.chainDeferred = nil
  local savedFP = ctx.flightPaths
  local savedSnap = ctx.snapshot
  ctx.flightPaths = d.partnerFlightPaths or {}
  ctx.snapshot = d.partnerPricingSnap or ctx.snapshot
  local cT, cM, cTotal, _, _, _, cPen =
    Planner.frontierItinerary(d.herLeg, d.herMethod,
      d.partnerPos, d.dest, d.quest, ctx, d.points)
  ctx.flightPaths = savedFP
  ctx.snapshot = savedSnap
  if cT == nil then
    -- Chain failure: the eager construction's downgrade,
    -- field for field. Travel and remaining stay canonical,
    -- partnerTravel stays nil, and remainingTravelWeight
    -- keeps the value computeFactMeta derived from the
    -- canonical remaining, exactly as the eager fact
    -- carries after its failed fold.
    perfInc("d1_resolved_failed")
    perfInc("d1_resolved_total")
    fact.assignee = d.myName
    fact.duoBucket = d.unlocksJoint and "catchup" or "solo"
    fact.partnerXpValue = 0
    return false
  end
  local herLeg, herMethod, herPen = d.herLeg, d.herMethod,
    d.herPen
  local herChain = 0
  if cTotal ~= nil then
    herLeg, herMethod = cT, cM
    herPen = cPen or herPen
    herChain = cTotal
  end
  fact.partnerTravel = herLeg
  if herLeg > d.canonTravel then
    fact.travel = herLeg
    fact.travelMethod = herMethod
    fact.travelPenalty = herPen or 0
  end
  if herChain > d.canonRemaining then
    fact.remainingTravel = herChain
  end
  fact.remainingTravelWeight = fact.remainingTravel or 0
  perfInc("d1_resolved_total")
  return true
end

-- Distance in yards between two points in one zone, through
-- FG.Distance.Yards when the Distance module is loaded (the
-- shipped load order loads it before Planner), with the same
-- per-axis zone dimensions math inline as the fallback for
-- standalone module use, mirroring Distance.Yards exactly.
local function yardsInZone(zoneId, x1, y1, x2, y2, dims, tuning)
  local dist = type(FG) == "table" and FG.Distance or nil
  if dist ~= nil and type(dist.Yards) == "function" then
    return dist.Yards(zoneId, x1, y1, x2, y2, dims, tuning)
  end
  local xSpan = tuning.mapUnitYards * 100
  local ySpan = xSpan
  local rect = dims ~= nil and dims[zoneId] or nil
  if rect ~= nil then
    if rect.x_span ~= nil then xSpan = rect.x_span end
    if rect.y_span ~= nil then ySpan = rect.y_span end
  end
  local dxYards = (x2 - x1) / 100 * xSpan
  local dyYards = (y2 - y1) / 100 * ySpan
  return math.sqrt(dxYards * dxYards + dyYards * dyYards)
end

-- True when the giver of a dungeon quest lies within the current hub or
-- on the current travel leg, plan line 395 and A7. The giver location is
-- tested against the target locations of hub cluster quests, not the
-- quest cluster id: a dungeon outcome quest lives in its own cluster
-- while its giver can stand in the hub. Coordinates are local to a
-- zone, so the giver zone must match the compared fact's zone first:
-- a giver in a dungeon zone is never "in the hub" of another zone
-- just because the numbers are close. A giver counts as on the travel
-- leg only when its projection falls between the player and the hub
-- destination, not merely near the player at the start of the leg,
-- and only when the leg runs in the giver's own zone.
local function giverInHub(quest, facts, hubIds, playerPos, tuning, selfId,
    zoneDims)
  local gx = quest.giver_x
  local gy = quest.giver_y
  if gx == nil or gy == nil then
    gx = quest.turnin_x
    gy = quest.turnin_y
  end
  if gx == nil or gy == nil then return false end
  local giverZone = quest.giver_zone_id or quest.zone_id
  if giverZone == nil then return false end
  -- The hub radius is a yard distance, not a map unit count
  -- (fix pass 45, P1.4e): the old radiusUnits divided
  -- clusterRadiusYards by mapUnitYards and compared raw map
  -- coordinates against the result, which made the effective
  -- radius about 1013 yards in The Barrens and 638 in
  -- Stranglethorn Vale (an ellipse, since the axis spans
  -- differ) against the intended 100 yard circle. The test now
  -- converts through the zone dimensions, like every other
  -- distance in the planner.
  local radiusYards = tuning.clusterRadiusYards
  for _, qid in ipairs(hubIds) do
    local fact = facts[qid]
    if qid ~= selfId and fact.zoneId == giverZone
        and fact.x ~= nil and fact.y ~= nil then
      if yardsInZone(giverZone, gx, gy, fact.x, fact.y, zoneDims,
          tuning) <= radiusYards then
        return true
      end
      if playerPos.zoneId == giverZone then
        -- The projection runs in yard-scaled coordinates
        -- (fix pass 47, follow-up review section 3 caveat to
        -- fix pass 45 item 8): projecting in raw map units
        -- picks the closest point under the wrong metric and
        -- overstates the distance on diagonals in zones whose
        -- axis spans differ (about 10 to 15 percent in a 3:2
        -- zone). Scaling both deltas by the zone spans before
        -- the dot products makes the projected point the true
        -- closest point; t is the same segment parameter
        -- either way, so the closest point is read back in
        -- map units unchanged. The span resolution mirrors
        -- Distance.Yards.
        local xSpan = tuning.mapUnitYards * 100
        local ySpan = xSpan
        local rect = zoneDims ~= nil and zoneDims[giverZone]
          or nil
        if rect ~= nil then
          if rect.x_span ~= nil then xSpan = rect.x_span end
          if rect.y_span ~= nil then ySpan = rect.y_span end
        end
        local dx = (fact.x - playerPos.x) * xSpan
        local dy = (fact.y - playerPos.y) * ySpan
        local lenSq = dx * dx + dy * dy
        if lenSq > 0 then
          local t = ((gx - playerPos.x) * xSpan * dx
            + (gy - playerPos.y) * ySpan * dy) / lenSq
          if t >= 0 and t <= 1 then
            local cx = playerPos.x
              + t * (fact.x - playerPos.x)
            local cy = playerPos.y
              + t * (fact.y - playerPos.y)
            if yardsInZone(giverZone, gx, gy, cx, cy, zoneDims,
                tuning) <= radiusYards then
              return true
            end
          end
        end
      end
    end
  end
  return false
end

local function objectiveRate(kind, tuning)
  if kind == "kill" then return tuning.objectiveSecondsPerKill end
  if kind == "collect" then return tuning.objectiveSecondsPerCollect end
  return tuning.objectiveSecondsPerOther
end

local function dropPointZoneSupported(z, ctx)
  if z == nil then return false end
  local zones = ctx.data and ctx.data.zones
  local zc = zones and zones.zone_continents
  if type(zc) ~= "table" or next(zc) == nil then return true end
  if zc[z] ~= nil then return true end
  local dims = ctx.zoneDims
  if type(dims) == "table" and dims[z] ~= nil then return true end
  local nodes = ctx.travel and ctx.travel.nodes
  if type(nodes) == "table" then
    for _, node in pairs(nodes) do
      if type(node) == "table" and node.zone_id == z then return true end
    end
  end
  return false
end

-- Resolve each required objective independently. An armed dungeon
-- can guide entrance and exit around a manual in-instance objective.
local function resolveAcquisition(qid, quest, objective, ctx)
  if objective == nil then return nil end
  local zone = objective.zone_id or quest.zone_id
  if zone ~= nil and objective.x ~= nil and objective.y ~= nil then
    return "waypoint", { zoneId = zone, x = objective.x, y = objective.y }
  end
  local id = quest.dungeon_id
  local dungeon = id and ctx.dungeons[id]
  if zone ~= nil and dungeon and #(dungeon.entrances or {}) > 0
      and insideDungeonArea(dungeon, dungeon.area_id or quest.zone_id, zone) then
    local mode = (ctx.jointModes or ctx.modes)[id]
    if mode == "Running" or (mode == "Pickup" and (ctx.snapshot.runIntent or {})[id]) then
      return "manualDungeon", { zoneId = zone }
    end
  end
  local eligibility = getEligibility()
  local itemSources = ctx.data and ctx.data.itemSources or nil
  local source, sourceId, relation = eligibility.RewardItemSource(
    ctx.quests, qid, objective, itemSources)
  if source then
    local available, inHand = eligibility.RewardAcquisitionAvailable(
      ctx.snapshot, ctx.data, ctx.tuning, qid, sourceId, relation)
    if available then
      if inHand then return "rewardInHand" end
      return "rewardQuest", source
    end
  end
  -- Emitted drop point (Council Pass 5 step 4, Stage B): the
  -- item source emission carries one representative spawn point
  -- per zone for the objective's item, from droppers whose
  -- recorded spawns have real coordinates (classification
  -- category (e+)). A proven point in a routable zone is a
  -- stronger acquisition location than the zone-level fallback
  -- below, so it wins: the objective resolves as an ordinary
  -- waypoint at the point. Points in unsupported zones
  -- (continent maps, battlegrounds) are skipped so dungeon
  -- zone-drop fallback still fires.
  if itemSources ~= nil and objective.kind == "collect"
      and objective.target_item_id ~= nil then
    local entry = itemSources[objective.target_item_id]
    local points = entry and entry.drop_points
    if points ~= nil and #points > 0 then
      local pick = nil
      for _, point in ipairs(points) do
        if dropPointZoneSupported(point.zone_id, ctx) then
          if pick == nil then pick = point end
          if point.zone_id == zone then pick = point break end
        end
      end
      if pick ~= nil and pick.zone_id ~= zone then
        for _, point in ipairs(points) do
          if dropPointZoneSupported(point.zone_id, ctx)
              and point.zone_id == quest.zone_id then
            pick = point
            break
          end
        end
      end
      if pick ~= nil then
        return "waypoint", { zoneId = pick.zone_id, x = pick.x,
          y = pick.y }
      end
    end
  end
  -- Zone-level drop (Council Pass 5 step 3): the objective names
  -- a dropper whose zone is a dungeon instance area with priced
  -- entrances, so the objective is farm-in-zone work in that
  -- instance. The destination carries the zone and the dungeon,
  -- never a coordinate: the source data has no spawn point to
  -- give, and none is invented.
  local dropId = eligibility.ZoneDropDungeon(ctx.dungeons, quest,
    objective)
  if dropId ~= nil then
    return "zoneDrop", { zoneId = zone, dungeonId = dropId }
  end
end

-- An explicit hand-in zone with no recipient point is not a return
-- to the giver. The live TurnIn branch has no such fallback.
local function missingRecipient(q)
  -- An instance quest can use the priced entrance in Running mode.
  return not q.dungeon_id and q.turnin_zone_id ~= nil
    and (q.turnin_x == nil or q.turnin_y == nil)
end

local function hasUnplacedObjective(qid, quest, ctx)
  if missingRecipient(quest) then return true end
  for _, objective in ipairs(quest.objectives or {}) do
    if not resolveAcquisition(qid, quest, objective, ctx) then return true end
  end
  return false
end

local function objectiveComplete(entry, objective, index)
  local progress = entry and (entry.objectives or {})[index]
  if not progress then return false end
  local need = progress.need
  if not need or need <= 0 then need = objective.count end
  return progress.finished == true or (need ~= nil and need > 0
    and (progress.have or 0) >= need)
end

-- Remaining objective time from the log, scaled by unfinished units
-- and optional orange-quest combat difficulty multiplier (fix pass 57).
local function remainingObjectiveSeconds(quest, logEntry, tuning, combatMult, samples, qid, level, project)
  if logEntry ~= nil and logEntry.readyToTurnIn then return 0 end
  local mult = combatMult or 1.0
  local earned,dropReserve,estimate = 0,0,0
  local byMob
  local cap = tuning.objectiveSecondsCap * (mult > 1.0 and mult or 1.0)
  local total = 0
  local objectives = quest.objectives or {}
  if #objectives == 0 then
    return math.min(quest.objective_seconds or 0,
      tuning.objectiveSecondsCap)
  end
  for i = 1, #objectives do
    local objective = objectives[i]
    local have = 0
    local need = objective.count or 0
    if logEntry ~= nil and logEntry.objectives ~= nil
        and logEntry.objectives[i] ~= nil then
      have = logEntry.objectives[i].have or 0
      if (logEntry.objectives[i].need or 0) > 0 then
        need = logEntry.objectives[i].need
      end
    end
    local left = need - have
    if left < 0 or objectiveComplete(logEntry, objective, i) then left = 0 end
    local rate = objectiveRate(objective.kind, tuning)
    if mult > 1.0 and (objective.kind == "kill" or objective.kind == "collect") then
      rate = rate * mult
    end
    -- The journey executes each index separately. One long
    -- objective cannot consume a different objective's allowance.
    local seconds = math.min(rate * left, cap)
    if project and left > 0 and need == objective.count and objective.mob_min_level then
      local eligibility = getEligibility()
      local count = eligibility.SoloFights(objective, left)
      if count then
        -- Multiple objectives for the same creature can progress on
        -- the same kills. Only price any additional fights.
        if #objectives > 1 then
          byMob = byMob or {}
          local npc = objective.target_npc_id
          local previous = byMob[npc] or 0
          byMob[npc] = math.max(previous, count)
          count = byMob[npc] - previous
        end
        -- Price every projected fight. Use the low end of the mob
        -- range and never count the projection as banked XP.
        seconds = count * tuning.objectiveSecondsPerKill * mult
        estimate = estimate + eligibility.SoloKillXp(level, objective.mob_min_level) * count
      end
    end
    if samples and left > 0 and need == objective.count then
      local key = table.concat({qid, i, level}, ":")
      local measured = samples.objectiveSeconds and samples.objectiveSeconds[key]
      if measured then seconds = measured * left / need end
      if objective.kind == "kill" and samples.killXp and samples.killXp[key] then
        earned = earned + samples.killXp[key] * left / need
      elseif objective.kind == "collect" and objective.verb ~= "buy"
          and objective.target_npc_id and not objective.source_quest_id
          and samples.dropXp and samples.dropXp[key] then
        dropReserve = dropReserve + samples.dropXp[key] * left / need
      end
    end
    total = total + seconds
  end
  return total, earned, dropReserve, estimate
end

local function appendAcquisition(points, qid, quest, objective, ctx, level)
  local kind, destination = resolveAcquisition(qid, quest, objective, ctx)
  if kind == "rewardQuest" then
    local source = destination
    points[#points + 1] = { zoneId = source.giver_zone_id, x = source.giver_x, y = source.giver_y }
    for _, work in ipairs(source.objectives) do
      points[#points + 1] = { zoneId = work.zone_id or source.zone_id, x = work.x, y = work.y }
    end
    points[#points + 1] = { zoneId = source.turnin_zone_id, x = source.turnin_x, y = source.turnin_y }
    local tuning = ctx.tuning
    local combatMult = combatDifficultyMultiplier(source, level, ctx.snapshot.partner ~= nil, tuning)
    return remainingObjectiveSeconds(source, nil, tuning, combatMult)
      + (source.turnin_seconds or tuning.turninSeconds)
  end
  if destination ~= nil then points[#points + 1] = destination end
  return 0
end

local function hasUnfinishedKillObjective(quest, logEntry)
  if logEntry ~= nil and logEntry.readyToTurnIn then return false end
  local objectives = quest and quest.objectives
  if objectives == nil then return false end
  for i = 1, #objectives do
    local obj = objectives[i]
    if (obj.kind == "kill" or obj.kind == "collect")
        and not objectiveComplete(logEntry, obj, i) then
      return true
    end
  end
  return false
end

local function nextObjective(quest, entry)
  if not entry then return nil end
  if entry.readyToTurnIn then return nil end
  local objectives = quest.objectives or {}
  for index, objective in ipairs(objectives) do
    if not objectiveComplete(entry, objective, index) then return index end
  end
  if #objectives == 0 then return 1 end
end

-- The two-stop comparison below normally considers only the held
-- quest. Before reversing it, check for a worthwhile pickup on the
-- original approach whose only field stop is exactly the proposed
-- first point. Going there before accepting would require a second
-- visit. Leave actual admission, block protection and pins to the
-- usual candidate and ordering rules.
local function sharedPickupOnApproach(origin, a, b, finish, quest, ctx,
    eligible, logMap, saving)
  local player, tuning = ctx.snapshot.player, ctx.tuning
  local zone = origin.zoneId
  if not eligible or a.zoneId ~= zone or b.zoneId ~= zone
      or finish.zoneId ~= zone or not origin.x or not origin.y
      or #(ctx.snapshot.questLog or {}) >= (tuning.questLogMaxSlots or 20)
      or next(ctx.snapshot.pinnedStops or {}) then return false end
  for _, id in ipairs(eligible) do
    local q = ctx.quests[id]
    local obj = q and q.objectives and q.objectives[1]
    if obj and not logMap[id] and #q.objectives == 1
        and obj.x == b.x and obj.y == b.y and (obj.zone_id or q.zone_id) == zone
        and (obj.kind == "kill" or obj.kind == "collect") and not obj.source_quest_id
        and q.giver_kind ~= "item" and not q.dungeon_id and not q.excluded_by_hint
        and not q.eligibility_unknown and not q.is_group and q.in_band ~= false
        and q.xp_known ~= false and (q.xp or 0) >
          getEligibility().EffectiveTrivialXpCap(player, ctx.data, tuning)
        and (q.quest_level or q.level or 1) <= player.level + combatWindowFor(player.level, false, tuning)
        and (q.max_useful_level and player.level <= q.max_useful_level
          or not q.max_useful_level and player.level - (q.level or q.quest_level or 1) < tuning.outlevelGap)
        and (q.giver_zone_id or q.zone_id) == zone
        and (q.turnin_zone_id or q.zone_id) == zone
        and q.giver_x and q.giver_y
        and q.giver_x == q.turnin_x and q.giver_y == q.turnin_y then
      local g = {zoneId = zone, x = q.giver_x, y = q.giver_y}
      local direct = priceLegChain({a}, origin, quest, ctx)
      local via = priceLegChain({g, a}, origin, quest, ctx)
      if direct and via and via - direct <= (tuning.protectedPickupDetourSeconds or 10) then
        -- Price each order through the same two hand-ins, consuming
        -- one-use shortcuts inside each trial. Neither job is dropped.
        local together = priceLegChain({g, a, b, g, finish}, origin, quest, ctx)
        local late = priceLegChain({b, a, g, b, g, finish}, origin, quest, ctx)
        local early = priceLegChain({b, g, a, b, g, finish}, origin, quest, ctx)
        return together and late and early and together + saving <= math.min(late, early)
      end
    end
  end
  return false
end

-- At most four independent collections, each in its own remote
-- zone. Comparing only the next target cannot see a second crossing.
-- Price complete orders, including the trip back to the recipient.
local function collectionOrder(quest, unfinished, from, active, qid, ctx, lead)
  if not ctx or ctx.snapshot.partner or ctx.hasClassShortcuts
      or quest.dungeon_id or not quest.turnin_x or not quest.turnin_y
      or next(ctx.snapshot.pinnedStops or {}) then return end
  local finish = { zoneId = quest.turnin_zone_id or quest.zone_id,
    x = quest.turnin_x, y = quest.turnin_y }
  if not finish.zoneId then return end
  local zones = { [from.zoneId] = true, [finish.zoneId] = true }
  local items, locations = {}, {}
  for _, idx in ipairs(unfinished) do
    local obj = quest.objectives[idx]
    local zone = obj.zone_id or quest.zone_id
    if obj.kind ~= "collect" or obj.source_quest_id or not obj.target_item_id
        or items[obj.target_item_id] or not zone or not obj.x or not obj.y
        or zones[zone] then return end
    items[obj.target_item_id] = true
    for _, pt in ipairs(active[zone] or {}) do
      if pt.qid ~= qid then return end
    end
    zones[zone] = true
    locations[idx] = { zoneId = zone, x = obj.x, y = obj.y }
  end
  local n = #unfinished
  local chain, order, used = { [n + 1] = finish }, {}, {}
  -- Reuse the raw travel options between the same two sites. Each
  -- complete trial owns its own elapsed time and hearth history.
  local best, cost, prices = {}, {}, {}
  local function price(i)
    if i > n then
      local total, _, _, penalty = priceLegChain(chain, from, quest, ctx, prices)
      if total and (penalty or 0) == 0 then
        local first = order[1]
        if not cost[first] or total < cost[first] then
          cost[first] = total
          best[first] = {}
          for j = 1, n do best[first][j] = order[j] end
        end
      end
      return
    end
    for _, idx in ipairs(unfinished) do
      if not used[idx] then
        used[idx], chain[i], order[i] = true, locations[idx], idx
        price(i + 1)
        used[idx] = nil
      end
    end
  end
  price(1)
  if not cost[lead] then return end
  local first = lead
  for _, idx in ipairs(unfinished) do
    if cost[idx] and cost[idx] < cost[first] then first = idx end
  end
  local margin = ctx.tuning.turnInReturnSweepMinSavingsSeconds or 10
  if cost[lead] - cost[first] < margin then first = lead end
  return best[first]
end

-- Dynamic multi-objective selection (fix pass 57): when a quest has
-- 2+ unfinished objectives, pick the nearest located one (with a
-- camp-overlap bonus when another active log objective sits within
-- campOverlapRadiusYards) instead of always marching in static index
-- order. Single-objective quests return immediately.
local function pickBestObjective(
    quest, entry, fromPos, activeLogPoints, zoneDims, tuning, selfQid, ctx, eligible, logMap)
  if not entry then return nil end
  if entry.readyToTurnIn then return nil end
  local objectives = quest.objectives or {}
  if #objectives == 0 then return 1 end
  local unfinished = {}
  for i = 1, #objectives do
    if not objectiveComplete(entry, objectives[i], i) then
      unfinished[#unfinished + 1] = i
    end
  end
  if #unfinished == 0 then return nil end
  if #unfinished == 1 or fromPos == nil
      or fromPos.zoneId == nil or fromPos.x == nil or fromPos.y == nil then
    return unfinished[1]
  end
  local overlapRadius = (tuning and tuning.campOverlapRadiusYards) or 175
  local bestIdx = unfinished[1]
  local bestScore = nil
  for u = 1, #unfinished do
    local idx = unfinished[u]
    local obj = objectives[idx]
    local score
    if obj.x == nil or obj.y == nil then
      score = 1e9 + idx
    else
      local oZone = obj.zone_id or quest.zone_id
      if oZone == fromPos.zoneId then
        score = yardsInZone(oZone, fromPos.x, fromPos.y, obj.x, obj.y,
          zoneDims, tuning)
      else
        score = 50000 + idx
      end
      if activeLogPoints ~= nil then
        local pts = activeLogPoints[oZone]
        if pts ~= nil then
          for p = 1, #pts do
            local pt = pts[p]
            if pt.qid ~= selfQid
                and yardsInZone(oZone, obj.x, obj.y, pt.x, pt.y,
                  zoneDims, tuning) <= overlapRadius then
              score = score - 120
              break
            end
          end
        end
      end
    end
    if bestScore == nil or score < bestScore - 1e-6 then
      bestScore = score
      bestIdx = idx
    end
  end
  if #unfinished == 3 or #unfinished == 4 then
    local order = collectionOrder(quest, unfinished, fromPos, activeLogPoints,
      selfQid, ctx, bestIdx)
    if order then return order[1], order end
  end
  -- With two independent field objectives, the return to the giver
  -- can dominate the walk to the nearest target. Compare the two
  -- complete trips, consuming shortcuts once inside each trial.
  if #unfinished == 2 and ctx and not ctx.snapshot.partner
      and not quest.dungeon_id and quest.turnin_x and quest.turnin_y then
    local other = unfinished[1] == bestIdx and unfinished[2] or unfinished[1]
    local function point(obj)
      if (obj.kind == "kill" or obj.kind == "collect") and obj.x and obj.y
          and not obj.source_quest_id then
        return { zoneId = obj.zone_id or quest.zone_id, x = obj.x, y = obj.y }
      end
    end
    local a, b = point(objectives[bestIdx]), point(objectives[other])
    if a and b then
      local finish = { zoneId = quest.turnin_zone_id or quest.zone_id,
        x = quest.turnin_x, y = quest.turnin_y }
      local first = priceLegChain({a, b, finish}, fromPos, quest, ctx)
      local second = priceLegChain({b, a, finish}, fromPos, quest, ctx)
      local saving = tuning.turnInReturnSweepMinSavingsSeconds or 10
      if second and (not first or second + saving <= first)
          and not (first and sharedPickupOnApproach(fromPos, a, b, finish,
            quest, ctx, eligible, logMap, saving)) then
        return other
      end
    end
  end
  return bestIdx
end

-- Lifecycle classification (corrective pass 2 closure, the
-- F1/F5 seam): the ONE authoritative read of a held log
-- entry's stage, used by every consumer that needs a seat's
-- readiness: F5 fact construction in both arms, F1's shared
-- classification, F1's stage-divergence withholding, and
-- DR4-11's partner XP readiness. Returns "absent" (no
-- entry), "failed", "ready", "exhausted", or "mid".
-- The game's explicit verdict governs whenever the record
-- carries it, in both directions: readyToTurnIn true is
-- ready even when the counts read short; readyToTurnIn
-- false is never ready, and when the tracked counts are
-- also exhausted the state is "exhausted"
-- (exhaustedAwaitingReady), kept distinct from both "mid"
-- and "ready" because the remaining completion is an event
-- or scripted step the counts cannot see. Only when the
-- record carries no verdict at all does static completeness
-- fill the gap (the F5 settlement): every objective
-- complete under objectiveComplete then reads ready. This
-- replaces the picker-nil read (pickBestObjective returns
-- nil for ready AND for exhausted entries alike), which the
-- F1 sites kept using after F5 had separated the states in
-- fact construction.
local function lifecycleClass(quest, entry)
  if entry == nil then return "absent" end
  if entry.isFailed == true then return "failed" end
  if entry.readyToTurnIn == true then return "ready" end
  local objectives = (quest and quest.objectives) or {}
  local complete = #objectives > 0
  for i = 1, #objectives do
    if not objectiveComplete(entry, objectives[i], i) then
      complete = false
      break
    end
  end
  if entry.readyToTurnIn == false then
    if complete then return "exhausted" end
    return "mid"
  end
  if complete then return "ready" end
  return "mid"
end

-- Same-quest objective consolidation (fix pass 63): the group of
-- unfinished objectives of one quest that are worked at the same
-- place as the picked objective. A live example (Nov 26,
-- 2026): Swelling Forces (98013) in the Mathystra ruins carries
-- three kill objectives a camp apart (Myrmidon (58.99, 24.79),
-- Sorceress (59.83, 23.54), Warrior (61.27, 22.06), all zone
-- 148). pickBestObjective aims the quest's one step at the
-- nearest of them, so as the player walks a few yards the step
-- retargets between mob types and reads as the guide changing
-- its mind. The group is the connected component of unfinished,
-- located objectives in the picked objective's zone under the
-- camp overlap radius (Tuning.campOverlapRadiusYards, the same
-- radius the cross-quest overlap block uses): two objectives
-- are linked when they are within the radius of each other, and
-- the group is everything reachable through links from the
-- picked objective. A component, not a star around the pick:
-- Myrmidon and Warrior are 191 yards apart (outside the
-- radius) but each is inside it of the Sorceress between them,
-- so a star group would gain or lose the Warrior depending on
-- which objective the picker happened to aim at, and the
-- membership would churn with the pick. The component is a
-- property of the quest's unfinished set alone: it changes
-- only when an objective completes, never when the player
-- moves. Returns the sorted objective indices, or nil when the
-- picked objective stands alone (or cannot be located), which
-- is the pre-pass behavior for that quest.
local function consolidationGroup(
    quest, logEntry, pickedIdx, zoneDims, tuning)
  if logEntry == nil or pickedIdx == nil then return nil end
  local objectives = quest.objectives or {}
  local picked = objectives[pickedIdx]
  if picked == nil or picked.x == nil or picked.y == nil then
    return nil
  end
  local zoneId = picked.zone_id or quest.zone_id
  if zoneId == nil then return nil end
  local radius = (tuning and tuning.campOverlapRadiusYards) or 175
  local located = {}
  for i = 1, #objectives do
    local o = objectives[i]
    if not objectiveComplete(logEntry, o, i)
        and o.x ~= nil and o.y ~= nil
        and (o.zone_id or quest.zone_id) == zoneId then
      located[i] = o
    end
  end
  if located[pickedIdx] == nil then return nil end
  local inGroup = { [pickedIdx] = true }
  local queue = { pickedIdx }
  local head = 1
  while head <= #queue do
    local cur = located[queue[head]]
    head = head + 1
    for i, o in pairs(located) do
      if not inGroup[i]
          and yardsInZone(zoneId, cur.x, cur.y, o.x, o.y,
            zoneDims, tuning) <= radius then
        inGroup[i] = true
        queue[#queue + 1] = i
      end
    end
  end
  local group = {}
  for i = 1, #objectives do
    if inGroup[i] then group[#group + 1] = i end
  end
  if #group < 2 then return nil end
  return group
end

local function stepKindFor(objective)
  if objective.kind == "kill" then return "Kill" end
  if objective.kind == "collect" then return "Collect" end
  if objective.kind == "use" then return "Use" end
  if objective.kind == "explore" then return "Explore" end
  return "Interact"
end

-- Item-starter hold (fix pass 10 Wave 4): a quest whose starter
-- is an item with no recorded coordinates (the Tome of Divinity
-- shape) can only be picked up by using an item the player may
-- or may not hold. An Accept exclusion for one is a
-- needs-confirmation hold, not missing data or missing transit,
-- so it carries its own exclusion reason and the horizon why
-- renders no "No coordinates" / "No transit" line for it.
local function isItemStarterHold(quest, kind)
  return kind == "Accept" and quest ~= nil
    and quest.giver_kind == "item"
    and quest.giver_x == nil and quest.giver_y == nil
end

local function trimWhy(why, maxChars)
  if #why <= maxChars then return why end
  local cut = string.sub(why, 1, maxChars)
  local lastSpace = nil
  for i = #cut, 1, -1 do
    if string.sub(cut, i, i) == " " then lastSpace = i break end
  end
  if lastSpace ~= nil and lastSpace > 20 then
    return string.sub(cut, 1, lastSpace - 1)
  end
  return cut
end

-- The guide can rotate the navigation target within a block. Its
-- work is the unordered set of objectives and their owners.
function Planner.BlockKey(step)
  local members = step and step.block and step.block.members
  if not members or #members == 0 then return nil end
  local keys = {}
  for i, m in ipairs(members) do
    keys[i] = table.concat({tostring(m.questId), tostring(m.objectiveIndex),
      tostring(m.stepKind), tostring(m.assignee), tostring(m.zoneId)}, ":")
  end
  table.sort(keys)
  return "block|" .. table.concat(keys, ",")
end

local function hashSteps(steps, dataVersion, tuningVersion)
  local parts = {}
  for i = 1, #steps do
    local s = steps[i]
    parts[#parts + 1] = Planner.BlockKey(s) or string.format(
      "%d|%d|%s|%s|%d|%s|%s|%s|%s|%s|%.4f|%s",
      s.questId, s.objectiveIndex, s.stepKind, s.targetName, s.zoneId,
      s.x and string.format("%.4f", s.x) or "?",
      s.y and string.format("%.4f", s.y) or "?",
      -- The Planner publishes false here. Init can later authorize
      -- auto-accept from client-local facts, outside the plan hash.
      s.assignee, "false", s.why,
      s.estimatedSeconds, s.travelMethod or "ground")
  end
  local canonical = table.concat(parts, ";")
    .. "|" .. dataVersion .. "|" .. tuningVersion
  local hash = 0
  local sbyte = string.byte
  for i = 1, #canonical do
    hash = (hash * 31 + sbyte(canonical, i)) % 4294967296
  end
  return string.format("%08x", hash)
end

function Planner.HashHorizon(horizon)
  local steps = {}
  if horizon.currentStep ~= nil then steps[1] = horizon.currentStep end
  for _, step in ipairs(horizon.nextSteps) do
    steps[#steps + 1] = step
  end
  return hashSteps(steps, horizon.dataVersion, horizon.tuningVersion)
end


local function sortedKeyList(tbl)
  local keys = {}
  if type(tbl) ~= "table" then return keys end
  for k, v in pairs(tbl) do
    if v then keys[#keys + 1] = tostring(k) .. "=" .. tostring(v) end
  end
  table.sort(keys)
  return keys
end

local function completedQuestsSig(comp)
  if type(comp) ~= "table" then return "0:0:0" end
  local count, s1, s2 = 0, 0, 0
  for k, v in pairs(comp) do
    if v then
      count = count + 1
      local n = tonumber(k) or 0
      s1 = (s1 + n * 2654435) % 2147483647
      s2 = (s2 + n * 40503 + 17) % 2147483647
    end
  end
  return count .. ":" .. s1 .. ":" .. s2
end

local function logMaterialSig(qlog)
  local parts = {}
  if type(qlog) ~= "table" then return "" end
  for _, e in ipairs(qlog) do
    if type(e) == "table" and e.questId ~= nil then
      local finMask = {}
      for oi, o in ipairs(e.objectives or {}) do
        local done = type(o) == "table" and (o.finished == true
          or ((o.need or 0) > 0 and (o.have or 0) >= o.need))
        finMask[oi] = done and "1" or "0"
      end
      parts[#parts + 1] = tostring(e.questId)
        .. ":" .. (e.readyToTurnIn and "1" or "0")
        .. ":" .. (e.isFailed and "1" or "0")
        .. ":" .. table.concat(finMask)
    end
  end
  table.sort(parts)
  return table.concat(parts, ";")
end

-- The hearth component of the material signature (yoyo
-- ordering pass, deep review R6). The planner and the travel
-- router price hearth legs from the bind location, the
-- availability flag, and the cooldown, so all three are
-- signed: the bind exactly (zone and coordinates), the
-- availability exactly, and the cooldown as a three-state
-- bucket: R ready (exactly zero), C cooling (a positive
-- number), U unknown (missing, not a number, or negative).
-- Every pricing consumer tests the cooldown against zero
-- exactly (hearthCooldownSeconds == 0), never its remaining
-- seconds, so the ready and cooling states capture every
-- price-relevant transition (crossing zero in either
-- direction) while a routine tick-down changes no price and
-- must not bust the signature every second. The unknown
-- state fails closed (addendum, Rowan's review): a missing
-- cooldown does not establish readiness, because the
-- consumers' == 0 test fails on nil, so signing nil as
-- ready stated the opposite of the price the planner would
-- compute. A negative value is invalid for the same reason:
-- it is not exactly zero, so it is not readiness either.
local function hearthMaterialSig(loc, avail, cooldownSeconds)
  local locPart = ""
  if type(loc) == "table" and loc.zoneId ~= nil then
    locPart = tostring(loc.zoneId) .. "@"
      .. tostring(loc.x) .. "," .. tostring(loc.y)
  end
  local cdPart
  if type(cooldownSeconds) == "number" and cooldownSeconds == 0 then
    cdPart = "R"
  elseif type(cooldownSeconds) == "number"
      and cooldownSeconds > 0 then
    cdPart = "C"
  else
    cdPart = "U"
  end
  return locPart .. ":" .. (avail and "1" or "0") .. ":" .. cdPart
end

local function seatMaterialSig(seat, comp, qlog, pins, skips, modes, intent, fps, hearthLoc, hearthAvail, hearthCd)
  if type(seat) ~= "table" then return "" end
  local pinList = {}
  if type(pins) == "table" then
    for i = 1, #pins do pinList[i] = tostring(pins[i]) end
  end
  return table.concat({
    tostring(seat.level or 0),
    tostring(seat.class or ""),
    tostring(seat.faction or ""),
    tostring(seat.race or ""),
    seat.inInstance and "1" or "0",
    completedQuestsSig(comp),
    logMaterialSig(qlog),
    table.concat(pinList, ","),
    table.concat(sortedKeyList(skips), ","),
    table.concat(sortedKeyList(modes), ","),
    table.concat(sortedKeyList(intent), ","),
    table.concat(sortedKeyList(fps), ","),
    hearthMaterialSig(hearthLoc, hearthAvail, hearthCd),
  }, "|")
end

local function snapshotMaterialFactsSig(snap)
  if type(snap) ~= "table" then return "" end
  local localSig = seatMaterialSig(snap.player, snap.completedQuests,
    snap.questLog, snap.pinnedStops, snap.skippedStops,
    snap.dungeonModes, snap.runIntent, snap.flightPaths,
    snap.hearthstoneLocation, snap.hearthAvailable,
    snap.hearthCooldownSeconds)
  local p = snap.partner
  if type(p) ~= "table" then
    if snap.bagDeliveries then
      localSig = localSig .. "/bags:" .. table.concat(sortedKeyList(snap.bagDeliveries), ",")
    end
    return localSig
  end
  local partnerSig = seatMaterialSig(p, p.completedQuests,
    p.questLog, p.pinnedStops, p.skippedStops,
    p.dungeonModes, p.runIntent, p.flightPaths,
    p.hearthstoneLocation, p.hearthAvailable,
    p.hearthCooldownSeconds)
  return localSig .. "||" .. partnerSig
end

-- One seat's shortcut availability signature (Gemini pass
-- B): every known shortcut spell with its eligibility
-- state, R ready, C cooling, U known but cooldown unknown,
-- K known with no cooldown capture (the pre-contract
-- shape). Round 2 folds the usability state in when a
-- spellUsable map was captured for the seat: a captured
-- unusable reads D and overrides, a ready spell whose
-- usability entry is missing downgrades to U. The fold
-- applies only when the map is present, so snapshots
-- without usability capture keep the round 1 signature
-- shape exactly. The id list mirrors TravelRouter's
-- canonical shortcut set; the router remains the authority
-- on what is offered, this is only the signature's
-- alphabet.
local SHORTCUT_SIG_IDS = { 556, 3561, 3562, 3563, 3565, 3566,
  3567, 10059, 11416, 11417, 11418, 11419, 11420, 18960 }

-- Whether a seat knows any canonical shortcut spell, and
-- whether either seat of a snapshot does (Pass D phase 2,
-- step D2.2; the P1 predicate, G05). Plan's ctx carries this
-- as hasClassShortcuts, the gate on the same-zone router
-- consult in legSeconds. The pre-D2.2 shape read "any spell
-- known at all", which ApiCompat's whole-book enumeration
-- (GetKnownSpells) makes true for every live character, so
-- the same-zone fast path never fired in live play. Only a
-- canonical shortcut can change a same-zone price (the
-- router offers nothing else from the spellbook), so the
-- predicate now tests membership in the canonical set. It
-- rides the Planner table into Plan under the register
-- discipline (the spellMapKey precedent).
local function seatKnowsClassShortcut(spells)
  if type(spells) ~= "table" then return false end
  for i = 1, #SHORTCUT_SIG_IDS do
    if spells[SHORTCUT_SIG_IDS[i]] == true then return true end
  end
  return false
end

local function snapshotKnowsClassShortcut(snap)
  if type(snap) ~= "table" then return false end
  if seatKnowsClassShortcut(snap.knownSpells) then
    return true
  end
  local partner = snap.partner
  return type(partner) == "table"
    and seatKnowsClassShortcut(partner.knownSpells)
end
Planner.snapshotKnowsClassShortcut = snapshotKnowsClassShortcut

local function seatShortcutSig(spells, cds, usable)
  if type(spells) ~= "table" then return "" end
  perfInc("seatShortcutSigBuilds")
  local parts = {}
  for i = 1, #SHORTCUT_SIG_IDS do
    local id = SHORTCUT_SIG_IDS[i]
    if spells[id] == true then
      local st = "U"
      if cds == nil then
        st = "K"
      elseif cds[id] == 0 then
        st = "R"
      elseif type(cds[id]) == "number" and cds[id] > 0 then
        st = "C"
      end
      if usable ~= nil then
        if usable[id] == false then
          st = "D"
        elseif usable[id] == nil and st == "R" then
          st = "U"
        end
      end
      parts[#parts + 1] = tostring(id) .. st
    end
  end
  return table.concat(parts, ",")
end

-- The travel-context signature of a snapshot: the hearth
-- facts that reprice every route without changing the
-- frontier, the bind, availability, and cooldown bucket,
-- for both seats. It is stamped on the horizon as
-- plannedTravelSig, the complete record of the travel
-- facts the plan was priced under (deep review R6).
-- Flight paths are deliberately not part of it: learning
-- a flight path already busts the material signature
-- above, and R6 names the hearthstone only.
-- Gemini pass B extends the record with both seats'
-- shortcut availability: a cooldown expiring or a spell
-- becoming castable reprices routes exactly as a hearth
-- cooldown change does, so it must invalidate price
-- comparability the same way (the strict stale-price
-- ruling: the signature extends invalidation only, it
-- never reprices a committed plan). The hearth prefix is
-- unchanged, so the components the ordering suites pin
-- keep their shape.
local function snapshotTravelSig(snap, tuning)
  if type(snap) ~= "table" then
    return ""
  end
  local p = snap.partner
  local partnerPart = ""
  local partnerShortcuts = ""
  local router = getTravelRouter()
  local transit = ""
  if router and router.FlightSetSignature and router.EffectiveGroundSpeed then
    transit = "||" .. router.FlightSetSignature(snap.flightPaths or {})
      .. "||" .. router.FlightSetSignature(p and p.flightPaths or {})
      .. "||" .. tostring(router.EffectiveGroundSpeed(snap, tuning))
  end
  if type(p) == "table" then
    partnerPart = hearthMaterialSig(p.hearthstoneLocation,
      p.hearthAvailable, p.hearthCooldownSeconds)
    partnerShortcuts = seatShortcutSig(p.knownSpells,
      p.spellCooldownSeconds, p.spellUsable)
  end
  return hearthMaterialSig(snap.hearthstoneLocation,
    snap.hearthAvailable, snap.hearthCooldownSeconds)
    .. "||" .. partnerPart
    .. "||" .. seatShortcutSig(snap.knownSpells,
      snap.spellCooldownSeconds, snap.spellUsable)
    .. "||" .. partnerShortcuts .. transit
end

-- The hearth anchor of a snapshot: the bind, both seats.
-- The derivation compares it against the committed
-- horizon's plannedHearthAnchorSig to decide whether the
-- hub inheritance survives. A bind change is a durable
-- repricing of every future route, so the old hub must
-- not scope the new derivation. The other two hearth
-- facts are signed in both signatures but are not release
-- triggers. The cooldown bucket is transient and
-- self-reversing, and the plan that spent the hearth
-- priced the spend. The availability flag means
-- has-a-hearthstone on the client (ApiCompat), but the
-- journey model derives it from the cooldown
-- (tools/journey_model.lua), so as a trigger it is
-- indistinguishable from a cast there; releasing the
-- inheritance on either one measurably rerouted the
-- strict journey (819 turn-ins and 278,603.16 travel
-- seconds against the combined tree's 826 and
-- 277,883.08, see the fix note). Both still bust the
-- material signature, so they end hub preservation and
-- the committed-lead derivation exactly as any other
-- material change does; only the cluster inheritance
-- keys on the bind alone.
local function hearthAnchorSig(loc)
  if type(loc) == "table" and loc.zoneId ~= nil then
    return tostring(loc.zoneId) .. "@"
      .. tostring(loc.x) .. "," .. tostring(loc.y)
  end
  return ""
end

local function snapshotHearthAnchorSig(snap)
  if type(snap) ~= "table" then
    return ""
  end
  local p = snap.partner
  local partnerPart = ""
  if type(p) == "table" then
    partnerPart = hearthAnchorSig(p.hearthstoneLocation)
  end
  return hearthAnchorSig(snap.hearthstoneLocation)
    .. "||" .. partnerPart
end

-- Protection classes for ordering transformations (yoyo
-- ordering pass, deep review R2 plus R9). One predicate for
-- every rewrite of the polished order: a step carries a
-- protection class, highest first, pin (the locked owner
-- ruling: pins lead), committed lead, retention lead. A
-- transformation must never displace a protected step, and
-- no class may silently outrank a higher one: a step that
-- is both pinned and the committed lead is protected as a
-- pin. The predicate lives outside Plan on purpose: Plan
-- compiles close to the Lua 5.1 register limit, so the
-- sweep passes its context in rather than Plan holding the
-- predicate and its class constants as locals.
local PROTECT_CLASS_PIN = 3
local PROTECT_CLASS_COMMITTED = 2
local PROTECT_CLASS_RETENTION = 1
local function stepProtectionClass(fact, pinnedSet,
    committedLeadQid, heldLead, heldQuestId)
  if fact == nil then return 0 end
  if pinnedSet ~= nil and pinnedSet[fact.questId] then
    return PROTECT_CLASS_PIN
  end
  if committedLeadQid ~= nil
      and fact.questId == committedLeadQid then
    return PROTECT_CLASS_COMMITTED
  end
  if heldLead and heldQuestId ~= nil
      and fact.questId == heldQuestId then
    return PROTECT_CLASS_RETENTION
  end
  return 0
end

-- Ordering polish (fix pass 42, cluster O, item O1; extended in fix
-- pass 57 with unified phase tiers and closed-loop return-to-town
-- anchoring for multi-camp field loops).
--
-- Extracted from Planner.Plan (Pass E, extraction 1) with no
-- behavioral change: the computation, its evaluation order,
-- its arithmetic, and its tie band are byte-identical to the
-- in-Plan block. The greedy region's closures it prices
-- through (tierOf, legFromPos, enterPartnerCtx,
-- exitPartnerCtx) arrive as parameters. Every other input is
-- a value or a shared table: the ctx fields and the fact
-- fields it writes (orderedTravel, travelMethod,
-- remainingTravel) are its published effects, and the
-- returned list replaces Plan's ordered only when the
-- re-simulation applies a winning order.
-- Fact construction (Pass E, extraction 3): the log-point
-- index, the per-quest fact build for both seats (meta,
-- starter and turn-in targeting, acquisition adoption, band
-- and window handling), the pickup bound and log-capacity
-- computation with its log-full exclusion pass, and the
-- cluster and fact id sets, extracted from Planner.Plan
-- with no behavioral change: the computation, its
-- enumeration order, its arithmetic, and its exclusion
-- decisions are byte-identical to the in-Plan code. The
-- stage's inputs arrive as parameters; its products are
-- returned in one table the caller binds to the same local
-- names Plan used, so every later stage reads and mutates
-- the identical tables. Its helper closures (indexLogPoints,
-- computeFactMeta) and scratch state (activeLogPoints,
-- exitBreadcrumbDist, clusterSeen) are internal and no
-- longer occupy Plan registers.
-- Cluster scoring and hub settlement (Pass E, extraction
-- 4): the catch-up and stay scoring with its bounds, the
-- cluster population, the hub pick with stickiness, the
-- committed-lead and retention-hold derivations, the joint
-- mode resolution and hub application, the hub re-pick, and
-- the inadmissible dungeon Accept removal pass, extracted
-- from Planner.Plan with no behavioral change: the
-- computation, its enumeration order, its arithmetic, and
-- its tie-breaking are byte-identical to the in-Plan code.
-- The stage's inputs arrive as parameters; it mutates the
-- shared facts, excluded, and clusters tables it is handed
-- (including removing inadmissible facts), and returns the
-- ten scalar and table products later stages read. Its
-- scoring and hub helper closures (exactScore,
-- clusterStayMult, applyHub, isDungeonAcceptBlocked,
-- clusterUsable, stepPrice) and its scratch state are
-- internal and no longer occupy Plan registers.
-- Plan assembly (Pass E, extraction 5): the retention
-- witness, the pin notes, step construction from the
-- polished order (blocks, fold ownership, travel legs and
-- their methods), the why construction, the cleanup and
-- held-out notes, and the published horizon table,
-- extracted from Planner.Plan with no behavioral change:
-- the computation, its enumeration order, its arithmetic,
-- and its text construction are byte-identical to the
-- in-Plan code. The stage's inputs arrive as parameters;
-- it returns the plan table, which is Plan's own return
-- value. Its helper closures (memberFor, foldOwnershipOk)
-- and scratch state are internal and no longer occupy Plan
-- registers; Plan itself is now the setup stage and the
-- four stage calls.
-- Input preparation (Pass E, extraction 6): the argument
-- guards, the eval-trace opening, data resolution, the
-- planning context construction, seat canonicalization
-- (which may replace the snapshot and rebuild the frontier
-- so both seats plan from the identical record), the
-- per-seat derived state (logs, completed sets, bridge
-- values, eligibility sets, flight paths, pin state), and
-- the origin and effective level, extracted from
-- Planner.Plan with no behavioral change: the computation,
-- its order, its arithmetic, and its guard messages are
-- byte-identical to the in-Plan code. The guards return
-- nil plus the message, which Plan forwards as its own
-- return, exactly as before. On success the stage returns
-- one table carrying every derived value the later stages
-- consume, including the possibly canonicalized snapshot
-- and frontier; Plan binds them to the same local names.
-- Its scratch state (edge index, raw graph views, bridge
-- sets, mode error, manifest) is internal and no longer
-- occupies Plan registers: Plan is now the pipeline
-- itself, five stage calls and their bindings.
local function preparePlanInputs(snapshot, frontier, data,
    tuning)
if snapshot == nil or frontier == nil or data == nil then
  return nil, "snapshot, frontier, and data are required"
end
if tuning == nil then return nil, "tuning is required" end
if Planner.evalTrace ~= nil then
  Planner.evalTrace.phase = "construct"
  Planner.evalTrace.position = 0
end
if snapshot.player == nil then return nil, "snapshot has no player" end
if snapshot.player.level == nil then
  return nil, "snapshot player has no level"
end
if snapshot.player.x == nil or snapshot.player.y == nil
    or snapshot.player.zoneId == nil then
  return nil, "snapshot player has no position"
end
-- Defaulted position (fix pass 18, capture F2): State records
-- a fabricated position in defaultsApplied, and that point
-- (zone 0, 50, 50) is not a measured position. It fails
-- validation with the same error as a nil position, mirroring
-- the TownStop check, instead of routing from a point that
-- does not exist.
if type(snapshot.defaultsApplied) == "table" then
  for _, key in ipairs(snapshot.defaultsApplied) do
    if key == "position" then
      return nil, "snapshot player has no position"
    end
  end
end
local modeErr = validateModes(snapshot.dungeonModes)
if modeErr ~= nil then return nil, modeErr end
local Eligibility = getEligibility()
if Eligibility == nil or type(Eligibility.BridgeValues) ~= "function"
    or type(Eligibility.DecayXp) ~= "function" then
  return nil, "Eligibility module not loaded"
end
local quests, prereqs, dungeons, travel, manifest = resolveData(data)
local dataVersion = manifest.data_version or data.dataVersion
if dataVersion == nil then
  return nil, "no known dataVersion in data"
end
if snapshot.dataVersion == nil then
  return nil, "snapshot has no dataVersion"
end
if snapshot.dataVersion ~= dataVersion then
  return nil, "stale dataVersion: snapshot has "
    .. tostring(snapshot.dataVersion) .. ", data has "
    .. tostring(dataVersion)
end
local tuningVersion = tuning.version or "unknown"
-- Fix pass 4, Wave 4 round 1 (F-4W4D-3): a snapshot whose
-- tuningVersion differs from the tuning table is refused the same
-- way. A tuning change was invisible to the planner even though
-- planHash includes the tuning version: probe A20 planned
-- identically with tuningVersion 9.9.9. The shipped snapshots
-- carry the tuning version (1.0.0), synced like the data version.
if snapshot.tuningVersion == nil then
  return nil, "snapshot has no tuningVersion"
end
if snapshot.tuningVersion ~= tuningVersion then
  return nil, "stale tuningVersion: snapshot has "
    .. tostring(snapshot.tuningVersion) .. ", tuning has "
    .. tostring(tuningVersion)
end

-- Fix pass 7 Wave A2 (party-sync F1, plan 1.7 steps 5-6): two-client
-- plan agreement. Both clients hold the same two player records but
-- sit in opposite seats, and planning from the local seat prices
-- and sequences from the local position, so mirrored snapshots
-- diverged. In duo mode the planner first canonicalizes the seat:
-- the two records are ordered by player name (level breaks a name
-- tie), and planning proceeds as if the first record were the
-- local player and the second the partner, whichever seat this
-- client actually occupies. Every later input (frontier, bridge
-- table, completed set, log, pins, hearth facts) comes from the
-- canonical records, so both clients compute the identical joint
-- snapshot and therefore the identical planHash. Solo planning is
-- untouched: this block runs only when a partner record exists.
local leaderModes = nil
-- Fix pass 8 (party-sync H1): the original partner record's
-- position completeness, captured before canonicalization swaps
-- the seats. A partner record with no position (the post-HELLO
-- window) marks the horizon as built on partial partner facts,
-- and a local pin defeated by that partner's skip is noted here
-- for the pinNotes channel (party-sync L3).
local duoPartial = false
local partnerSkipPinNotes = {}
-- Pin origin (fix pass 62): in duo, which player pinned each
-- quest, computed inside the reconciliation block below from
-- the two raw pin lists and the canonical order, so both
-- clients derive the identical map: a pin the canonical
-- player made is theirs, including a quest both players
-- pinned (the canonical player's pins lead the merged list).
-- The map feeds the step stamp (why is a planHash input, so
-- the stamp must agree byte for byte across clients) and the
-- non-hash pinOwner step field the Viewer relativizes. Solo
-- planning leaves it nil and keeps the old stamp.
local pinOrigin = nil
local callerView = { swapped = false, snapshot = snapshot, frontier = frontier }
if snapshot.partner ~= nil then
  local partner = snapshot.partner
  if partner.zoneId == nil or partner.x == nil
      or partner.y == nil then
    duoPartial = true
  end
  if snapshot.pinnedStops ~= nil
      and partner.skippedStops ~= nil then
    local skipName = partner.name or "Partner"
    for i = 1, #snapshot.pinnedStops do
      local qid = snapshot.pinnedStops[i]
      if partner.skippedStops[qid] then
        partnerSkipPinNotes[#partnerSkipPinNotes + 1] = {
          questId = qid,
          text = "Pinned stop " .. qid .. " was skipped by "
            .. skipName .. ".",
        }
      end
    end
  end
  local myName0 = (snapshot.player and snapshot.player.name) or "PlayerOne"
  local partnerName0 = partner.name or "Partner"
  -- Reconciliation step 4: the leader is named by the snapshot or
  -- the partner record when either carries it; the leader's mode
  -- map governs joint horizon scoring (see jointModes below).
  local leaderName = snapshot.leaderName or partner.leaderName
    or snapshot.partyLeaderName or partner.partyLeaderName
  if leaderName ~= nil then
    if leaderName == partnerName0 then
      leaderModes = partner.dungeonModes
    elseif leaderName == myName0 then
      leaderModes = snapshot.dungeonModes
    end
  end
  if leaderModes == nil then
    leaderModes = snapshot.leaderDungeonModes
      or partner.leaderDungeonModes
  end
  -- The local seat as a partner-style record, used when the
  -- canonical order puts the partner in the local seat.
  -- The local seat as a record, built by the authoritative
  -- projection (Corrective Program Pass 1): the one field
  -- list every reconstruction uses, so the canonical swap's
  -- view of this seat carries its professions, reputations,
  -- spell maps and completion-history confidence alongside
  -- the sets the old hand-built record carried (DR-R1-01,
  -- DR3-01, DR-R4-12).
  local localRecord = seatRecordFromSnapshot(snapshot,
    leaderName, leaderModes, myName0)
  -- Pins merge in canonical order: the canonical player's pins in
  -- their own order, then the other player's pins not already
  -- listed, so both clients order merged pins identically.
  local function mergedPins(first, second)
    local out, seen = {}, {}
    for _, list in ipairs({ first or {}, second or {} }) do
      for i = 1, #list do
        if not seen[list[i]] then
          seen[list[i]] = true
          out[#out + 1] = list[i]
        end
      end
    end
    return out
  end
  local partnerFirst = false
  if partnerName0 ~= myName0 then
    partnerFirst = partnerName0 < myName0
  elseif (partner.level or 0) ~= (snapshot.player.level or 0) then
    partnerFirst = (partner.level or 0) < (snapshot.player.level or 0)
  end
  -- Pin origin (fix pass 62): the canonical player's pins are
  -- attributed to the canonical player, the other player's
  -- remaining pins to them. Both clients hold both raw lists
  -- and compute partnerFirst from the same comparison, so the
  -- map is identical on both seats even when the canonical
  -- swap below does not run (partial partner facts).
  pinOrigin = {}
  local originFirst = partnerFirst and (partner.pinnedStops or {})
    or (snapshot.pinnedStops or {})
  local originFirstName = partnerFirst and partnerName0 or myName0
  local originSecond = partnerFirst and (snapshot.pinnedStops or {})
    or (partner.pinnedStops or {})
  local originSecondName = partnerFirst and myName0 or partnerName0
  for i = 1, #originFirst do
    if pinOrigin[originFirst[i]] == nil then
      pinOrigin[originFirst[i]] = originFirstName
    end
  end
  for i = 1, #originSecond do
    if pinOrigin[originSecond[i]] == nil then
      pinOrigin[originSecond[i]] = originSecondName
    end
  end
  -- The canonical swap runs only when the partner position is
  -- known (fix pass 8, party-sync H1): swapping in a positionless
  -- partner would put a fabricated position (the local player's)
  -- in the canonical seat. With partial partner facts the local
  -- seat plans as itself below, partner position dependent
  -- contributions are skipped, and the horizon is marked.
  if partnerFirst and not duoPartial then
    callerView.swapped = true
    -- The canonical seat's snapshot is the authoritative
    -- projection of the partner record (Corrective Program
    -- Pass 1), the construction fix pass 52's gate-fact list
    -- anticipated: every fact the record carries projects,
    -- including the spell cooldown and usability maps the
    -- old explicit list dropped for both seats (DR3-01) and
    -- the completion-history confidence (DR-R4-12). The
    -- duo-level fields (pins merged in canonical order, the
    -- resolved leader fields, the planning envelope) are
    -- stamped on top, as before.
    local eff = projectSeatSnapshot(partner, snapshot.player,
      partnerName0)
    eff.version = snapshot.version
    eff.stateVersion = snapshot.stateVersion
    eff.dataVersion = snapshot.dataVersion
    eff.tuningVersion = snapshot.tuningVersion
    eff.timeSeconds = snapshot.timeSeconds
    eff.committedHorizon = snapshot.committedHorizon
    eff.pinnedStops = mergedPins(partner.pinnedStops,
      snapshot.pinnedStops)
    eff.partner = localRecord
    eff.leaderName = leaderName
    eff.leaderDungeonModes = leaderModes
    -- Step D2.6: the rebuild is skipped when the
    -- equivalence predicate proves the incoming frontier
    -- already is the frontier eff produces (the two seats
    -- agree on every governing input); the predicate
    -- fails closed, so any doubt rebuilds as before.
    local Eligibility0 = getEligibility()
    if Eligibility0 ~= nil
        and type(Eligibility0.BuildFrontier) == "function"
        and not frontierReusable(Eligibility0, snapshot,
          eff, data) then
      frontier = Eligibility0.BuildFrontier(eff, data, tuning)
    end
    snapshot = eff
  else
    local eff = {}
    for k, v in pairs(snapshot) do eff[k] = v end
    eff.pinnedStops = mergedPins(snapshot.pinnedStops,
      not duoPartial and partner.pinnedStops or nil)
    eff.leaderName = leaderName
    eff.leaderDungeonModes = leaderModes
    -- Council pass 2, P2-4: the frontier rebuild the swap
    -- branch performs above is not optional on this branch.
    -- Without it the planner plans from the frontier Init
    -- built on the local snapshot, whose pin set is the local
    -- player's alone, so a pin the partner set never reaches
    -- the pin gates (Eligibility's off-island starter gate
    -- reads the pin set of the snapshot the frontier was
    -- built from) and the two clients commit different plans
    -- for the same shared state. Rebuilding from eff here
    -- makes the planning frontier a function of the canonical
    -- records and the merged pins on both seats, which is the
    -- invariant the canonicalization block states above.
    -- Step D2.6: the rebuild is skipped only when the
    -- equivalence predicate proves the incoming frontier
    -- already is the frontier eff produces (the merged pin
    -- set adds nothing the local set lacks and the leader
    -- resolution agrees); the predicate fails closed, so
    -- any doubt rebuilds and the P2-4 invariant holds
    -- either way, by recomputation or by proof.
    local Eligibility0 = getEligibility()
    if Eligibility0 ~= nil
        and type(Eligibility0.BuildFrontier) == "function"
        and not frontierReusable(Eligibility0, snapshot,
          eff, data) then
      frontier = Eligibility0.BuildFrontier(eff, data, tuning)
    end
    snapshot = eff
  end
end

-- Flight paths as a normalized set for the requires check: keys
-- compare by number when they look numeric, so JSON string keys
-- and Lua number keys match.
local flightPaths = {}
if snapshot.flightPaths ~= nil then
  for k in pairs(snapshot.flightPaths) do
    flightPaths[tonumber(k) or k] = true
  end
end

local rawEdges = travel.edges or {}
local rawNodes = travel.nodes or {}
local immutable = isImmutableData(data)
local edgeIndex = immutable and edgeIndexCache[rawEdges] or nil
if edgeIndex == nil or edgeIndex._nodes ~= rawNodes then
  edgeIndex = { _nodes = rawNodes }
  local zoneNodes = {}
  local zoneMultiNode = {}
  local hasNegEdge = false
  for _, node in pairs(rawNodes) do
    local zid = node and node.zone_id
    if zid ~= nil then
      local list = zoneNodes[zid]
      if not list then list = {} zoneNodes[zid] = list end
      list[#list + 1] = node
      if #list >= 2 then zoneMultiNode[zid] = true end
    end
  end
  for i = 1, #rawEdges do
    local edge = rawEdges[i]
    if edge.cost_seconds ~= nil and edge.cost_seconds < 0 then
      hasNegEdge = true
    end
    local fn = rawNodes[edge.from_node_id]
    local tn = rawNodes[edge.to_node_id]
    if fn ~= nil and tn ~= nil and fn.zone_id ~= nil and tn.zone_id ~= nil then
      local byTo = edgeIndex[fn.zone_id]
      if byTo == nil then
        byTo = {}
        edgeIndex[fn.zone_id] = byTo
      end
      local bucket = byTo[tn.zone_id]
      if bucket == nil then
        bucket = {}
        byTo[tn.zone_id] = bucket
      end
      bucket[#bucket + 1] = edge
    end
  end
  edgeIndex._zoneMultiNode = zoneMultiNode
  edgeIndex._zoneNodes = zoneNodes
  edgeIndex._hasNegEdge = hasNegEdge
  if immutable then edgeIndexCache[rawEdges] = edgeIndex end
end

local hasClassShortcuts =
  Planner.snapshotKnowsClassShortcut(snapshot)

local ctx = {
  snapshot = snapshot,
  data = data,
  quests = quests,
  prereqs = prereqs,
  dungeons = dungeons,
  travel = travel,
  edgeIndex = edgeIndex,
  zoneMultiNode = edgeIndex._zoneMultiNode,
  -- The open factor must be a lower bound in instance areas too.
  walkNodes = not snapshot.partner and not hasClassShortcuts
    and not edgeIndex._hasNegEdge and (tuning.groundFactorOpen or -1) >= 0
    and (tuning.groundFactorIndoor or 2) >= tuning.groundFactorOpen
    and (tuning.flightBaseSeconds or 0) >= 0 and (tuning.boatDefaultSeconds or 0) >= 0
    and (tuning.lethalZonePenaltySeconds or 0) >= 0
    and (tuning.lethalZoneExtraSecondsPerLevel or 0) >= 0
    and edgeIndex._zoneNodes or nil,
  hasNegEdge = edgeIndex._hasNegEdge,
  hasClassShortcuts = hasClassShortcuts,
  tuning = tuning,
  modes = snapshot.dungeonModes or {},
  flightPaths = flightPaths,
  -- Router view of the data for cross-zone leg pricing (fix
  -- pass 9 Wave B, F04): the travel graph plus the offline
  -- pairs table and the zone table (names and per-axis
  -- dimensions, F07), in the shape TravelRouter.SolveRoute
  -- reads. Built from the same data argument as everything
  -- else in this ctx, so a data double shapes the router the
  -- same way it shapes the direct pricing.
  -- The router view comes from the router's own constructor
  -- (Gemini pass B, G04), the same one Eligibility and
  -- TownStop use: it carries the manifest and the data
  -- version beside the graph tables, so the live planner
  -- fails closed on entrance-less dungeons and shares the
  -- router cache generation Init's solves use.
  routerData = Planner.routerDataFor(data),
  zoneDims = data.zones ~= nil
    and data.zones.zone_dimensions or nil,
  -- Memo of router-priced cross-zone legs for this Plan call,
  -- keyed in routerLegSeconds. Fresh per call: flight paths and
  -- faction are inputs to the key, never assumed stable across
  -- calls.
  legMemo = {},
  -- Hearth use in this horizon only: set when a taken step spends
  -- it, read by legSeconds. Fresh on every Plan call, never stored.
  hearthSpent = false,
  -- The partner's own hearth use in this horizon (fix pass 45,
  -- P1.4c): the two stones are separate, so the partner pricing
  -- context (enterPartnerCtx below) exchanges hearthSpent with
  -- this field instead of sharing one flag across both players.
  partnerHearthSpent = false,
  -- Shortcut spell spends in this horizon (Gemini pass B),
  -- the hearth discipline made time-aware: shortcutSpentAt is
  -- the ACTIVE seat's map of spell to the modeled elapsed
  -- second it was spent at, partnerShortcutSpentAt the other
  -- seat's, exchanged by enterPartnerCtx with the hearth bit;
  -- shortcutElapsed is the horizon's joint modeled travel
  -- clock both seats' recast rules read. Fresh per Plan call.
  shortcutSpentAt = nil,
  partnerShortcutSpentAt = nil,
  shortcutElapsed = 0,
}
-- The joint (leader) dungeon mode map, resolved once here in
-- the leaderModes or ctx.modes shape the jointModes local
-- below uses (fix pass 45, P1.4d), stored on ctx for the
-- module-level readers that cannot see that local: legSeconds
-- reads it for dungeon entry authorization (fix pass 46).
-- Solo planning has no leader map, so this is ctx.modes
-- itself and solo behavior is unchanged.
ctx.jointModes = leaderModes or ctx.modes
-- String keys from a JSON-decoded snapshot are normalized here so a
-- direct Core call sees the same completed set as the harness stub.
-- The normalization is cached per source table (cachedNumberKeys
-- above): rebuilding it on every Plan call is the W4-2 F1 cost.
local completedSet = cachedNumberKeys(snapshot.completedQuests)
local player = snapshot.player
local logMap = {}
local logSet = {}
if snapshot.questLog then
  for i = 1, #snapshot.questLog do
    local entry = snapshot.questLog[i]
    logMap[entry.questId] = entry
    logSet[entry.questId] = true
  end
end
local pinnedSet = {}
if snapshot.pinnedStops then
  for i = 1, #snapshot.pinnedStops do
    pinnedSet[snapshot.pinnedStops[i]] = true
  end
end

local maxBand = tuning.maxBandLevel
  or ((manifest.band == "1-60") and 60 or 10)
-- Frontier restricted bridge call (Wave 3, Part A): Plan reads
-- bridge entries only for fact quest ids (traced below), and
-- local facts are built only from frontier.eligible, so the
-- local call is restricted to that set. Read sites: the facts
-- loop (bridgeValues[qid] for eligible qid), the cluster
-- scoring loop (addTargets reads bridgeValues[qid] only for
-- fact qids), and the why builder (bridgeValues[fact.questId]
-- for emitted steps, a subset of facts). No other read exists.
local localBridgeSet = {}
for i = 1, #(frontier.eligible or {}) do
  localBridgeSet[frontier.eligible[i]] = true
end
local bridgeValues = Eligibility.BridgeValues(snapshot, data,
  tuning, localBridgeSet, true)
local partner = snapshot.partner
local partnerName = (partner and partner.name) or "Partner"
local myName = (snapshot.player and snapshot.player.name) or "PlayerOne"
local partnerEligibleSet = nil
local partnerEligibleList = nil
local unresolvedShareSet = nil
local partnerBridgeValues = nil
local partnerCompletedSet = nil
local partnerLogMap = nil
local partnerPos = nil
local partnerLevel = player.level
local partnerFlightPaths = nil
local partnerPricingSnap = nil
local localEligibleSet = {}
for i = 1, #(frontier.eligible or {}) do
  localEligibleSet[frontier.eligible[i]] = true
end
if partner ~= nil then
  partnerLevel = partner.level or player.level
  -- Partner-owned frontier inputs (party-sync F9): the partner
  -- pseudo-snapshot carries the partner's own flight paths, skips,
  -- and pins (Wave A1 puts them on the partner record). A field
  -- genuinely absent from the record falls back to an empty table,
  -- never to the local player's facts: The partner's eligibility must
  -- not be computed as if they had the local flight paths or had
  -- skipped the same quests as the local player.
  -- The partner seat's pricing snapshot is the authoritative
  -- projection of the partner record (Corrective Program
  -- Pass 1), replacing the hand-built pseudo-snapshot whose
  -- field list dropped the partner's professions,
  -- reputations and spell completeness, so her gates read
  -- unresolved here and the shared classification was
  -- withheld (DR-R1-01, DR4-02). The nested partner record
  -- (the canonical seat, from this snapshot) is the same
  -- projection in record shape; Eligibility's partner-facts
  -- leg reads it. A field genuinely absent from the record
  -- falls back to an empty table, never to the local
  -- player's facts: The partner's eligibility must not be
  -- computed as if they had the local flight paths or had
  -- skipped the same quests as the local player.
  partnerPricingSnap = projectSeatSnapshot(partner, player,
    partnerName)
  partnerPricingSnap.stateVersion = snapshot.stateVersion or 0
  partnerPricingSnap.dataVersion = snapshot.dataVersion
  partnerPricingSnap.tuningVersion = snapshot.tuningVersion
  partnerPricingSnap.partner =
    seatRecordFromSnapshot(snapshot, nil, nil, myName)
  partnerFlightPaths = {}
  for k in pairs(partnerPricingSnap.flightPaths) do
    partnerFlightPaths[tonumber(k) or k] = true
  end
  local pFrontier = Eligibility.BuildFrontier(partnerPricingSnap, data, tuning)
  ctx.partnerCleanupValued = pFrontier and pFrontier.cleanupValued or nil
  callerView.partnerFrontier = pFrontier
  callerView.partnerFlightPaths = partnerFlightPaths
  callerView.partnerPricingSnap = partnerPricingSnap
  partnerEligibleSet = {}
  partnerEligibleList = (pFrontier and pFrontier.eligible) or {}
  -- Partner bridge table (Wave 3, Part A): partner facts are
  -- built only from partnerEligibleList, and every partner
  -- bridge read in Plan is for a fact quest id (the partner
  -- facts loop, the cluster loop's partner addTargets for fact
  -- qids, shared or partner owned). The table itself comes from
  -- BuildFrontier, whose internal BridgeValues call cannot be
  -- restricted to the eligible set: BuildFrontier reads bridge
  -- values for every hard gate passing candidate, including
  -- trivial candidates that end up blocked rather than
  -- eligible, and that classification decides the eligible set
  -- itself. The partner table is therefore the unrestricted
  -- superset table, which the Part A cache rule expressly
  -- allows to serve frontier restricted reads.
  partnerBridgeValues = (pFrontier and pFrontier.bridgeValues) or {}
  for i = 1, #partnerEligibleList do
    partnerEligibleSet[partnerEligibleList[i]] = true
  end
  -- Unverifiable acceptance gates (fix pass 18, planner
  -- F-1): shared classification below must not assert Both
  -- for a quest whose acceptance gate either seat's fact set
  -- cannot verify. A quest a seat holds in the log never
  -- appears in that seat's unresolved list (the availability
  -- gates do not re-block logged quests), so a held quest
  -- can still be shared.
  -- Fix pass 48 (Opus intake D1): the set is built from the
  -- four acceptance-fact gates only (required_skill,
  -- required_min_rep, required_max_rep, required_spell).
  -- The old build took every unresolved entry, so a quest
  -- whose minimum level is merely UNKNOWN (an XP-table gap,
  -- 1,344 of 6,080 source quests) could never be shared even
  -- when both players plainly meet the quest's own level:
  -- level uncertainty is not an acceptance fact, and the
  -- level window already runs on the quest's shipped level
  -- for both players. The remaining unresolved kinds
  -- (min_level, required_specialization, required_ranks)
  -- likewise state no acceptance fact.
  -- Corrective Program Pass 1: the set folds BOTH frontiers.
  -- Before the authoritative projection, the partner
  -- frontier was built from a fact-free pseudo-snapshot, so
  -- every gated quest was unresolved there and this set
  -- withheld Both in both orientations by construction (the
  -- masking DR4-02 named). With both frontiers now computed
  -- from the seats' real facts, the partner frontier alone
  -- no longer covers the case the F-1 rule exists for: when
  -- the unverifiable seat is the CANONICAL seat, its
  -- unresolved gates live in the main frontier, and asserting
  -- Both there would claim a pickup that seat cannot be
  -- verified for. Folding the canonical frontier's entries
  -- in, under the same fp48 filter, keeps the F-1 rule seat-
  -- symmetric: Both is asserted exactly when both seats'
  -- gates resolve.
  unresolvedShareSet = {}
  local shareBlocking = {
    required_skill = true, required_min_rep = true,
    required_max_rep = true, required_spell = true,
  }
  local function foldUnresolved(f)
    if f == nil or f.unresolved == nil then return end
    for i = 1, #f.unresolved do
      local entry = f.unresolved[i]
      for j = 1, #(entry.gates or {}) do
        if shareBlocking[entry.gates[j]] then
          unresolvedShareSet[entry.questId] = true
          break
        end
      end
    end
  end
  foldUnresolved(pFrontier)
  foldUnresolved(frontier)
  partnerCompletedSet = cachedNumberKeys(partner.completedQuests)
  partnerLogMap = {}
  if partner.questLog ~= nil then
    for i = 1, #partner.questLog do
      local entry = partner.questLog[i]
      partnerLogMap[entry.questId] = entry
    end
  end
  -- The partner position is a fact, never a substitution (fix
  -- pass 8, party-sync H1): an incomplete partner position stays
  -- unknown, so partner travel pricing and the split penalty
  -- geometry that read partnerPos are skipped, and the horizon
  -- is marked as built on partial partner facts.
  local seat = partnerPricingSnap.player
  if seat.zoneId ~= nil and seat.x ~= nil and seat.y ~= nil then
    partnerPos = { zoneId = seat.zoneId, x = seat.x, y = seat.y }
  else
    duoPartial = true
  end
end
local from = { zoneId = player.zoneId, x = player.x, y = player.y }
local effLevel = (partner ~= nil)
  and math.min(player.level, partnerLevel) or player.level
ctx.callerView = callerView
return {
  Eligibility = Eligibility, bridgeValues = bridgeValues,
  completedSet = completedSet, ctx = ctx,
  dataVersion = dataVersion, dungeons = dungeons,
  duoPartial = duoPartial, effLevel = effLevel,
  flightPaths = flightPaths, from = from,
  frontier = frontier, leaderModes = leaderModes,
  localEligibleSet = localEligibleSet, logMap = logMap,
  logSet = logSet, maxBand = maxBand, myName = myName,
  partner = partner, partnerBridgeValues = partnerBridgeValues,
  partnerCompletedSet = partnerCompletedSet,
  partnerEligibleList = partnerEligibleList,
  partnerEligibleSet = partnerEligibleSet,
  partnerFlightPaths = partnerFlightPaths,
  partnerLevel = partnerLevel, partnerLogMap = partnerLogMap,
  partnerName = partnerName, partnerPos = partnerPos,
  partnerPricingSnap = partnerPricingSnap,
  partnerSkipPinNotes = partnerSkipPinNotes,
  unresolvedShareSet = unresolvedShareSet,
  pinOrigin = pinOrigin, pinnedSet = pinnedSet,
  player = player, prereqs = prereqs, quests = quests,
  snapshot = snapshot, travel = travel,
  tuningVersion = tuningVersion,
}
end

-- Count local pickup options for the caller. Leveling one character
-- does not advance the other seat. Keep the ordinary pickup ceiling
-- and do not promise an item drop or two mutually exclusive choices.
local function localUnlocks(ctx, blocked, excluded, solo)
  local snap, tuning = ctx.snapshot, ctx.tuning
  local player = snap.player
  if #(snap.questLog or {}) >= (tuning.questLogMaxSlots or 20) then return 0 end
  local level = player.level + 1
  if not solo then
    if not snap.partner or not snap.partner.level then return 0 end
    level = math.min(level, snap.partner.level)
  end
  local limit = level + combatWindowFor(level, not solo, tuning)
  local band = tuning.maxBandLevel or ((ctx.data.manifest or {}).band == "1-60" and 60 or 10)
  local ids = {}
  local function consider(id)
    local q = ctx.quests[id]
    if q and (q.giver_zone_id or q.zone_id) == player.zoneId
        and q.giver_x and q.giver_y and q.giver_kind ~= "item"
        and (q.min_level or 1) <= player.level + 1
        and (q.quest_level or q.level or 1) <= limit
        and (q.level or q.quest_level or 1) <= band and q.in_band ~= false then
      ids[#ids + 1] = id
    end
  end
  for _, b in ipairs(blocked) do
    if b.reason == "below min level" or b.reason == "quest level too high" then
      consider(b.questId)
    end
  end
  -- Non-combat pickups can be eligible already but outside the
  -- planner bound. Only the solo exclusions belong to one seat.
  if solo then
    for _, b in ipairs(excluded) do
      if b.reason == "pickup above level bound" then consider(b.questId) end
    end
  end
  if #ids < 2 then return 0 end
  local check = getEligibility().NextLevelPickupCheck(snap, ctx.data, tuning)
  local count, taken = 0, {}
  for _, id in ipairs(ids) do
    local q = ctx.quests[id]
    local group = q.exclusive_group_id
    if not taken[group] and check(id) and not hasUnplacedObjective(id, q, ctx) then
      if group then taken[group] = true end
      count = count + 1
    end
  end
  return count
end

local function assemblePlan(facts, bandHeldOut, bridgeValues,
    clusters, completedSet, ctx, dataVersion,
    dingTurnInActive, dungeons, duoPartial, eligibleIds,
    excluded, factsSig, flightPaths, from, frontier,
    heldGeneration, heldQuestId, hub, leaderModes, logMap,
    logSet, ordered,
    overlapRadius, partner, partnerLogMap, partnerName,
    partnerSkipPinNotes, pickupBoundCap, pickupBoundLevel,
    pinOrigin, pinnedSet, player, prev, quests, snapshot,
    travel, tuning, tuningVersion)
if Planner.evalTrace ~= nil then
  Planner.evalTrace.phase = "assemble"
end

-- Retention witness (Council Pass 4): the hold is named only
-- when the held quest actually reached the published horizon;
-- a hold the ordering could not place stays silent rather than
-- claiming a retention that did not happen.
local retentionNoted = false
if heldQuestId ~= nil then
  for _, fact in ipairs(ordered) do
    if fact.questId == heldQuestId then
      retentionNoted = true
      break
    end
  end
end

-- F10 (fix pass 4, round 2): a pinned stop that was not taken
-- surfaces its reason in the horizon why instead of silently
-- doing nothing. A pin is an explicit user action. Only the
-- causes the planner can name get a note: no travel path (the
-- quest was held out of the facts for it), a blocked trivial
-- leaf (the frontier blocks it as a low-XP leaf), and (fix
-- pass 18, planner B-1) the repeatable and event pollution
-- gates, which a pin cannot override. Fix pass 27 adds the
-- dungeon causes: an entrance or exit the planner cannot
-- price, and a dungeon held Off at the frontier, which never
-- reaches the facts at all. A pin not
-- taken for any other cause stays unnamed, as before. The notes
-- are carried to the why construction below, ahead of the
-- generic held-out notes, so the reason for an explicit user
-- action is the note the 140 character why limit keeps.
local pinNotes = {}
-- Normal snapshots carry an empty list. Building the reason maps
-- would copy every blocked quest even when no note can be emitted.
if snapshot.pinnedStops ~= nil
    and (#snapshot.pinnedStops > 0 or #partnerSkipPinNotes > 0) then
  local takenIds = {}
  for _, fact in ipairs(ordered) do takenIds[fact.questId] = true end
  local excludedReason = {}
  for i = 1, #excluded do
    local id = excluded[i].questId
    if pinnedSet[id] then excludedReason[id] = excluded[i].reason end
  end
  local blockedReason = {}
  for i = 1, #(frontier.blocked or {}) do
    local id = frontier.blocked[i].questId
    if pinnedSet[id] then blockedReason[id] = frontier.blocked[i].reason end
  end
  local dungeonGatedSet = {}
  for i = 1, #(frontier.dungeonGated or {}) do
    local id = frontier.dungeonGated[i]
    if pinnedSet[id] then dungeonGatedSet[id] = true end
  end
  local notedPins = {}
  for i = 1, #snapshot.pinnedStops do
    local qid = snapshot.pinnedStops[i]
    if not takenIds[qid] then
      if excludedReason[qid] == "no travel path to objective" then
        pinNotes[#pinNotes + 1] =
          "Pinned stop " .. qid .. " has no travel path."
        notedPins[qid] = true
      elseif excludedReason[qid] == "dungeon entrance unreachable" then
        pinNotes[#pinNotes + 1] =
          "Pinned stop " .. qid
          .. " cannot reach its dungeon entrance."
        notedPins[qid] = true
      elseif excludedReason[qid] == "dungeon exit unreachable" then
        pinNotes[#pinNotes + 1] =
          "Pinned stop " .. qid .. " cannot leave its dungeon."
        notedPins[qid] = true
      elseif dungeonGatedSet[qid] then
        -- A pinned dungeon quest whose dungeon is Off never
        -- reaches the facts; name the gate instead of dropping
        -- the pin silently (fix pass 27).
        local quest = quests[qid]
        local dungeon = quest and dungeons[quest.dungeon_id]
        if dungeon ~= nil and dungeon.name ~= nil then
          pinNotes[#pinNotes + 1] =
            "Pinned stop " .. qid .. " is in " .. dungeon.name
            .. ", which is set to Off."
        else
          pinNotes[#pinNotes + 1] =
            "Pinned stop " .. qid
            .. " is held by a dungeon set to Off."
        end
        notedPins[qid] = true
      elseif blockedReason[qid] ==
          "low XP leaf, no downstream unlock" then
        pinNotes[#pinNotes + 1] =
          "Pinned stop " .. qid .. " is a blocked leaf."
        notedPins[qid] = true
      elseif blockedReason[qid] == "repeatable quest" then
        -- Fix pass 18, planner B-1: a pin does nothing for a
        -- repeatable quest (the pin exception exists only for
        -- the group gate), and the pin note now says so
        -- instead of failing silently.
        pinNotes[#pinNotes + 1] =
          "Pinned stop " .. qid .. " is a repeatable quest."
        notedPins[qid] = true
      elseif blockedReason[qid] == "event quest" then
        pinNotes[#pinNotes + 1] =
          "Pinned stop " .. qid .. " is an event quest."
        notedPins[qid] = true
      end
    end
  end
  -- Party-sync L3 (fix pass 8): a pin the partner's skip defeated
  -- is named for the pinning player through this same channel.
  -- The notes were captured from the original local snapshot
  -- before canonicalization, so they fire only on the seat that
  -- pinned the quest, never on the seat that skipped it.
  for i = 1, #partnerSkipPinNotes do
    local entry = partnerSkipPinNotes[i]
    if not takenIds[entry.questId]
        and not notedPins[entry.questId] then
      pinNotes[#pinNotes + 1] = entry.text
      notedPins[entry.questId] = true
    end
  end
end

local steps = {}
for _, fact in ipairs(ordered) do
  local why = nil
  -- Pin origin (fix pass 62): in duo the stamp names the
  -- player who pinned the quest, identically on both clients
  -- (why is a planHash input); the Viewer rewrites its own
  -- player's name to "you" for display. pinOwner rides the
  -- step as a non-hash field for that relativization and for
  -- the block member markers. Solo keeps the old stamp and
  -- no pinOwner.
  local stepPinOwner = nil
  if retentionNoted and fact.questId == heldQuestId then
    why = "Held from the previous plan: its window closes at this level."
  elseif pinnedSet[fact.questId] then
    if pinOrigin ~= nil then
      stepPinOwner = pinOrigin[fact.questId]
    end
    if stepPinOwner ~= nil then
      why = "Pinned by " .. stepPinOwner .. "."
    else
      why = "Pinned by you."
    end
  elseif fact.outingKind == "hearthHub" then
    why = "Use your Hearthstone to reach several nearby pickups sooner."
  elseif fact.outingKind == "beforeHearth" then
    why = "Pick up this delivery before leaving. It pays sooner than the other trip."
  elseif fact.outingKind == "beforeDelivery" then
    why = "Finish the nearby work before leaving for " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "fieldUnlock" then
    why = "Finish this quest to unlock another objective near " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "outboundMessage" then
    why = "Collect the nearby rewards together. Save " .. quests[fact.circuitQuestId].name .. " for the next trip out."
  elseif fact.outingKind == "returnDelivery" then
    why = "Finish here first. Pick up " .. quests[fact.outingWitness].name .. " for the return to turn in " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "rewardOrder" then
    why = "Turn this in before heading to the two rewards near " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "pairedLetters" then
    why = "Pick this up for the same trip as " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "onReturn" then
    why = "Pick this up on the way back to turn in " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "unlockDelivery" then
    why = "Turn this in first to unlock a delivery near " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "fieldCircuit" then
    why = "Do this stop first to avoid doubling back for " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "nearReward" then
    why = "Turn this in on the way to " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "fieldSweep" then
    why = "Finish this objective before returning to turn in " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "sharedDrop" then
    why = "Stay here for the remaining objective on the same enemies before turning in " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "sharedTarget" then
    why = "Pick this up before fighting the same enemies for " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "localTrip" then
    why = "Join the collection and delivery on one trip through this area."
  elseif fact.outingKind == "expiringPair" then
    why = "Pick this up with " .. quests[fact.outingWitness].name .. " before both rewards lose XP."
  elseif fact.outingKind == "beforeBoard" then
    why = "Pick up the local delivery before the longer trip for " .. quests[fact.outingWitness].name .. "."
  elseif fact.outingKind == "flightDelivery" then
    why = "Take this delivery before flying out. The recipient is near " .. quests[fact.outingWitness].name .. "."
  elseif fact.outingKind == "passingBatch" then
    why = "Pick this up nearby before heading to " .. quests[fact.outingWitness].name .. "."
  elseif fact.outingKind == "zoneVisit" then
    why = "Pick this up first to fit more work into the visit before " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "fieldGiver" then
    why = "Pick this up on the way to the same area as " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "returnVisit" then
    why = "Finish the nearby work before returning to " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "terrainTrip" then
    why = "Take this stop first to shorten the trip through your remaining quests."
  elseif fact.outingKind == "stock" then
    why = "Pick this up now for a later visit with " .. quests[fact.outingWitness].name .. "."
  elseif fact.outingKind == "tripStop" then
    why = "Make this stop on the way to " .. quests[fact.outingWitness].name .. "."
  elseif fact.outingKind == "milestone" then
    why = "Do your new class quest first. It finishes sooner than the round trip for " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "field" then
    why = "Pick up before leaving to share the field work with " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "departure" then
    why = "Take " .. quests[fact.outingWitness].name .. " on the way back to town to avoid a second trip."
  elseif fact.outingKind == "returnMessage" then
    why = "Pick up this delivery before returning for " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "sameGiver" then
    why = "Pick this up with " .. quests[fact.outingWitness].name .. " so you can go straight to the objective later."
  elseif fact.outingKind == "localLoop" then
    why = "Finish this nearby job before flying out for " .. quests[fact.circuitQuestId].name .. "."
  elseif fact.outingKind == "mail" then
    why = "Pick this up before departure to combine the deliveries."
  elseif fact.outingKind == "messages" then
    why = "Deliver here first. You can pick up " .. quests[fact.outingWitness].name .. " at the same stop."
  elseif fact.outingKind == "shortfall" then
    why = "Finish this first to help unlock " .. quests[fact.outingWitness].name .. " on the next trip."
  elseif fact.outingKind == "arrival" then
    why = "Finish this area before delivering " .. quests[fact.circuitQuestId].name .. " and picking up " .. quests[fact.outingWitness].name .. "."
  elseif fact.outingKind == "round" then
    why = "Take this delivery first. " .. quests[fact.outingWitness].name .. " brings you back here."
  elseif fact.outingKind == "port" then
    why = "Deliver on the way to local work and return to port before sailing."
  elseif fact.outingKind == "inbound" then
    why = "Deliver on arrival to unlock " .. quests[fact.outingWitness].name .. " during the same visit."
  elseif fact.outingKind == "level" then
    why = "Level first to share a field visit with " .. quests[fact.outingWitness].name .. "."
  elseif fact.bagDelivery then
    why = "All listed items are in your bags. Confirm the hand-in with the giver."
  elseif fact.resumedTrip then
    why = "Resume the trip after collecting on the way."
  elseif fact.levelFirst then
    why = "Level up on a local delivery before making a long collection trip."
  elseif ctx.carryTrip and fact.questId==ctx.carryTrip.questId and fact.kind=="Accept" then
    why = "Pick up now for a later visit with " .. (quests[ctx.carryTrip.field].name or "nearby work") .. "."
  elseif fact.isBridge then
    -- A partner-only source need not occur on the local frontier.
    local bridge = fact.partnerBridge or bridgeValues[fact.questId]
    local targetName = nil
    if bridge ~= nil and bridge.targets ~= nil then
      local bestXp = nil
      for i = 1, #bridge.targets do
        local target = bridge.targets[i]
        if bestXp == nil or target.xp > bestXp then
          bestXp = target.xp
          local targetQuest = quests[target.questId]
          if targetQuest ~= nil then targetName = targetQuest.name end
        end
      end
    end
    if targetName ~= nil then
      why = "Bridge: unlocks " .. targetName .. "."
    else
      why = "Bridge: unlocks a later chain."
    end
  elseif fact.kind == "TurnIn" then
    if dingTurnInActive and fact.zoneId == player.zoneId
        and not fact.ownerPartner and player.xp and player.xpMax
        and player.xp + (fact.xpValue or 0) >= player.xpMax then
      why = "Ready to turn in (dings level " .. (player.level + 1) .. ")."
    elseif dingTurnInActive and partner and partner.xp and partner.xpMax
        and (fact.ownerPartner or fact.duoBucket == "shared")
        and partner.xp + (fact.ownerPartner and fact.xpValue or fact.partnerXpValue or 0)
          >= partner.xpMax then
      why = "Ready to turn in (" .. (partner.name or "partner") .. " dings)."
    else
      why = "Ready to turn in."
    end
  elseif fact.quest.dungeon_id ~= nil then
    local dungeon = dungeons[fact.quest.dungeon_id]
    local name = fact.quest.dungeon_id
    if dungeon ~= nil and dungeon.name ~= nil then name = dungeon.name end
    why = "Dungeon quest: " .. name .. "."
  elseif fact.kind == "Accept" then
    -- The card title already shows the quest name (fix pass 9,
    -- design judgment D1), so when the step target is the
    -- starter entity the why names who to pick up from, not the
    -- quest again. When the target fell back to the quest name
    -- itself (no giver name on the record), the why keeps the
    -- long-standing form.
    if fact.targetName ~= nil and fact.quest ~= nil
        and fact.targetName ~= fact.quest.name then
      why = "Pick up from " .. fact.targetName .. "."
    else
      why = "Pick up " .. fact.targetName .. "."
    end
  else
    why = "Work on " .. fact.targetName .. "."
  end
  local stepAssignee = fact.assignee or "PlayerOne"
  local duoNote = ""
  if partner ~= nil then
    if fact.duoBucket == "shared" then
      duoNote = " Shared with " .. partnerName .. "."
    elseif fact.duoBucket == "catchup" then
      duoNote = " Catch-up for " .. stepAssignee .. "."
    end
  end
  -- Per-step planned XP and cluster (fix pass 8, routing-core
  -- F4 and F5): Hysteresis.horizonXpTotal sums the step xp field
  -- for its no-less-work guard, and Hysteresis.stepCluster reads
  -- the step cluster field for the tactical classification. The
  -- XP is the step quest's decayed XP for its assignee: a shared
  -- step sums both characters' decayed XP, a partner owned step
  -- carries the partner's decayed XP (its fact xpValue already
  -- is), and an unknown XP quest contributes zero. The cluster
  -- is the fact's cluster id; the "none" sentinel for a quest
  -- with no cluster is emitted as no field, so two unclustered
  -- steps never read as the same cluster.
  local stepXp = fact.xpValue or 0
  if fact.duoBucket == "shared" then
    stepXp = stepXp + (fact.partnerXpValue or 0)
  end
  -- Group flag (fix pass 10 Wave 2): a step whose quest the
  -- data stamps is_group carries group = true, so the Viewer
  -- can mark it and a solo player is never surprised by an
  -- elite target. Not a planHash input: hashSteps reads named
  -- fields only, so the flag never changes plan agreement.
  local stepQuest = quests[fact.questId]
  -- Pickup danger flag (fix pass 55, scaled to <= +3 in fix pass 57):
  -- a pinned pickup the sanity bound would have excluded carries
  -- pickupDanger, so the Viewer can warn on the step.
  local stepQuestLevel = stepQuest ~= nil
    and (stepQuest.quest_level or stepQuest.level) or nil
  local pickupDanger = (pinnedSet[fact.questId]
    and fact.kind == "Accept"
    and stepQuestLevel ~= nil
    and stepQuestLevel > pickupBoundLevel + pickupBoundCap) or nil
  -- Zone-level drop name (Council Pass 5 step 3): the instance
  -- the step's item drops in, carried on the step so the card
  -- can name it without a data lookup.
  local dropDungeonName = nil
  if fact.dropDungeonId ~= nil then
    local dropDungeon = dungeons[fact.dropDungeonId]
    dropDungeonName = dropDungeon and dropDungeon.name or nil
  end
  steps[#steps + 1] = {
    questId = fact.questId,
    objectiveIndex = fact.objectiveIndex,
    itemId = fact.itemId,
    stepKind = fact.kind,
    bagDelivery = fact.bagDelivery,
    group = (stepQuest ~= nil and stepQuest.is_group) or nil,
    exhaustedAwaitingReady = fact.exhaustedAwaitingReady,
    protectedWork = fact.protectedWork,
    -- A projection at selection time, never a renewable hold.
    circuitQuestId = fact.circuitQuestId,
    circuitSaving = fact.circuitSaving,
    outingWitness = fact.outingWitness,
    pickupDanger = pickupDanger,
    -- Pin origin (fix pass 62): the player who pinned this
    -- step's quest in duo, nil solo or unpinned. Not a
    -- planHash input: hashSteps reads named fields only.
    pinOwner = stepPinOwner,
    -- Retention stamp (Council Pass 4): this step is the
    -- active hold from the previous committed horizon, so
    -- /fg why can name the hold and its release condition
    -- (contract R11). Not a planHash input: hashSteps reads
    -- named fields only.
    heldFromPrevPlan = (retentionNoted
      and fact.questId == heldQuestId) or nil,
    -- Renewal generation of the hold (corrective pass 3,
    -- G7): the witness the NEXT replan's derivation reads
    -- to bound renewal. Not a planHash input, on the same
    -- named-fields ground as the stamp above.
    heldGeneration = (retentionNoted
      and fact.questId == heldQuestId) and heldGeneration
      or nil,
    xp = stepXp,
    cluster = (fact.cluster ~= nil and fact.cluster ~= "none")
      and fact.cluster or nil,
    targetName = fact.targetName,
    targetNpcName = fact.targetNpcName,
    targetKind = fact.targetKind,
    zoneId = fact.zoneId,
    x = fact.x,
    y = fact.y,
    why = why .. duoNote,
    autoAcceptAllowed = false,
    assignee = stepAssignee,
    duoBucket = fact.duoBucket,
    -- The travel the planner chose for this leg: "ground",
    -- "flight", "boat", "zeppelin", "dungeon", "portal",
    -- "teleport", or "hearth".
    travelMethod = fact.travelMethod,
    -- Per-seat approach methods on a shared step
    -- (corrective pass 9, V5 Stage F; DR-R4-11
    -- publication): travelMethod is the joint (determining)
    -- seat's method; this map, keyed by player name,
    -- carries each seat's own modeled approach method so
    -- Init can publish per-seat travel instructions. Not a
    -- planHash input: hashSteps reads named fields only.
    approachMethods = fact.approachMethods,
    -- Zone-level drop (Council Pass 5 step 3): this step's
    -- objective is farm-in-zone work in the named instance.
    -- The step names the dropper (targetNpcName), the item
    -- (targetName), and the instance (dropZoneName), and
    -- carries no coordinate the data does not have. Not
    -- planHash inputs: hashSteps reads named fields only.
    zoneDrop = fact.dropDungeonId ~= nil or nil,
    dropDungeonId = fact.dropDungeonId,
    dropZoneName = dropDungeonName,
    estimatedSeconds = (fact.orderedTravel or fact.travel)
      + fact.completion + (fact.remainingTravel or 0),
    -- The lethality penalty component inside
    -- estimatedSeconds (corrective pass 4, P3; DR3-06):
    -- accounted separately so displays can present travel
    -- time net of the risk penalty. The combined
    -- estimatedSeconds above is unchanged.
    penaltySeconds = fact.travelPenalty or 0,
  }
  -- Same-quest objective consolidation (fix pass 63): a work
  -- step whose quest has co-located unfinished objectives
  -- carries them as block members in the fix pass 58 shape,
  -- flagged sameQuest, so the card shows every objective of
  -- the stop together and the step reads as one job. The
  -- lead member is the picked objective (the step's own);
  -- the rest follow in objective order. The members are
  -- non-hash metadata like the cross-quest block: the step's
  -- own fields (target, seconds, XP) already price the whole
  -- quest, because the fact's completion time sums every
  -- unfinished objective, so consolidation regroups the
  -- presentation and adds or removes no work. The step is
  -- stamped consolidated: Init keys its identity on the
  -- quest alone (see horizonStepKey), so the step persists
  -- while the pick walks between members and while members
  -- complete one by one.
  if fact.groupObjectives ~= nil then
    local step = steps[#steps]
    local quest = fact.quest
    local function memberFor(oi, isLead)
      local o = (quest.objectives or {})[oi] or {}
      local yards = 0
      if not isLead and o.x ~= nil and o.y ~= nil
          and step.x ~= nil and step.y ~= nil then
        yards = math.floor(yardsInZone(step.zoneId, step.x,
          step.y, o.x, o.y, ctx.zoneDims, tuning) + 0.5)
      end
      return {
        questId = fact.questId,
        objectiveIndex = oi,
        group = step.group,
        stepKind = stepKindFor(o),
        name = quest.name or step.targetName,
        objectiveText = o.notes or o.target_npc_name
          or step.targetName,
        targetNpcName = o.target_npc_name,
        assignee = stepAssignee,
        duoBucket = fact.duoBucket,
        pinned = pinnedSet[fact.questId],
        pinOwner = stepPinOwner,
        zoneId = o.zone_id or quest.zone_id,
        x = o.x, y = o.y, yards = yards,
        sameQuest = true,
        lead = isLead or nil,
      }
    end
    local members = { memberFor(fact.objectiveIndex, true) }
    for gi = 1, #fact.groupObjectives do
      local oi = fact.groupObjectives[gi]
      if oi ~= fact.objectiveIndex then
        members[#members + 1] = memberFor(oi, false)
      end
    end
    step.block = { members = members }
    step.consolidated = true
  end
end

-- Co-located in-log objectives on the active step ("Also here",
-- fix pass 57): non-hash UI metadata for Viewer and MapPins.
if steps[1] ~= nil and steps[1].zoneId ~= nil
    and steps[1].x ~= nil and steps[1].y ~= nil then
  local s1 = steps[1]
  local alsoHere = {}
  local logIds = sortedKeys(logMap)
  for li = 1, #logIds do
    local lqid = logIds[li]
    if lqid ~= s1.questId and facts[lqid] and not facts[lqid].ownerPartner then
      local lEntry = logMap[lqid]
      local lq = quests[lqid]
      if lq ~= nil and lEntry ~= nil and not lEntry.readyToTurnIn
          and not lEntry.isFailed then
        local objs = lq.objectives or {}
        local bestObj, bestDist, bestOi = nil, nil, nil
        for oi = 1, #objs do
          local o = objs[oi]
          if not objectiveComplete(lEntry, o, oi)
              and (o.zone_id or lq.zone_id) == s1.zoneId
              and o.x ~= nil and o.y ~= nil then
            local d = yardsInZone(s1.zoneId, s1.x, s1.y, o.x, o.y,
              ctx.zoneDims, tuning)
            if d <= overlapRadius and (bestDist == nil or d < bestDist) then
              bestObj, bestDist, bestOi = o, d, oi
            end
          end
        end
        if bestObj ~= nil then
          alsoHere[#alsoHere + 1] = {
            questId = lqid,
            objectiveIndex = bestOi,
            name = lq.name or ("Quest " .. lqid),
            objectiveText = bestObj.notes or bestObj.target_npc_name
              or lq.name or ("Quest " .. lqid),
            yards = math.floor(bestDist + 0.5),
            zoneId = s1.zoneId,
            x = bestObj.x,
            y = bestObj.y,
          }
        end
      end
    end
  end
  if #alsoHere > 0 then
    table.sort(alsoHere, function(a, b)
      if a.yards ~= b.yards then return a.yards < b.yards end
      return a.questId < b.questId
    end)
    while #alsoHere > 3 do alsoHere[#alsoHere] = nil end
    s1.alsoHere = alsoHere
    -- Overlap block (fix pass 58 stage 3): when the lead step
    -- is objective work, the co-located in-log quests above
    -- stop being a footnote and become one combined block on
    -- the lead step, so the card can show every objective and
    -- counter together. A member whose own window step is
    -- itself co-located with the lead step is folded: its
    -- step leaves the window below, so the quest never also
    -- appears as a separate step while the overlap holds. A
    -- member whose window step is somewhere else is not
    -- folded (its planned work is genuinely elsewhere); a
    -- member with no window step joins on the nearest
    -- incomplete objective, the one alsoHere picked. The block
    -- member identities, unlike the display order, are hashed.
    if s1.stepKind ~= "Accept" and s1.stepKind ~= "TurnIn"
        and s1.stepKind ~= "Travel" then
      local stepByQuest = {}
      for si = 2, #steps do
        stepByQuest[steps[si].questId] = si
      end
      local leadQuest = quests[s1.questId]
      local leadObj = leadQuest ~= nil
        and (leadQuest.objectives or {})[s1.objectiveIndex or 1]
        or nil
      -- Same-quest consolidation (fix pass 63): when the
      -- lead step already carries its own quest's co-located
      -- objectives as block members, those members are the
      -- base of this block and the folded quests below join
      -- them; the block is one list however its members got
      -- there. Without them, the lead member is built here
      -- as before.
      local members
      if s1.block ~= nil and type(s1.block.members) == "table"
          and #s1.block.members > 0 then
        members = s1.block.members
      else
        members = { {
          questId = s1.questId,
          objectiveIndex = s1.objectiveIndex,
          stepKind = s1.stepKind,
          name = (leadQuest ~= nil and leadQuest.name)
            or s1.targetName or ("Quest " .. s1.questId),
          objectiveText = (leadObj ~= nil
              and (leadObj.notes or leadObj.target_npc_name))
            or s1.targetName,
          assignee = s1.assignee,
          duoBucket = s1.duoBucket,
          -- Pin state (fix pass 62): block members carry their
          -- pin like any step, so a pinned member is visible on
          -- the block and removable from the card even when its
          -- own step was folded away below.
          group = s1.group,
          pinned = pinnedSet[s1.questId],
          pinOwner = (pinOrigin ~= nil
            and pinOrigin[s1.questId]) or nil,
          zoneId = s1.zoneId, x = s1.x, y = s1.y, yards = 0,
          lead = true,
        } }
      end
      -- Ownership (Council pass 2, P2-5): a fold is a
      -- transfer, not just a grouping. The folded step leaves
      -- the window and its XP and seconds move onto the lead
      -- step, so folding one player's step into a lead owned
      -- by the other player prices the first player's work
      -- onto the second's step and hides it from its owner.
      -- A step folds only when the lead's owner covers the
      -- step's owner: the same player on both, or a shared
      -- ("Both") lead, whose work is joint by construction.
      -- A step the lead does not cover keeps its own step in
      -- its owner's seat at its own price. Solo has no
      -- partner, every step carries the local player's name,
      -- and the test is always true there.
      local function foldOwnershipOk(memberAssignee)
        return memberAssignee == s1.assignee
          or s1.assignee == "Both"
      end
      local foldIdx = {}
      local foldXp, foldSeconds = 0, 0
      for ai = 1, #alsoHere do
        local entry = alsoHere[ai]
        local si = stepByQuest[entry.questId]
        local member = nil
        if si ~= nil then
          local st = steps[si]
          if st.stepKind ~= "Accept" and st.stepKind ~= "TurnIn"
              and st.stepKind ~= "Travel"
              and st.zoneId == s1.zoneId
              and st.x ~= nil and st.y ~= nil then
            local d = yardsInZone(s1.zoneId, s1.x, s1.y,
              st.x, st.y, ctx.zoneDims, tuning)
            if d <= overlapRadius
                and foldOwnershipOk(st.assignee) then
              local stQuest = quests[st.questId]
              local stObj = stQuest ~= nil
                and (stQuest.objectives or {})[st.objectiveIndex or 1]
                or nil
              member = {
                questId = st.questId,
                objectiveIndex = st.objectiveIndex,
                stepKind = st.stepKind,
                name = entry.name,
                objectiveText = (stObj ~= nil
                    and (stObj.notes or stObj.target_npc_name))
                  or entry.objectiveText,
                assignee = st.assignee,
                duoBucket = st.duoBucket,
                -- Pin state (fix pass 62): a folded member
                -- keeps the pin its own step carried, so the
                -- pin survives the fold visibly.
                group = st.group,
                pinned = pinnedSet[st.questId],
                pinOwner = (pinOrigin ~= nil
                  and pinOrigin[st.questId]) or nil,
                zoneId = st.zoneId, x = st.x, y = st.y,
                yards = math.floor(d + 0.5),
              }
              foldIdx[si] = true
              foldXp = foldXp + (st.xp or 0)
              foldSeconds = foldSeconds
                + (st.estimatedSeconds or 0)
            end
          end
        else
          local lq = quests[entry.questId]
          local lo = lq ~= nil
            and (lq.objectives or {})[entry.objectiveIndex or 1]
            or nil
          member = {
            questId = entry.questId,
            objectiveIndex = entry.objectiveIndex,
            stepKind = lo ~= nil and stepKindFor(lo) or "Interact",
            name = entry.name,
            objectiveText = entry.objectiveText,
            assignee = player.name,
            duoBucket = (partnerLogMap ~= nil
                and partnerLogMap[entry.questId] ~= nil
                and not partnerLogMap[entry.questId].isFailed)
              and "shared" or nil,
            -- Pin state (fix pass 62): a member with no
            -- window step of its own can still be pinned.
            group = lq and lq.is_group or nil,
            pinned = pinnedSet[entry.questId],
            pinOwner = (pinOrigin ~= nil
              and pinOrigin[entry.questId]) or nil,
            zoneId = entry.zoneId, x = entry.x, y = entry.y,
            yards = entry.yards,
          }
        end
        if member ~= nil then
          members[#members + 1] = member
        end
      end
      if #members > 1 then
        s1.block = { members = members }
        if next(foldIdx) ~= nil then
          -- The folded work does not leave the horizon: its
          -- XP and seconds move onto the block step, so the
          -- totals Hysteresis and Proposal compare (planned
          -- XP over the full sequence, matched-prefix seconds)
          -- are invariant under folding. Folding regroups the
          -- presentation; it neither adds nor removes work.
          s1.xp = (s1.xp or 0) + foldXp
          s1.estimatedSeconds = (s1.estimatedSeconds or 0)
            + foldSeconds
          local kept = {}
          for si = 1, #steps do
            if not foldIdx[si] then
              kept[#kept + 1] = steps[si]
            end
          end
          steps = kept
        end
      end
    end
  end
end

-- Cleanup valuation detour (corrective pass 9, family
-- V4; DR2-04): the marginal price of finishing a
-- cleanup-valued quest on the published route, as the
-- cheapest insertion of its nearest unfinished located
-- objective into the route (player start, then each
-- published step in order), with the tail priced as the
-- one-way leg from the last route point. Legs price with
-- splitLeg's stone-spent direct read, the same read the
-- cross-zone turn-in return and the pickup detour use,
-- so the valuation does not depend on in-plan resource
-- state. The cheapest insertion over all unfinished
-- located objectives wins; nil when no objective has
-- coordinates or no insertion prices.
local blocked = frontier.blocked or {}
local cleanup = {}
local fpDetour = nil
local grindAdvice = nil
do
  local cv = ctx.callerView
  local swapped = cv ~= nil and cv.swapped == true
  local cFrontier = swapped and (cv.partnerFrontier or cv.frontier) or frontier
  local cBlocked = cFrontier.blocked or {}
  local cPlayer = swapped and cv.snapshot.player or player
  local cFrom = swapped
    and { zoneId = cPlayer.zoneId, x = cPlayer.x, y = cPlayer.y }
    or from
  local cLogMap = swapped and (partnerLogMap or {}) or logMap
  local cLogSet = logSet
  if swapped then
    cLogSet = {}
    for _, le in ipairs(cv.snapshot.questLog or {}) do
      cLogSet[le.questId] = true
    end
  end
  local cFlightPaths = swapped and (cv.partnerFlightPaths or {})
    or ctx.flightPaths
  local cCtx = ctx
  if swapped then
    cCtx = {}
    for k, v in pairs(ctx) do cCtx[k] = v end
    cCtx.snapshot = cv.partnerPricingSnap or cv.snapshot
    cCtx.flightPaths = cFlightPaths
    cCtx.legMemo = {}
    cCtx.hasClassShortcuts = Planner.snapshotKnowsClassShortcut(cCtx.snapshot)
  end

  local function cleanupDetourSeconds(qid)
    local quest = quests[qid]
    if quest == nil then return nil end
    local entry = cLogMap[qid]
    local route = { cFrom }
    for si = 1, #steps do
      local sp = steps[si]
      if sp.zoneId ~= nil and sp.x ~= nil and sp.y ~= nil then
        route[#route + 1] = { zoneId = sp.zoneId, x = sp.x,
          y = sp.y }
      end
    end
    local best = nil
    local objs = quest.objectives or {}
    for oi = 1, #objs do
      local o = objs[oi]
      if o.x ~= nil and o.y ~= nil
          and not objectiveComplete(entry, o, oi) then
        local oz = o.zone_id or quest.zone_id
        if oz ~= nil then
          local pt = { zoneId = oz, x = o.x, y = o.y }
          local cand = nil
          for ri = 1, #route - 1 do
            local a = splitLeg(route[ri], pt, nil, cCtx, true,
              false)
            local b = splitLeg(pt, route[ri + 1], nil, cCtx,
              true, false)
            local c = splitLeg(route[ri], route[ri + 1], nil,
              cCtx, true, false)
            if a ~= nil and b ~= nil and c ~= nil then
              local d = a + b - c
              if cand == nil or d < cand then cand = d end
            end
          end
          local tail = splitLeg(route[#route], pt, nil, cCtx,
            true, false)
          if tail ~= nil and (cand == nil or tail < cand) then
            cand = tail
          end
          if cand ~= nil and (best == nil or cand < best) then
            best = cand
          end
        end
      end
    end
    if best ~= nil and best < 0 then best = 0 end
    return best
  end

  -- Cleanup belongs to the caller, who may be the other seat.
  if next(cLogSet) then
    for i = 1, #cBlocked do
      local entry = cBlocked[i]
      if entry.reason == "low XP leaf, no downstream unlock"
          and cLogSet[entry.questId] then
        cleanup[#cleanup + 1] = {
          questId = entry.questId,
          reason = entry.reason,
        }
      end
    end
  end
  -- Cleanup-valued quests (family V4, DR2-04): one that the
  -- published horizon took for this seat is planned work and is
  -- not also a cleanup candidate; one not taken is published
  -- carrying its priced detour in the caller's own seat.
  local takenIds = {}
  for _, fact in ipairs(ordered) do
    if fact.duoBucket == "shared"
        or ((not swapped) == (not fact.ownerPartner)) then
      takenIds[fact.questId] = true
    end
  end
  local detourMax = tuning.cleanupDetourMaxSeconds or 300
  for _, qid in ipairs(cFrontier.cleanupValued or {}) do
    if cLogSet[qid] and not takenIds[qid] then
      local detour = cleanupDetourSeconds(qid)
      local reason
      if detour == nil then
        reason = "cleanup valued: no priced route to its"
          .. " remaining work"
      elseif detour > detourMax then
        reason = string.format("cleanup valued: priced"
          .. " detour about %d s, beyond the opportunistic"
          .. " bound", math.floor(detour + 0.5))
      else
        reason = string.format("cleanup valued: priced"
          .. " detour about %d s",
          math.floor(detour + 0.5))
      end
      cleanup[#cleanup + 1] = {
        questId = qid,
        reason = reason,
        detourSeconds = detour,
      }
    end
  end
  table.sort(cleanup, function(a, b) return a.questId < b.questId end)

  -- Undiscovered Flight Path discovery detour (fix pass 57):
  -- check friendly flight nodes within fpDiscoveryDetourMaxYards
  -- of the local player or the active step.
  local fpDetourMax = tuning.fpDiscoveryDetourMaxYards or 200
  local nodes = travel.nodes
  if type(nodes) == "table" and fpDetourMax > 0 then
    local myFac = travellerFaction(cCtx)
    local bestDist, bestGain
    local forecast = not partner and #steps>0 and not next(pinnedSet)
      and not ctx.hasClassShortcuts and snapshot.hearthWasRead
      and tuning.fpForecastMinSavingsSeconds and FG and FG.TravelRouter
      and FG.TravelRouter.FlightVisitSavings
    local checkedZones = { [cPlayer.zoneId] = true }
    local scanZones = { cPlayer.zoneId }
    if steps[1] ~= nil and steps[1].zoneId ~= nil
        and not checkedZones[steps[1].zoneId] then
      scanZones[#scanZones + 1] = steps[1].zoneId
    end
    for zi = 1, #scanZones do
      local zList = flightNodesInZone(nodes, scanZones[zi])
      if zList ~= nil then
        for ni = 1, #zList do
          local nid = zList[ni].id
          local node = zList[ni].node
          if nodeAllowed(node, myFac) and type(node.requires) == "table"
              and #node.requires > 0 then
            local missingFp = nil
            for ri = 1, #node.requires do
              local want = tonumber(node.requires[ri]) or node.requires[ri]
              if not cFlightPaths[want] then
                missingFp = want
                break
              end
            end
            if missingFp ~= nil then
              local d = nil
              if node.zone_id == cPlayer.zoneId
                  and cFrom.x ~= nil and cFrom.y ~= nil then
                d = yardsInZone(node.zone_id, cFrom.x, cFrom.y,
                  node.x, node.y, ctx.zoneDims, tuning)
              end
              local here = d
              if steps[1] ~= nil and steps[1].zoneId == node.zone_id
                  and steps[1].x ~= nil and steps[1].y ~= nil then
                local ds = yardsInZone(node.zone_id, steps[1].x, steps[1].y,
                  node.x, node.y, ctx.zoneDims, tuning)
                if d == nil or ds < d then d = ds end
              end
              local gain
              if forecast and here and here <= (tuning.fpForecastMaxYards or fpDetourMax) then
                gain = forecast(snapshot,steps,node,ctx.data,tuning)
                if gain and gain < tuning.fpForecastMinSavingsSeconds then gain=nil end
              end
              -- Value a newly learned path only after a paid walk
              -- from the current location. Keep the old nearby tip
              -- when no measured alternative clears the threshold.
              if (gain and (not bestGain or gain>bestGain))
                  or (not bestGain and d and d<=fpDetourMax and (not bestDist or d<bestDist)) then
                bestDist, bestGain = d, gain
                fpDetour = {
                  nodeId = nid,
                  flightPathId = missingFp,
                  name = node.name or tostring(nid),
                  npcName = node.npc_name,
                  zoneId = node.zone_id,
                  x = node.x,
                  y = node.y,
                  yards = math.floor((gain and here or d) + 0.5),
                  forecastSavings = gain,
                }
              end
            end
          end
        end
      end
    end
  end

  -- Grind-to-ding & quest-drought fallback advice (fix pass 57).
  if cPlayer.level < 60 then
    if not dingTurnInActive
        and type(cPlayer.xp) == "number" and type(cPlayer.xpMax) == "number"
        and cPlayer.xpMax > 0 then
      local xpLeft = cPlayer.xpMax - cPlayer.xp
      local maxFrac = tuning.grindToDingMaxFraction or 0.20
      if xpLeft > 0 and (xpLeft / cPlayer.xpMax) <= maxFrac then
        local nextLvl = cPlayer.level + 1
        local unlocks = localUnlocks(cCtx, cBlocked, excluded, partner == nil)
        if unlocks >= 2 then
          grindAdvice = {
            kind = "grind_to_ding",
            xpNeeded = xpLeft,
            targetLevel = nextLvl,
            unlocksCount = unlocks,
            reason = string.format(
              "Earn %d XP to reach level %d. %d local pickups may open.",
              xpLeft, nextLvl, unlocks),
          }
        end
      end
    end
    if grindAdvice == nil then
      if #steps == 0 and #eligibleIds == 0 then
        grindAdvice = {
          kind = "quest_drought",
          targetLevel = cPlayer.level + 1,
          reason = string.format(
            "No local quests at level %d. Check another hub.",
            cPlayer.level),
        }
      elseif #steps > 0 and hub ~= nil and clusters[hub] ~= nil
          and clusters[hub]._exact and (steps[1].xp or 0) > 0 then
        local xpPerHr = (clusters[hub].score or 0) * 3600
        local floor = tuning.grindDroughtXpPerHourFloor or 1800
        if xpPerHr > 0 and xpPerHr < floor then
          grindAdvice = {
            kind = "quest_drought",
            xpPerHour = math.floor(xpPerHr + 0.5),
            targetLevel = cPlayer.level + 1,
            reason = string.format(
              "Low quest XP per hour (~%d) at level %d. Check nearby hubs.",
              math.floor(xpPerHr + 0.5), cPlayer.level),
          }
        end
      end
    end
  end
end

local why = nil
if #steps == 0 then
  if #eligibleIds == 0 and excluded[1] and (excluded[1].reason == "optional library book"
      or excluded[1].reason == "library hand-ins unconfirmed") then
    why = "Only optional library work remains. Pin a book to collect it or turn in a ready quest."
  elseif #eligibleIds == 0 then
    why = "No eligible quests remain at level " .. player.level .. "."
  elseif #excluded > 0 then
    local allMissing = true
    local allLogFull = true
    local boundCount, waiting = 0, 0
    for i = 1, #excluded do
      if excluded[i].reason == "awaiting quest readiness" then waiting = waiting + 1 end
      if excluded[i].reason == "pickup above level bound" then
        boundCount = boundCount + 1
      end
      if excluded[i].reason ~= "missing coordinates"
          and excluded[i].reason ~= "item starter unconfirmed" then
        allMissing = false
      end
      if excluded[i].reason ~= "quest log full" then
        allLogFull = false
      end
    end
    if allLogFull then
      why = "Quest log full: turn in or abandon a quest."
    elseif boundCount > 0 then
      why = string.format("No actionable step. %d pickups above the level bound.", boundCount)
      if not partner and not grindAdvice and player.level < 60
          and player.xpMax and player.xp and player.xp < player.xpMax
          and #(snapshot.questLog or {}) == 0 then
        local missing = player.xpMax - player.xp
        local reason = string.format("Earn %d XP to reach level %d, then check again.",
          missing, player.level + 1)
        grindAdvice = { kind = "quest_drought", xpNeeded = missing,
          targetLevel = player.level + 1, reason = reason }
        why = why .. " " .. reason
      end
    elseif waiting > 0 then
      why = "Objectives finished. Check the quest log for remaining requirements."
    elseif allMissing then
      why = "No coordinates for an eligible quest."
    else
      why = "No path to any eligible quest: transit unavailable."
    end
  else
    why = "No eligible quests can be reached from here."
  end
else
  local firstQuest = quests[steps[1].questId]
  local firstName = steps[1].targetName
  if firstQuest ~= nil and firstQuest.name ~= nil then
    firstName = firstQuest.name
  end
  why = "Level " .. player.level .. ": " .. firstName .. " first"
  if #steps > 1 then
    local more = #steps - 1
    if more == 1 then
      why = why .. ", 1 more step"
    else
      why = why .. ", " .. more .. " more steps"
    end
  end
  why = why .. "."
  if prev ~= nil and prev.currentStep ~= nil then
    local prevId = prev.currentStep.questId
    if prevId ~= steps[1].questId then
      if ctx.snapshot.completedQuests ~= nil
          and completedSet[prevId] then
        local prevQuest = quests[prevId]
        local prevName = prevQuest and prevQuest.name or ("quest " .. prevId)
        why = "Finished " .. prevName .. ". " .. why
      else
        why = "Replanned. " .. why
      end
    end
  end
end
-- Held out quests are named in the horizon why even when the horizon
-- is non-empty. This supersedes judgment call 10 from the Milestone 1
-- build, which surfaced exclusion reasons only when the horizon was
-- empty: A13 requires the reason to name the missing transit, and a
-- non-empty horizon must not hide it. Transit reasons come first and
-- take precedence over the band reason when both apply to one quest,
-- since a quest held out for both is recorded under transit only.
-- Notes are added only while the 140 character why limit allows.
-- The excluded list is sorted by quest id before rendering: one of
-- its append sites iterates pairs(facts), so rendering order would
-- otherwise rest on unsorted hash iteration (plan rule 10).
table.sort(excluded, function(a, b) return a.questId < b.questId end)
local heldOutNotes = {}
local notedLogFull = false
for i = 1, #excluded do
  if excluded[i].reason == "item starter unconfirmed"
      or excluded[i].reason == "optional library book"
      or excluded[i].reason == "library hand-ins unconfirmed"
      or excluded[i].reason == "awaiting quest readiness"
      or excluded[i].reason == "pickup above level bound"
      or excluded[i].reason == "quest level too high" then
    -- Deliberate safety / confirmation holds do not emit "No transit".
  elseif excluded[i].reason == "quest log full" then
    if not notedLogFull then
      notedLogFull = true
      heldOutNotes[#heldOutNotes + 1] = "Quest log full."
    end
  elseif excluded[i].reason == "missing turn-in coordinates" then
    heldOutNotes[#heldOutNotes + 1] =
      "No hand-in location for " .. excluded[i].questId .. "."
  elseif excluded[i].reason == "missing coordinates" then
    heldOutNotes[#heldOutNotes + 1] =
      "No coordinates for " .. excluded[i].questId .. "."
  elseif excluded[i].reason == "quest failed" then
    local failedQuest = quests[excluded[i].questId]
    local failedName = failedQuest ~= nil and failedQuest.name
      or ("quest " .. excluded[i].questId)
    heldOutNotes[#heldOutNotes + 1] =
      "Quest failed: " .. failedName
        .. ". Abandon it and pick it up again to retry it."
  elseif excluded[i].reason == "dungeon entrance unreachable" then
    -- The entrance, not the transit, is the missing piece:
    -- the fix is reaching or discovering it, not finding a
    -- faster route (fix pass 27).
    heldOutNotes[#heldOutNotes + 1] =
      "Dungeon entrance unreachable: " .. excluded[i].questId .. "."
  elseif excluded[i].reason == "dungeon exit unreachable" then
    heldOutNotes[#heldOutNotes + 1] =
      "Dungeon exit unreachable: " .. excluded[i].questId .. "."
  else
    heldOutNotes[#heldOutNotes + 1] =
      "No transit to " .. excluded[i].questId .. "."
  end
end
for i = 1, #bandHeldOut do
  local reason = bandHeldOut[i].reason
  heldOutNotes[#heldOutNotes + 1] = reason:sub(1, 1):upper()
    .. reason:sub(2) .. ": " .. bandHeldOut[i].questId .. "."
end
-- Blocked log quests that surface nowhere else are named here too.
-- Low XP leaf log quests already surface as cleanup candidates, so
-- they are not repeated; every other blocked log quest (an exclusive
-- branch taken, a skip, a lost prerequisite) would otherwise vanish
-- with no reason at all.
if next(logSet) then
  local lowLeafReason = "low XP leaf, no downstream unlock"
  for i = 1, #blocked do
    local entry = blocked[i]
    if entry.reason ~= lowLeafReason and logSet[entry.questId] then
      local reason = entry.reason
      heldOutNotes[#heldOutNotes + 1] = reason:sub(1, 1):upper()
        .. reason:sub(2) .. ": " .. entry.questId .. "."
    end
  end
  -- Dungeon-gated log quests surface nowhere else either: they are
  -- not in blocked, so the loop above never names them, and the
  -- horizon excludes them while the dungeon is Off. A quest already
  -- in the log must not vanish without a reason, so name it here
  -- with the gate that holds it: an outcome quest is held by its own
  -- dungeon, a dungeon-only prerequisite by the dungeon it feeds.
  for i = 1, #(frontier.dungeonGated or {}) do
    local qid = frontier.dungeonGated[i]
    if logSet[qid] then
      local quest = quests[qid]
      local reason = "dungeon-only prerequisite, dungeon Off"
      if quest ~= nil and quest.dungeon_id ~= nil then
        reason = "dungeon is Off"
      end
      heldOutNotes[#heldOutNotes + 1] = reason:sub(1, 1):upper()
        .. reason:sub(2) .. ": " .. qid .. "."
    end
  end
end
-- Retention note (Council Pass 4): the active hold is named
-- in the horizon why with its release condition (contract
-- R11). It is inserted after the pin notes below, ahead of
-- the generic held-out notes: appended here it would fall
-- behind them and the 140 character why limit would trim it
-- in exactly the crowded states the hold matters in.
local retentionNotes = {}
if retentionNoted then
  retentionNotes[#retentionNotes + 1] =
    "Held from the previous plan: " .. tostring(heldQuestId)
    .. " (window closes at this level)."
end
-- Reconciliation step 4 (Wave A2): a leader-mode difference is
-- recorded in the why only when it reaches the joint horizon: a
-- dungeon whose leader mode differs from the local player's own
-- mode and whose quest is one of the emitted steps.
if partner ~= nil and leaderModes ~= nil then
  local stepDungeons = {}
  for i = 1, #steps do
    local q = quests[steps[i].questId]
    if q ~= nil and q.dungeon_id ~= nil then
      stepDungeons[q.dungeon_id] = true
    end
  end
  for _, did in ipairs(sortedKeys(stepDungeons)) do
    local lm = leaderModes[did]
    local own = (snapshot.dungeonModes or {})[did] or "Off"
    if lm ~= nil and lm ~= own then
      heldOutNotes[#heldOutNotes + 1] =
        "Leader mode for " .. tostring(did) .. ": " .. lm .. "."
    end
  end
end
-- F10: pin-not-taken notes go first, ahead of the generic
-- held-out notes above, so the reason for an explicit user
-- action is the note the 140 character why limit keeps.
for i = #pinNotes, 1, -1 do
  table.insert(heldOutNotes, 1, pinNotes[i])
end
-- Retention notes (Council Pass 4) sit behind the pin notes
-- and ahead of the generic held-out notes, for the same F10
-- reason: the reason for a commitment the player is being
-- sent on is the note the why limit should keep.
for i = #retentionNotes, 1, -1 do
  table.insert(heldOutNotes, #pinNotes + 1, retentionNotes[i])
end
-- Partial partner facts (fix pass 8, party-sync H1): the note
-- goes first, ahead of the pin notes, so the 140 character why
-- limit keeps the fact that this horizon is partial.
if duoPartial then
  table.insert(heldOutNotes, 1,
    "Partner position unknown: some duo steps may be missing from this plan.")
end
local whyMax = tuning.whyMaxChars or 140
for i = 1, #heldOutNotes do
  local note = heldOutNotes[i]
  if #why + 1 + #note <= whyMax then
    why = why .. " " .. note
  end
end
why = trimWhy(why, whyMax)

local camp
if snapshot.campSeconds and FG.Camps and not partner and not next(pinnedSet)
    and not ctx.carryTrip and not ctx.tripSchedule and not ctx.portTrip and not ctx.localTrip then
  camp = FG.Camps.Choose(snapshot, ctx.data, tuning, facts, steps, excluded, factsSig)
  if camp then
    steps, fpDetour = {}, nil
    local zone = ctx.data.zones.area_names[camp.zoneId] or "field"
    why = string.format("%s in %s (%.1f, %.1f). Earn %d XP to reach %d. /fg camps off to resume quests.",
      camp.targetName, zone, camp.x, camp.y, camp.xpNeeded, player.level + 1)
    grindAdvice = {kind="camp", reason=why, xpNeeded=camp.xpNeeded, targetLevel=player.level+1}
  end
end
local currentStep = steps[1]
local nextSteps = {}
for i = 2, #steps do nextSteps[#nextSteps + 1] = steps[i] end
local horizon = {
  version = 1,
  dataVersion = dataVersion,
  tuningVersion = tuningVersion,
  stateVersion = snapshot.stateVersion or 0,
  -- The player level this horizon was planned at: a jump of 2 or
  -- more from it re-opens the hub choice on the next plan.
  plannedLevel = player.level,
  plannedOrigin = { player.zoneId, player.x, player.y,
    partner and partner.zoneId, partner and partner.x, partner and partner.y },
  plannedHub = hub,
  plannedFactsSig = factsSig,
  plannedTravelSig = snapshotTravelSig(snapshot, tuning),
  plannedHearthAnchorSig = snapshotHearthAnchorSig(snapshot),
  currentStep = currentStep,
  nextSteps = nextSteps,
  why = why,
  fpDetour = fpDetour,
  grindAdvice = grindAdvice, camp = camp,
  carryTrip = ctx.carryTrip,
  localTrip = ctx.localTrip,
  portTrip = ctx.portTrip,
  returnVisit = ctx.returnVisit,
  departureZone = ctx.departureZone,
  tripSchedule = ctx.tripSchedule,
  pendingCamp = ctx.pendingCamp,
  -- Fix pass 5 (F10): the untaken-pin notes, published as data
  -- so Hysteresis can carry the reason into the switch decision.
  -- The candidate why alone does not reach the viewer: the
  -- replay keeps the committed route on a rejected switch and
  -- the candidate why goes with it. The switch reason is the
  -- output the viewer receives on rejection.
  pinNotes = pinNotes,
  -- Fix pass 27: the structured exclusion list, so the reason
  -- a quest was held out is inspectable without parsing the
  -- 140 character why.
  excluded = excluded,
  -- Fix pass 8 (party-sync H1): true only when the partner
  -- record carried no usable position and position dependent
  -- duo contributions were skipped; absent otherwise, so a
  -- fully positioned duo horizon is unmarked.
  partnerFactsPartial = duoPartial or nil,
  cleanupCandidates = cleanup,
  planHash = "",
  generatedAt = snapshot.timeSeconds or 0,
}
-- The one canonical hash (plan 1.5), solo and duo alike. The old
-- duoPlanSignature, a weaker second hash over questId, stepKind,
-- and assignee only, is removed (fix pass 7 Wave A2, party-sync
-- F1): PartySync compares planHash everywhere now.
horizon.planHash = Planner.HashHorizon(horizon)
return horizon
end

local function scoreClustersAndHub(Eligibility,
    bridgeValues, clusterIds, completedSet, clusters, ctx,
    data, excluded, factIds, facts, from, frontier, leaderModes,
    myName, partner, partnerBridgeValues,
    partnerCompletedSet, partnerLevel, partnerName,
    partnerPos, pinnedSet, player, snapshot, tuning)
-- catchUpPreference is a tuning value from 0 to 1 (default 0.5): it
-- weights the bridge value of goals that close the gap for the
-- lower-level player. The invented multipliers are gone: no shared
-- times 2.0, no bridge target times 1.5, no split penalty divisor.
local catchUpPref = tuning.catchUpPreference or 0.5
if catchUpPref < 0 then catchUpPref = 0 end
if catchUpPref > 1 then catchUpPref = 1 end
local independentFraction = tuning.duoIndependentUtilityFraction
  or 0.5
local splitPenaltyScore = tuning.duoSplitPenaltyScore or 0.05
local lowerName = nil
if partner ~= nil and player.level ~= partnerLevel then
  if player.level < partnerLevel then
    lowerName = myName
  else
    lowerName = partnerName
  end
end
local catchUpActive = lowerName ~= nil and catchUpPref > 0
-- Hub slice size (fix pass 54): a cluster is scored by the
-- best short horizon it could serve, and a horizon holds at
-- most this many steps in total (the same cap the horizon
-- builder below applies: 1 + horizonMaxNextSteps). The slice
-- bound is a property of the horizon, never of any cluster:
-- no cluster can lend a hub score more steps than one
-- horizon could actually take from it.
local hubSliceSize = 1 + (tuning.horizonMaxNextSteps or 4)
if hubSliceSize < 1 then hubSliceSize = 1 end
-- Cluster score bounds (Wave 3, Part B; aggregation reshaped
-- by fix pass 54). Every term that adds to a fact's num in
-- the exact loop below is bounded here, term by term:
-- (1) the fact's own xp: fact.xpValue is a decayed xp, at most
-- xpBound(quest) by the decay proof on BridgeSourceBound; a
-- shared fact adds the partner's decayed xp for the same quest,
-- at most xpBound again; a solo fact scales by
-- independentFraction (a non negative factor, applied to the
-- bound exactly as the exact loop applies it to the value); a
-- catchup fact keeps its own xp unscaled.
-- (2) bridge target xp: the counted targets of a fact are a
-- subset of the source's shipped closure, each contributing at
-- most xpBound(target), so one player's table contributes at
-- most bound(source); a shared fact reads both tables, at most
-- bound(source) twice; a partner owned fact reads only the
-- partner table.
-- (3) the catchup weighting adds at most catchUpPref times the
-- fact's counted target xp, at most catchUpPref times the
-- bridge bound in (2); the bound charges (1 + catchUpPref)
-- times the bridge bound for every catchup bucket fact whether
-- or not the weighting fires for that fact, which only loosens
-- the bound.
-- Aggregation: a ranked prefix or a paid singleton is a subset
-- of at most hubSliceSize facts. Each alternative has m
-- facts, 1 <= m <= hubSliceSize. Its num is at most the sum
-- of the m largest per-fact num bounds above, and its den is
-- at least the sum of the m smallest fact completion times
-- plus the cluster's minimum fact travel: the exact den adds
-- target times (non negative) on top of exactly those terms,
-- the slice's own entry travel is at least the cluster
-- minimum, and the floor of 1 is applied the same way.
-- scoreBound is the max over m of that ratio. The split
-- penalty only lowers an exact score (a subtraction clamped
-- at 0), so ignoring it cannot break admissibility. Bounds
-- are unavailable, and every cluster is scored exactly, when
-- bridgeChains or closures are absent, when the tuning hop
-- limit exceeds the shipped closure depth, when a hop
-- discount is outside 0 to 1, or when independentFraction is
-- negative (a negative scale would flip the own xp bound).
-- No term is left unbounded: the exact loop adds nothing to
-- a fact's num beyond (1), (2), and (3).
-- Unresolved deferred facts (corrective pass 9, V5-D1): a
-- shared fact whose partner chain fold is deferred carries
-- its pre-resolution classification into this aggregation,
-- and resolution can reclassify it (shared, catchup, or
-- solo), moving terms (1) and (2) between their shapes.
-- Its bound entry is the maximum over the three outcomes,
-- computed in the aggregation loop below; the settled-fact
-- arms are unchanged.
local effBridgeHops, effBridgeDiscounts =
  Eligibility.EffectiveBridgeParams(data, tuning)
local maxDiscountOk = true
if effBridgeDiscounts ~= nil then
  for i = 1, #effBridgeDiscounts do
    local d = effBridgeDiscounts[i]
    if d < 0 or d > 1 then maxDiscountOk = false end
  end
end
local overlapRadius = tuning.campOverlapRadiusYards or 175
local overlapDiscount = tuning.campOverlapTimeDiscount or 0.35
local zoneContinents = data.zones ~= nil and data.zones.zone_continents or nil
local playerContinent = zoneContinents ~= nil and player.zoneId ~= nil
  and zoneContinents[player.zoneId] or nil
local zoneStayBonus = (zoneContinents ~= nil
    and tuning.liveZoneStayBonusFraction ~= nil)
  and tuning.liveZoneStayBonusFraction
  or (tuning.zoneStayBonusFraction or 0.15)
-- Use the broader search only when the competing hubs cannot all
-- be represented in one horizon. Keep the existing comparisons
-- for small outings, including priced pairs and mission boards.
ctx.batchVisits = tuning.visitBatchMinOffers and not partner and not next(pinnedSet)
  and snapshot.questLogStatus == "trusted" and snapshot.questLog
  and ctx.zoneDims and player.zoneId and player.level and player.xpMax
  and #clusterIds > 1 + tuning.horizonMaxNextSteps

-- A full preview of rewards already constitutes a batch. Keep
-- its existing turn-in order, including the original hub scores.
if ctx.batchVisits and #snapshot.questLog > tuning.horizonMaxNextSteps then
  local ready = 0
  for _, entry in ipairs(snapshot.questLog) do
    if entry.readyToTurnIn then ready = ready + 1 end
  end
  ctx.readyBatch = ready > tuning.horizonMaxNextSteps
end
local enabled = tuning.crossZoneBatches and tuning.crossZoneBatches[player.faction]
ctx.crossZone = ctx.batchVisits and not ctx.readyBatch and enabled and enabled[player.class]
ctx.priceVisits = ctx.crossZone == "priced"
-- Only a held job establishes the destination while combat estimates
-- are provisional, or when this profile uses pickup batching alone.
ctx.forecastVisits = ctx.priceVisits and not ctx.combatBids

-- A visit can span several clusters. When the last hand-in empties
-- the log, count the remaining local offers before judging a departure.
-- Apply the same multiplier to the score and its pruning bound.
local visitOffers
if ctx.batchVisits and (#snapshot.questLog == 0 or ctx.crossZone and ctx.activeLog and #ctx.activeLog == 0) then
  visitOffers = {}
  for _, id in ipairs(factIds) do
    local f = facts[id]
    if f.kind == "Accept" and f.zoneId and not f.unconfirmed
        and not f.trivial and f.xpValue and f.xpValue > 0
        and f.quest.turnin_zone_id == f.zoneId and not f.quest.dungeon_id
        and not f.quest.is_group and f.quest.level
        and f.quest.level >= player.level - tuning.visitBatchLevelGap then
      visitOffers[f.zoneId] = (visitOffers[f.zoneId] or 0) + 1
    end
  end
  if (visitOffers[player.zoneId] or 0) >= tuning.visitBatchMinOffers then
    zoneStayBonus = zoneStayBonus + tuning.visitBatchBonusFraction
  end
end
local continentStayBonus = (zoneContinents ~= nil
    and tuning.sameContinentBonusFraction ~= nil)
  and tuning.sameContinentBonusFraction or 0
local shippedBridgeHops = data.bridgeChains ~= nil
  and (data.bridgeChains.max_hops or 3) or 3
local boundsAvailable = branchBoundEnabled
  and type(Eligibility.BridgeSourceBound) == "function"
  and data.bridgeChains ~= nil
  and data.bridgeChains.closures ~= nil
  and (effBridgeHops or 3) <= shippedBridgeHops
  and maxDiscountOk
  and independentFraction >= 0
  and overlapDiscount >= 0 and overlapDiscount < 1
  and zoneStayBonus >= 0
  and continentStayBonus >= 0
-- The pruning bound can assume a local pickup saves a zone change.
-- The exact bid must check where the work actually takes place.
local function earnsStay(f)
  if f.zoneId ~= player.zoneId then return false end
  if ctx.priceVisits and f.kind == "Accept" then
    -- A direct reply to the giver closes a round trip. Count it only
    -- from the giver, with a live bridge to the reverse delivery.
    local q = f.quest
    if ctx.combatBids and f.travel == 0 and f.bridgeValue > 0 and q.giver_npc_id and q.turnin_npc_id
        and #(q.objectives or {}) == 1 and q.objectives[1].kind == "talk" then
      for _, target in ipairs(bridgeValues[f.questId] and bridgeValues[f.questId].targets or {}) do
        local reply = ctx.quests[target.questId]
        if reply and reply.prev_quest_id == f.questId and reply.turnin_zone_id == player.zoneId
            and reply.giver_zone_id == q.turnin_zone_id and reply.giver_npc_id == q.turnin_npc_id
            and reply.turnin_npc_id == q.giver_npc_id and #(reply.objectives or {}) == 1
            and reply.objectives[1].kind == "talk" then return true end
      end
    end
    for _, point in ipairs(f.remainingPoints) do
      if point.zoneId ~= player.zoneId then return false end
    end
  end
  return true
end
local function clusterStayMult(inZone, inContinent)
  if inZone and zoneStayBonus > 0 then
    return 1 + zoneStayBonus
  elseif inContinent and continentStayBonus > 0 then
    return 1 + continentStayBonus
  end
  return 1.0
end
local function xpBoundOf(quest)
  local xp = 0
  if quest ~= nil and quest.xp ~= nil
      and quest.xp_known ~= false then
    xp = quest.xp
  end
  return xp + 25
end
for _, clusterId in ipairs(clusterIds) do
  clusters[clusterId] = {
    score = nil, bestBridge = 0, inPlayerZone = false,
    inPlayerContinent = false,
    _qids = {}, _topUb = {}, _smallComp = {}, _minTravel = nil,
    _boundOk = boundsAvailable, _exact = false,
  }
end
-- Bounded sorted inserts for the bound aggregates: _topUb
-- holds the hubSliceSize largest per-fact num bounds
-- (descending), _smallComp the hubSliceSize smallest fact
-- net denominator lower bounds (ascending).
local function insertDescBounded(list, value)
  local pos = #list + 1
  for i = 1, #list do
    if value > list[i] then
      pos = i
      break
    end
  end
  table.insert(list, pos, value)
  if #list > hubSliceSize then list[#list] = nil end
end
local function insertAscBounded(list, value)
  local pos = #list + 1
  for i = 1, #list do
    if value < list[i] then
      pos = i
      break
    end
  end
  table.insert(list, pos, value)
  if #list > hubSliceSize then list[#list] = nil end
end
for _, qid in ipairs(factIds) do
  local fact = facts[qid]
  -- Cleanup-valued facts (corrective pass 9, family V4;
  -- DR2-04) are riders, not destinations: they contribute
  -- nothing to their cluster's aggregation, so a rotted
  -- held quest can never pull the hub toward itself or
  -- lend its cluster a score (the DF-01 discipline: a
  -- valuation correction must not move hub selection).
  -- The cluster entry itself exists regardless, built
  -- from the full fact set in buildFacts, so tierOf's
  -- bestBridge read on the fact's cluster stays sound;
  -- the fact's own bridgeValue is 0 by the frontier's
  -- block condition, so bestBridge is unaffected.
  if not fact.cleanupValued then
  local entry = clusters[fact.cluster]
  entry._qids[#entry._qids + 1] = qid
  if fact.zoneId == player.zoneId then
    entry.inPlayerZone = true
  end
  if playerContinent ~= nil and fact.zoneId ~= nil
      and zoneContinents[fact.zoneId] == playerContinent then
    entry.inPlayerContinent = true
  end
  if fact.bridgeValue > entry.bestBridge then
    entry.bestBridge = fact.bridgeValue
  end
  local minFactDen = fact.completion
    - (fact.isField and ((fact.fieldComp or 0) * overlapDiscount) or 0)
  if minFactDen < 0 then minFactDen = 0 end
  insertAscBounded(entry._smallComp, minFactDen)
  if entry._minTravel == nil or fact.travel < entry._minTravel then
    entry._minTravel = fact.travel
  end
  if entry._boundOk then
    local xpB = xpBoundOf(fact.quest) + (fact.fieldXp or 0) + (fact.fieldEstimate or 0)
    local localBase = xpB
    local ownUpper = localBase * (fact.localXpMult or 1.0)
    if partner ~= nil then
      if fact.duoBucket == "shared" then
        ownUpper = ownUpper + xpB * (fact.partnerXpMult or 1.0)
      elseif fact.duoBucket == "solo" then
        ownUpper = ownUpper * independentFraction
      end
    end
    local sourceBound = Eligibility.BridgeSourceBound(data, qid)
    if sourceBound == nil then
      entry._boundOk = false
    elseif fact._deferredPartnerChain ~= nil then
      -- Classification-aware bound (corrective pass 9,
      -- V5-D1; Rowan's binding amendment to the D1 design).
      -- This aggregation runs before any gate can resolve
      -- the fact, and resolution can change more than the
      -- travel values: a chain failure reclassifies the
      -- fact from shared to catchup or solo, which changes
      -- the assignee, drops the partner XP contribution,
      -- changes which bridge tables contribute, and changes
      -- whether catch-up weighting or the independent
      -- utility fraction applies. Those are NUMERATOR
      -- terms, so a bound computed from the pre-resolution
      -- shared classification alone is not admissible: in
      -- particular the solo outcome scales the own XP by
      -- independentFraction, which the supported tuning
      -- domain permits above 1 (the availability condition
      -- above requires only non-negativity), and the
      -- shared outcome's partner term need not cover that
      -- scale. The entry therefore charges the maximum
      -- over the three resolution outcomes, each bounded
      -- exactly as the corresponding settled classification
      -- is bounded above: shared (own XP both seats, two
      -- bridge tables), catchup (own XP unscaled, one
      -- table weighted by (1 + catchUpPref), the charge
      -- the settled catchup arm already makes whether or
      -- not the weighting fires for the resolved
      -- assignee), and solo (own XP scaled by
      -- independentFraction, one table). The denominator
      -- side needs no such treatment: _smallComp reads
      -- completion, which the fold never writes, and
      -- _minTravel reads the canonical travel, a lower
      -- bound of the joint travel, which can only loosen
      -- the ratio. The utility preferences themselves are
      -- untouched; only the bound's coverage widened.
      local ownLocal = localBase * (fact.localXpMult or 1.0)
      local ub = ownLocal + xpB * (fact.partnerXpMult or 1.0)
        + sourceBound * 2
      local alt = ownLocal + sourceBound * (1 + catchUpPref)
      if alt > ub then ub = alt end
      alt = ownLocal * independentFraction + sourceBound
      if alt > ub then ub = alt end
      insertDescBounded(entry._topUb, ub)
    else
      local tables = 1
      if partner ~= nil and not fact.ownerPartner
          and fact.duoBucket == "shared" then
        tables = 2
      end
      local bridgeTerm = sourceBound * tables
      if partner ~= nil and fact.duoBucket == "catchup" then
        bridgeTerm = bridgeTerm * (1 + catchUpPref)
      end
      insertDescBounded(entry._topUb, ownUpper + bridgeTerm)
    end
  end
  end
end
local function clusterScoreBound(clusterId)
  local entry = clusters[clusterId]
  if not entry._boundOk then return nil end
  local minTravel = entry._minTravel or 0
  local bound = 0
  local numSum, denSum = 0, 0
  local m = #entry._topUb
  if #entry._smallComp < m then m = #entry._smallComp end
  for i = 1, m do
    numSum = numSum + entry._topUb[i]
    denSum = denSum + entry._smallComp[i]
    local den = denSum + minTravel
    if den < 1 then den = 1 end
    local b = numSum / den
    if b > bound then bound = b end
  end
  local stayMult = clusterStayMult(entry.inPlayerZone, entry.inPlayerContinent)
  -- A subset may include only the same-continent members. Keep
  -- the bound admissible even for a larger continent preference.
  if not partner and entry.inPlayerContinent then
    stayMult = math.max(stayMult, 1 + continentStayBonus)
  end
  if stayMult > 1.0 then
    bound = bound * stayMult
  end
  return bound
end
local function exactScore(clusterId)
  local existing = clusters[clusterId]
  if existing ~= nil and existing._exact then
    return existing.score
  end
  branchBoundStats.exact = branchBoundStats.exact + 1
  -- Fix pass 54 & 57: score the best short horizon slice of this
  -- micro-hub, incorporating milestone/rested multipliers,
  -- full remaining travel, camp-overlap completion
  -- synergy, and current-zone stay momentum. A quest with
  -- unknown XP contributes zero XP to the rate (checkpoint 3C).
  local score = 0
  local contribs = {}
  local bestBridge = 0
  local clusterQids = existing ~= nil and existing._qids or factIds
  -- Resolution gate (corrective pass 9, V5-D1): a cluster
  -- about to be exact-scored resolves its deferred partner
  -- chains first, so every value and classification the
  -- score reads is the exact eager value. This gate fires
  -- before any consequential contribution or classification
  -- read in this function, per Rowan's resolver contract.
  for _, qid in ipairs(clusterQids) do
    local f = facts[qid]
    if f ~= nil and f._deferredPartnerChain ~= nil then
      resolveDeferredPartnerChain(f, ctx)
      perfInc("d1_resolved_score")
    end
  end
  for _, qid in ipairs(clusterQids) do
    local fact = facts[qid]
    if fact.cluster == clusterId then
      -- Field XP affects rates and their pruning bounds only. It is
      -- never claimable as ready XP and cannot trigger a turn-in ding.
      local baseXp = (fact.xpValue or 0) + (fact.fieldXp or 0) + (fact.fieldEstimate or 0)
      local qXp = baseXp * (fact.localXpMult or 1.0)
      local divergedSolo = false
      if partner ~= nil then
        if fact.duoBucket == "shared" then
          -- Joint score for a shared goal: the SUM of both
          -- characters' utilities, each decayed at that
          -- character's own level (Step 8), not local times two.
          qXp = qXp
            + ((fact.partnerXpValue or 0) * (fact.partnerXpMult or 1.0))
        elseif fact.duoBucket == "solo" then
          -- Bucket 3: a reduced utility for an independent goal.
          qXp = qXp * independentFraction
          if partnerPos ~= nil
              and fact.zoneId ~= partnerPos.zoneId then
            divergedSolo = true
          end
        end
      end
      local fDen = fact.completion + (fact.remainingTravelWeight or 0)
      -- An isolated pickup can force another trip out. Estimate that
      -- exposure from the inbound price. Other local offers can
      -- share that cost, but they only remove it for a reward here.
      -- A delivery out of the zone still requires a separate leg.
      -- Older offers have less time at full XP. Do not make them
      -- wait for a second pickup that may never arrive.
      if ctx.forecastVisits and visitOffers and #snapshot.questLog == 0
          and fact.kind == "Accept" and fact.zoneId ~= player.zoneId
          and fact.quest.level and fact.quest.level > player.level - tuning.visitBatchLevelGap then
        local count = visitOffers[fact.zoneId] or 0
        if count < tuning.visitBatchMinOffers or fact.quest.turnin_zone_id ~= fact.zoneId then
          fDen = fDen + fact.travel / (1 + count)
        end
      end
      -- Bridge targets enter from the OWNING player's bridge
      -- table (routing-core F3): a partner-only quest reads the
      -- partner's table, a shared quest reads both tables, each
      -- target counted once per player per cluster. A target the
      -- owning player already completed counts zero for that
      -- player (Step 4 rule). No multipliers: the discounted XP
      -- and discounted time from the table enter as they are,
      -- which is the Resolution R-B shape the solo score uses.
      --
      -- Slice-aware assignment (corrective pass 9, V1;
      -- DR-R2-04): the contribution first records every target
      -- the fact's tables list, WITHOUT crediting any of them,
      -- and ranks on the standalone total (own terms plus all
      -- listed targets). Credit is assigned only after the
      -- sort and the slice, below: each target goes to the
      -- earliest slice member in rate order that lists it, so
      -- credit always lands on a fact the selected slice
      -- actually contains, a shared target is never counted
      -- twice for one player, and a target no slice member
      -- lists earns nothing. The old shape credited targets
      -- during this loop in quest id order, before the sort,
      -- so the first fact to list a target owned its credit
      -- even when the slice ranked it last or left it out.
      -- Eligibility's bridge walk remains the AND gate: a
      -- target whose prerequisite groups require co-sources
      -- the walk cannot satisfy from this source is never in
      -- this fact's list at all, so assignment only ever
      -- redistributes credit the walk already proved
      -- satisfiable from the credited source.
      local candTargets = {}
      local function collectTargets(bvTable, ownerCompleted, tag)
        if bvTable == nil or bvTable.targets == nil then return end
        for i = 1, #bvTable.targets do
          local target = bvTable.targets[i]
          candTargets[#candTargets + 1] = {
            tag = tag, questId = target.questId,
            xp = target.xp or 0, time = target.time or 0,
            done = ownerCompleted[target.questId] and true or false,
          }
        end
      end
      if fact.ownerPartner then
        collectTargets(partnerBridgeValues
          and partnerBridgeValues[qid], partnerCompletedSet, "P")
      else
        collectTargets(bridgeValues[qid], completedSet, "L")
        if partner ~= nil and fact.duoBucket == "shared" then
          collectTargets(partnerBridgeValues
            and partnerBridgeValues[qid], partnerCompletedSet, "P")
        end
      end
      local listXp, listTime = 0, 0
      for i = 1, #candTargets do
        local ct = candTargets[i]
        if not ct.done then
          listXp = listXp + ct.xp
          listTime = listTime + ct.time
        end
      end
      -- Catch-up weighting: the lower-level player's Bucket 2
      -- bridge value (the discounted downstream XP from that
      -- player's own table, counted above) is weighted up by the
      -- preference. At equal levels lowerName is nil and the
      -- preference has no directional effect. The standalone
      -- total carries the weighting on the full listed total;
      -- the assigned total below carries it on the assigned
      -- total, the same rule at both stages.
      local catchup = partner ~= nil and fact.duoBucket == "catchup"
        and catchUpActive and fact.assignee == lowerName
      -- Consider stopping at a cashable reward, or before a chain
      -- with no known XP. Keep the source's entire required travel
      -- and remove both the optional trip's time and its XP.
      if not partner and listTime > 0 and qXp > 0 and not fact.trivial
          and not fact.quest.dungeon_id and not fact.exhaustedAwaitingReady
          and (listXp == 0 or fact.kind == "TurnIn" or (fact.kind == "Accept"
            and fact.quest.giver_kind ~= "item" and #(fact.quest.objectives or {}) == 0
            and fact.remainingTravelWeight == 0 and fact.x and fact.y
            and fact.x == fact.quest.turnin_x and fact.y == fact.quest.turnin_y
            and fact.zoneId == (fact.quest.turnin_zone_id or fact.quest.zone_id))) then
        local mult = clusterStayMult(earnsStay(fact),
          playerContinent and zoneContinents[fact.zoneId] == playerContinent)
        local immediate = qXp / math.max(1, fDen + fact.travel) * mult
        if immediate > score then score = immediate end
      end
      local sNum = qXp + listXp
      if catchup then sNum = sNum + catchUpPref * listXp end
      contribs[#contribs + 1] = {
        qid = qid, num = sNum, den = fDen + listTime,
        ownNum = qXp, ownDen = fDen, targets = candTargets,
        catchup = catchup and true or false,
        travel = fact.travel, divergedSolo = divergedSolo,
        isField = fact.isField, fieldComp = fact.fieldComp or 0,
        zoneId = fact.zoneId, x = fact.x, y = fact.y,
        targetNpcName = fact.targetNpcName,
      }
      if fact.bridgeValue > bestBridge then
        bestBridge = fact.bridgeValue
      end
    end
  end
  -- Rank the facts by the planner's own per-quest valuation
  -- rate (contribution XP per contribution second). Ties
  -- break by quest id, so the ranking is a total order and
  -- the slice is deterministic.
  table.sort(contribs, function(a, b)
    local aDen = a.den > 0 and a.den or 1
    local bDen = b.den > 0 and b.den or 1
    local aRate = a.num / aDen
    local bRate = b.num / bDen
    if aRate ~= bRate then return aRate > bRate end
    return a.qid < b.qid
  end)
  local limit = math.min(#contribs, hubSliceSize)
  if not partner and #contribs > 1 then
    -- The rate sort omits the approach. Even a fact below the cut
    -- can win on its own. Price each standalone offer before assigning
    -- shared bridge targets to the prefix, paying its whole itinerary.
    local groups
    limit = 0
    for i = 1, #contribs do
      local c = contribs[i]
      local mult = clusterStayMult(earnsStay(facts[c.qid]),
        playerContinent and zoneContinents[c.zoneId] == playerContinent)
      local single = c.num / math.max(1, c.den + c.travel) * mult
      if single > score then score = single end
      -- Compact in rank order. Mirror exclusiveBlocked/take for
      -- unheld siblings. A displaced offer still competed above.
      if limit < hubSliceSize then
        local f = facts[c.qid]
        local group = not f.logEntry and f.quest.exclusive_group_id
        if not group or not groups or not groups[group] then
          limit = limit + 1
          contribs[limit] = c
          if group then
            groups = groups or {}
            groups[group] = true
          end
        end
      end
    end
  end
  -- Assignment (DR-R2-04, see above): walk the slice in
  -- rate order and give each listed target to the first
  -- slice member that lists it, once per owning player.
  -- The member's contribution is then its own terms plus
  -- its ASSIGNED targets only; a member whose listed
  -- targets all went to earlier members, or whose targets
  -- the owner already completed, contributes its own terms
  -- alone.
  local seenTargets = {}
  for i = 1, limit do
    local c = contribs[i]
    local aXp, aTime = 0, 0
    for j = 1, #c.targets do
      local ct = c.targets[j]
      local key = ct.tag .. ":" .. tostring(ct.questId)
      if seenTargets[key] == nil then
        seenTargets[key] = true
        if not ct.done then
          aXp = aXp + ct.xp
          aTime = aTime + ct.time
        end
      end
    end
    c.num = c.ownNum + aXp
    if c.catchup then c.num = c.num + catchUpPref * aXp end
    c.den = c.ownDen + aTime
    c.targets = nil
  end
  local entry = clusters[clusterId]
  local zoneMult = clusterStayMult(entry.inPlayerZone, entry.inPlayerContinent)
  local localZone = false
  local farthest, terminal = 0, not partner
  local freeSlots = (tuning.questLogMaxSlots or 20) - #(snapshot.questLog or {})
  local sharedDelivery, deliveryWork = freeSlots >= 2, 0
  local cumNum, cumDen = 0, 0
  local sliceTravel = nil
  local sliceDiverged = false
  for i = 1, limit do
    local c = contribs[i]
    local overlapSave = 0
    if c.isField and overlapDiscount > 0 and c.fieldComp > 0 then
      for j = 1, i - 1 do
        local p = contribs[j]
        if p.isField and p.zoneId == c.zoneId then
          local sameCamp = (c.targetNpcName ~= nil
              and c.targetNpcName == p.targetNpcName)
            or (c.x ~= nil and c.y ~= nil and p.x ~= nil and p.y ~= nil
              and yardsInZone(c.zoneId, c.x, c.y, p.x, p.y,
                ctx.zoneDims, tuning) <= overlapRadius)
          if sameCamp then
            overlapSave = c.fieldComp * overlapDiscount
            break
          end
        end
      end
    end
    cumNum = cumNum + c.num
    cumDen = cumDen + (c.den - overlapSave)
    if sliceTravel == nil or c.travel < sliceTravel then
      sliceTravel = c.travel
    end
    if c.divergedSolo then sliceDiverged = true end
    local den = cumDen + (sliceTravel or 0)
    if not partner and (#contribs > 1 or ctx.priceVisits) then
      local f = facts[c.qid]
      -- Only a selected stop can earn the current-zone premium.
      -- Keep the existing continent preference at hub scope.
      localZone = localZone or earnsStay(f)
      zoneMult = clusterStayMult(localZone, entry.inPlayerContinent)
      -- Held jobs with nothing beyond the next stop must at least
      -- reach the most distant stop. No added charge for a tail
      -- that already connects sites or for duplicated approaches.
      if terminal then
        terminal = f.logEntry and c.x and c.y and not f.quest.dungeon_id
          and f.remainingTravelWeight == 0 and f.bridgeValue == 0 and c.den == f.completion
        if terminal then
          if c.travel > farthest then farthest = c.travel end
          den = cumDen + farthest
        end
      end
      -- For identical bare deliveries, one fully priced giver to
      -- hand-in leg serves every pickup. Keep both interactions.
      -- Mixed prefixes revert to the original sum of full prices.
      if sharedDelivery then
        local first = facts[contribs[1].qid]
        local finish = f.remainingPoints[1]
        local common = first.remainingPoints[1]
        sharedDelivery = i <= freeSlots and c.x and c.y and #f.remainingPoints == 1
          and f.kind == "Accept" and not f.quest.dungeon_id
          and f.quest.giver_kind ~= "item" and #(f.quest.objectives or {}) == 0
          and c.den == f.completion + f.remainingTravelWeight and f.remainingTravelWeight > 0
          and f.bridgeValue == 0
          and finish and finish.x and finish.y and common
          and f.zoneId == first.zoneId and c.x == first.x and c.y == first.y
          and finish.zoneId == common.zoneId and finish.x == common.x and finish.y == common.y
          and f.travel == first.travel and f.remainingTravelWeight == first.remainingTravelWeight
        if sharedDelivery then
          deliveryWork = deliveryWork + f.completion
          den = f.travel + f.remainingTravelWeight + deliveryWork
        end
      end
    end
    if den < 1 then den = 1 end
    local s = (cumNum / den) * zoneMult
    if sliceDiverged then
      -- Split penalty: a subtraction in score units (XP per
      -- second) when a Bucket 3 goal in this slice would pull
      -- one player into a different zone from the partner,
      -- not a divisor. Each prefix carries its own penalty
      -- state, so a prefix that avoids the diverged fact is
      -- never charged for it.
      s = s - splitPenaltyScore
      if s < 0 then s = 0 end
    end
    if s > score then score = s end
  end
  entry.score = score
  entry.bestBridge = bestBridge
  entry._exact = true
  return score
end

local factsSig = snapshotMaterialFactsSig(snapshot)
local hub = nil
local prevHubSticky = false
local committedLeadQid = nil
local prev = snapshot.committedHorizon
local sameMaterialFacts = prev ~= nil
  and prev.plannedFactsSig ~= nil
  and prev.plannedFactsSig == factsSig
if prev ~= nil and prev.currentStep ~= nil then
  local prevFact = facts[prev.currentStep.questId]
  if prevFact ~= nil then
    -- A level jump of 2 or more since this horizon was planned
    -- re-opens the hub choice (plan line 225, amended): stickiness
    -- keeps the old hub only while the level is close to the level
    -- the horizon was planned at. Without a recorded plannedLevel
    -- the old horizon keeps its stickiness.
    -- When no material fact changed since prev was planned
    -- (sameMaterialFacts), preserve the actual hub prev was planned
    -- from (prev.plannedHub) rather than prevFact.cluster: when the
    -- committed lead came from outside the hub (in-log quest, town
    -- sweep, or hub pickup), replacing hub with prevFact.cluster
    -- mutates the candidate set on the very next replan and induces
    -- a same-position 2-cycle oscillation.
    -- A durable travel-context change releases the hub
    -- inheritance (yoyo ordering pass, deep review R6).
    -- The comparison is on the hearth anchor
    -- (plannedHearthAnchorSig: the bind, both seats),
    -- the travel fact whose
    -- change reprices every route durably without
    -- changing the frontier. When the anchor changes, the
    -- hub is not inherited at all, neither as
    -- prev.plannedHub nor as prevFact.cluster, and is
    -- re-picked by score below exactly as a fresh plan
    -- picks it: inheriting the old lead's cluster would
    -- keep deriving the old lead from inside the old hub,
    -- which never sees the new prices (a hearth rebind
    -- reprices the migration hub, but the inherited local
    -- hub still derives the local lead). A cooldown bucket
    -- flip or an availability flip does not release it
    -- (see the anchor's definition: the bucket is
    -- transient and self-reversing, the spending plan
    -- priced the spend, and the model derives
    -- availability from the cooldown). Membership changes (completions,
    -- pickups) keep the inheritance, so ordinary play
    -- keeps its candidate-set stability; the frontier
    -- itself changed there, and the inherited hub is what
    -- scopes it. Horizons stamped before the anchor
    -- existed carry no plannedHearthAnchorSig and keep
    -- the inheritance, having nothing to release against.
    -- Under unchanged material facts the preservation
    -- branch above remains the anti-oscillation
    -- guarantee.
    local travelChanged = prev.plannedHearthAnchorSig ~= nil
      and prev.plannedHearthAnchorSig
        ~= snapshotHearthAnchorSig(snapshot)
    if prev.plannedLevel == nil
        or player.level - prev.plannedLevel < 2 then
      if sameMaterialFacts and prev.plannedHub ~= nil
          and clusters[prev.plannedHub] ~= nil then
        hub = prev.plannedHub
        prevHubSticky = true
      elseif not travelChanged then
        hub = prevFact.cluster
      end
      if sameMaterialFacts
          and prevFact.kind == prev.currentStep.stepKind
          and (prev.currentStep.objectiveIndex == nil
            or prevFact.objectiveIndex == prev.currentStep.objectiveIndex) then
        committedLeadQid = prevFact.questId
      end
    end
  end
end
if hub == nil then
  -- Branch and bound pick: clusters are visited in the same
  -- ascending order as the exact pick. A cluster whose score
  -- bound is at most the incumbent best exact score cannot
  -- strictly exceed it, and an equal score never displaces an
  -- earlier hub in ascending order, so its exact score is not
  -- needed for the pick and is skipped. Any later reader of a
  -- skipped cluster's score goes through exactScore, which
  -- computes and memoizes it on demand.
  branchBoundStats.boundPicks = branchBoundStats.boundPicks + 1
  local bestScore = nil
  for _, clusterId in ipairs(clusterIds) do
    local bound = clusterScoreBound(clusterId)
    if bound ~= nil and bestScore ~= nil and bound <= bestScore then
      branchBoundStats.skipped = branchBoundStats.skipped + 1
    else
      local score = exactScore(clusterId)
      if bestScore == nil or score > bestScore
          or (score == bestScore and clusterId < hub) then
        bestScore = score
        hub = clusterId
      end
    end
  end
end

-- The planner's own pre-ordering step price: travel plus
-- completion plus the remaining chain travel, the same sum
-- step construction uses before orderedTravel exists. Shared
-- by the last-chance rule below and the Pass 4 retention rule.
local function stepPrice(f)
  return (f.travel or 0) + (f.completion or 0)
    + (f.remainingTravel or 0)
end

-- Near a level boundary, compare proven solo deliveries before
-- committing to a chain or cluster. The lower bound on any two
-- deliveries is the cheapest first cash-in plus another turn-in.
-- No credit here for a quest that has yet to unlock. Leave ordinary
-- work, pins, protected blocks and transport tradeoffs alone.
if hub and not partner and not prevHubSticky and not committedLeadQid
    and not next(pinnedSet) and player.xp and player.xpMax
    and player.xpMax > player.xp and player.xp > 0
    and #(snapshot.questLog or {}) < (tuning.questLogMaxSlots or 20) then
  local needed = player.xpMax - player.xp
  local firstCost, best, bestCost
  local canCompare = true
  for _, id in ipairs(factIds) do
    local f = facts[id]
    local q = f.quest
    if f.kind == "Accept" and f.zoneId == player.zoneId
        and not q.dungeon_id and q.giver_kind ~= "item"
        and #(q.objectives or {}) == 0 and not f.trivial
        and (q.turnin_zone_id or q.zone_id) == player.zoneId
        and q.turnin_x and q.turnin_y and f.travelMethod == "ground"
        and q.xp_known ~= false and f.xpValue then
      local cost = stepPrice(f)
      if not firstCost or cost < firstCost then firstCost = cost end
      if f.xpValue >= needed and (not bestCost or cost < bestCost) then
        best, bestCost = f, cost
      end
    elseif not f.cleanupValued and (f.logEntry or f.cluster == hub) then
      canCompare = false
      break
    end
  end
  if canCompare and best and bestCost < firstCost + tuning.turninSeconds then
    hub = best.cluster
    best.directFinish = true
  end
end

-- Last-chance rule (Council Pass 3, checkpoint 3A): cluster
-- scores compare XP rates only, so a hub whose slice is fresh
-- outbids the player's own zone even when a local quest's
-- useful window closes at the player's current level and
-- leaving strands it for good. When the pick would move the
-- player out of their current zone, an admissible local fact
-- whose window closes now (player level at the quest's
-- max_useful_level, and not already trivial: a quest already
-- past its window is a leftover, not a last chance) and
-- whose own step price beats the cheapest step the picked
-- hub offers keeps the pick local: the expiring work is
-- planned before departure. The migration lead is not
-- ordered yet at pick time, so the comparison prices the
-- picked hub by its cheapest fact, the lowest price at
-- which the migration could start.
-- Last-chance is for the initial pick. It is skipped when the
-- hub was restored from the committed plan (prevHubSticky) and
-- also when the committed lead itself is being held under
-- unchanged material facts (committedLeadQid, the Grok lead-hold
-- condition keyed on the same signature): replacing the hub in
-- either case trades the committed route for a local quest just
-- because the player moved.
if committedLeadQid == nil and not prevHubSticky
    and hub ~= nil and player.zoneId ~= nil
    and clusters[hub] ~= nil and not clusters[hub].inPlayerZone then
  -- Resolution gate (corrective pass 9, V5-D1): the rule
  -- below prices the picked hub's facts and the expiring
  -- local facts with stepPrice, so exactly those facts
  -- resolve first (the second loop mirrors the pricing
  -- loop's own filter, so a fact the rule cannot price is
  -- not resolved for it).
  for _, qid in ipairs(clusters[hub]._qids) do
    local f = facts[qid]
    if f ~= nil and f._deferredPartnerChain ~= nil then
      resolveDeferredPartnerChain(f, ctx)
      perfInc("d1_resolved_lastchance")
    end
  end
  for _, qid in ipairs(factIds) do
    local f = facts[qid]
    if f ~= nil and f._deferredPartnerChain ~= nil
        and not f.ownerPartner and f.zoneId == player.zoneId
        and f.quest.max_useful_level ~= nil
        and player.level >= f.quest.max_useful_level
        and not f.trivial then
      resolveDeferredPartnerChain(f, ctx)
      perfInc("d1_resolved_lastchance")
    end
  end
  local migrationPrice = nil
  for _, qid in ipairs(clusters[hub]._qids) do
    local p = stepPrice(facts[qid])
    if migrationPrice == nil or p < migrationPrice then
      migrationPrice = p
    end
  end
  if migrationPrice ~= nil then
    local bestQid, bestPrice = nil, nil
    for _, qid in ipairs(factIds) do
      local f = facts[qid]
      if not f.ownerPartner and f.zoneId == player.zoneId
          and f.quest.max_useful_level ~= nil
          and player.level >= f.quest.max_useful_level
          and not f.trivial then
        local p = stepPrice(f)
        if p < migrationPrice
            and (bestPrice == nil or p < bestPrice) then
          bestQid, bestPrice = qid, p
        end
      end
    end
    if bestQid ~= nil then
      hub = facts[bestQid].cluster
    end
  end
end

-- Handoff retention (Council Pass 4): a quest the previous
-- committed horizon already admitted and priced can lose its
-- place at a replan boundary even when nothing about it
-- changed: the lead completes in an adjacent zone (the
-- specimen: quest 6103's turn-in in Darnassus, zone 1657), the
-- replan's hub pick goes elsewhere, and the hub candidate
-- filter drops the quest from the plan entirely, one replan
-- before its window closes. Retention derives the hold from
-- the previous committed horizon on the snapshot (stamped by
-- Init before planning), so it keeps no state of its own and
-- clears itself: a held quest that completes or becomes
-- ineligible has no fact, one accepted into the log has a log
-- entry, and one already past its window is trivial. One hold
-- at a time, the first qualifying quest in horizon order. The
-- window test is the last-chance rule's: the window closes at
-- the player's current level. A partner-owned step is never
-- held here (contract R8: holds are evaluated per objective
-- ownership), and a pinned quest needs no hold.
local heldQuestId, heldLead = nil, false
local heldGeneration = nil
if hub ~= nil and prev ~= nil then
  local heldFact = nil
  -- Renewal bound (corrective pass 3, G7; contract R6):
  -- the witness each candidate carries is the generation
  -- stamped on the previous horizon's step that names it
  -- (a block member inherits its containing step's
  -- witness). An unstamped step is a genuine witness: the
  -- committed plan reached the quest by normal evaluation,
  -- generation 0, so its first hold is generation 1. A
  -- step stamped heldFromPrevPlan witnesses on the
  -- strength of the previous hold alone, so its candidate
  -- hold is one generation further. A candidate whose
  -- next generation would exceed
  -- tuning.retentionMaxGenerations does not qualify, and
  -- the scan continues: a later candidate with a fresher
  -- witness can still be held. Before this bound the hold
  -- renewed itself indefinitely under unchanged facts
  -- (DR3-15: 50 of 50 replans).
  local retentionMaxGenerations =
    tuning.retentionMaxGenerations or 2
  local function considerHeld(qid, witnessGen)
    if heldFact ~= nil or qid == nil then return end
    local f = facts[qid]
    if f ~= nil and f.logEntry == nil and not f.ownerPartner
        and not pinnedSet[qid]
        and f.quest.max_useful_level ~= nil
        and player.level >= f.quest.max_useful_level
        and not f.trivial
        and f.cluster ~= nil and f.cluster ~= "none"
        and clusters[f.cluster] ~= nil
        and f.cluster ~= hub then
      local nextGen = (witnessGen or 0) + 1
      if nextGen <= retentionMaxGenerations then
        heldFact = f
        heldGeneration = nextGen
      end
    end
  end
  local function scanHeldStep(step)
    if step == nil then return end
    local witnessGen = 0
    if step.heldFromPrevPlan then
      witnessGen = step.heldGeneration or 1
    end
    considerHeld(step.questId, witnessGen)
    if step.block ~= nil and type(step.block.members) == "table" then
      for _, m in ipairs(step.block.members) do
        considerHeld(m.questId, witnessGen)
      end
    end
  end
  scanHeldStep(prev.currentStep)
  for _, s in ipairs(prev.nextSteps or {}) do scanHeldStep(s) end
  if heldFact ~= nil then
    heldQuestId = heldFact.questId
    -- Leadership is priced the way the last-chance rule prices
    -- the migration: against the cheapest step the picked hub
    -- offers, the lowest price at which the new plan could
    -- start. When the held step beats it, the pick becomes the
    -- held quest's cluster and ordering takes it first; when
    -- it does not, the quest still keeps horizon membership
    -- through the candidate bypass and the post-loop append
    -- below. When the last-chance rule already moved the pick
    -- to a cheaper in-window local candidate, that candidate's
    -- cluster prices the rival, so the 3A pick keeps the lead
    -- and the held quest is retained as a member: the cheaper
    -- candidate replaces the hold as the lead.
    -- Resolution gate (corrective pass 9, V5-D1): the
    -- leadership test below prices the held fact and the
    -- picked hub's facts with stepPrice, so those facts
    -- resolve before the comparison.
    if heldFact._deferredPartnerChain ~= nil then
      resolveDeferredPartnerChain(heldFact, ctx)
      perfInc("d1_resolved_retention")
    end
    if clusters[hub] ~= nil and clusters[hub]._qids ~= nil then
      for _, qid in ipairs(clusters[hub]._qids) do
        local f = facts[qid]
        if f ~= nil and f._deferredPartnerChain ~= nil then
          resolveDeferredPartnerChain(f, ctx)
          perfInc("d1_resolved_retention")
        end
      end
    end
    local rivalPrice, paying
    if clusters[hub] ~= nil and clusters[hub]._qids ~= nil then
      for _, qid in ipairs(clusters[hub]._qids) do
        local f = facts[qid]
        if not f.unconfirmed and not (f.kind == "Accept" and f.quest.giver_kind == "item")
            and ((f.xpValue or 0) > 0 or f.bridgeValue > 0) then
          paying = true
        end
        local p = stepPrice(f)
        if rivalPrice == nil or p < rivalPrice then
          rivalPrice = p
        end
      end
    end
    -- An expiring offer with no known award or unlock can stay
    -- on the horizon, but its low price alone cannot justify a
    -- solo detour ahead of confirmed work. An uncertain profession
    -- gate or an item start cannot prove a payoff. Leave class work alone.
    if committedLeadQid == nil
        and (not paying or partner or heldFact.xpValue or heldFact.bridgeValue > 0
          or heldFact.isClassMilestone or heldFact.quest.class_id or heldFact.quest.class_ids)
        and rivalPrice ~= nil and stepPrice(heldFact) < rivalPrice then
      hub = heldFact.cluster
      heldLead = true
    end
  end
end

-- Dungeon pickup in the hub, plan line 395 and A7. A dungeon outcome
-- quest under Pickup or Running whose giver stands in the current hub
-- or on the current travel leg is picked up in the hub: the Accept or
-- TurnIn step walks to the giver on the ground, it does not pay the
-- dungeon entry cost, and it does not move the travel zone into the
-- instance. Other dungeon steps keep the entry cost. The geographic
-- test also runs for non-dungeon quests: a bridge quest outside the
-- hub cluster whose giver stands in the hub is a hub candidate too.
-- Reconciliation step 4 (fix pass 7 Wave A2): each player's own
-- mode governed their own frontier above; the LEADER's mode map
-- governs these joint horizon decisions (hub pickup qualification
-- and dungeon Accept admissibility) when a leader map is known.
local jointModes = leaderModes or ctx.modes
local function applyHub(hubId)
  -- Rebuild once per hub choice, including after a dungeon removal.
  local hubIds = {}
  for qid, fact in pairs(facts) do
    -- The quest's own fact never qualifies it: a lone remote dungeon
    -- quest would otherwise become its own hub and qualify itself as
    -- an in-passing pickup with no independently reachable hub. A
    -- dungeon Accept fact never anchors another quest either: two
    -- dungeon outcomes at the same giver would otherwise qualify
    -- each other while neither is reachable without the entry leg.
    -- A dungeon TurnIn or objective step can still anchor: its giver
    -- or objective is a real stop the player is already working.
    local isDungeonAccept = fact.quest ~= nil
      and fact.quest.dungeon_id ~= nil and fact.kind == "Accept"
    if fact.cluster == hubId and not isDungeonAccept then
      hubIds[#hubIds + 1] = qid
    end
  end
  table.sort(hubIds)
  for qid, fact in pairs(facts) do
    -- A second hub choice must clear the first choice's flags.
    if fact.giverInHub then fact.giverInHub = nil end
    if fact.hubPickup then fact.hubPickup = nil end
    local quest = fact.quest
    if giverInHub(quest, facts, hubIds, from, tuning, qid,
        ctx.zoneDims) then
      fact.giverInHub = true
      if quest.dungeon_id ~= nil then
        local mode = jointModes[quest.dungeon_id] or "Off"
        if (mode == "Pickup" or mode == "Running")
            and (fact.kind == "Accept" or fact.kind == "TurnIn") then
          -- Ordering stays in the giver's zone even for a
          -- cross-water pickup.
          fact.hubPickup = true
        end
      end
    end
  end
end

-- A dungeon Accept under Pickup is admissible only when the player
-- can reach the giver without the dungeon entry leg: the giver
-- stands in the hub (hubPickup), or the player is already in the
-- giver's zone. Otherwise the quest can become its own hub and
-- qualify itself as an in-passing pickup while the only way in is
-- the fixed entry placeholder, which is not a real route. A pin
-- may change the order of reachable work, but it does not admit a
-- pickup with no independent route: a pinned stop still needs the
-- giver in the hub or in the player's zone. Running keeps the
-- entry leg as the run model, so it is admissible.
local function isDungeonAcceptBlocked(fact)
  local quest = fact.quest
  if quest.dungeon_id == nil or fact.kind ~= "Accept" then
    return false
  end
  local mode = jointModes[quest.dungeon_id] or "Off"
  if mode ~= "Pickup" then return false end
  if fact.hubPickup then return false end
  if pinnedSet[fact.questId] and fact.travelMethod ~= "dungeon"
      and ctx.dungeons[quest.dungeon_id] and ctx.dungeons[quest.dungeon_id].area_id then
    return false
  end
  local giverZone = quest.giver_zone_id or quest.zone_id
  if giverZone == player.zoneId then return false end
  return true
end

applyHub(hub)
-- Resolution gate (corrective pass 9, V5-D1): the
-- dungeon-Accept verdict below (isDungeonAcceptBlocked,
-- consulted by clusterUsable and by the removal loop)
-- reads fact.travelMethod for a pinned dungeon Accept,
-- the one post-pick verdict that reads a fold-written
-- field, so a deferred fact of exactly that shape resolves
-- before the verdict. Every other input the verdict reads
-- (kind, the quest's dungeon, hub standing, the giver's
-- zone) is fold-invariant, and no other deferred shape is
-- resolved here.
for qid, fact in pairs(facts) do
  if fact._deferredPartnerChain ~= nil
      and pinnedSet[qid] and fact.kind == "Accept"
      and fact.quest.dungeon_id ~= nil then
    resolveDeferredPartnerChain(fact, ctx)
    perfInc("d1_resolved_dungeon")
  end
end
-- Re-pick the hub when the chosen hub has no admissible fact: a hub
-- made only of inadmissible dungeon Accepts would offer a step the
-- player cannot reach. Re-pick by score, never by stickiness, and
-- re-apply the hub test after each re-pick, since giverInHub and
-- hubPickup depend on the hub.
local function clusterUsable(clusterId)
  for _, qid in ipairs(sortedKeys(facts)) do
    local fact = facts[qid]
    if fact.cluster == clusterId and not isDungeonAcceptBlocked(fact) then
      return true
    end
  end
  return false
end
local triedHubs = {}
while hub ~= nil and not clusterUsable(hub) do
  triedHubs[hub] = true
  local bestScore = nil
  local nextHub = nil
  for _, clusterId in ipairs(clusterIds) do
    if not triedHubs[clusterId] then
      local score = exactScore(clusterId)
      if bestScore == nil or score > bestScore
          or (score == bestScore and clusterId < nextHub) then
        bestScore = score
        nextHub = clusterId
      end
    end
  end
  hub = nextHub
  if hub ~= nil then applyHub(hub) end
end
-- Inadmissible dungeon Accepts leave the horizon and are named in
-- the why as no travel path, so the reason names the missing route
-- instead of silently dropping the quest.
local removedClusters = {}
for qid, fact in pairs(facts) do
  if isDungeonAcceptBlocked(fact) then
    excluded[#excluded + 1] = {
      questId = qid,
      reason = "no travel path to objective",
    }
    if fact._deferredPartnerChain ~= nil then
      perfInc("d1_discarded")
      perfInc("d1_swept_dungeon")
    end
    removedClusters[fact.cluster] = true
    facts[qid] = nil
  end
end
for clusterId in pairs(removedClusters) do
  local best = 0
  for _, qid in ipairs(sortedKeys(facts)) do
    local fact = facts[qid]
    if fact.cluster == clusterId and fact.bridgeValue > best then
      best = fact.bridgeValue
    end
  end
  if clusters[clusterId] ~= nil then
    clusters[clusterId].bestBridge = best
  end
end
return catchUpActive, committedLeadQid, factsSig, heldLead,
  heldQuestId, heldGeneration, hub, jointModes, lowerName,
  overlapRadius, prev
end

local function buildFacts(Eligibility, bridgeValues, ctx,
    data, effLevel, flightPaths, from, frontier,
    localEligibleSet, logMap, maxBand, myName, partner,
    partnerBridgeValues, partnerEligibleList,
    partnerEligibleSet, partnerFlightPaths, partnerLevel,
    partnerLogMap, partnerName, partnerPos,
    partnerPricingSnap, unresolvedShareSet, pinnedSet,
    player, prereqs, quests, snapshot, tuning)
-- Pre-index unfinished located objectives across active log quests
-- (fix pass 57) for multi-objective camp-overlap picking.
local activeLogPoints = {}
local function indexLogPoints(lMap)
  if lMap == nil then return end
  for lqid, lEntry in pairs(lMap) do
    local lq = quests[lqid]
    if lq ~= nil and lEntry ~= nil and not lEntry.readyToTurnIn
        and not lEntry.isFailed then
      local objs = lq.objectives or {}
      for oi = 1, #objs do
        local o = objs[oi]
        if o.x ~= nil and o.y ~= nil
            and not objectiveComplete(lEntry, o, oi) then
          local oz = o.zone_id or lq.zone_id
          if oz ~= nil then
            local bucket = activeLogPoints[oz]
            if bucket == nil then
              bucket = {}
              activeLogPoints[oz] = bucket
            end
            bucket[#bucket + 1] = { qid = lqid, x = o.x, y = o.y }
          end
        end
      end
    end
  end
end
indexLogPoints(logMap)
if partner ~= nil then indexLogPoints(partnerLogMap) end

local facts = {}
local excluded = {}
local bandHeldOut = {}
local eligibleIds = frontier.eligible or {}
-- Failed log quests (fix pass 18, capture F1): Eligibility
-- blocks them from the frontier, and this filter keeps the
-- guarantee when a caller hands Plan a frontier built another
-- way: a failed quest's objectives are never routed to. The
-- exclusion reason surfaces in the held-out notes below.
do
  local kept = {}
  for i = 1, #eligibleIds do
    local qid = eligibleIds[i]
    local entry = logMap[qid]
    local q = quests[qid]
    if entry ~= nil and entry.isFailed then
      excluded[#excluded + 1] = {
        questId = qid, reason = "quest failed",
      }
    elseif q and q.sort_id == -284 and not partner
        and (q.alliance_contact or (q.giver_npc_id == q.turnin_npc_id
          and (q.giver_npc_id == 211022 or q.giver_npc_id == 211033)))
        and not pinnedSet[qid] and q.objectives and #q.objectives == 1 then
      -- The library milestones look like a conversation, but require
      -- multiple book hand-ins. Only the live ready flag proves it.
      -- Optional off-site books give roughly one kill of XP apiece.
      -- Keep pins, real log work and the Mage research unlock.
      local o = q.objectives[1]
      if o.kind == "talk" and not (entry and entry.readyToTurnIn) then
        excluded[#excluded + 1] = {questId=qid, reason="library hand-ins unconfirmed"}
      elseif not entry and o.kind == "collect" and o.zone_id ~= q.giver_zone_id
          and (q.xp_known == false or q.xp and q.level and q.xp <= 2 * (45 + 5*q.level))
          and player.class ~= "Mage" and player.class ~= 8 then
        excluded[#excluded + 1] = {questId=qid, reason="optional library book"}
      else
        kept[#kept + 1] = qid
      end
    else
      kept[#kept + 1] = qid
    end
  end
  eligibleIds = kept
end

-- Opportunity-cost Hearth check (fix pass 57): true when Hearthstone
-- is ready and either bound outside the player's current zone or an
-- in-log ready TurnIn waits in another zone (so a local same-zone
-- hearth saving >= 120s still fires freely when no cross-zone hearth
-- move is imminent).
if snapshot.hearthAvailable == true
    and snapshot.hearthCooldownSeconds == 0
    and snapshot.hearthstoneLocation ~= nil
    and snapshot.hearthstoneLocation.zoneId ~= nil then
  if snapshot.hearthstoneLocation.zoneId ~= player.zoneId then
    ctx.hasCrossZoneHearthCandidate = true
  else
    for _, entry in ipairs(snapshot.questLog or {}) do
      if entry.readyToTurnIn then
        local q = quests[entry.questId]
        local tz = q and (q.turnin_zone_id or q.zone_id)
        if tz ~= nil and tz ~= player.zoneId and q.turnin_x and q.turnin_y
            and not entry.isFailed and snapshot.hearthstoneLocation.x
            and snapshot.hearthstoneLocation.y
            and routerLegSeconds(ctx, snapshot.hearthstoneLocation,
              { zoneId = tz, x = q.turnin_x, y = q.turnin_y }) ~= nil then
          ctx.hasCrossZoneHearthCandidate = true
          break
        end
      end
    end
  end
end

local exitBreadcrumbDist = tuning.exitBreadcrumbDistanceYards or 300
local function computeFactMeta(
    qid, quest, logEntry, kind, dest, remainingPoints, remainingTravel,
    xpValue, trivial, fieldComp, refPos, isPartner)
  local qLevel = quest.quest_level or quest.level or 1
  local isMilestone = isClassMilestoneQuest(qid, quest)
  local safeMilestone = isMilestone and qLevel <= effLevel + 1
  local milestoneMult = safeMilestone
    and (tuning.classMilestoneMultiplier or 1.60) or 1.0
  local restedBonus = tuning.restedKillXpBonus or 0.35
  local localRested = (player.restedXp or 0) > 0
    and hasUnfinishedKillObjective(quest, isPartner and logMap[qid] or logEntry)
  local partnerRested = (partner ~= nil)
    and ((partner.restedXp or 0) > 0)
    and hasUnfinishedKillObjective(quest,
      isPartner and logEntry or (partnerLogMap and partnerLogMap[qid]))
  local localXpMult = milestoneMult * (localRested and (1 + restedBonus) or 1.0)
  local partnerXpMult = milestoneMult
    * (partnerRested and (1 + restedBonus) or 1.0)
  local isField = (kind ~= "Accept" and kind ~= "TurnIn")
  -- The reward requires reaching the turn-in even when it is in
  -- this zone. A common zone alone does not prove a shared trip.
  local remWeight = remainingTravel or 0
  local isExit = false
  if not hasCombatObjective(quest) and not isMilestone then
    if kind == "Accept" then
      local tz = quest.turnin_zone_id or quest.zone_id
      local tx, ty = quest.turnin_x, quest.turnin_y
      if tz ~= nil and dest.zoneId ~= nil and tz ~= dest.zoneId then
        isExit = true
      elseif tz == dest.zoneId and tx ~= nil and ty ~= nil
          and dest.x ~= nil and dest.y ~= nil
          and yardsInZone(dest.zoneId, dest.x, dest.y, tx, ty,
            ctx.zoneDims, tuning) > exitBreadcrumbDist then
        isExit = true
      end
    elseif kind == "TurnIn" and refPos ~= nil then
      if dest.zoneId ~= nil and refPos.zoneId ~= nil
          and dest.zoneId ~= refPos.zoneId then
        isExit = true
      elseif dest.zoneId == refPos.zoneId
          and dest.x ~= nil and dest.y ~= nil
          and refPos.x ~= nil and refPos.y ~= nil
          and yardsInZone(dest.zoneId, refPos.x, refPos.y, dest.x, dest.y,
            ctx.zoneDims, tuning) > exitBreadcrumbDist then
        isExit = true
      end
    end
  end
  -- Unknown-XP honesty (Council Pass 3, checkpoint 3C): a quest
  -- whose record carries no XP is credited zero XP in the rate
  -- and bound math below. Fix pass 57 invented a level-curve
  -- value for such quests near the player; the invention is
  -- removed, and no field carries a substitute.
  -- Only the fact needs to retain these values. Avoid a separate
  -- metadata table per candidate.
  return safeMilestone, localXpMult, partnerXpMult, isField,
    fieldComp or 0, remWeight, isExit
end

-- A full bag observation can eliminate a shopping trip. It cannot
-- open a gated quest. Credit each stack to at most one eligible
-- offer, with pins first and the frontier's canonical order after.
local bagOffers
if not partner and snapshot.bagDeliveries then
  local pending, used = {}, {}
  for _, entry in ipairs(frontier.unresolved or {}) do pending[entry.questId] = true end
  local function consider(id)
    if not snapshot.bagDeliveries[id] or pending[id] or logMap[id] then return end
    local q = quests[id]
    if not q or not q.bag_delivery or not localEligibleSet[id] or q.excluded_by_hint then return end
    for _, o in ipairs(q.objectives) do
      if used[o.target_item_id] then return end
    end
    for _, o in ipairs(q.objectives) do used[o.target_item_id] = true end
    bagOffers = bagOffers or {}
    bagOffers[id] = true
  end
  for _, id in ipairs(snapshot.pinnedStops or {}) do consider(id) end
  for _, id in ipairs(eligibleIds) do consider(id) end
end

-- A profitable circuit before sailing can briefly empty the log at
-- two intermediate hand-ins. Do not bid for a new destination there.
-- The itinerary only suppresses estimates. Normal selection still
-- decides every step from current facts, including during the circuit.
local through = tuning.combatProjectionThrough and tuning.combatProjectionThrough[player.class]
ctx.combatBids = not partner and through and player.level and player.level<=through
local departure = ctx.combatBids and player.xpMax and player.zoneId
    and snapshot.questLogStatus=="trusted" and snapshot.questLog
    and #snapshot.questLog==0 and not next(snapshot.pinnedStops or {})
local port = snapshot.committedHorizon and snapshot.committedHorizon.portTrip
if ctx.combatBids and port and port.started and not next(snapshot.pinnedStops or {}) and player.zoneId==port.zone
    and player.level==port.level and snapshot.timeSeconds and snapshot.timeSeconds>=port.started
    and snapshot.timeSeconds-port.started<tuning.carryMaxSeconds
    and not (snapshot.completedQuests or {})[port.last]
    and not (snapshot.skippedStops or {})[port.last]
    and not (snapshot.skippedStops or {})[port.field]
    and localEligibleSet[port.last]
    and (localEligibleSet[port.field] or (snapshot.completedQuests or {})[port.field]) then
  ctx.portTrip=port
  departure=false
end
if departure then
  -- Keep the origin of an open pickup bid while travelling. Crossing
  -- the border alone must not remove its combat value.
  local prev=snapshot.committedHorizon
  local step=prev and prev.currentStep
  ctx.departureZone=player.zoneId
  if step and step.stepKind=="Accept" and prev.departureZone and localEligibleSet[step.questId]
      and not (snapshot.skippedStops or {})[step.questId] then
    ctx.departureZone=prev.departureZone
  end
end

for _, qid in ipairs(eligibleIds) do
  local quest = quests[qid]
  if quest ~= nil and not quest.excluded_by_hint then
    local logEntry = logMap[qid]
    local dest = nil
    local kind = nil
    local objectiveIndex = 0
    local itemId = nil
    local targetName = quest.name or ("Quest " .. qid)
    local targetNpcName = nil
    local targetKind = nil
    local picked, collection = pickBestObjective(quest, logEntry, from,
      activeLogPoints, ctx.zoneDims, tuning, qid, ctx, eligibleIds, logMap)
    -- Readiness vs exhaustion (corrective pass 2, F5,
    -- DR-R1-08): pickBestObjective returns nil both for a
    -- ready entry and for a counts-exhausted one, and the
    -- base code read every nil as a TurnIn. The game's
    -- explicit verdict governs whenever the record carries
    -- it, in both directions: readyToTurnIn true builds a
    -- TurnIn even when the counts still read short, and
    -- readyToTurnIn false NEVER builds one on static
    -- grounds, because counts met with the objective
    -- unfinished is exactly the exhaustion shape (an event
    -- or scripted completion the counts cannot see). Only
    -- when the record carries no verdict at all (the flag
    -- absent, the shape the older fixtures and harness
    -- records take) does static completeness fill the gap:
    -- picker nil then means every objective complete, and
    -- the TurnIn stands as it did before this pass. (The
    -- first version of this fix required the flag true and
    -- demoted flag-absent complete entries to work steps;
    -- the full battery's Pass 1 child-acquisition suite
    -- caught it, and this three-way rule is the result.)
    -- A counts-exhausted entry builds a work step on its
    -- final objective, flagged exhaustedAwaitingReady.
    -- The states come from the one lifecycle classification
    -- (corrective pass 2 closure): "ready" is the game's
    -- true verdict or, with no verdict recorded, static
    -- completeness; "exhausted" is the explicit false
    -- verdict over exhausted counts.
    local localClass = lifecycleClass(quest, logEntry)
    local gameReady = localClass == "ready"
    local exhausted = localClass == "exhausted"
    local allDone = gameReady
    if logEntry == nil then
      kind = "Accept"
      -- The step target is the quest starter entity, not the
      -- quest title (fix pass 9, F13): the shipped record
      -- carries giver_entity_name and giver_kind ("npc",
      -- "object", or "item") from Wave A. Records without an
      -- entity name fall back to the giver NPC name, then to
      -- the quest name, which keeps pre-Wave-A data shapes
      -- (and the replay fixtures, whose quests carry no giver
      -- names) planning exactly as before.
      targetName = quest.giver_entity_name or quest.giver_npc_name
        or targetName
      targetNpcName = quest.giver_npc_name
      targetKind = quest.giver_kind
      dest = {
        zoneId = quest.giver_zone_id or quest.zone_id,
        x = quest.giver_x,
        y = quest.giver_y,
      }
    elseif allDone then
      kind = "TurnIn"
      targetNpcName = quest.turnin_npc_name
      -- The step target is the turn-in NPC, not the quest
      -- title (fix pass 10): leaving targetName as the quest
      -- name printed it three times on the card (kind line,
      -- title, route label). Falls back to the quest name
      -- when no turn-in NPC is recorded.
      if quest.turnin_npc_name ~= nil then
        targetName = quest.turnin_npc_name
      end
      dest = {
        zoneId = quest.turnin_zone_id or quest.zone_id,
        x = quest.turnin_x,
        y = quest.turnin_y,
      }
    else
      local objectives = quest.objectives or {}
      if picked == nil then
        -- Counts-exhausted, game not ready (F5): aim at the
        -- final objective. (pickBestObjective returns 1, not
        -- nil, for a zero-objective entry, so an exhausted
        -- entry always has a final objective to aim at.)
        picked = #objectives
      end
      local objective = objectives[picked] or {}
      kind = stepKindFor(objective)
      objectiveIndex = picked
      itemId = objective.use_item_id or objective.target_item_id
      dest = {
        zoneId = objective.zone_id or quest.zone_id,
        x = objective.x,
        y = objective.y,
      }
      -- A zone-level drop objective (Council Pass 5 step 3)
      -- marks its destination with the dungeon whose area
      -- holds the dropper, so leg pricing routes through the
      -- instance entrance instead of failing on the missing
      -- coordinate the source data never recorded. An
      -- objective the acquisition resolution locates at an
      -- emitted drop point (Council Pass 5 step 4) adopts
      -- that point as its destination outright.
      if dest.x == nil or dest.y == nil then
        local resKind, resDest = resolveAcquisition(qid, quest,
          objective, ctx)
        if resKind == "zoneDrop" then
          dest.dungeonId = resDest.dungeonId
        elseif resKind == "waypoint" then
          dest.zoneId = resDest.zoneId
          dest.x = resDest.x
          dest.y = resDest.y
        end
      end
      if objective.notes ~= nil then targetName = objective.notes end
      targetNpcName = objective.target_npc_name
    end
    local travel = nil
    local travelMethod = nil
    local travelPenalty = 0
    local missingCoords = dest.zoneId == nil or dest.x == nil
      or dest.y == nil
    -- Every objective needs a waypoint for a new pickup. Quests
    -- already held still get their next reachable objective or turn-in.
    local supplied = bagOffers and bagOffers[qid] and kind == "Accept"
    local acceptCoordless = not supplied and kind == "Accept" and hasUnplacedObjective(qid, quest, ctx)
    travel, travelMethod, _, travelPenalty = legSeconds(from,
      dest, quest, ctx, true)
    travelPenalty = travelPenalty or 0
    if kind == "Accept" and missingRecipient(quest) and not isItemStarterHold(quest,kind) then
      excluded[#excluded + 1] = { questId = qid, reason = "missing turn-in coordinates" }
    elseif travel == nil or acceptCoordless then
      excluded[#excluded + 1] = {
        questId = qid,
        reason = isItemStarterHold(quest, kind)
            and "item starter unconfirmed"
          or ((missingCoords or acceptCoordless)
            and "missing coordinates"
            or noPathReason(travelMethod)),
      }
    elseif (quest.level or quest.quest_level or 1) > maxBand
        or quest.in_band == false then
      -- Horizon band boundary: hold out quests above maxBandLevel
      -- (10 for M1 band 1-10, 60 for live band 1-60). Keep exact
      -- "above level 10 band" phrasing when maxBand == 10.
      local bandReason = "above level " .. tostring(maxBand) .. " band"
      if (quest.level or quest.quest_level or 1) <= maxBand then
        bandReason = "out of band"
      end
      bandHeldOut[#bandHeldOut + 1] = {
        questId = qid,
        reason = bandReason,
      }
    else
      local cMult = combatDifficultyMultiplier(quest, effLevel,
        partner ~= nil, tuning)
      local samples = tuning.soloObservations
      if samples and (partner or player.class ~= samples.class or player.race ~= samples.race) then
        samples = nil
      end
      local objSecs, fieldXp, dropReserve, estimate = remainingObjectiveSeconds(quest, logEntry,
        tuning, cMult, samples, qid, player.level, departure and not samples and not supplied
          and not quest.is_group and not quest.dungeon_id and dest.zoneId~=ctx.departureZone)
      if supplied then objSecs, fieldXp, dropReserve = 0, 0, 0 end
      if samples and not logEntry and samples.starterSeconds and quest.giver_kind == "item" then
        objSecs = objSecs + (samples.starterSeconds[tostring(qid)] or 0)
      end
      local completion = objSecs
        + (quest.turnin_seconds or tuning.turninSeconds)
      local xpValue = nil
      if quest.xp ~= nil and quest.xp_known ~= false then
        xpValue = Eligibility.DecayXp(quest.xp,
          quest.level or quest.quest_level or 1, player.level)
      end
      local bridge = bridgeValues[qid] or { value = 0, time = 0 }
      local level = quest.level or quest.quest_level or 1
      -- Remaining quest travel after this step's destination: an
      -- Accept still has to walk giver to every objective in order
      -- to turn-in, an objective step still has to reach the
      -- remaining unfinished objectives and then the turn-in, a
      -- TurnIn has nothing left. Priced with the same leg model as
      -- the step itself, matching the compiler's
      -- travel_seconds_for_quest. When a leg in that chain has no
      -- path, the quest is held out with a no travel path reason:
      -- the old Accept fallback to compiled whole-loop travel and
      -- the old objective-step fallback to zero both published an
      -- ETA for a trip that cannot be made.
      local remainingTravel = 0
      local remainingPoints = {}
      local noRemainingPath = false
      if kind == "Accept" then
        local objectives = quest.objectives or {}
        local turnin = {
          zoneId = quest.turnin_zone_id or quest.zone_id,
          x = quest.turnin_x,
          y = quest.turnin_y,
        }
        local points = {}
        for i = 1, supplied and 0 or #objectives do
          local obj = objectives[i]
          completion = completion + appendAcquisition(points, qid, quest, obj, ctx, effLevel)
        end
        if turnin.x ~= nil and turnin.y ~= nil then
          points[#points + 1] = turnin
        elseif #points > 0 then
          -- No turn-in means the trip ends at the giver, matching
          -- the compiler; dest is the giver on an Accept.
          points[#points + 1] = dest
        end
        -- The remaining chain prices with the hearth state the
        -- approach leg leaves behind: an approach that spent the
        -- hearth closes it for the rest of this itinerary, so the
        -- chain cannot spend it again. The state is restored
        -- after: this pricing is hypothetical, the spend commits
        -- only when the step is taken. The approach leg itself
        -- is chosen against the chain (fix pass 5, New 2): when
        -- it spent the hearth, its non-hearth alternative is
        -- priced too, and the cheaper itinerary wins, so a boat
        -- to the giver that saves the hearth for a later leg
        -- is not displaced by a cheap hearth first.
        local chosenTravel, chosenMethod, total, _, _, _,
          itineraryPen =
          Planner.frontierItinerary(travel, travelMethod, from,
            dest, quest, ctx, points)
        if chosenTravel == nil and #points > 0 then
          noRemainingPath = true
        elseif total ~= nil then
          travel = chosenTravel
          travelMethod = chosenMethod
          remainingTravel = total
          travelPenalty = itineraryPen or 0
        end
        remainingPoints = points
      elseif kind ~= "TurnIn" and (not missingCoords
          or resolveAcquisition(qid, quest, (quest.objectives or {})[picked], ctx) == "manualDungeon"
          or dest.dungeonId ~= nil) then
        local objectives = quest.objectives or {}
        local turnin = {
          zoneId = quest.turnin_zone_id or quest.zone_id,
          x = quest.turnin_x,
          y = quest.turnin_y,
        }
        local points = {}
        -- Keep the chosen continuation in the score and ordering search.
        for pos = 1, #(collection or objectives) do
          local i = collection and collection[pos] or pos
          if i ~= objectiveIndex then
            local obj = objectives[i]
            if not objectiveComplete(logEntry, obj, i) then
              completion = completion + appendAcquisition(points, qid, quest, obj, ctx, effLevel)
            end
          end
        end
        if turnin.x ~= nil and turnin.y ~= nil then
          points[#points + 1] = turnin
        end
        -- Same hearth state as the Accept branch above: the chain
        -- prices with the approach leg's spend applied, and the
        -- state is restored after this hypothetical pricing. The
        -- approach leg itself is chosen against the chain the
        -- same way (fix pass 5, New 2), so a boat to the
        -- objective that saves the hearth for the turn-in leg
        -- is not displaced by a cheap hearth first.
        local chosenTravel, chosenMethod, total, _, _, _,
          itineraryPen =
          Planner.frontierItinerary(travel, travelMethod, from,
            dest, quest, ctx, points)
        if chosenTravel == nil and #points > 0 then
          noRemainingPath = true
        elseif total ~= nil then
          travel = chosenTravel
          travelMethod = chosenMethod
          remainingTravel = total
          travelPenalty = itineraryPen or 0
        end
        remainingPoints = points
      end
      if noRemainingPath then
        excluded[#excluded + 1] = {
          questId = qid,
          reason = "no travel path to objective",
        }
      else
        local trivial = false
        if quest.max_useful_level ~= nil then
          trivial = player.level > quest.max_useful_level
        elseif player.level - level >= tuning.outlevelGap then
          trivial = true
        end
        local trivCap = Eligibility.EffectiveTrivialXpCap(
          player, data, tuning)
        if quest.xp ~= nil and quest.xp_known ~= false
            and quest.xp <= trivCap then
          trivial = true
        end
        -- Retain the bridge explanation even when readiness bypasses filtering.
        local assignee = myName
        local duoBucket = nil
        local partnerXpValue = 0
        local partnerTravel = nil
        local deferredRecord = nil
        if partner ~= nil then
          -- Step 8 buckets (fix pass 7 Wave A2): Bucket 1 shared
          -- when both players can progress the quest; Bucket 2
          -- when this player's completion unlocks a quest the pair
          -- can then do together (the downstream quest is already
          -- progressable by the partner); otherwise Bucket 3
          -- independent. A downstream quest the partner merely
          -- completed is not joint work ahead, so it no longer
          -- promotes the quest into Bucket 2.
          -- Level window, duo half (fix pass 9 Wave H, scaled in
          -- fix pass 57): a shared step must pass the window for
          -- BOTH members.
          -- Stage rule (corrective pass 2, F1, DR-R1-02 and
          -- DR4-09): shared classification derives from BOTH
          -- seats' lifecycle stages under one rule, never from
          -- raw log presence. A seat's stage for this quest is
          -- the lifecycleClass read (absent, failed, mid,
          -- exhausted, ready). The closure of this pass moved
          -- this site onto that classification: the picker-nil
          -- read it used before counted a counts-exhausted
          -- partner (explicit not-ready verdict) as ready, so
          -- her stage is now "exhausted", never ready, and an
          -- exhausted partner cannot make a shared TurnIn
          -- eligible. A quest FAILED on either seat never
          -- classifies shared: the raw-map disjunct this
          -- replaces resurrected exactly the entry the partner
          -- frontier had rejected as failed, and the step XP
          -- then summed a share for work she cannot perform.
          -- A shared TurnIn requires every holding seat ready
          -- (an absent seat keeps the Bucket 1 classification
          -- the Round 1 register recorded as by design). A
          -- shared Accept requires the partner not already
          -- holding the quest. A shared work step requires the
          -- partner absent-but-eligible or holding mid; when
          -- she is ready while this seat is mid, the stages
          -- diverge, the classification is not shared, and the
          -- local fact is withheld before the partner block
          -- below so her TurnIn publishes as her own step.
          -- The work arm reads the class itself, not a
          -- ready boolean (final closure correction): the
          -- governing table for a partner-held work quest
          -- is mid shared; ready not shared (her TurnIn
          -- takes precedence); exhausted not shared (her
          -- counts are complete and the game says not
          -- ready, so there is no work left to share);
          -- failed not shared. The first closure version
          -- wrote this arm as not pReady, which collapsed
          -- mid and exhausted into one arm and classified
          -- an exhausted partner's quest as shared work,
          -- crediting her XP share through pNeeds for work
          -- she cannot perform.
          local pEntry = partnerLogMap[qid]
          local pFailed = pEntry ~= nil
            and pEntry.isFailed == true
          local pClass = nil
          local pReady = false
          if pEntry ~= nil and not pFailed then
            pClass = lifecycleClass(quest, pEntry)
            pReady = pClass == "ready"
          end
          local stageShared = false
          if not pFailed then
            if kind == "TurnIn" then
              stageShared = pReady
            elseif kind == "Accept" then
              stageShared = pEntry == nil
                and partnerEligibleSet[qid] == true
            elseif pEntry ~= nil then
              -- Eligibility to pick up does not imply a shared action.
              stageShared = pClass == "mid" and objectiveIndex > 0
                and not objectiveComplete(pEntry,
                  (quest.objectives or {})[objectiveIndex] or {}, objectiveIndex)
            end
          end
          local pNeeds = stageShared and partnerPos ~= nil
            and windowPassesFor(quest, player.level,
              logMap[qid] ~= nil, true, tuning)
            and windowPassesFor(quest, partnerLevel,
              partnerLogMap[qid] ~= nil, true, tuning)
            -- Fix pass 18, planner F-1: no shared assertion
            -- when the partner fact set cannot verify the
            -- quest's profession, reputation, or spell gates;
            -- the step falls through to the catchup or solo
            -- buckets below instead.
            and not (unresolvedShareSet ~= nil
              and unresolvedShareSet[qid])
          local unlocksJoint = false
          local ds = questField(quest, prereqs, qid, "downstream_ids")
          if ds ~= nil then
            for di = 1, #ds do
              local cid = ds[di]
              if partnerEligibleSet[cid]
                  or partnerLogMap[cid] ~= nil then
                unlocksJoint = true
                break
              end
            end
          end
          if pNeeds then
            assignee = "Both"
            duoBucket = "shared"
            if quest.xp ~= nil and quest.xp_known ~= false then
              partnerXpValue = Eligibility.DecayXp(quest.xp,
                level, partnerLevel) or 0
            else
              -- Unknown XP stays unknown on the shared
              -- contribution too (corrective pass 9, V5;
              -- DR-R2-08): a nil partnerXpValue records an
              -- unresolved partner share, distinct from the
              -- 0 a non-shared fact carries for no share at
              -- all. The consumers (step emission,
              -- exactScore, the ding sums) all read it with
              -- their own "or 0" under the zero-credit
              -- convention, so the distinction survives to
              -- any future boundary that keys on it.
              partnerXpValue = nil
            end
          elseif unlocksJoint then
            assignee = myName
            duoBucket = "catchup"
          else
            assignee = myName
            duoBucket = "solo"
          end
          -- Independent shared transportation feasibility
          -- (corrective pass 9, V5; DR-R4-11, entry and
          -- valuation half): a shared step's approach was
          -- priced from the canonical seat's resources
          -- alone, so a partner who cannot fly the
          -- canonical seat's flight, or whose stone cannot
          -- serve, was published an arrival she cannot
          -- execute. Her approach is now priced under her
          -- own travel facts (the partner block's swap
          -- idiom), and the fact's approach becomes the
          -- later of the two independent arrivals: the
          -- seats travel concurrently, so shared work can
          -- begin only when both have arrived. A partner
          -- with no route to the destination at all fails
          -- the shared classification outright; her arrival
          -- is never priced from this seat's resources (the
          -- no-fallback pairing policy).
          if duoBucket == "shared" and partnerPos ~= nil then
            local savedFP = ctx.flightPaths
            local savedSnap = ctx.snapshot
            ctx.flightPaths = partnerFlightPaths or {}
            ctx.snapshot = partnerPricingSnap or ctx.snapshot
            local herLeg, herMethod, _, herPen = legSeconds(
              partnerPos, dest, quest, ctx, true)
            -- Her whole itinerary, not only her approach
            -- (corrective pass 9, V5 Stage F; DR-R4-11's
            -- remaining half, the two boundaries the V5
            -- fix log declared): the canonical seat's
            -- approach was chosen against its remaining
            -- chain by frontierItinerary above, and the
            -- fact's remainingTravel is that seat's chain
            -- alone, so a shared fact published an arrival
            -- she cannot execute whenever her own chain
            -- (her flights, her stone) is the slower one.
            -- Her itinerary now runs through the same
            -- machinery under her own travel facts: her
            -- approach gains the approach-versus-chain
            -- trade the canonical approach already makes,
            -- and the fact's remaining chain becomes the
            -- later of the two seats' chains, the same
            -- later-arrival fold as the approach. A chain
            -- she cannot travel at all fails the shared
            -- classification outright, as her approach
            -- already did. The pricing runs under the
            -- same partial context swap as her approach
            -- leg (and as the partner-owned facts below
            -- build their itineraries): the canonical
            -- projected hearth fields are consulted, a
            -- standing construction-site approximation
            -- recorded in the Stage F fix log.
            local herChain = 0
            if herLeg ~= nil and #remainingPoints > 0 then
              -- Deferred second-seat chain evaluation
              -- (corrective pass 9, V5-D1): her bare
              -- approach above still prices exactly, and
              -- its failure still downgrades below at
              -- construction; only the chain fold is
              -- deferred, recorded on the fact for a
              -- decision gate to resolve (see
              -- resolveDeferredPartnerChain). The fact
              -- keeps its canonical travel and remaining
              -- values, lower bounds of the joint values,
              -- and is marked explicitly unresolved. The
              -- sweeps below delete most such facts on
              -- value-independent grounds (log membership,
              -- pinned state, quest level), which is the
              -- waste this deferral removes: on the
              -- measured party workloads every deferred
              -- fold was discarded unevaluated.
              deferredRecord = {
                herLeg = herLeg, herMethod = herMethod,
                herPen = herPen, points = remainingPoints,
                dest = dest, quest = quest,
                partnerPos = partnerPos,
                partnerFlightPaths = partnerFlightPaths,
                partnerPricingSnap = partnerPricingSnap,
                canonTravel = travel,
                canonRemaining = remainingTravel,
                unlocksJoint = unlocksJoint,
                myName = myName,
              }
              perfInc("d1_deferred_created")
            end
            ctx.flightPaths = savedFP
            ctx.snapshot = savedSnap
            if herLeg == nil then
              assignee = myName
              duoBucket = unlocksJoint and "catchup" or "solo"
              partnerXpValue = 0
            elseif deferredRecord == nil then
              partnerTravel = herLeg
              if herLeg > travel then
                travel = herLeg
                travelMethod = herMethod
                travelPenalty = herPen or 0
              end
              if herChain > remainingTravel then
                remainingTravel = herChain
              end
            end
          end
        end
        local isClassMilestone, localXpMult, partnerXpMult,
          isField, fieldComp, remainingTravelWeight, isExitBreadcrumb = computeFactMeta(
          qid, quest, logEntry, kind, dest, remainingPoints,
          remainingTravel, xpValue, trivial, objSecs, from, false)
        -- Same-quest consolidation group (fix pass 63): the
        -- co-located unfinished objectives of this quest,
        -- computed from this fact's own log entry only. A duo
        -- fact never groups objectives across owners
        -- (contract R8): the local fact reads the local log,
        -- the partner fact below reads the partner log.
        local groupObjectives = nil
        if logEntry ~= nil and objectiveIndex > 0 then
          groupObjectives = consolidationGroup(quest, logEntry,
            objectiveIndex, ctx.zoneDims, tuning)
        end
        -- Most candidates are unheld pickups. Keep absent fields
        -- and neutral score multipliers out of their records so
        -- they fit the smaller Lua table even after hub selection.
        local fact = {
          questId = qid,
          quest = quest,
          kind = kind,
          objectiveIndex = objectiveIndex,
          targetName = targetName,
          targetNpcName = targetNpcName,
          targetKind = targetKind,
          zoneId = dest.zoneId,
          x = dest.x,
          y = dest.y,
          travel = travel,
          completion = completion,
          remainingTravel = remainingTravel,
          travelPenalty = travelPenalty,
          xpValue = xpValue,
          bridgeValue = bridge.value,
          bridgeTime = bridge.time,
          cluster = quest.cluster_id or "none",
          trivial = trivial and not gameReady,
          travelMethod = travelMethod,
          remainingPoints = remainingPoints,
          remainingFrom = dest,
          assignee = assignee,
          partnerXpValue = partnerXpValue,
          ownerPartner = false,
          isClassMilestone = isClassMilestone,
          isField = isField,
          remainingTravelWeight = remainingTravelWeight,
          isExitBreadcrumb = isExitBreadcrumb,
        }
        if logEntry ~= nil then fact.logEntry = logEntry end
        if exhausted then fact.exhaustedAwaitingReady = exhausted end
        if groupObjectives ~= nil then fact.groupObjectives = groupObjectives end
        if itemId ~= nil then fact.itemId = itemId end
        if dest.dungeonId ~= nil then fact.dropDungeonId = dest.dungeonId end
        if supplied then fact.bagDelivery = true end
        if samples then fact.fieldXp = fieldXp end
        if estimate and estimate > 0 then fact.fieldEstimate = estimate end
        if dropReserve and dropReserve>0 then fact.dropReserve = dropReserve end
        if localXpMult ~= 1 then fact.localXpMult = localXpMult end
        if partnerXpMult ~= 1 then fact.partnerXpMult = partnerXpMult end
        if isField then fact.fieldComp = fieldComp end
        if trivial and bridge.value > 0 then fact.isBridge = true end
        if partnerTravel ~= nil then fact.partnerTravel = partnerTravel end
        if duoBucket ~= nil then fact.duoBucket = duoBucket end
        facts[qid] = fact
        if deferredRecord ~= nil then
          -- Explicit unresolved representation (V5-D1):
          -- the record and its marker ride the fact, so
          -- every consumer can tell the fact's travel-side
          -- values are canonical lower bounds, not exact
          -- prices, until a gate resolves them.
          fact._deferredPartnerChain = deferredRecord
          fact.chainDeferred = true
        end
      end
    end
  end
end

-- Partner-only candidates when duoing (fix pass 7 Wave A2). These
-- are generated through the same machinery as local facts: the
-- step kind and objective come from the partner's own log entry
-- (routing-core F4: the first incomplete objective, never blindly
-- objective 1), travel and the remaining chain price from the
-- partner's own position with the partner's own flight paths and
-- hearth facts, and the Step 8 bucket is decided by whether the
-- completion unlocks joint work, with no inclusion gate dropping
-- other partner quests silently (the old block admitted only
-- quests that unlocked the local player or were turn-ins, and
-- only in the local player's zone).
-- Stage divergence (corrective pass 2, F1, DR4-09's mirror):
-- the canonical seat is mid-work on a quest the partner holds
-- READY. One fact per quest cannot carry both stages, and the
-- shared classification above already refused the pairing;
-- publishing the local work fact would still suppress her
-- turn-in from the horizon entirely, because the partner
-- block below only builds facts for quests with no local
-- fact. Withhold the local fact so the partner machinery
-- publishes her TurnIn as a partner-owned step; this seat's
-- work step returns on the recompute after her turn-in. The
-- withholding is guarded to the shapes where her TurnIn fact
-- is certainly buildable instead: she is frontier eligible
-- for the quest, the turn-in has coordinates, and the local
-- step is not pinned (pins lead). Keep the local option until we
-- know the partner's approach is feasible and have priced it.
local stagedLocal
if partner ~= nil and partnerPos ~= nil then
  for qid, fact in pairs(facts) do
    if not fact.ownerPartner and fact.logEntry ~= nil
        and fact.kind ~= "TurnIn" and fact.kind ~= "Accept"
        and not pinnedSet[qid]
        and partnerEligibleSet[qid] == true then
      local pEntry = partnerLogMap[qid]
      if pEntry ~= nil and pEntry.isFailed ~= true
          and fact.quest.turnin_x ~= nil
          and fact.quest.turnin_y ~= nil
          and lifecycleClass(fact.quest, pEntry) == "ready" then
        if fact._deferredPartnerChain ~= nil then
          perfInc("d1_discarded")
          perfInc("d1_swept_withheld")
        end
        stagedLocal = stagedLocal or {}
        stagedLocal[qid] = fact
        facts[qid] = nil
      end
    end
  end
end

if partner ~= nil and partnerEligibleList ~= nil and partnerPos ~= nil then
  local pLevel = partnerLevel
  -- Price partner legs under the partner's own travel facts for
  -- the whole block; the context is restored afterwards.
  local savedCtxFP = ctx.flightPaths
  local savedCtxSnap = ctx.snapshot
  ctx.flightPaths = partnerFlightPaths or {}
  ctx.snapshot = partnerPricingSnap or ctx.snapshot
  for _, qid in ipairs(partnerEligibleList) do
    if facts[qid] == nil then
      local quest = quests[qid]
      if quest ~= nil and not quest.excluded_by_hint
          and (quest.level or quest.quest_level or 1) <= maxBand
          and quest.in_band ~= false then
        local pLog = partnerLogMap[qid]
        local pKind = nil
        local pDest = nil
        local pObjIdx = 0
        local pItemId = nil
        local pTarget = quest.name or ("Quest " .. qid)
        local pNpc = nil
        local pTargetKind = nil
        local picked = pickBestObjective(quest, pLog, partnerPos,
          activeLogPoints, ctx.zoneDims, tuning, qid)
        if pLog == nil then
          pKind = "Accept"
          -- Same starter rule as local facts (fix pass 9, F13).
          pTarget = quest.giver_entity_name or quest.giver_npc_name
            or pTarget
          pNpc = quest.giver_npc_name
          pTargetKind = quest.giver_kind
          pDest = {
            zoneId = quest.giver_zone_id or quest.zone_id,
            x = quest.giver_x, y = quest.giver_y,
          }
        end
        -- Readiness vs exhaustion (corrective pass 2, F5,
        -- DR-R1-08), the same three-way distinction as local
        -- facts, read from the one lifecycle classification
        -- (corrective pass 2 closure): her explicit verdict
        -- governs when present (true builds her TurnIn, false
        -- never does), static completeness fills only the
        -- flag's absence, and counts exhaustion builds her
        -- work step on the final objective instead.
        local pClass = lifecycleClass(quest, pLog)
        local pGameReady = pClass == "ready"
        local pExhausted = pClass == "exhausted"
        if pLog ~= nil and pGameReady then
          pKind = "TurnIn"
          pNpc = quest.turnin_npc_name
          -- Same turn-in target rule as local facts (fix pass 10).
          if quest.turnin_npc_name ~= nil then
            pTarget = quest.turnin_npc_name
          end
          pDest = {
            zoneId = quest.turnin_zone_id or quest.zone_id,
            x = quest.turnin_x, y = quest.turnin_y,
          }
        elseif pLog ~= nil and pKind == nil then
          if picked == nil then picked = #(quest.objectives or {}) end
          local objectives = quest.objectives or {}
          local obj = objectives[picked] or {}
          pKind = stepKindFor(obj)
          pObjIdx = picked
          pItemId = obj.use_item_id or obj.target_item_id
          if obj.notes ~= nil then pTarget = obj.notes end
          pNpc = obj.target_npc_name
          pDest = {
            zoneId = obj.zone_id or quest.zone_id,
            x = obj.x, y = obj.y,
          }
          -- Same acquisition adoption as local facts: the
          -- zone-level drop marking (Council Pass 5 step 3)
          -- and the emitted drop point (step 4).
          if pDest.x == nil or pDest.y == nil then
            local resKind, resDest = resolveAcquisition(qid,
              quest, obj, ctx)
            if resKind == "zoneDrop" then
              pDest.dungeonId = resDest.dungeonId
            elseif resKind == "waypoint" then
              pDest.zoneId = resDest.zoneId
              pDest.x = resDest.x
              pDest.y = resDest.y
            end
          end
        end
        local pAcceptCoordless = pKind == "Accept"
          and hasUnplacedObjective(qid, quest, ctx)
        if pDest == nil or pDest.zoneId == nil
            or pAcceptCoordless then
          excluded[#excluded + 1] = {
            questId = qid,
            reason = isItemStarterHold(quest, pKind)
                and "item starter unconfirmed"
              or "missing coordinates",
          }
        else
          local pTravel, pMethod, _, pTravelPen = legSeconds(
            partnerPos, pDest, quest, ctx, true)
          pTravelPen = pTravelPen or 0
          if pTravel == nil then
            excluded[#excluded + 1] = {
              questId = qid,
              reason = isItemStarterHold(quest, pKind)
                  and "item starter unconfirmed"
                or noPathReason(pMethod),
            }
          else
            -- Remaining chain, built exactly as the local path
            -- builds it: an Accept walks giver to objectives to
            -- turn-in, an objective step walks the remaining
            -- unfinished objectives to the turn-in.
            local points = {}
            local childWorkSeconds = 0
            local turnin = {
              zoneId = quest.turnin_zone_id or quest.zone_id,
              x = quest.turnin_x, y = quest.turnin_y,
            }
            if pKind == "Accept" then
              local objectives = quest.objectives or {}
              for i = 1, #objectives do
                local obj = objectives[i]
                childWorkSeconds = childWorkSeconds
                  + appendAcquisition(points, qid, quest, obj, ctx, effLevel)
              end
              if turnin.x ~= nil and turnin.y ~= nil then
                points[#points + 1] = turnin
              elseif #points > 0 then
                points[#points + 1] = pDest
              end
            elseif pKind ~= "TurnIn" and ((pDest.x and pDest.y)
                or resolveAcquisition(qid, quest, (quest.objectives or {})[pObjIdx], ctx)
                  == "manualDungeon"
                or pDest.dungeonId ~= nil) then
              local objectives = quest.objectives or {}
              for i = 1, #objectives do
                if i ~= pObjIdx then
                  local obj = objectives[i]
                  if not objectiveComplete(pLog, obj, i) then
                    childWorkSeconds = childWorkSeconds
                      + appendAcquisition(points, qid, quest, obj, ctx, effLevel)
                  end
                end
              end
              if turnin.x ~= nil and turnin.y ~= nil then
                points[#points + 1] = turnin
              end
            end
            local chosenTravel, chosenMethod, total, _, _, _,
              itineraryPen =
              Planner.frontierItinerary(pTravel, pMethod,
                partnerPos, pDest, quest, ctx, points)
            if chosenTravel == nil and #points > 0 then
              excluded[#excluded + 1] = {
                questId = qid, reason = "no travel path to objective",
              }
            else
              if total ~= nil then
                pTravel = chosenTravel
                pMethod = chosenMethod
                pTravelPen = itineraryPen or 0
              end
              local pBridge = partnerBridgeValues[qid]
                or { value = 0, time = 0 }
              -- Bucket 2 when completing this quest unlocks a
              -- quest the pair can then do together: a downstream
              -- quest the local player can already progress.
              -- Anything else is a Bucket 3 candidate.
              local unlocksJoint = false
              local ds = questField(quest, prereqs, qid,
                "downstream_ids")
              if ds ~= nil then
                for di = 1, #ds do
                  if localEligibleSet[ds[di]]
                      or logMap[ds[di]] ~= nil then
                    unlocksJoint = true
                    break
                  end
                end
              end
              local pLevelQuest = quest.level
                or quest.quest_level or 1
              local pTrivial = false
              if quest.max_useful_level ~= nil then
                pTrivial = pLevel > quest.max_useful_level
              elseif pLevel - pLevelQuest >= tuning.outlevelGap then
                pTrivial = true
              end
              local pTrivCap = Eligibility.EffectiveTrivialXpCap(
                partnerPricingSnap.player, data, tuning)
              if quest.xp ~= nil and quest.xp_known ~= false
                  and quest.xp <= pTrivCap then
                pTrivial = true
              end
              -- Preserve the same distinction for a partner-owned bridge.
              local pCMult = combatDifficultyMultiplier(quest, effLevel,
                true, tuning)
              local pObjSecs = remainingObjectiveSeconds(quest, pLog,
                tuning, pCMult) + childWorkSeconds
              local pXpValue = (quest.xp ~= nil
                  and quest.xp_known ~= false)
                and Eligibility.DecayXp(quest.xp, pLevelQuest,
                  pLevel)
                or nil
              local isClassMilestone, _, partnerXpMult,
                isField, fieldComp, remainingTravelWeight, isExitBreadcrumb = computeFactMeta(
                qid, quest, pLog, pKind, pDest, points, total or 0,
                pXpValue, pTrivial, pObjSecs, partnerPos, true)
              -- Same-quest consolidation group (fix pass 63),
              -- from the partner's own log entry only, exactly
              -- as the local fact groups from the local log:
              -- objectives never consolidate across owners.
              local pGroupObjectives = nil
              if pLog ~= nil and pObjIdx > 0 then
                pGroupObjectives = consolidationGroup(quest,
                  pLog, pObjIdx, ctx.zoneDims, tuning)
              end
              local fact = {
                questId = qid,
                quest = quest,
                kind = pKind,
                objectiveIndex = pObjIdx,
                targetName = pTarget,
                targetNpcName = pNpc,
                targetKind = pTargetKind,
                zoneId = pDest.zoneId,
                x = pDest.x,
                y = pDest.y,
                travel = pTravel,
                completion = pObjSecs
                  + (quest.turnin_seconds or tuning.turninSeconds),
                remainingTravel = total or 0,
                travelPenalty = pTravelPen,
                -- Unknown XP stays unknown (corrective pass 9,
                -- V5; DR-R2-08): pXpValue is nil when the
                -- quest's XP is unknown, and the nil is the
                -- three-state distinction tierOf's unknownLow
                -- branch keys on. The old "or 0" collapsed
                -- unknown into known-zero, so a partner-owned
                -- unknown-XP quest could never demote the way
                -- the identical local-owned quest does. Every
                -- consumer of fact.xpValue either keys on the
                -- nil deliberately (tierOf, the piggyback set,
                -- townSweep candidacy) or sums under the
                -- documented zero-credit convention with an
                -- explicit "or 0" of its own (step emission,
                -- exactScore, the ding sums), so the stored
                -- nil reaches the decision boundaries intact.
                xpValue = pXpValue,
                bridgeValue = pBridge.value,
                cluster = quest.cluster_id or "none",
                trivial = pTrivial and not pGameReady,
                partnerBridge = pTrivial and pBridge or nil,
                travelMethod = pMethod,
                remainingPoints = points,
                remainingFrom = pDest,
                assignee = partnerName,
                duoBucket = unlocksJoint and "catchup" or "solo",
                partnerXpValue = 0,
                ownerPartner = true,
                isClassMilestone = isClassMilestone,
                isField = isField,
                remainingTravelWeight = remainingTravelWeight,
                isExitBreadcrumb = isExitBreadcrumb,
              }
              if pLog ~= nil then fact.logEntry = pLog end
              if pExhausted then fact.exhaustedAwaitingReady = pExhausted end
              if pGroupObjectives ~= nil then fact.groupObjectives = pGroupObjectives end
              if pItemId ~= nil then fact.itemId = pItemId end
              if pDest.dungeonId ~= nil then fact.dropDungeonId = pDest.dungeonId end
              if partnerXpMult ~= 1 then fact.localXpMult = partnerXpMult end
              if partnerXpMult ~= 1 then fact.partnerXpMult = partnerXpMult end
              if isField then fact.fieldComp = fieldComp end
              if pTrivial and pBridge.value > 0 then fact.isBridge = true end
              facts[qid] = fact
            end
          end
        end
      end
    end
  end
  ctx.flightPaths = savedCtxFP
  ctx.snapshot = savedCtxSnap
end

if stagedLocal then
  for qid, work in pairs(stagedLocal) do
    local remote = facts[qid]
    -- When a single nearby objective can be finished before the
    -- partner even arrives, preserve it for a joint hand-in.
    if not remote or (not work.exhaustedAwaitingReady and not work.trivial
        and not work.quest.dungeon_id and work.zoneId == player.zoneId
        and #(work.remainingPoints or {}) == 1
        and work.travel <= (tuning.protectedPickupDetourSeconds or 10)
        and work.travel + work.completion < remote.travel) then
      facts[qid] = work
    end
  end
end

-- Duo level window on the lower partner (fix pass 43, cluster
-- A; scaled to <= +3 in fix pass 57).
if partner ~= nil then
  local lowerLevel = math.min(player.level, partnerLevel)
  for qid, fact in pairs(facts) do
    if fact.kind ~= "TurnIn"
        and logMap[qid] == nil and partnerLogMap[qid] == nil
        and not windowPassesFor(fact.quest, lowerLevel, false,
          true, tuning) then
      excluded[#excluded + 1] = {
        questId = qid, reason = "quest level too high",
      }
      if fact._deferredPartnerChain ~= nil then
        perfInc("d1_discarded")
        perfInc("d1_swept_window")
      end
      facts[qid] = nil
    end
  end
end

-- Counts alone can be exhausted while a script still has work.
-- When the tracker positively marks every objective finished, do
-- not send either seat to kill or collect it again.
for qid, fact in pairs(facts) do
  if fact.exhaustedAwaitingReady then
    local objectives = fact.quest.objectives or {}
    local progress = fact.logEntry and fact.logEntry.objectives or {}
    local finished = #objectives > 0
    for i = 1, #objectives do
      if not progress[i] or not progress[i].finished then finished = false break end
    end
    if finished then
      excluded[#excluded + 1] = {questId = qid, reason = "awaiting quest readiness"}
      facts[qid] = nil
    end
  end
end

-- Pickup sanity bound (fix pass 55, scaled to <= +3 in fix pass 57):
-- never offers an unpinned pickup above the scaled combat/pickup cap
-- (+2 at lvl 1-4 solo, +3 max everywhere). Pinned overrides pass and
-- carry pickupDanger = true for the Viewer warning.
local pickupBoundLevel = player.level
if partner ~= nil then
  pickupBoundLevel = math.min(player.level, partnerLevel)
end
local pickupBoundCap = combatWindowFor(
  pickupBoundLevel, partner ~= nil, tuning)
for qid, fact in pairs(facts) do
  if fact.kind == "Accept"
      and logMap[qid] == nil
      and (partnerLogMap == nil or partnerLogMap[qid] == nil)
      and not pinnedSet[qid]
      and (fact.quest.quest_level or fact.quest.level or 1)
        > pickupBoundLevel + pickupBoundCap then
    excluded[#excluded + 1] = {
      questId = qid, reason = "pickup above level bound",
    }
    if fact._deferredPartnerChain ~= nil then
      perfInc("d1_discarded")
      perfInc("d1_swept_pickup")
    end
    facts[qid] = nil
  end
end

-- Classic/Forever 20-quest log capacity (fix pass 57): when a seat
-- holds 20 quests (0 free slots), exclude infeasible Accepts for that
-- seat so the horizon focuses on finishing and turning in log quests.
local maxLogSlots = tuning.questLogMaxSlots or 20
local freeLogSlots = math.max(0, maxLogSlots - #(snapshot.questLog or {}))
local partnerFreeLogSlots = partner ~= nil
  and math.max(0, maxLogSlots - #(partner.questLog or {}))
  or maxLogSlots
if freeLogSlots == 0 or (partner ~= nil and partnerFreeLogSlots == 0) then
  -- Same-horizon turn-in relief (corrective pass 2, DR1-03):
  -- the pre-filter used to delete every unpinned Accept fact
  -- for a full seat before candidates were built, so the
  -- authoritative capacity predicate never saw the legitimate
  -- cell the take() accounting implements: turn in, then pick
  -- up, in one horizon. An Accept fact now survives for a
  -- full seat when a TurnIn fact that seat actually holds is
  -- in the fact set (per-seat membership, the F6 rule); the
  -- predicate and the accounting then govern the sequence.
  -- With no such TurnIn the exclusion stands, reason
  -- unchanged. This is not a solo degradation of a shared
  -- Accept (the DR4-14 owner question, still held): a
  -- surviving shared Accept still requires both seats'
  -- slots at take time.
  local localTurnInHeld, partnerTurnInHeld = false, false
  for tqid, tfact in pairs(facts) do
    if tfact.kind == "TurnIn" then
      if not tfact.ownerPartner and logMap[tqid] ~= nil then
        localTurnInHeld = true
      end
      if partner ~= nil and partnerLogMap ~= nil
          and (tfact.ownerPartner
            or tfact.duoBucket == "shared")
          and partnerLogMap[tqid] ~= nil then
        partnerTurnInHeld = true
      end
    end
  end
  for qid, fact in pairs(facts) do
    if fact.kind == "Accept" then
      local blockedFull = false
      if fact.ownerPartner then
        blockedFull = partnerFreeLogSlots == 0
          and not partnerTurnInHeld
      elseif fact.duoBucket == "shared" then
        blockedFull = (freeLogSlots == 0 and not localTurnInHeld)
          or (partnerFreeLogSlots == 0 and not partnerTurnInHeld)
      else
        blockedFull = freeLogSlots == 0 and not localTurnInHeld
      end
      if blockedFull then
        excluded[#excluded + 1] = {
          questId = qid, reason = "quest log full",
        }
        if fact._deferredPartnerChain ~= nil then
          perfInc("d1_discarded")
          perfInc("d1_swept_capacity")
        end
        facts[qid] = nil
      end
    end
  end
end

-- Cleanup valuation mark (corrective pass 9, family V4;
-- DR2-04): each seat's frontier names the held trivial leaves
-- it valued instead of blocking (Eligibility's age arm). Mark
-- canonical-owned facts from frontier.cleanupValued, partner-
-- owned facts from ctx.partnerCleanupValued, and shared facts
-- only when both seats value them as cleanup so canonical swap
-- stays symmetric across clients.
do
  local valuedSet = {}
  for _, qid in ipairs(frontier.cleanupValued or {}) do
    valuedSet[qid] = true
  end
  local partnerValuedSet = {}
  for _, qid in ipairs(ctx.partnerCleanupValued or {}) do
    partnerValuedSet[qid] = true
  end
  for qid, fact in pairs(facts) do
    if fact.ownerPartner then
      if partnerValuedSet[qid] then
        fact.cleanupValued = true
      end
    elseif valuedSet[qid] then
      if fact.duoBucket ~= "shared" or partnerValuedSet[qid] then
        fact.cleanupValued = true
      end
    end
  end
end

-- Build both sorted indexes from the final survivors in the same
-- traversal. Count deferred partner chains only after all sweeps.
local clusterIds,clusterSeen,factIds = {},{},{}
for qid,fact in pairs(facts) do
  factIds[#factIds+1] = qid
  if not clusterSeen[fact.cluster] then
    clusterSeen[fact.cluster] = true
    clusterIds[#clusterIds+1] = fact.cluster
  end
  if fact._deferredPartnerChain ~= nil then perfInc("d1_deferred_at_return") end
end
table.sort(clusterIds)
table.sort(factIds)
local clusters = {}
return {
  facts = facts, excluded = excluded,
  bandHeldOut = bandHeldOut, eligibleIds = eligibleIds,
  pickupBoundLevel = pickupBoundLevel,
  pickupBoundCap = pickupBoundCap,
  maxLogSlots = maxLogSlots, freeLogSlots = freeLogSlots,
  partnerFreeLogSlots = partnerFreeLogSlots,
  clusterIds = clusterIds, factIds = factIds,
  clusters = clusters,
}
end

local function runOrderingPolish(ordered, ctx, tuning,
    snapshot, player, partnerPos, pinnedSet, heldLead,
    heldQuestId, committedLeadQid, turnInBlockProtected,
    hearthSpent0, partnerHearthSpent0, tierOf, legFromPos,
    enterPartnerCtx, exitPartnerCtx)
if orderingPolishEnabled and #ordered >= 2 then
  if Planner.evalTrace ~= nil then
    Planner.evalTrace.phase = "polish"
  end
  -- The greedy spend timestamps the polish restores on a
  -- no-apply outcome (DR3-11); the applied outcome's branch
  -- spend times are unproven, so they are marked at the
  -- order's start below, never earlier than truth.
  local greedySpentAt = ctx.hearthSpentAt
  local greedyPartnerSpentAt = ctx.partnerHearthSpentAt
  local nSteps = #ordered
  local factIndex = {}
  for i = 1, nSteps do factIndex[ordered[i]] = i end
  local freePositions = {}
  local movableFacts = {}
  local fieldCount, passedProtected = 0, false
  for i = 1, nSteps do
    local fact = ordered[i]
    if fact.protectedWork then passedProtected = true end
    local barrier = pinnedSet[fact.questId]
      or fact.passLead
      or (passedProtected and fact.kind == "Accept" and not fact.ownerPartner)
      or (heldLead and fact.questId == heldQuestId)
      or (committedLeadQid ~= nil and fact.questId == committedLeadQid)
      or (fact.quest ~= nil and fact.quest.dungeon_id ~= nil)
    if not barrier then
      freePositions[#freePositions + 1] = i
      movableFacts[#movableFacts + 1] = fact
      if fact.isField then fieldCount = fieldCount + 1 end
    end
  end
  if #movableFacts >= 2 then
    local spentGreedy = ctx.hearthSpent
    local spentPartnerGreedy = ctx.partnerHearthSpent
    -- The greedy shortcut state rides on the ctx (Gemini
    -- pass B, register discipline): the polish restore
    -- branches below read it back from these fields, which
    -- no priceStep save/restore touches.
    ctx.greedySpellLocal = ctx.shortcutSpentAt
    ctx.greedySpellPartner = ctx.partnerShortcutSpentAt
    ctx.greedySpellElapsed = ctx.shortcutElapsed
    local polishSpeed = effectiveGroundSpeed(ctx)
    local priceMemo = {}
    -- Each approach starts with the branch's own spent flag, keyed
    -- below. A previous spend without an exact timestamp is treated
    -- as fresh at entry. A ready stone can recover inside a remaining
    -- chain, so keep exact arrival times wherever splitLeg can offer
    -- it there, including the first leg from remainingFrom.
    local solo = snapshot.partner == nil and not ctx.hasClassShortcuts
    local timed
    if solo and snapshot.hearthAvailable == true then
      timed = {}
      local bind = snapshot.hearthstoneLocation
      for _, f in ipairs(ordered) do
        local zone = (f.remainingFrom or f).zoneId
        if f.dropDungeonId or f.quest.dungeon_id or not zone or not bind
            or not bind.zoneId or snapshot.hearthCooldownSeconds ~= 0 then
          timed[f] = true
        else
          for _, pt in ipairs(f.remainingPoints or {}) do
            if pt.dungeonId or pt.zoneId ~= zone or pt.zoneId == bind.zoneId then
              timed[f] = true
              break
            end
          end
        end
      end
    end
    -- The predecessor a step prices from is its OWN owner's
    -- previous step (P2-11 chains). Selecting it with the
    -- and/or idiom (fact.ownerPartner and fromPartner or
    -- fromLocal) falls through to fromLocal whenever a
    -- partner owned step has no partner predecessor yet, so
    -- her chain head priced from the local player's last
    -- stop; the explicit branch preserves nil, and priceStep
    -- seeds a nil predecessor from the owner's own position.
    local function ownerPred(fact, fromLocal, fromPartner)
      if fact.ownerPartner then return fromPartner end
      return fromLocal
    end
    -- The shortcut state threads through one in/out table
    -- (Gemini pass B, register discipline): spellIO.l and
    -- spellIO.p are the two seats' spent maps, spellIO.e
    -- the modeled elapsed time; priceStep reads the state
    -- at entry and writes the post-step state back before
    -- returning, on memo hits and misses alike. Plan's
    -- register ceiling has no room for the six locals the
    -- value-threaded form cost at the re-simulation's peak
    -- statement, so the state rides in a table the callers
    -- already hold.
    local function priceStep(fact, fromFact, spentBefore,
        spellIO, partnerFromFact, partnerSpentBefore)
      local spellLocalBefore = spellIO.l
      local spellPartnerBefore = spellIO.p
      local elapsedBefore = spellIO.e or 0
      local fromIdx = 0
      if fromFact ~= nil then fromIdx = factIndex[fromFact] end
      local key = (fromIdx * 32 + factIndex[fact]) * 2
        + (spentBefore and 1 or 0)
      -- Keep exact diagnostic identities even on a reusable edge.
      local staticSolo = solo and not (timed and timed[fact])
      local edgeKey = key
      if not staticSolo or Planner.evalTrace ~= nil then
        key = key .. "|" .. Planner.spellMapKey(spellLocalBefore)
          .. "|" .. Planner.spellMapKey(spellPartnerBefore)
          .. "|" .. tostring(elapsedBefore)
      end
      -- A shared step's price also depends on the
      -- partner's branch predecessor and her branch hearth
      -- state (corrective pass 9, V5; DR-R4-11), so the
      -- key extends for shared facts only; every other
      -- fact's key is unchanged.
      local isSharedStep = fact.duoBucket == "shared"
        and not fact.ownerPartner
      if isSharedStep then
        local pFromIdx = 0
        if partnerFromFact ~= nil then
          pFromIdx = factIndex[partnerFromFact]
        end
        key = key .. "|s" .. tostring(pFromIdx) .. "|"
          .. (partnerSpentBefore and "1" or "0")
      end
      local traceKey = key
      if staticSolo then key = edgeKey end
      -- D2.1 still counts every exact state visited by the search.
      if Planner.PerfStats() ~= nil
          and Planner.d21StreamOpen("Step") then
        Planner.noteD21State("Step",
          Planner.spellMapKey(spellLocalBefore) .. "|"
            .. Planner.spellMapKey(spellPartnerBefore) .. "@"
            .. tostring(elapsedBefore),
          Planner.capabilityPairSig(snapshot, spellLocalBefore,
            spellPartnerBefore, elapsedBefore, tuning))
      end
      -- Pass D counters, reached through the Planner table
      -- (Plan's upvalue budget has no room for a counter
      -- local): the memo's hit rate split by whether the
      -- branch state already carries a hypothetical spell
      -- expenditure, the before/after-spend comparison the
      -- Phase 2 baseline attributes.
      Planner.perfInc("priceMemoCalls")
      local memoSpent = (spellLocalBefore ~= nil
          and next(spellLocalBefore) ~= nil)
        or (spellPartnerBefore ~= nil
          and next(spellPartnerBefore) ~= nil)
      if memoSpent then
        Planner.perfInc("priceMemoCallsSpent")
      end
      local hit = priceMemo[key]
      if hit ~= nil then
        Planner.perfInc("priceMemoHits")
        if memoSpent then
          Planner.perfInc("priceMemoHitsSpent")
        end
      else
        Planner.perfInc("priceMemoMisses")
        if memoSpent then
          Planner.perfInc("priceMemoMissesSpent")
        end
      end
      if hit ~= nil then
        if Planner.evalTrace ~= nil then
          local et = Planner.evalTrace
          -- A priced route can explicitly leave the hearth unused.
          -- Only a failed price has no post-step state.
          local spentAfter
          if hit ~= false then spentAfter = hit[2] end
          et.records[#et.records + 1] = { kind = "step",
            phase = et.phase, qid = fact.questId,
            fromQid = fromFact and fromFact.questId or 0,
            spent = spentBefore and 1 or 0, memo = 1,
            exact = traceKey,
            cap = Planner.capabilityPairSig(snapshot,
              spellLocalBefore, spellPartnerBefore,
              elapsedBefore, tuning),
            total = hit ~= false and hit[1] or nil,
            spentAfter = spentAfter }
        end
        if hit == false then return nil end
        -- Reuse only the duration across different arrival times.
        spellIO.l, spellIO.p, spellIO.e = hit[6], hit[7],
          staticSolo and elapsedBefore + hit[3] or hit[8]
        return hit[1], hit[2], hit[3], hit[4], hit[5], hit[9],
          hit[10], hit[11], hit[12]
      end
      local fromPos = nil
      if fromFact ~= nil then
        fromPos = { zoneId = fromFact.zoneId,
          x = fromFact.x, y = fromFact.y }
      elseif fact.ownerPartner and partnerPos ~= nil then
        -- First partner owned step in the order: its chain
        -- starts at the partner's own position (P2-11), the
        -- same seed fact building used for her base travel.
        fromPos = { zoneId = partnerPos.zoneId,
          x = partnerPos.x, y = partnerPos.y }
      else
        fromPos = { zoneId = player.zoneId, x = player.x, y = player.y }
      end
      local localSpentBefore = ctx.hearthSpent
      local localSpentAtSaved = ctx.hearthSpentAt
      local spellLocalSaved = ctx.shortcutSpentAt
      local spellPartnerSaved = ctx.partnerShortcutSpentAt
      local elapsedSaved = ctx.shortcutElapsed
      local savedPartner = enterPartnerCtx(fact)
      ctx.hearthSpent = spentBefore
      -- The branch's spend carries no proven timestamp of
      -- its own (DR3-11): read it as spent at the branch's
      -- own elapsed, the latest time it could have been
      -- spent, so the polish never grants a recovery the
      -- branch has not earned; an unspent branch reads
      -- unspent.
      ctx.hearthSpentAt = spentBefore
        and (elapsedBefore or 0) or nil
      -- The branch's shortcut state for this step (Gemini
      -- pass B, round 2 effects): BOTH seat maps are set
      -- from the branch state, the owner's in the active
      -- field and the other seat's in the other field, so
      -- the pricing views overlay each snapshot seat from
      -- its own branch map at the branch's modeled elapsed
      -- time. Round 1 set only the active field and left
      -- the other seat's view on whatever the greedy pass
      -- had left in the ctx.
      if fact.ownerPartner then
        ctx.shortcutSpentAt = spellPartnerBefore
        ctx.partnerShortcutSpentAt = spellLocalBefore
      else
        ctx.shortcutSpentAt = spellLocalBefore
        ctx.partnerShortcutSpentAt = spellPartnerBefore
      end
      ctx.shortcutElapsed = elapsedBefore or 0
      local leg, method, legFx, legPen = legFromPos(
        fact.questId, fromPos)
      local result = nil
      if leg ~= nil then
        local legB, methodB, fxB, penB = nil, nil, nil, nil
        if method == "hearth" and not spentBefore then
          legB, methodB, fxB, penB = legFromPos(fact.questId,
            fromPos, true)
        end
        local chosenLeg, chosenMethod, remaining, chainUsed,
            fxUsed, approachFx, itineraryPen =
          chooseApproachAndChain(leg, method, legB, methodB,
            fact.remainingPoints or {},
            fact.remainingFrom or
              { zoneId = fact.zoneId, x = fact.x, y = fact.y },
            fact.quest, ctx, legFx, fxB, legPen, penB)
        if chosenLeg ~= nil then
          -- The branch state this step leaves for the
          -- order's later steps follows the same chronology
          -- convention as the greedy take (corrective pass
          -- 3, G1): only the immediate approach's hearth
          -- spend and casts enter the successor state, and
          -- the branch clock advances by the approach alone.
          -- The step's own published total (result[1]) still
          -- carries its full itinerary.
          local spentAfter = spentBefore
            or chosenMethod == "hearth"
          local spellLocalAfter = spellLocalBefore
          local spellPartnerAfter = spellPartnerBefore
          -- Every cast commits to its CASTER's seat in the
          -- branch's root-oriented maps: for a partner
          -- owned step the pricing snapshot's seats are
          -- swapped relative to these maps, so the apply
          -- runs swapped (Gemini pass B round 2). Round 1
          -- committed the single first spell to the quest
          -- owner's map.
          if approachFx ~= nil then
            spellLocalAfter, spellPartnerAfter =
              Planner.fxApply(spellLocalBefore,
                spellPartnerBefore, approachFx,
                elapsedBefore or 0,
                fact.ownerPartner and true or false)
          end
          -- Joint arrival (corrective pass 9, V5;
          -- DR-R4-11): a shared step prices the partner's
          -- independent approach in this branch too, from
          -- her branch predecessor under her branch hearth
          -- state, and the step's approach becomes the
          -- later of the two arrivals, exactly as the
          -- greedy take publishes. Her branch hearth state
          -- rides the ctx partner fields into the forced
          -- partner pricing and is restored after; her
          -- successor state returns as the seventh value
          -- for the callers to thread. A branch where she
          -- cannot reach the destination cannot price the
          -- step at all.
          local jointLeg, jointMethod, jointPen = chosenLeg,
            chosenMethod, itineraryPen or 0
          local partnerSpentAfter = nil
          local jointOk = true
          -- Per-seat approach methods (corrective pass 9,
          -- V5 Stage F; DR-R4-11 publication): the joint
          -- method alone cannot publish both seats' travel
          -- instructions, so a shared step also carries
          -- each seat's own approach method out of the
          -- pricing (result slots 11 and 12) for the
          -- callers to stamp on the fact.
          local jointHerMethod, jointLocalMethod = nil, nil
          if isSharedStep then
            local herFromPos = nil
            if partnerFromFact ~= nil then
              herFromPos = {
                zoneId = partnerFromFact.zoneId,
                x = partnerFromFact.x, y = partnerFromFact.y }
            elseif partnerPos ~= nil then
              herFromPos = { zoneId = partnerPos.zoneId,
                x = partnerPos.x, y = partnerPos.y }
            end
            local savedPH = ctx.partnerHearthSpent
            local savedPHAt = ctx.partnerHearthSpentAt
            ctx.partnerHearthSpent = partnerSpentBefore
              or false
            ctx.partnerHearthSpentAt = partnerSpentBefore
              and (elapsedBefore or 0) or nil
            local herLeg, herMethod, herFx, herPen = nil, nil,
              nil, nil
            if herFromPos ~= nil then
              herLeg, herMethod, herFx, herPen = legFromPos(
                fact.questId, herFromPos, nil, true)
            end
            -- Her remaining chain in this branch too
            -- (Stage F; DR-R4-11's remaining half), priced
            -- under her branch state through the same
            -- frontierItinerary fold as the take: her
            -- approach becomes chain-aware and the branch's
            -- remaining chain becomes the later of the two
            -- seats' chains. A branch where she cannot
            -- travel the chain cannot price the step.
            if herLeg ~= nil
                and #(fact.remainingPoints or {}) > 0 then
              ctx.partnerHearthSpent = partnerSpentBefore
                or false
              ctx.partnerHearthSpentAt = partnerSpentBefore
                and (elapsedBefore or 0) or nil
              local savedP = enterPartnerCtx(fact, true)
              local cT, cM, cTotal, _, _, cFx, cPen =
                Planner.frontierItinerary(herLeg, herMethod,
                  herFromPos,
                  fact.remainingFrom or
                    { zoneId = fact.zoneId, x = fact.x,
                      y = fact.y },
                  fact.quest, ctx, fact.remainingPoints)
              exitPartnerCtx(savedP)
              if cT == nil then
                herLeg = nil
              elseif cTotal ~= nil then
                herLeg, herMethod, herFx = cT, cM, cFx
                herPen = cPen or herPen
                if cTotal > (remaining or 0) then
                  remaining = cTotal
                end
              end
            end
            ctx.partnerHearthSpent = savedPH
            ctx.partnerHearthSpentAt = savedPHAt
            if herLeg == nil then
              jointOk = false
            else
              partnerSpentAfter = partnerSpentBefore
                or herMethod == "hearth"
              if herFx ~= nil then
                spellLocalAfter, spellPartnerAfter =
                  Planner.fxApply(spellLocalAfter,
                    spellPartnerAfter, herFx,
                    elapsedBefore or 0, true)
              end
              if herLeg > jointLeg then
                jointLeg = herLeg
                jointMethod = herMethod
                jointPen = herPen or 0
              end
              jointHerMethod = herMethod
              jointLocalMethod = chosenMethod
            end
          end
          if jointOk then
            result = { jointLeg + (remaining or 0),
              spentAfter and true or false, jointLeg,
              jointMethod, remaining or 0, spellLocalAfter,
              spellPartnerAfter,
              (elapsedBefore or 0) + jointLeg,
              jointPen, partnerSpentAfter, jointHerMethod,
              jointLocalMethod }
          end
        end
      end
      ctx.hearthSpent = spentBefore
      ctx.hearthSpentAt = spentBefore
        and (elapsedBefore or 0) or nil
      exitPartnerCtx(savedPartner)
      if savedPartner ~= nil then
        ctx.hearthSpent = localSpentBefore
      end
      ctx.hearthSpentAt = localSpentAtSaved
      ctx.shortcutSpentAt = spellLocalSaved
      ctx.partnerShortcutSpentAt = spellPartnerSaved
      ctx.shortcutElapsed = elapsedSaved
      if result == nil then
        if Planner.evalTrace ~= nil then
          local et = Planner.evalTrace
          et.records[#et.records + 1] = { kind = "step",
            phase = et.phase, qid = fact.questId,
            fromQid = fromFact and fromFact.questId or 0,
            spent = spentBefore and 1 or 0, memo = 0,
            exact = traceKey,
            cap = Planner.capabilityPairSig(snapshot,
              spellLocalBefore, spellPartnerBefore,
              elapsedBefore, tuning) }
        end
        priceMemo[key] = false
        return nil
      end
      if Planner.evalTrace ~= nil then
        local et = Planner.evalTrace
        et.records[#et.records + 1] = { kind = "step",
          phase = et.phase, qid = fact.questId,
          fromQid = fromFact and fromFact.questId or 0,
          spent = spentBefore and 1 or 0, memo = 0,
          exact = traceKey,
          cap = Planner.capabilityPairSig(snapshot,
            spellLocalBefore, spellPartnerBefore,
            elapsedBefore, tuning),
          total = result[1], spentAfter = result[2] }
      end
      priceMemo[key] = result
      spellIO.l, spellIO.p, spellIO.e = result[6], result[7],
        result[8]
      return result[1], result[2], result[3], result[4],
        result[5], result[9], result[10], result[11],
        result[12]
    end
    local function priceOrder(seq)
      local total = 0
      local spentLocal = hearthSpent0
      local spentPartner = partnerHearthSpent0
      local spellIO = { l = nil, p = nil, e = 0 }
      -- One predecessor chain per owner (P2-11): a step prices
      -- from the previous step of its own owner, never from the
      -- other player's last stop. lastFact still tracks the
      -- final positioned step of the whole order for the
      -- return-to-town closure below.
      local fromLocal, fromPartner, lastFact = nil, nil, nil
      for i = 1, nSteps do
        local fact = seq[i]
        -- The owner's own hearth state (fix pass 56): keep explicit
        -- branch so false partner state never falls through to local.
        local before = spentLocal
        if fact.ownerPartner then before = spentPartner end
        local stepTotal, spentAfter, _, _, _, _,
          partnerSpentAfter = priceStep(fact,
          ownerPred(fact, fromLocal, fromPartner), before,
          spellIO, fromPartner, spentPartner)
        if stepTotal == nil then return nil end
        total = total + stepTotal
        if fact.ownerPartner then
          spentPartner = spentAfter
        else
          spentLocal = spentAfter
        end
        if partnerSpentAfter ~= nil then
          spentPartner = partnerSpentAfter
        end
        if fact.x ~= nil and fact.y ~= nil then
          if fact.ownerPartner then
            fromPartner = fact
          elseif fact.duoBucket == "shared" then
            -- Both seats end a shared step at its
            -- destination (the Pass 5 S4 exit rule, threaded
            -- through the polish by V5).
            fromLocal = fact
            fromPartner = fact
          else
            fromLocal = fact
          end
          lastFact = fact
        end
      end
      -- Closed-loop return-to-town closure (fix pass 57): when 2+
      -- field steps finish in the same zone as their turn-in town,
      -- add a 0.5x return-to-turnin closure term so the loop sweeps
      -- outward and finishes near town instead of stranding far away.
      if fieldCount >= 2 and lastFact ~= nil and lastFact.isField
          and lastFact.zoneId ~= nil and lastFact.x ~= nil
          and lastFact.y ~= nil and lastFact.quest ~= nil then
        local tz = lastFact.quest.turnin_zone_id or lastFact.quest.zone_id
        local tx, ty = lastFact.quest.turnin_x, lastFact.quest.turnin_y
        if tz == lastFact.zoneId and tx ~= nil and ty ~= nil then
          total = total + 0.5 * groundSeconds(
            lastFact.zoneId, lastFact.x, lastFact.y, tx, ty,
            tuning.groundFactorOpen, tuning, ctx.zoneDims, polishSpeed)
        end
      end
      return total
    end
    -- Tie band (integration fix, fix pass 42): a challenger must
    -- beat the incumbent total by more than this many seconds.
    -- Leg prices reach the polish through router and cache
    -- summation paths whose last bits vary between processes,
    -- so a hairline band (the original 1e-9) let near-tied
    -- orders flip leads between runs; the replay golden for
    -- or-exclusive event 4 flipped on exactly that. 0.05 s is
    -- far above summation noise and far below any route
    -- difference a player could feel, and inside the band the
    -- greedy order stands, which is the deterministic outcome.
    local ORDER_TIE_EPSILON = 0.05
    local bestSeq = nil
    local bestTotal = priceOrder(ordered)
    if bestTotal ~= nil then
      bestSeq = {}
      local workSeq = {}
      local isBarrierPos = {}
      local posTier = {}
      for i = 1, nSteps do
        bestSeq[i] = ordered[i]
        workSeq[i] = ordered[i]
        isBarrierPos[i] = true
      end
      for s = 1, #freePositions do
        local p = freePositions[s]
        isBarrierPos[p] = false
        posTier[p] = ordered[p]._chosenTier or tierOf(ordered[p])
      end
      local nMov = #movableFacts
      local movTier = {}
      for j = 1, nMov do
        movTier[j] = movableFacts[j]._chosenTier or tierOf(movableFacts[j])
      end
      local closureCheck = fieldCount >= 2
      local usedFact = {}
      -- priceStep writes only these three outputs. Keep one frame
      -- per active depth, restoring all three from the parent on
      -- every branch so siblings never inherit a spend.
      local frames = {}
      -- Incremental DFS over positions 1..nSteps with exact branch-and-bound
      -- pruning (all leg costs and the return-to-town closure term are >= 0,
      -- so partial >= bestTotal - ORDER_TIE_EPSILON can never beat bestTotal).
      -- Per-owner predecessor chains (P2-11), as in
      -- priceOrder: fromLocal and fromPartner carry each
      -- owner's last positioned step, lastFact the last
      -- positioned step overall for the closure term.
      local function dfs(posIdx, curTotal, spentLocal, spentPartner,
          fromLocal, fromPartner, lastFact, spellIO)
        if posIdx > nSteps then
          local finalTotal = curTotal
          if closureCheck and lastFact ~= nil and lastFact.isField
              and lastFact.zoneId ~= nil and lastFact.x ~= nil
              and lastFact.y ~= nil and lastFact.quest ~= nil then
            local tz = lastFact.quest.turnin_zone_id or lastFact.quest.zone_id
            local tx, ty = lastFact.quest.turnin_x, lastFact.quest.turnin_y
            if tz == lastFact.zoneId and tx ~= nil and ty ~= nil then
              finalTotal = finalTotal + 0.5 * groundSeconds(
                lastFact.zoneId, lastFact.x, lastFact.y, tx, ty,
                tuning.groundFactorOpen, tuning, ctx.zoneDims, polishSpeed)
            end
          end
          if workSeq[1].initialBacktrack and not ordered[1].initialBacktrack then
            finalTotal = finalTotal + tuning.backtrackPenaltySeconds
          end
          if finalTotal < bestTotal - ORDER_TIE_EPSILON then
            bestTotal = finalTotal
            for i = 1, nSteps do bestSeq[i] = workSeq[i] end
          end
          return
        end
        local io = frames[posIdx]
        if not io then
          io = { l = nil, p = nil, e = 0 }
          frames[posIdx] = io
        end
        if isBarrierPos[posIdx] then
          local fact = ordered[posIdx]
          local before = spentLocal
          if fact.ownerPartner then before = spentPartner end
          io.l, io.p, io.e = spellIO.l, spellIO.p, spellIO.e
          local stepTotal, spentAfter, _, _, _, _,
            partnerSpentAfter = priceStep(fact,
            ownerPred(fact, fromLocal, fromPartner), before, io,
            fromPartner, spentPartner)
          if stepTotal == nil then return end
          local nextTotal = curTotal + stepTotal
          if nextTotal >= bestTotal - ORDER_TIE_EPSILON then return end
          workSeq[posIdx] = fact
          local nextLocal, nextPartner = spentLocal, spentPartner
          if fact.ownerPartner then
            nextPartner = spentAfter
          else
            nextLocal = spentAfter
          end
          if partnerSpentAfter ~= nil then
            nextPartner = partnerSpentAfter
          end
          local nFromLocal, nFromPartner, nLast =
            fromLocal, fromPartner, lastFact
          if fact.x ~= nil and fact.y ~= nil then
            if fact.ownerPartner then
              nFromPartner = fact
            elseif fact.duoBucket == "shared" then
              nFromLocal = fact
              nFromPartner = fact
            else
              nFromLocal = fact
            end
            nLast = fact
          end
          dfs(posIdx + 1, nextTotal, nextLocal, nextPartner,
            nFromLocal, nFromPartner, nLast, io)
          return
        end
        local wantTier = posTier[posIdx]
        for j = 1, nMov do
          -- Hold precedence (review fix): the polish may not
          -- move a membership-only held quest into the lead
          -- position either. Positions keep the greedy tier
          -- sequence, so this bites only when the hold and
          -- the chosen lead share a tier and the swap would
          -- price cheaper; the hold stays a member behind
          -- the lead the price tests chose.
          local holdAtLead = posIdx == 1
            and heldQuestId ~= nil and not heldLead
            and movableFacts[j].questId == heldQuestId
          if movTier[j] == wantTier and not usedFact[j]
              and not holdAtLead then
            local fact = movableFacts[j]
            local before = spentLocal
            if fact.ownerPartner then before = spentPartner end
            io.l, io.p, io.e = spellIO.l, spellIO.p, spellIO.e
            local stepTotal, spentAfter, _, _, _, _,
              partnerSpentAfter = priceStep(fact,
              ownerPred(fact, fromLocal, fromPartner), before,
              io, fromPartner, spentPartner)
            if stepTotal ~= nil then
              local nextTotal = curTotal + stepTotal
              if nextTotal < bestTotal - ORDER_TIE_EPSILON then
                usedFact[j] = true
                workSeq[posIdx] = fact
                local nextLocal, nextPartner = spentLocal, spentPartner
                if fact.ownerPartner then
                  nextPartner = spentAfter
                else
                  nextLocal = spentAfter
                end
                if partnerSpentAfter ~= nil then
                  nextPartner = partnerSpentAfter
                end
                local nFromLocal, nFromPartner, nLast =
                  fromLocal, fromPartner, lastFact
                if fact.x ~= nil and fact.y ~= nil then
                  if fact.ownerPartner then
                    nFromPartner = fact
                  elseif fact.duoBucket == "shared" then
                    nFromLocal = fact
                    nFromPartner = fact
                  else
                    nFromLocal = fact
                  end
                  nLast = fact
                end
                dfs(posIdx + 1, nextTotal, nextLocal, nextPartner,
                  nFromLocal, nFromPartner, nLast, io)
                usedFact[j] = false
              end
            end
          end
        end
      end
      dfs(1, 0, hearthSpent0, partnerHearthSpent0, nil, nil, nil,
        { l = nil, p = nil, e = 0 })
    end
    -- Protected steps (stepProtectionClass, defined above
    -- Plan): the polish above already treats all three
    -- classes as barriers; the turn-in sweep below consults
    -- the same predicate for its departure scan, its batch
    -- membership, and its collection window.
    -- A batch of ready local turn-ins can be stranded after a
    -- cross-zone excursion by the exit-breadcrumb tier, even when
    -- that excursion makes the horizon return to the player's
    -- starting zone. Try one bounded zone-sweep insertion, preserving
    -- every other step's relative order, and accept it only when the
    -- full priced horizon proves the R3 minimum travel saving.
    -- The bestSeq condition is containment (Gemini code
    -- review pass A, G01): bestSeq stays nil whenever
    -- priceOrder could not price the greedy order, and the
    -- sweep has no sequence to scan in that case; the
    -- greedy horizon above stands as published.
    if not turnInBlockProtected and bestSeq ~= nil then
      -- A protected step is never displaced by the sweep:
      -- the departure scan skips every protected step, so
      -- the batch may only be inserted ahead of an
      -- unprotected departure, and batch collection stops
      -- at the first protected step behind the departure,
      -- so no batch member can jump a protected step either.
      local firstDeparture = nil
      for i = 1, nSteps do
        local fact = bestSeq[i]
        if fact.zoneId ~= player.zoneId
            and stepProtectionClass(fact, pinnedSet,
              committedLeadQid, heldLead, heldQuestId) == 0 then
          firstDeparture = i
          break
        end
      end
      if firstDeparture ~= nil then
        local returningTurnIns = {}
        local returningSet = {}
        for i = firstDeparture + 1, nSteps do
          local fact = bestSeq[i]
          if stepProtectionClass(fact, pinnedSet,
              committedLeadQid, heldLead, heldQuestId) > 0 then
            break
          end
          if fact.kind == "TurnIn" and not fact.ownerPartner
              and stepProtectionClass(fact, pinnedSet,
                committedLeadQid, heldLead, heldQuestId) == 0
              and fact.quest.dungeon_id == nil
              and fact.zoneId == player.zoneId
              and fact.isExitBreadcrumb then
            returningTurnIns[#returningTurnIns + 1] = fact
            returningSet[fact] = true
          end
        end
        if #returningTurnIns
            >= (tuning.turnInReturnSweepMinQuests or 2) then
          local sweepSeq = {}
          for i = 1, firstDeparture - 1 do
            sweepSeq[#sweepSeq + 1] = bestSeq[i]
          end
          for _, fact in ipairs(returningTurnIns) do
            sweepSeq[#sweepSeq + 1] = fact
          end
          for i = firstDeparture, nSteps do
            local fact = bestSeq[i]
            if not returningSet[fact] then
              sweepSeq[#sweepSeq + 1] = fact
            end
          end
          local currentPrice = priceOrder(bestSeq)
          local sweepPrice = priceOrder(sweepSeq)
          local minimumSaving =
            tuning.turnInReturnSweepMinSavingsSeconds or 10
          if currentPrice ~= nil and sweepPrice ~= nil
              and sweepPrice <= currentPrice - minimumSaving then
            bestSeq = sweepSeq
            bestTotal = sweepPrice
          end
        end
      end
    end
    local differs = false
    if bestSeq ~= nil then
      for i = 1, nSteps do
        if bestSeq[i] ~= ordered[i] then differs = true break end
      end
    end
    -- Reordering can put a pickup before the turn-in that frees its
    -- slot. Check both seats after every rewrite.
    if differs then
      local cap = tuning.questLogMaxSlots or 20
      local free = math.max(0, cap - #(snapshot.questLog or {}))
      local remote = math.max(0, cap - #(snapshot.partner and snapshot.partner.questLog or {}))
      for _, fact in ipairs(bestSeq) do
        free = free + fact.localSlotChange
        remote = remote + fact.partnerSlotChange
        if free < 0 or remote < 0 then differs = false break end
      end
    end
    if differs then
      -- Re-simulate the winning order, writing the published
      -- travel fields for every step (barriers included: their
      -- positions stay, their ETAs follow the new context), and
      -- leave the hearth state where the winning order leaves it.
      local spentLocal = hearthSpent0
      local spentPartner = partnerHearthSpent0
      local fromLocal, fromPartner = nil, nil
      local applied = true
      local writes = {}
      -- The re-simulation's shortcut state (priceStep's
      -- in/out table) rides in the writes table's named
      -- fields (Gemini pass B, register discipline): writes
      -- already holds a register at this, Plan's peak
      -- statement, and a separate state table would put
      -- Plan over its ceiling. The array entries below are
      -- the per-step writes; l, p, and e are the two seats'
      -- spent maps and the modeled elapsed time.
      writes.e = 0
      for i = 1, nSteps do
        local fact = bestSeq[i]
        -- The owner's own hearth state (fix pass 56): the
        -- and/or form fell through to spentLocal whenever a
        -- partner step's owner state was false (unspent), so
        -- a partner step priced with the local player's spent
        -- stone once any local step had spent it.
        local before = spentLocal
        if fact.ownerPartner then before = spentPartner end
        local stepTotal, spentAfter, chosenLeg, chosenMethod,
          remaining, stepPen, partnerSpentAfter, wHerMethod,
          wLocalMethod = priceStep(
            fact, ownerPred(fact, fromLocal, fromPartner),
            before, writes, fromPartner, spentPartner)
        if stepTotal == nil then applied = false break end
        writes[i] = { fact = fact, leg = chosenLeg,
          method = chosenMethod, remaining = remaining,
          penalty = stepPen, herMethod = wHerMethod,
          localMethod = wLocalMethod }
        if fact.ownerPartner then
          spentPartner = spentAfter
        else
          spentLocal = spentAfter
        end
        if partnerSpentAfter ~= nil then
          spentPartner = partnerSpentAfter
        end
        if fact.x ~= nil and fact.y ~= nil then
          if fact.ownerPartner then
            fromPartner = fact
          elseif fact.duoBucket == "shared" then
            fromLocal = fact
            fromPartner = fact
          else
            fromLocal = fact
          end
        end
      end
      if applied then
        local partner = snapshot and snapshot.partner or nil
        for i = 1, nSteps do
          local w = writes[i]
          w.fact.orderedTravel = w.leg
          w.fact.travelMethod = w.method or "ground"
          w.fact.remainingTravel = w.remaining
          w.fact.travelPenalty = w.penalty or 0
          -- Per-seat approach methods (Stage F; DR-R4-11
          -- publication): the re-simulation's own per-seat
          -- methods replace the take's stamp, so the
          -- published step carries the approaches this
          -- order actually priced.
          if w.herMethod ~= nil and w.localMethod ~= nil
              and partner ~= nil and partner.name ~= nil
              and player ~= nil and player.name ~= nil then
            w.fact.approachMethods = {
              [player.name] = w.localMethod,
              [partner.name] = w.herMethod,
            }
          end
        end
        ctx.hearthSpent = spentLocal
        ctx.hearthSpentAt = spentLocal and 0 or nil
        ctx.partnerHearthSpent = spentPartner
        ctx.partnerHearthSpentAt = spentPartner and 0 or nil
        ctx.shortcutSpentAt = writes.l
        ctx.partnerShortcutSpentAt = writes.p
        ctx.shortcutElapsed = writes.e
        ordered = bestSeq
      else
        ctx.hearthSpent = spentGreedy
        ctx.hearthSpentAt = greedySpentAt
        ctx.partnerHearthSpent = spentPartnerGreedy
        ctx.partnerHearthSpentAt = greedyPartnerSpentAt
        ctx.shortcutSpentAt = ctx.greedySpellLocal
        ctx.partnerShortcutSpentAt = ctx.greedySpellPartner
        ctx.shortcutElapsed = ctx.greedySpellElapsed
      end
    else
      ctx.hearthSpent = spentGreedy
      ctx.hearthSpentAt = greedySpentAt
      ctx.partnerHearthSpent = spentPartnerGreedy
      ctx.partnerHearthSpentAt = greedyPartnerSpentAt
      ctx.shortcutSpentAt = ctx.greedySpellLocal
      ctx.partnerShortcutSpentAt = ctx.greedySpellPartner
      ctx.shortcutElapsed = ctx.greedySpellElapsed
    end
  end
end
  return ordered
end

-- A giver on the way is evidence for the pickup leg only. After an
-- accept the next pass can inherit its cluster, including a different
-- zone. Do not expand a solo hub through such a giver when the hub
-- already has useful work and no independent trip goes that way.
-- Keep the ordinary pool if the witness is missing. This applies
-- only to extra pickups, never to the frontier or committed work.
local function scopePassingPickups(candidates, candidateSet, facts, hub,
    heldId, committedId, slots, tuning)
  local witness
  for _, id in ipairs(candidates) do
    local f = facts[id]
    -- A small reward can still unlock a chain. After an accept the
    -- hub is inherited and the nearly free first leg is real work.
    local closeBridge = f.logEntry and f.bridgeValue > 0 and f.travel
      and f.travel <= (tuning.protectedPickupDetourSeconds or 10)
    if f.cluster == hub and (not f.trivial or closeBridge) and not f.unconfirmed
        and not f.exhaustedAwaitingReady and not f.quest.dungeon_id
        and f.xpValue and f.xpValue > 0 and (f.logEntry or slots > 0) then
      witness = true
      break
    end
  end
  if not witness then return end
  -- Going to a zone does not establish a visit to every point in
  -- it. An actual shared stop must be on an independent itinerary.
  local stops
  local function shared(point)
    if not point.x or not point.y or point.dungeonId then return false end
    if not stops then
      stops = {}
      local function mark(p)
        if p.zoneId and p.x and p.y and not p.dungeonId then
          local zone = stops[p.zoneId] or {}
          local column = zone[p.x] or {}
          column[p.y] = true
          zone[p.x], stops[p.zoneId] = column, zone
        end
      end
      for _, otherId in ipairs(candidates) do
        local other = facts[otherId]
        if other.logEntry or other.cluster == hub then
          mark(other)
          for _, p in ipairs(other.remainingPoints or {}) do mark(p) end
        end
      end
    end
    local zone = stops[point.zoneId]
    return zone and zone[point.x] and zone[point.x][point.y]
  end
  local kept = 0
  for _, id in ipairs(candidates) do
    local f = facts[id]
    local incidental = false
    if f.kind == "Accept" and f.giverInHub and f.cluster ~= hub
        and not f.quest.dungeon_id and not f.isClassMilestone
        and id ~= heldId and id ~= committedId then
      for _, point in ipairs(f.remainingPoints or {}) do
        if point.zoneId and point.zoneId ~= f.zoneId
            and not shared(point) then
          incidental = true
          break
        end
      end
    end
    if incidental then
      candidateSet[id] = nil
    else
      kept = kept + 1
      candidates[kept] = id
    end
  end
  for i = #candidates, kept + 1, -1 do candidates[i] = nil end
end

local function samePoint(a, b)
  return a.zoneId == b.zoneId and a.x == b.x and a.y == b.y
end

-- Require a free pickup or a priced insertion at the same giver.
-- Either both deliveries end at the same stop, or a protected field
-- departure would otherwise leave an identified giver behind.
local function departurePickup(lead, candidates, facts, pos, ctx, protected,
    logCapacityAllows, exclusiveBlocked)
  if not lead.logEntry or lead.trivial or lead.quest.dungeon_id
      or lead.exhaustedAwaitingReady or not pos.x or not pos.y
      or not lead.x or not lead.y or samePoint(lead, pos) then return end
  local function endsAtLead(f)
    if not f.remainingPoints or #f.remainingPoints == 0 then return false end
    for _, p in ipairs(f.remainingPoints) do
      if p.dungeonId or not samePoint(p, lead) then return false end
    end
    return true
  end
  local camp = protected and lead.isField
  local delivery = not protected and lead.zoneId == pos.zoneId
    and lead.travel and lead.travel > (ctx.tuning.turnInReturnSweepMinSavingsSeconds or 10)
    and (lead.kind == "TurnIn" or (lead.kind == "Interact" and endsAtLead(lead)))
  if not camp and not delivery then return end
  local function onDeparture(f)
    if f.zoneId ~= pos.zoneId or not f.x or not f.y then return false end
    local here = samePoint(f, pos)
    if delivery and here then return true end
    local limit = ctx.tuning.protectedPickupDetourSeconds or 10
    if not here and (not f.travel or f.travel > limit or not lead.travel
        or f.travel >= lead.travel or f.travelMethod ~= "ground"
        or lead.travelMethod ~= "ground") then return false end
    -- Compare the two recorded giver positions, not a moving player's
    -- coordinates against an exact NPC spawn. A later hand-in here
    -- already supplies a return, so keep the ordinary ordering then.
    local matched = false
    for _, entry in ipairs(ctx.snapshot.questLog or {}) do
      local q = ctx.quests[entry.questId]
      if not q or not q.turnin_x or not q.turnin_y or not (q.turnin_zone_id or q.zone_id)
          or ((q.turnin_zone_id or q.zone_id) == f.zoneId
            and q.turnin_x == f.x and q.turnin_y == f.y) then return false end
      if q.giver_kind == "npc" and q.giver_npc_id and q.giver_npc_id == f.quest.giver_npc_id
          and q.giver_x == f.x and q.giver_y == f.y
          and (q.giver_zone_id or q.zone_id) == f.zoneId then matched = true end
    end
    if not matched or here then return matched end
    local onward, method = legSeconds(f, lead, lead.quest, ctx, true)
    if method ~= "ground" or not onward or f.travel + onward - lead.travel > limit then
      return false
    end
    -- A short walk back to the giver can start a long trip in the
    -- wrong direction. For a paid field pickup the chosen stop must
    -- also fit on the way from that giver to the new objective.
    if camp then
      local objective = f.remainingPoints[1]
      local direct, directMethod = legSeconds(f, objective, f.quest, ctx, true)
      local via, viaMethod = legSeconds(lead, objective, f.quest, ctx, true)
      return directMethod == "ground" and viaMethod == "ground"
        and direct and via and onward + via - direct <= limit
    end
    return true
  end
  -- Candidates are sorted by quest ID.
  for _, id in ipairs(candidates) do
    local f = facts[id]
    local q = f.quest
    if f.kind == "Accept" and f.zoneId == pos.zoneId and not f.trivial
        and not f.unconfirmed and not q.dungeon_id and not q.exclusive_group_id
        and not f.isClassMilestone and q.giver_kind == "npc"
        and f.xpValue and f.xpValue > 0 and logCapacityAllows(f)
        and not exclusiveBlocked(f) and q.turnin_x and q.turnin_y then
      if delivery and f.isExitBreadcrumb and endsAtLead(f)
          and (#(q.objectives or {}) == 0
            or (#q.objectives == 1 and q.objectives[1].kind == "talk")) and onDeparture(f) then
        return f
      end
      if camp and hasCombatObjective(q)
          and f.remainingPoints and #f.remainingPoints > 0 then
        local localWork = true
        for _, p in ipairs(f.remainingPoints) do
          if p.zoneId ~= pos.zoneId or not p.x or not p.y or p.dungeonId then
            localWork = false
            break
          end
        end
        if localWork and onDeparture(f) then return f end
      end
    end
  end
end

-- Compare two first stops only. A final field objective supplies a
-- return witness at the same turn-in, or a ready hand-in can lie on
-- the way to already chosen work. Require ordinary ground legs in
-- both orders so neither comparison borrows a one-use shortcut.
local function firstPassStop(lead, candidates, facts, pos, ctx, pinned)
  if not lead.logEntry or not (lead.isField or lead.kind == "TurnIn")
      or lead.zoneId ~= pos.zoneId or not lead.x or not lead.y
      or lead.quest.dungeon_id or lead.trivial or lead.exhaustedAwaitingReady
      or pinned[lead.questId] then return end
  local function walk(a, b)
    local seconds, method = legSeconds(a, b, b.quest, ctx, true)
    if method == "ground" then return seconds end
  end
  local threshold = ctx.tuning.turnInReturnSweepMinSavingsSeconds or 10
  local lastReturn = lead.kind == "TurnIn" and not lead.directFinish
    and not lead.isExitBreadcrumb and not lead.isClassMilestone
    and next(pinned) == nil and #(ctx.snapshot.questLog or {}) == 2
  local best, saved
  for _, id in ipairs(candidates) do
    local f = facts[id]
    if f.logEntry and not f.quest.dungeon_id and not pinned[id]
        and f.x and f.y and f.zoneId == pos.zoneId and not f.trivial
        and not f.exhaustedAwaitingReady
        and ((lead.isField and f.kind == "TurnIn")
          or (lead.kind == "TurnIn" and f.isField)) then
      local work = lead.isField and lead or f
      local ready = lead.isField and f or lead
      local tail = work.remainingPoints or {}
      local finish = #tail == 1 and tail[1]
      if finish and finish.zoneId == pos.zoneId and finish.x and finish.y then
        local common = finish.x == ready.x and finish.y == ready.y
        local nearby = lastReturn and not finish.dungeonId and not work.dropDungeonId
          and not work.isClassMilestone and work.xpValue and work.xpValue > 0
          and yardsInZone(pos.zoneId, ready.x, ready.y, finish.x, finish.y,
            ctx.zoneDims, ctx.tuning) <= (ctx.tuning.turnInBlockRadiusYards or 150)
        local usual = common and (work.quest.quest_level or work.quest.level or 1)
          < ctx.snapshot.player.level + 2
        if lead.isField or usual or nearby then
          local t, w, link = walk(pos, ready), walk(pos, work), walk(ready, work)
          local saving
          if t and w and link then
            if not lead.isField and usual and t > threshold then
              -- Identical return stops cancel the last leg.
              saving = t + link - w
            elseif (lead.isField and t + link <= w + 0.05)
                or (nearby and t > threshold and w < t) then
              -- Complete the same work in both orders, ending at the
              -- field quest's actual hand-in. Count all directed legs.
              local back = walk(work, ready)
              local exit = walk(ready, finish)
              local onward = walk(work, finish)
              if back and exit and onward then
                local readyFirst = t + link + onward
                local workFirst = w + back + exit
                saving = lead.isField and (workFirst - readyFirst)
                  or (readyFirst - workFirst)
              end
            end
          end
          if saving and saving >= threshold and (not saved or saving > saved
              or (saving == saved and id < best.questId)) then
            best, saved = f, saving
          end
        end
      end
    end
  end
  return best
end

-- Compare two complete loops through the same hand-in. At most two
-- unfinished sites per job, preserving the per-job order. Re-evaluate
-- after each event. Neither the preview nor a previous saving is a hold.
local function fieldTrip(lead, facts, pos, ctx, partner, partnerPos, partnerLog,
    enterPartner, exitPartner, logCapacityAllows, exclusiveBlocked)
  local snap, tuning = ctx.snapshot, ctx.tuning
  local log = snap.questLog or {}
  if not pos or not pos.x or not pos.y or #log < 1 or #log > 2 or not lead.logEntry
      or not (lead.isField or lead.kind == "TurnIn") then return end
  if partner and (not partnerPos or partnerPos.zoneId ~= pos.zoneId
      or #(partner.questLog or {}) ~= #log) then return end
  local threshold = tuning.turnInReturnSweepMinSavingsSeconds
  local limit = tuning.protectedPickupDetourSeconds
  local function usable(f)
    if not f or f.trivial or f.unconfirmed or f.isClassMilestone or f.ownerPartner
        or f.exhaustedAwaitingReady or f.dropDungeonId or f.directFinish
        or not f.x or not f.y or not f.zoneId or not f.xpValue or f.xpValue <= 0 then return false end
    local q = f.quest
    if q.dungeon_id or not q.turnin_x or not q.turnin_y or not hasCombatObjective(q)
        or q.exclusive_group_id or q.giver_kind ~= "npc" or not q.giver_npc_id then return false end
    if partner then
      if f.duoBucket ~= "shared" or f._deferredPartnerChain then return false end
      if f.logEntry then
        local entry = partnerLog[f.questId]
        if not entry or entry.isFailed or (not not entry.readyToTurnIn) ~= (not not f.logEntry.readyToTurnIn) then
          return false
        end
        for i,o in ipairs(q.objectives) do
          local left = (entry.objectives or {})[i]
          local right = (f.logEntry.objectives or {})[i]
          if not left or not right or left.have ~= right.have or left.need ~= right.need
              or objectiveComplete(entry,o,i) ~= objectiveComplete(f.logEntry,o,i) then return false end
        end
      end
    end
    return true
  end
  if not usable(lead) then return end
  local q = lead.quest
  local home = {zoneId=q.turnin_zone_id or q.zone_id, x=q.turnin_x, y=q.turnin_y}
  local function sites(f)
    local a = {}
    if f.isField then a[1] = f end
    if f.kind ~= "TurnIn" then
      local tail = f.remainingPoints
      if not tail or #tail == 0 or not samePoint(tail[#tail],home) then return end
      for i=1,#tail-1 do a[#a+1]=tail[i] end
      if #a == 0 or #a > 2 then return end
      for _,p in ipairs(a) do
        if p.dungeonId or not p.zoneId or not p.x or not p.y or p.zoneId ~= a[1].zoneId then return end
      end
    end
    return a
  end
  local a = sites(lead)
  if not a then return end
  local function wouldLevel(seat,xp)
    return seat.xp and seat.xpMax and seat.xpMax > 0 and seat.xp + (xp or 0) >= seat.xpMax
  end
  if wouldLevel(snap.player,lead.xpValue) or (partner and wouldLevel(partner,lead.partnerXpValue)) then return end
  local pickup = #log == 1
  local ids = {}
  if pickup then
    if not lead.isField or pos.zoneId ~= (q.giver_zone_id or q.zone_id) then return end
    for id,f in pairs(facts) do
      if f.kind == "Accept" and f.quest.giver_npc_id == q.giver_npc_id
          and f.zoneId == pos.zoneId and f.x == q.giver_x and f.y == q.giver_y then
        ids[#ids+1]=id
      end
    end
    table.sort(ids)
  else
    for _,entry in ipairs(log) do
      if entry.questId ~= lead.questId then ids[1]=entry.questId end
    end
  end
  local function price(f,b,origin)
    -- No speculative reuse of a hearth, spell or unconfirmed transit.
    local function walk(x,y)
      if samePoint(x,y) then return 0 end
      local t,m,fx,risk=legSeconds(x,y,nil,ctx,true)
      if m=="ground" and not fx and (risk or 0)==0 then return t end
    end
    local function via(x,y,tail)
      local t=walk(x,y)
      if t and tail then return t+tail end
    end
    -- End at the common return even when one job is already ready.
    local function merge(x,i,j)
      if i>#a and j>#b then return walk(x,home) end
      local l,r
      if i<=#a then l=via(x,a[i],merge(a[i],i+1,j)) end
      if j<=#b then r=via(x,b[j],merge(b[j],i,j+1)) end
      if l and r then return math.min(l,r) end
      return l or r
    end
    local function first(x)
      return via(x,a[1],merge(a[1],2,1))
    end
    local function second(x)
      return via(x,b[1],merge(b[1],1,2))
    end
    local direct = walk(origin,home)
    if not direct then return end
    if #a==0 then
      if direct<=threshold or b[1].zoneId~=origin.zoneId then return end
      local back=via(origin,home,merge(home,1,1))
      local stay=merge(origin,1,1)
      if back and stay then return back-stay end
    elseif pickup then
      local approach=walk(origin,f)
      if not approach or approach>limit then return end
      local onward,straight=walk(f,a[1]),walk(origin,a[1])
      if not onward or not straight or approach+onward-straight>limit then return end
      local left,right=first(f),second(f)
      local solo=merge(origin,1,#b+1)
      local later=via(home,f,merge(f,#a+1,1))
      if not left or not right or not solo or not later then return end
      local joint=approach+math.min(left,right)
      -- Adding the job must earn at least the selected loop's rate.
      if joint+f.completion+lead.completion >
          (solo+lead.completion)*(1+(f.xpValue+(f.fieldXp or 0))/(lead.xpValue+(lead.fieldXp or 0))) then return end
      return solo+later-joint
    else
      local left,right=first(origin),second(origin)
      if left and right then return left-right end
    end
  end
  local best,saved
  for i=1,math.min(#ids,tuning.tripPickupLimit or 0) do
    local f=facts[ids[i]]
    if usable(f) and (f.isField or pickup) and not exclusiveBlocked(f)
        and logCapacityAllows(f) and f.quest.giver_npc_id==q.giver_npc_id
        and not (pickup and f.logEntry) then
      local b=sites(f)
      if b and (#a==0 or a[1].zoneId==b[1].zoneId) then
        local gain=price(f,b,pos)
        if partner and gain and gain>=threshold then
          local savedCtx=enterPartner(f,true)
          local other=savedCtx and price(f,b,partnerPos)
          exitPartner(savedCtx)
          gain=other and math.min(gain,other)
        end
        if gain and gain>=threshold and (not saved or gain>saved) then
          best,saved=f,gain
        end
      end
    end
  end
  return best
end

-- A held delivery may share the crossing with another at the same
-- source. A ready hand-in also justifies checking nearby deliveries
-- already in the pool for this trip.
-- Require two confirmed endpoints and enough value at the far end to
-- pay for visiting both recipients, including a return to the first.
local function sharedCrossing(lead, facts, pos, ctx, capacity, blocked, candidates, slots)
  local tuning, snapshot = ctx.tuning, ctx.snapshot
  local log = snapshot.questLog or {}
  if not lead.logEntry or not pos or not pos.x or not pos.y
      or #log < 1 or #log > 2
      or (lead.kind ~= "Interact" and lead.kind ~= "TurnIn")
      or not lead.x or not lead.y or not lead.travel or lead.travelPenalty > 0
      or (lead.travelMethod ~= "ground" and lead.travelMethod ~= "flight")
      or lead.directFinish or lead.exhaustedAwaitingReady then return end
  -- A single delivery may show up as a talk step or already ready.
  -- Both must still have room and return to the exact same stop.
  local localReturn = pos.zoneId == lead.zoneId
  if localReturn and (#log ~= 1 or lead.logEntry.isFailed
      or (lead.kind == "TurnIn" and not lead.logEntry.readyToTurnIn)
      or lead.travelMethod ~= "ground" or lead.bridgeValue > 0 or lead.dropDungeonId
      or slots - 1 <= (tuning.questLogTightSlots or 3) or tuning.horizonMaxNextSteps < 2
      or not snapshot.player.xp or not snapshot.player.xpMax) then return end
  local function delivery(f)
    local q = f.quest
    local objectives = q.objectives or {}
    if f.trivial or f.unconfirmed or f.isClassMilestone or q.dungeon_id
        or q.exclusive_group_id or not f.xpValue or f.xpValue <= 0
        or not q.turnin_x or not q.turnin_y or (q.turnin_zone_id or q.zone_id) ~= lead.zoneId
        or (f.kind ~= "TurnIn" and (#objectives > 1
          or (#objectives == 1 and objectives[1].kind ~= "talk"))) then return end
    local dest = { zoneId=lead.zoneId, x=q.turnin_x, y=q.turnin_y }
    for _, point in ipairs(f.remainingPoints) do
      if point.dungeonId or not samePoint(point, dest) then return end
    end
    return dest
  end
  local q, player = lead.quest, snapshot.player
  local function messageToRecipient(job)
    local objectives = job.objectives or {}
    local o = objectives[1]
    return job.turnin_npc_id and #objectives == 1 and o.kind == "talk" and not o.source_quest_id
      and (o.zone_id or job.zone_id) == lead.zoneId and o.x == lead.x and o.y == lead.y
  end
  local message = localReturn and messageToRecipient(q)
  if localReturn and lead.kind == "Interact" and not message then return end
  local target = delivery(lead)
  if not target or not samePoint(target, lead)
      or (player.xp and player.xpMax and player.xp + lead.xpValue >= player.xpMax) then return end
  -- A completed field job supplies a return even if it began in
  -- another zone. A second held delivery is compatible only when
  -- it already ends at exactly the same stop. Never displace work
  -- in the field or a hand-in that would give the next level.
  local ready = lead.kind == "TurnIn" and lead.logEntry.readyToTurnIn
  if #log == 2 then
    local other = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
    if not other or not other.logEntry or not samePoint(other, lead)
        or (other.kind ~= "Interact" and other.kind ~= "TurnIn")
        or other.directFinish or other.exhaustedAwaitingReady then return end
    local second = delivery(other)
    if not second or not samePoint(second, lead)
        or (player.xp and player.xpMax and player.xp + other.xpValue >= player.xpMax) then return end
    ready = ready or (other.kind == "TurnIn" and other.logEntry.readyToTurnIn)
    if not ready then return end
  end
  local function ground(a, b)
    if samePoint(a, b) then return 0 end
    local t, m, fx, risk = legSeconds(a, b, nil, ctx, true)
    if m == "ground" and not fx and (risk or 0) == 0 then return t end
  end
  local limit = tuning.protectedPickupDetourSeconds
  local function sameRecipient(other)
    return message and other.turnin_npc_id == q.turnin_npc_id and messageToRecipient(other)
  end
  local function pickup(f)
    local other = f.quest
    if localReturn then
      if not ready and not sameRecipient(other) then return end
      return (other.giver_kind == "npc" or other.giver_kind == "object")
        and not f.directFinish and not f.exhaustedAwaitingReady and not f.logEntry
        and f.travel and f.travelMethod == "ground" and f.travelPenalty == 0 and f.travel < lead.travel and not f.dropDungeonId
        and f.xpValue and player.xp + lead.xpValue + f.xpValue < player.xpMax
        and other.turnin_x == lead.x and other.turnin_y == lead.y
        and yardsInZone(pos.zoneId, pos.x, pos.y, f.x, f.y, ctx.zoneDims, tuning)
          <= tuning.localFieldSweepRadiusYards
    end
    if ready and candidates[f.questId] then
      return (other.giver_kind == "npc" or other.giver_kind == "object")
        and f.travel and f.travel <= limit and f.travelMethod == "ground" and f.travelPenalty == 0
    end
    return #log == 1 and f.x == q.giver_x and f.y == q.giver_y
      and (q.giver_zone_id or q.zone_id) == f.zoneId and q.giver_kind == other.giver_kind
      and ((q.giver_kind == "npc" and q.giver_npc_id and q.giver_npc_id == other.giver_npc_id)
        or (q.giver_kind == "object" and q.giver_entity_name and q.giver_entity_name == other.giver_entity_name))
  end
  -- Compare both orders through the delivery's recipient. Price
  -- the return to the giver separately from the outward crossing.
  local function ordinary(a, b)
    local t, m, fx, risk = legSeconds(a, b, nil, ctx, true)
    if (m == "ground" or m == "flight") and not fx and (risk or 0) == 0 then return t end
  end
  local best, saved, priced = nil, nil, 0
  local rate = (lead.xpValue + lead.bridgeValue) / math.max(1, lead.travel + lead.completion)
  for id, f in pairs(facts) do
    if f.kind == "Accept" and f.zoneId == pos.zoneId and f.x and f.y
        and pickup(f) and capacity(f) and not blocked(f) then
      local dest = delivery(f)
      if localReturn and dest then
        priced = priced + 1
        if priced > tuning.tripPickupLimit then return end
      end
      local approach = dest and ground(pos, f)
      if approach and (localReturn or approach <= limit) and yardsInZone(dest.zoneId, dest.x, dest.y,
          lead.x, lead.y, ctx.zoneDims, tuning) <= tuning.turnInBlockRadiusYards then
        local t, m, fx, risk = legSeconds(f, lead, q, ctx, true)
        local outward, back = ground(lead, dest), ground(dest, lead)
        -- A normal local return must get closer. A second message
        -- for the same NPC may be just behind us at the giver.
        local detour = t and approach + t - lead.travel
        local short = detour and detour <= limit and (not localReturn or sameRecipient(f.quest))
        local progress = localReturn and ready and t and t < lead.travel and detour <= f.completion
        if t and m == lead.travelMethod and not fx and (risk or 0) == 0 and outward and back
            and (not localReturn or approach < t) and (short or progress) then
          local added = math.max(0, approach + t - lead.travel) + outward + back
          local value = f.xpValue / math.max(1, added + f.completion)
          if added + tuning.turnInReturnSweepMinSavingsSeconds < lead.travel
              and (value > rate or (best and value == rate and id < best.questId)) then
            if ready or localReturn then
              local reverse, separate = ordinary(lead, f), ordinary(f, dest)
              local gain = reverse and separate
                and lead.travel + reverse + separate - (approach + t + outward)
              if gain and gain >= tuning.turnInReturnSweepMinSavingsSeconds then
                best, rate, saved = f, value, math.floor(gain)
              end
            else
              best, rate = f, value
            end
          end
        end
      end
    end
  end
  if saved then best.circuitQuestId, best.circuitSaving = lead.questId, saved end
  return best
end

-- Two solo jobs may start and finish at different NPCs. Price a
-- complete trip, preserving each job's internal order. Only the first
-- action is selected. No hypothetical progress is written to the log.
local function circuitStops(fact)
  if not fact or not fact.zoneId or not fact.x or not fact.y
      or fact.trivial or fact.isClassMilestone or fact.unconfirmed
      or fact.exhaustedAwaitingReady or fact.directFinish or fact.dropDungeonId
      or fact.travelPenalty > 0 or not fact.xpValue or fact.xpValue <= 0 then return end
  local q = fact.quest
  if not hasCombatObjective(q) or q.dungeon_id or q.exclusive_group_id or q.giver_kind ~= "npc"
      or not q.turnin_x or not q.turnin_y then return end
  -- A new pickup can change which objective comes next. Do not
  -- promise an order across multiple unfinished objectives. Each
  -- job may have one field stop left, plus its confirmed recipient.
  if fact.kind == "Accept" then
    if #(q.objectives or {}) ~= 1 or #fact.remainingPoints ~= 2 then return end
  elseif fact.isField then
    if #fact.remainingPoints ~= 1 then return end
    for i, objective in ipairs(q.objectives or {}) do
      if i ~= fact.objectiveIndex and not objectiveComplete(fact.logEntry, objective, i) then return end
    end
  elseif fact.kind ~= "TurnIn" then
    return
  end
  local points = { fact }
  for _, p in ipairs(fact.remainingPoints) do
    if not p.x or not p.y or not p.zoneId or p.dungeonId then return end
    if not samePoint(p, points[#points]) then points[#points + 1] = p end
  end
  local last = points[#points]
  if last.zoneId == (q.turnin_zone_id or q.zone_id)
      and last.x == q.turnin_x and last.y == q.turnin_y then return points end
end

local function circuitLegs(ctx)
  -- Cache directed costs only inside this comparison. Reject any
  -- path that would depend on a shortcut, a risk or unknown access.
  local legs = {}
  local function leg(x, y)
    if samePoint(x, y) then return 0 end
    local row = legs[x]
    if not row then row = {} legs[x] = row end
    if row[y] == nil then
      local seconds, method, fx, risk = legSeconds(x, y, nil, ctx, true)
      if seconds and (method == "ground" or method == "flight")
          and not fx and (risk or 0) == 0 then
        row[y] = seconds
      else
        row[y] = math.huge
      end
    end
    return row[y]
  end
  return leg
end

local function circuitChoice(best, lead, saved)
  if best then
    best.circuitQuestId = lead.questId
    best.circuitSaving = math.floor(saved)
  end
  return best
end

local function flightWork(f,blocked)
  return f and f.x and f.y and f.zoneId and f.travel and f.travelPenalty == 0
    and not f.trivial and not f.isClassMilestone and not f.unconfirmed
    and not f.directFinish and not f.exhaustedAwaitingReady and not f.dropDungeonId
    and not (f.logEntry and f.logEntry.isFailed) and not blocked(f)
    and f.xpValue and f.xpValue > 0 and f.quest.xp_known
    and not f.quest.dungeon_id and not f.quest.exclusive_group_id
end

-- A remote collection can ride two independent visits. The giver is
-- the end of the return trip. Compare the dedicated round trip with
-- round trips from BOTH witnesses, so neither assumes a free exit.
-- Only a published pickup can start a hold. Its deadline never slides.
local function carryJob(f, factionPair)
  return f and f.x and f.y and f.zoneId and f.travel and f.travelPenalty == 0
    and not f.trivial and not f.unconfirmed and not f.directFinish
    and not f.exhaustedAwaitingReady and not f.dropDungeonId
    and f.xpValue and f.xpValue > 0 and f.quest.xp_known and not f.isClassMilestone
    and not f.quest.class_id and not f.quest.dungeon_id and (not f.quest.exclusive_group_id or factionPair == true)
    and not (f.logEntry and f.logEntry.isFailed)
end

local function carryPrice(ctx, memo, allowTransit, world)
  local s,t = ctx.snapshot,ctx.tuning
  local router = FG.TravelRouter
  local view = {player=s.player,flightPaths=ctx.flightPaths,knownSpells=s.knownSpells,
    hearthAvailable=false,_flightSet=ctx.flightPaths,_fpSig=router.FlightSetSignature(ctx.flightPaths)}
  local function price(a,b)
    if samePoint(a,b) then return 0 end
    if memo and memo[a] and memo[a][b] then return memo[a][b] end
    local secs,mode,fx,risk = router.PriceLeg(a,b,view,world or ctx.data,t)
    if not secs or fx or (risk or 0)~=0 or (mode~="ground" and mode~="flight" and mode~="boat"
        and not (allowTransit and mode=="portal")) then
      secs = math.huge
    end
    if memo then
      memo[a] = memo[a] or {}
      memo[a][b] = secs
    end
    return secs
  end
  -- Favor the dedicated trip even if the stone cools en route.
  local function direct(a,b)
    local cost = price(a,b)
    local bind = s.hearthstoneLocation
    if bind then
      if not bind.zoneId or not bind.x or not bind.y then return math.huge end
      local tail = price(bind,b)
      if tail==math.huge then return math.huge end
      cost = math.min(cost,t.hearthCastSeconds+tail)
    end
    return cost
  end
  return price,direct
end

-- Two independent field jobs ending in the same town can pay for
-- a third pickup at departure. With the three in the log, test the
-- remaining field work against taking a ready reward back first.
-- Check at most four field points (24 orders). No retained plan.
local function townFieldTrip(lead, facts, candidates, pos, ctx, capacity, blocked, slots, credit, protected)
  local t, s = ctx.tuning, ctx.snapshot
  local log, p = s.questLog or {}, s.player
  local start = #log == 2 and lead.isField and protected
  if not start and not (#log == 3 and lead.kind == "TurnIn") then return end
  if not lead.logEntry or not pos or not pos.x or not pos.y or not pos.zoneId
      or not lead.travel or lead.travel <= t.tacticalDetourSeconds or ctx.hasClassShortcuts
      or not p.level or not p.xp or not p.xpMax or s.questLogStatus ~= "trusted"
      or not s.hearthWasRead or not s.hearthstoneLocation or not FG or not FG.TravelRouter
      or not FG.TravelRouter.PriceLeg or not FG.TravelRouter.FlightSetSignature
      or (start and (slots-1 <= t.questLogTightSlots or (t.tripPickupLimit or 0) < 3)) then return end
  local z = pos.zoneId
  local function job(f)
    if not carryJob(f) or not f.remainingPoints or f.zoneId ~= z or f.travelMethod ~= "ground" or blocked(f)
        or not capacity(f) or f.bridgeValue > 0 or f.dropReserve or (f.fieldXp or 0) > 0 then return end
    local q = f.quest
    if q.giver_kind ~= "npc" or not q.giver_npc_id or q.giver_npc_id ~= q.turnin_npc_id
        or q.class_ids or q.is_group or not q.is_leaf or q.required_skill
        or not q.turnin_x or not q.turnin_y or (q.turnin_zone_id or q.zone_id) ~= z
        or (q.giver_zone_id or q.zone_id) ~= z or q.giver_x ~= q.turnin_x or q.giver_y ~= q.turnin_y
        or #(q.objectives or {}) < 1 or #q.objectives > 3 then return end
    local entry, stops, units = f.logEntry, {}, 0
    if entry then
      if f.kind == "TurnIn" then
        if start or not entry.readyToTurnIn or credit(f) > 0 then return end
      elseif not f.isField or (protected and not f.protectedWork) then return end
    elseif f.kind ~= "Accept" or f.travel > t.protectedPickupDetourSeconds then return end
    for i, o in ipairs(q.objectives) do
      if (o.kind ~= "collect" and o.kind ~= "kill") or o.verb == "buy" or o.source_quest_id
          or not o.x or not o.y or (o.zone_id or q.zone_id) ~= z then return end
      if not entry or not objectiveComplete(entry,o,i) then
        local progress = entry and (entry.objectives or {})[i]
        local count = progress and progress.need or o.count
        if not count or count < 1 or (entry and not progress) then return end
        if o.kind == "kill" or o.target_npc_id then
          units = units + math.max(0, count - (progress and progress.have or 0))
        end
        if entry and i == f.objectiveIndex then
          stops[#stops+1] = f
        else
          stops[#stops+1] = {zoneId=z,x=o.x,y=o.y}
        end
      end
    end
    if #stops ~= #f.remainingPoints - (entry and 0 or 1)
        or (f.kind == "TurnIn") ~= (#stops == 0) then return end
    local home = #stops == 0 and f or f.remainingPoints[#f.remainingPoints]
    if not home or home.dungeonId or home.zoneId ~= z or home.x ~= q.turnin_x or home.y ~= q.turnin_y then return end
    return {f=f, sites=stops, home=home, units=units}
  end
  local jobs, visits, units, reward, other = {}, {}, 0, 0
  for i, e in ipairs(log) do
    local a = job(facts[e.questId])
    if not a or not a.f.logEntry or (start and #a.sites ~= 1) then return end
    jobs[i] = a
    if a.f ~= lead then other = a.f end
    units, reward = units + a.units, reward + a.f.xpValue
    for _, point in ipairs(a.sites) do visits[#visits+1] = point end
  end
  if not other or #visits < 1 or #visits > math.min(4,t.horizonMaxNextSteps) then return end

  local best, gain, priced = nil, 0, 0
  local function compare(extra)
    if extra then jobs[3] = extra end
    -- Reserve headroom for one kill per drop, without awarding XP.
    local earned = (units + (extra and extra.units or 0)) * (45 + 5*p.level)
    if p.xp + reward + (extra and extra.f.xpValue or 0) + earned
        + math.min(earned,p.restedXp or 0) >= p.xpMax then return end
    local price, direct = carryPrice(ctx, {})
    local spread = 0
    for _, a in ipairs(jobs) do
      for _, b in ipairs(jobs) do
        if yardsInZone(z,a.home.x,a.home.y,b.home.x,b.home.y,ctx.zoneDims,t)
            > t.townBatchRadiusYards then return end
        spread = math.max(spread, price(a.home,b.home))
      end
    end
    -- Give a separate visit a ready hearth on every leg and
    -- the shortest finish. Pay for every recipient in the joint
    -- trip, including repositioning to the same endpoint.
    local function finish(x)
      local lo, hi = math.huge, 0
      for _, a in ipairs(jobs) do
        lo = math.min(lo,direct(x,a.home))
        hi = math.max(hi,price(x,a.home))
      end
      return lo, hi + 3 * spread
    end
    local lower, upper = math.huge, {}
    local sites = extra and extra.sites or visits
    -- At departure the insertion is between the two existing
    -- jobs. After progress the cheaper comparison starts at the
    -- ready recipient. Only a fact that can actually lead now
    -- may start the joint order.
    local function order(i, prev, cheap, full)
      if i > #sites then
        local head = sites[1]
        if extra then
          lower = math.min(lower,cheap + direct(prev,extra.f))
          upper[head] = math.max(upper[head] or 0,full + price(prev,other))
        else
          local lo, hi = finish(prev)
          lower = math.min(lower,cheap + lo)
          upper[head] = math.max(upper[head] or 0,full + hi)
        end
        return
      end
      for j=i,#sites do
        sites[i],sites[j] = sites[j],sites[i]
        local point = sites[i]
        local from = i == 1 and (extra and extra.f or lead) or prev
        order(i+1,point,cheap + direct(from,point),full + price(prev,point))
        sites[i],sites[j] = sites[j],sites[i]
      end
    end
    order(1,extra and lead or pos,0,0)
    local function keep(f, delta)
      if delta < math.huge and delta >= t.tacticalDetourSeconds
          and (not best or delta > gain or (delta == gain and f.questId < best.questId)) then
        best, gain = f, delta
      end
    end
    if extra then
      local out = price(pos,extra.f) + price(extra.f,lead)
      if out - direct(pos,lead) > t.protectedPickupDetourSeconds then return end
      local afterLead = finish(lead)
      local afterOther, back = finish(other)
      local base = math.min(direct(pos,lead) + direct(lead,other) + afterOther,
        direct(pos,other) + direct(other,lead) + afterLead)
      local between = 0
      for _, point in ipairs(sites) do between = math.max(between,upper[point]) end
      keep(extra.f,base + lower - out - between - back)
    else
      for _, a in ipairs(jobs) do
        local f = a.f
        if f.isField and f.travel < lead.travel and upper[f] then
          keep(f,direct(pos,lead) + lower - upper[f])
        end
      end
    end
  end
  if start then
    for _, id in ipairs(candidates) do
      local f = facts[id]
      if f and f.kind == "Accept" and f.travel and f.travel <= t.protectedPickupDetourSeconds then
        local extra = job(f)
        if extra and #extra.sites+1 <= t.horizonMaxNextSteps then
          priced = priced + 1
          if priced > t.tripPickupLimit then return end
          compare(extra)
        end
      end
    end
  else
    compare()
  end
  if best then
    best.finishCamp = true
    return circuitChoice(best,lead,gain)
  end
end

local function startCarry(lead,facts,pos,ctx,slots)
  local s,t = ctx.snapshot,ctx.tuning
  if lead.kind~="Accept" or #(s.questLog or {})>0
      or s.questLogStatus=="degraded" or ctx.hasClassShortcuts or not t.carryMaxSeconds or t.carryMaxSeconds<=0
      or not FG or not FG.TravelRouter or not FG.TravelRouter.PriceLeg
      or not FG.TravelRouter.FlightSetSignature or not FG.TravelRouter.EffectiveGroundSpeed
      or not pos.x or not pos.y or not s.player.xp or not s.player.xpMax or not s.timeSeconds
      or slots-2<=t.questLogTightSlots or (t.tripPickupLimit or 0)<2
      or not carryJob(lead) or lead.travelMethod~="ground" then return end
  local land = ctx.data.zones and ctx.data.zones.zone_continents
  if not land or not land[pos.zoneId] then return end
  -- A ground departure can pass the same giver. Only take a
  -- nearby offer on the way to a self-contained job on this
  -- continent. Never cross the sea just to collect the offer.
  local leaving = lead.zoneId~=pos.zoneId
  if leaving and land[lead.zoneId]~=land[pos.zoneId] then return end
  local item,site
  for _,f in pairs(facts) do
    if f.zoneId==pos.zoneId and f.kind=="Accept" and f.travelMethod=="ground" then
      local q = f.quest
      local o = #(q.objectives or {})==1 and q.objectives[1]
      -- A vendor can be out of stock. Do not promise a return
      -- collection or reserve log space on that basis.
      if o and o.kind=="collect" and o.verb~="buy" and o.count and o.count>0 and o.target_npc_id
          and o.zone_id and land[o.zone_id] and land[o.zone_id]~=land[pos.zoneId]
          and not o.source_quest_id and q.giver_kind=="npc" and q.giver_npc_id
          and q.turnin_npc_id==q.giver_npc_id and carryJob(f)
          and #f.remainingPoints==2 and samePoint(f,f.remainingPoints[2])
          and not f.remainingPoints[1].dungeonId and not f.remainingPoints[2].dungeonId
          and f.remainingPoints[1].zoneId==o.zone_id and o.x and o.y
          and o.x==f.remainingPoints[1].x and o.y==f.remainingPoints[1].y then
        if item then return end
        item,site = f,f.remainingPoints[1]
      end
    end
  end
  if not item or (leaving and item.travel>t.protectedPickupDetourSeconds) then return end
  local price,direct = carryPrice(ctx)
  local a,b = direct(item,site),direct(site,item)
  if math.max(a,b)==math.huge or math.min(a,b)<t.carryMinLegSeconds then return end
  local field,back,localWork,fieldCost,backCost
  for _,f in pairs(facts) do
    if f~=item and f.kind=="Accept" and carryJob(f) then
      local q = f.quest
      local o = #(q.objectives or {})==1 and q.objectives[1]
      if o and not o.source_quest_id and #f.remainingPoints==2
          and not f.remainingPoints[1].dungeonId and not f.remainingPoints[2].dungeonId then
        local first,last = f.remainingPoints[1],f.remainingPoints[2]
        if f.zoneId==lead.zoneId and first.zoneId==lead.zoneId and last.zoneId==lead.zoneId
            and (lead==item or f==lead) and (f.xpValue+f.bridgeValue)>=item.xpValue*t.carryLocalFraction
            and (not localWork or f.travel<localWork.travel or
              (f.travel==localWork.travel and f.questId<localWork.questId)) then
          localWork = f
        elseif f.zoneId==site.zoneId and first.zoneId==site.zoneId and last.zoneId==site.zoneId
            and f.xpValue>=item.xpValue and q.giver_kind=="npc" then
          local cost = price(f,site)+price(site,f)
          if cost<math.huge and (not field or cost<fieldCost or (cost==fieldCost and f.questId<field.questId)) then
            field,fieldCost = f,cost
          end
        elseif land[f.zoneId]==land[site.zoneId] and last.zoneId==pos.zoneId
            and samePoint(first,last) and o.kind=="talk" and q.giver_kind=="npc"
            and (f.zoneId==site.zoneId or samePoint(last,item)) then
          local cost = price(last,item)+price(item,last)
          if cost<math.huge and (not back or cost<backCost or (cost==backCost and f.questId<back.questId)) then
            back,backCost = f,cost
          end
        end
      end
    end
  end
  -- With a level in reach the next payoff matters more. Keep a
  -- remote leaf available after the level, without skipping a chain,
  -- reducing its reward or losing its last eligible pickup window.
  local p,q = s.player,item.quest
  if lead==item and not item.dropReserve and q.is_leaf and not item.isBridge and item.bridgeValue==0
      and #(q.downstream_ids or {})==0 and (item.fieldXp or 0)==0
      and p.xp<p.xpMax and p.xp+item.xpValue+(item.fieldXp or 0)>=p.xpMax
      and q.max_useful_level and q.max_useful_level>p.level
      and FG.Eligibility.DecayXp(q.xp,q.level,p.level+1)==item.xpValue then
    local best,soonest
    for _,f in pairs(facts) do
      if f.kind=="Accept" and f.zoneId==pos.zoneId and f.travelMethod=="ground"
          and f.bridgeValue>0 and carryJob(f) and p.xp+f.xpValue>=p.xpMax
          and #f.remainingPoints==2 and f.quest.objectives[1].kind=="talk"
          and not f.quest.objectives[1].source_quest_id then
        local dest = f.remainingPoints[1]
        if dest.zoneId==pos.zoneId and not dest.dungeonId and samePoint(dest,f.remainingPoints[2])
            and price(dest,item)<=t.tacticalDetourSeconds then
          local time = f.travel+price(f,dest)+f.completion
          if time+t.carryMinGainSeconds<a+b+item.completion
              and (not best or time<soonest or (time==soonest and f.questId<best.questId)) then
            best,soonest = f,time
          end
        end
      end
    end
    if best then
      best.finishCamp,best.levelFirst = true,true
      return best
    end
  end
  if not field or not back or not localWork then return end
  -- A local lead that comes straight back to this giver leaves the
  -- offer available. Recheck it after that reward and any new travel.
  if item~=lead and price(localWork.remainingPoints[2],item)<=t.tacticalDetourSeconds then return end
  local detour = item.travel+price(item,localWork)-localWork.travel
  local gain = a+b-fieldCost-backCost-math.max(0,detour)
  local pay = item.xpValue+field.xpValue+back.xpValue+localWork.xpValue
  if (leaving and detour>t.tacticalDetourSeconds) or detour>t.carryPickupSeconds or gain<t.carryMinGainSeconds
      or p.xp+pay+(item.fieldXp or 0)+(field.fieldXp or 0)+(localWork.fieldXp or 0)
        +(item.dropReserve or 0)+(field.dropReserve or 0)+(localWork.dropReserve or 0)>=p.xpMax then return end
  local bind = s.hearthstoneLocation
  ctx.carryTrip = {questId=item.questId,field=field.questId,back=back.questId,
    flights=FG.TravelRouter.FlightSetSignature(ctx.flightPaths),
    speed=FG.TravelRouter.EffectiveGroundSpeed(s,t),
    bind=bind and {zoneId=bind.zoneId,x=bind.x,y=bind.y},
    level=s.player.level,started=s.timeSeconds,saving=math.floor(gain),
    home=item.zoneId,away=site.zoneId,returnCost=backCost,dedicated=a+b}
  item.finishCamp = true
  return item
end

local schedule = {}

-- Set aside one fact for ordering only. The real frontier, log,
-- available slots, exclusive groups and completion history stay intact.
function schedule.park(ctx,build,item)
  -- Leave the reserved slot charged. Local batching checks need to
  -- see the active jobs only, not reject a pair because of the carry.
  local facts = build.facts
  if item.logEntry then
    local active = {}
    for _,entry in ipairs(ctx.activeLog or ctx.snapshot.questLog) do
      if entry.questId~=item.questId then active[#active+1]=entry end
    end
    ctx.activeLog = active
  end
  facts[item.questId] = nil
  local sameCluster
  for i=#build.factIds,1,-1 do
    local id = build.factIds[i]
    if id==item.questId then table.remove(build.factIds,i)
    elseif facts[id].cluster==item.cluster then sameCluster=true end
  end
  if not sameCluster then
    for i,c in ipairs(build.clusterIds) do
      if c==item.cluster then table.remove(build.clusterIds,i);break end
    end
  end
end

function schedule.resumeCarry(ctx,build,previous)
  local s,t = ctx.snapshot,ctx.tuning
  local hold = previous.carryTrip
  local p,facts = s.player,build.facts
  local item,field,back = facts[hold.questId],facts[hold.field],facts[hold.back]
  local router,bind = FG and FG.TravelRouter,s.hearthstoneLocation
  if not router or not router.FlightSetSignature or not router.EffectiveGroundSpeed
      or not hold.started or not hold.dedicated or not hold.returnCost
      or (bind or hold.bind) and not (bind and hold.bind and samePoint(bind,hold.bind))
      or hold.flights~=router.FlightSetSignature(ctx.flightPaths)
      or hold.speed~=router.EffectiveGroundSpeed(s,t)
      or ctx.hasClassShortcuts or not t.carryMaxSeconds or not s.timeSeconds
      or p.level~=hold.level or s.timeSeconds<hold.started
      or s.timeSeconds-hold.started>=t.carryMaxSeconds
      or not p.xp or not p.xpMax or not p.x or not p.y or not p.zoneId
      or build.freeLogSlots<=t.questLogTightSlots or s.questLogStatus=="degraded"
      or not carryJob(item) or not carryJob(back)
      or p.xp+item.xpValue+(item.fieldXp or 0)+(item.dropReserve or 0)>=p.xpMax or #build.factIds<2 then return end
  if item.kind=="Accept" then
    -- A position-only refresh on the walk to the giver must not
    -- turn the same pickup back into a dedicated round trip.
    local step = previous.currentStep
    if step and step.questId==hold.questId and step.stepKind=="Accept"
        and carryJob(field) and previous.plannedFactsSig==snapshotMaterialFactsSig(s) then
      ctx.pendingCarry = hold
    end
    return
  end
  if not item.logEntry or (item.kind~="Collect" and item.kind~="TurnIn") then return end
  if item.kind=="Collect" then
    local prog = item.logEntry.objectives and item.logEntry.objectives[1]
    if not carryJob(field) or item.zoneId~=hold.away then return end
    if p.zoneId==hold.away or (prog and (prog.have or 0)>0)
        or item.travel<=t.protectedPickupDetourSeconds then
      -- Resume normal objective ordering during combat, retaining
      -- the return comparison until the collection is complete.
      ctx.carryTrip = hold
      return
    end
  elseif p.zoneId==hold.home or item.zoneId~=hold.home or item.travel<=t.protectedPickupDetourSeconds then
    return
  end
  if hold.resume and item.kind=="TurnIn" then
    -- Resume the exact pickup that justified the insertion, once.
    -- Fresh pins, level changes, missing offers or a different origin
    -- cancel it. Never edit the previously published horizon.
    local step,target = previous.currentStep,hold.resume
    local lead = facts[target.questId]
    if step and step.questId==hold.questId and step.stepKind=="Collect"
        and p.zoneId==hold.away and carryJob(lead) and lead.kind=="Accept"
        and samePoint(target,lead) and lead.travelMethod~="hearth"
        and lead.travel<=target.seconds+t.tacticalDetourSeconds then
      ctx.resumeTrip = lead
    end
    local updated = {}
    for k,v in pairs(hold) do if k~="resume" then updated[k]=v end end
    hold = updated
  end
  ctx.carryTrip,ctx.carried = hold,item
  schedule.park(ctx,build,item)
end

local function collectOnPass(lead,pos,ctx)
  local f,h,t = ctx.carried,ctx.carryTrip,ctx.tuning
  if f.kind~="Collect" or not carryJob(lead) or lead.zoneId==pos.zoneId
      or f.travelMethod=="hearth" or lead.travelMethod=="hearth" then return end
  local land = ctx.data.zones and ctx.data.zones.zone_continents
  if not land or not land[h.away] then return end
  if lead.zoneId~=h.away and (land[pos.zoneId]~=land[h.away] or land[lead.zoneId]~=land[h.away]) then return end
  local price = carryPrice(ctx)
  local tail = price(f,lead)
  local extra = f.travel+tail-lead.travel
  if extra+h.returnCost+t.carryMinGainSeconds<=h.dedicated
      and (lead.zoneId==h.away or extra<=h.dedicated*t.carryDetourFraction) then
    f.finishCamp = true
    if lead.kind=="Accept" then
      local updated = {}
      for k,v in pairs(h) do updated[k]=v end
      updated.resume = {questId=lead.questId,zoneId=lead.zoneId,x=lead.x,y=lead.y,seconds=tail}
      ctx.carryTrip = updated
    end
    return f
  end
end

-- Two pickups in town and a third on the way to an overlapping
-- collection site. Rebuild the remaining trip from the live facts.
-- Check the whole eligible frontier once the town pair is held.
local function collectionTrip(lead, facts, candidateSet, pos, ctx, capacity, blocked, slots, credit)
  local s,t = ctx.snapshot,ctx.tuning
  local p,log,bind = s.player,s.questLog or {},s.hearthstoneLocation
  local z = lead.zoneId
  if #log > 3 or ctx.hasClassShortcuts or not z
      or not pos or not pos.x or not pos.y or not pos.zoneId
      or (lead.kind ~= "Accept" and lead.kind ~= "Collect" and lead.kind ~= "TurnIn")
      or not p.xp or not p.xpMax or p.xp >= p.xpMax or t.horizonMaxNextSteps < 3
      or (t.tripPickupLimit or 0) < 3 or slots - (3 - #log) <= t.questLogTightSlots
      or (bind and (bind.zoneId == z or s.hearthAvailable ~= true
        or s.hearthCooldownSeconds ~= 0)) then return end

  local function stops(f)
    if f.zoneId ~= z then return end
    local q = f.quest
    local o = #(q.objectives or {}) == 1 and q.objectives[1]
    if not o or o.kind ~= "collect" or o.verb == "buy" or o.source_quest_id or not o.x or not o.y
        or (o.zone_id or q.zone_id) ~= z or q.class_id or not q.giver_npc_id
        or q.giver_npc_id ~= q.turnin_npc_id or not q.giver_x or not q.giver_y
        or q.giver_x ~= q.turnin_x or q.giver_y ~= q.turnin_y
        or (q.giver_zone_id or q.zone_id) ~= z or (q.turnin_zone_id or q.zone_id) ~= z
        or f.bridgeValue > 0 or not flightWork(f,blocked) or not capacity(f) then return end
    local r = circuitStops(f)
    if not r then return end
    if f.kind == "TurnIn" then
      if #r ~= 1 or not f.logEntry or not f.logEntry.readyToTurnIn then return end
    elseif #r ~= (f.logEntry and 2 or 3) or r[#r-1].x ~= o.x or r[#r-1].y ~= o.y
        or r[#r-1].zoneId ~= z or (not f.logEntry and not samePoint(f,r[3])) then return end
    return r
  end
  local first = stops(lead)
  if not first or (#log < 2 and not candidateSet[lead.questId]) then return end
  local jobs = {first}
  for id,f in pairs(facts) do
    if f ~= lead and (#log >= 2 or candidateSet[id]) then
      local r = stops(f)
      if r then
        if #jobs == 3 then return end
        jobs[#jobs+1] = r
      end
    end
  end
  if #jobs ~= 3 then return end
  local held,work,xp,late,items = 0,0,0,0,0
  for _,r in ipairs(jobs) do
    local f = r[1]
    if f.logEntry then held = held + 1 end
    if f.kind == "TurnIn" then
      late = math.max(late,credit(f))
      if #log < 3 or f.travel <= t.protectedPickupDetourSeconds then return end
    elseif #log < 3 then
      local o = f.quest.objectives[1]
      if o.target_npc_id then
        if not o.count or o.count <= 0 then return end
        items = items + o.count
      end
    end
    xp = xp + f.xpValue + (f.fieldXp or 0)
    work = work + f.completion
  end
  if held ~= #log or p.xp + xp >= p.xpMax then return end
  -- Collection time does not include XP for kills. Before adding
  -- work, leave room for one same-level kill per NPC drop plus
  -- available rest. Never credit this estimate to the trip.
  if items > 0 then
    if not p.level then return end
    local kills = items * (45 + 5*p.level)
    if p.xp + xp + kills + math.min(kills,p.restedXp or 0) >= p.xpMax then return end
  end
  local function yards(a,b)
    return yardsInZone(z,a.x,a.y,b.x,b.y,ctx.zoneDims,t)
  end
  local town,overlap
  for i,a in ipairs(jobs) do
    for j = i+1,3 do
      local b = jobs[j]
      local gap = yards(a[#a],b[#b])
      if not gap then return end
      if gap <= t.townBatchRadiusYards then town = true end
      if gap > t.localFieldSweepRadiusYards then
        local x,y = a[1].quest.objectives[1],b[1].quest.objectives[1]
        if (yards(x,y) or math.huge) <= t.campOverlapRadiusYards then overlap = true end
      end
    end
  end
  if not town or not overlap then return end

  -- At most four progress states per job, times three last jobs.
  -- A directed cost depends only on the previous stop and the
  -- progress vector. No hearth, spell, unknown or risky legs.
  local leg,memo,index = circuitLegs(ctx),{},{1,1,1}
  local function visit(from,last)
    local key = ((index[1]*4+index[2])*4+index[3])*4+last
    if memo[key] then return memo[key] end
    local best = math.huge
    local done = true
    for j = 1,3 do
      local k = index[j]
      local dest = jobs[j][k]
      if dest then
        done = false
        index[j] = k+1
        best = math.min(best,leg(from,dest)+visit(dest,j))
        index[j] = k
      end
    end
    if done then best = 0 end
    memo[key] = best
    return best
  end
  local best,cost,original = nil,math.huge
  for j,r in ipairs(jobs) do
    local f = r[1]
    index[j] = 2
    local price = leg(pos,f)+visit(f,j)
    index[j] = 1
    if f == lead then original = price end
    if price < cost or (best and price == cost and f.questId < best.questId) then
      best,cost = f,price
    end
  end
  if not best or original == math.huge then return end
  if #log == 0 then
    for _,r in ipairs(jobs) do
      local f = r[1]
      local solo = leg(pos,f)+leg(f,r[2])+leg(r[2],r[3])+f.completion
      if solo == math.huge or xp*solo < (f.xpValue+(f.fieldXp or 0))*(cost+work) then return end
    end
  end
  -- A new pickup must also pay for itself against skipping it.
  -- A completed index excludes that job from the same search.
  for j,r in ipairs(jobs) do
    local f = r[1]
    if not f.logEntry then
      index[j] = #r+1
      local pair = visit(pos,0)+work-f.completion
      index[j] = 1
      if pair == math.huge or xp*pair < (xp-f.xpValue-(f.fieldXp or 0))*(cost+work) then return end
    end
  end
  if best ~= lead then
    local gain = original-cost-late
    if gain < t.turnInReturnSweepMinSavingsSeconds then return end
    circuitChoice(best,lead,gain)
  end
  best.finishCamp = true
  return best
end

-- A ready flight out can immediately bring the player back to the
-- same camp. Check a local delivery with an independent field job
-- at its recipient, then price the flight on the remaining circuit.
local function flightFromCamp(lead,facts,pos,ctx,capacity,blocked,slots,credit)
  local s,t = ctx.snapshot,ctx.tuning
  local p,log,bind = s.player,s.questLog or {},s.hearthstoneLocation
  if #log < 1 or #log > 2 or ctx.hasClassShortcuts or not pos or not pos.zoneId
      or not pos.x or not pos.y or not p.level or not p.xp or not p.xpMax
      or t.horizonMaxNextSteps < 4 or (t.tripPickupLimit or 0) < 2
      or slots - (2-#log) <= t.questLogTightSlots
      or (bind and (bind.zoneId == pos.zoneId or not s.hearthAvailable
        or s.hearthCooldownSeconds ~= 0)) then return end
  local remote,held
  for _,entry in ipairs(log) do
    local f = facts[entry.questId]
    if not f or not f.logEntry or entry.isFailed then return end
    if f.kind == "TurnIn" and f.zoneId ~= pos.zoneId then
      if remote or not entry.readyToTurnIn or f.travelMethod ~= "flight" then return end
      remote = f
    else
      held = f
    end
  end
  if not remote or remote.bridgeValue > 0 or not flightWork(remote,blocked)
      or remote.travel <= t.protectedPickupDetourSeconds
      or remote.quest.class_id or (bind and bind.zoneId == remote.zoneId)
      or (lead ~= remote and lead.zoneId ~= pos.zoneId) then return end
  local q = remote.quest
  local o = #(q.objectives or {}) == 1 and q.objectives[1]
  if not o or o.kind ~= "kill" or (o.zone_id or q.zone_id) ~= pos.zoneId
      or not q.giver_npc_id or q.giver_npc_id ~= q.turnin_npc_id
      or (q.giver_zone_id or q.zone_id) ~= remote.zoneId then return end

  local function localJob(f)
    return f.zoneId == pos.zoneId and flightWork(f,blocked) and capacity(f)
      and not f.quest.class_id and (f.quest.turnin_zone_id or f.quest.zone_id) == pos.zoneId
  end
  local function nearby(a,b)
    local d = yardsInZone(pos.zoneId,a.x,a.y,b.x,b.y,ctx.zoneDims,t)
    return d and d <= t.turnInBlockRadiusYards
  end
  -- When the field work finishes, a short local payment may
  -- otherwise send us back to camp before the flight. Require
  -- an independent local follow-up to justify returning there.
  if held and held.kind == "TurnIn" then
    if (lead ~= held and lead ~= remote) or not held.logEntry.readyToTurnIn
        or not localJob(held) or held.bridgeValue > 0 or held.travel <= t.tacticalDetourSeconds
        or p.xp+held.xpValue+remote.xpValue >= p.xpMax then return end
    local nextJob
    for _,f in pairs(facts) do
      if f.kind == "Accept" and f.bridgeValue > 0 and f.quest.giver_kind == "npc"
          and localJob(f) and nearby(held,f) and #f.remainingPoints == 2
          and samePoint(f.remainingPoints[1],f.remainingPoints[2])
          and f.remainingPoints[1].zoneId == pos.zoneId
          and not f.remainingPoints[1].dungeonId and not f.remainingPoints[2].dungeonId then
        if nextJob then return end
        nextJob = f
      end
    end
    if not nextJob then return end
    local leg = circuitLegs(ctx)
    local home = leg(pos,held)+leg(held,remote)+leg(remote,nextJob)
    local away = leg(pos,remote)+leg(remote,held)+leg(held,nextJob)
    if math.max(home,away) == math.huge then return end
    local gain = home-away-credit(held)
    if gain >= t.turnInReturnSweepMinSavingsSeconds then
      return circuitChoice(remote,held,gain)
    end
    return
  end
  -- Limit this to a single independent round trip with confirmed
  -- kill sites. Reserve XP for kills before starting a new job.
  local field,camp,reserve
  for _,f in pairs(facts) do
    local job = f.quest
    if f.zoneId == pos.zoneId and (f.kind == "Accept" or f.kind == "Kill")
        and job.giver_npc_id and job.giver_npc_id == job.turnin_npc_id
        and job.giver_x and job.giver_y and job.turnin_x == job.giver_x
        and job.turnin_y == job.giver_y and (job.giver_zone_id or job.zone_id) == pos.zoneId
        and job.giver_kind == "npc" and f.bridgeValue == 0 and #(job.objectives or {}) >= 2
        and #job.objectives <= t.horizonMaxNextSteps and localJob(f)
        and f.xpValue >= remote.xpValue and (not held or held.kind ~= "Kill" or f == held) then
      local kills,valid = 0,true
      for _,site in ipairs(job.objectives) do
        if site.kind ~= "kill" or not site.count or site.count <= 0 or site.source_quest_id
            or (site.zone_id or job.zone_id) ~= pos.zoneId or not site.x or not site.y then
          valid = false
          break
        end
        kills = kills+site.count
      end
      if valid then
        if field then return end
        field = f
        camp = {zoneId=pos.zoneId,x=job.giver_x,y=job.giver_y}
        reserve = f.fieldXp or 0
        if not f.logEntry then
          local earned = kills*(45+5*p.level)
          reserve = math.max(reserve,earned+math.min(earned,p.restedXp or 0))
        end
      end
    end
  end
  if not field then return end
  local total = p.xp+remote.xpValue+field.xpValue+reserve
  if total >= p.xpMax then return end
  local leg = circuitLegs(ctx)
  local margin = t.turnInReturnSweepMinSavingsSeconds
  local function choose(f,before,after)
    if math.max(before,after)==math.huge then return end
    local gain = before-after-credit(remote)
    if gain < margin then return end
    f.finishCamp = true
    return circuitChoice(f,remote,gain)
  end
  local start = field
  if held and held ~= field then
    if lead ~= held or held.kind ~= "Interact" or not localJob(held)
        or total+held.xpValue >= p.xpMax or held.bridgeValue <= 0
        or #held.remainingPoints ~= 1 or not samePoint(held,held.remainingPoints[1])
        or not nearby(held,camp) or held.travel > t.tacticalDetourSeconds then return end
    if leg(held,camp) == math.huge then return end
    start = held
  end
  if not held and lead == remote and not nearby(pos,camp) then
    local message
    for _,f in pairs(facts) do
      local job = f.quest
      local obj = #(job.objectives or {})==1 and job.objectives[1]
      if f.kind == "Accept" and f.zoneId == pos.zoneId and job.giver_kind == "object"
          and job.turnin_npc_id and f.bridgeValue > 0 and f.travelMethod == "ground"
          and obj and obj.kind == "talk" and not obj.source_quest_id and localJob(f)
          and #f.remainingPoints == 2 and samePoint(f.remainingPoints[1],f.remainingPoints[2])
          and not f.remainingPoints[1].dungeonId and not f.remainingPoints[2].dungeonId
          and f.remainingPoints[2].zoneId == pos.zoneId and nearby(f.remainingPoints[2],camp)
          and total+f.xpValue < p.xpMax then
        if message then return end
        message = f
      end
    end
    if not message then return end
    local dest = message.remainingPoints[2]
    local time = leg(pos,message)+leg(message,dest)+message.completion
    if time == math.huge or (message.xpValue+message.bridgeValue)*(remote.travel+remote.completion)
        <= remote.xpValue*time then return end
    return choose(message,leg(pos,remote)+leg(remote,message)+leg(dest,camp),
      leg(pos,message)+leg(dest,remote)+leg(remote,camp))
  end
  if (lead ~= start and lead ~= remote) or (not held and not nearby(pos,camp)) then return end
  local points = field.remainingPoints
  if #points < 1 or not samePoint(points[#points],camp) then return end
  local last = field
  for i=1,#points-1 do
    local site = points[i]
    if not site.x or not site.y or site.zoneId ~= pos.zoneId or site.dungeonId
        or leg(last,site)==math.huge then return end
    last = site
  end
  -- Inserting the hand-in before the next action or at the
  -- last field site differs only in the two displaced legs.
  return choose(start,leg(pos,remote)+leg(remote,start)+leg(last,camp),
    leg(pos,start)+leg(last,remote)+leg(remote,camp))
end

-- Collect confirmed profession referrals before the first long
-- flight. Keep the current delivery order available and give
-- the separate trip a free return to the extra giver.
local function professionFlight(lead,facts,candidates,pos,ctx,capacity,blocked,slots)
  local s,t = ctx.snapshot,ctx.tuning
  local p,log = s.player,s.questLog or {}
  if not lead.logEntry or lead.kind ~= "Interact" or not lead.quest.required_skill
      or lead.travelMethod ~= "flight" or ctx.hasClassShortcuts or not lead.quest.cluster_id
      or not pos or not pos.x or not pos.y or not pos.zoneId or lead.zoneId == pos.zoneId
      or #log < 1 or #log > 2 or slots-1 <= t.questLogTightSlots or t.horizonMaxNextSteps < 3
      or (t.tripPickupLimit or 0) < 2 or not p.xp or not p.xpMax then return end
  local continents = ctx.data.zones and ctx.data.zones.zone_continents
  local away = continents and continents[lead.zoneId]
  if not away or not continents[pos.zoneId] or continents[pos.zoneId] == away then return end
  local function destination(f)
    local q = f.quest
    local o = #(q.objectives or {}) == 1 and q.objectives[1]
    local skill = q.required_skill
    local rank = skill and (s.professions or {})[skill.skill_id]
    if not rank or not skill.value or rank < skill.value or q.class_id or q.giver_kind ~= "npc"
        or not q.giver_npc_id or not q.turnin_npc_id or (q.giver_zone_id or q.zone_id) ~= pos.zoneId
        or q.cluster_id ~= lead.quest.cluster_id or f.bridgeValue > 0 or not flightWork(f,blocked)
        or not o or o.kind ~= "talk" or o.source_quest_id or not o.x or not o.y
        or o.x ~= q.turnin_x or o.y ~= q.turnin_y or (o.zone_id or q.zone_id) ~= (q.turnin_zone_id or q.zone_id)
        or continents[o.zone_id or q.zone_id] ~= away or #f.remainingPoints ~= (f.logEntry and 1 or 2) then return end
    local dest = f.remainingPoints[1]
    if dest.x ~= o.x or dest.y ~= o.y or dest.zoneId ~= (o.zone_id or q.zone_id)
        or (f.logEntry and not samePoint(dest,f)) then return end
    for _,point in ipairs(f.remainingPoints) do
      if point.dungeonId or not samePoint(point,dest) then return end
    end
    return dest
  end
  local rewards,work,other = 0,0
  for _,entry in ipairs(log) do
    local f = facts[entry.questId]
    if not f or not f.logEntry or f.kind ~= "Interact" or not destination(f) then return end
    if f ~= lead then other = f end
    rewards,work = rewards+f.xpValue,work+f.completion
  end
  if p.xp+rewards >= p.xpMax then return end
  local leg = circuitLegs(ctx)
  local bind = s.hearthstoneLocation
  local invalid
  local function price(from,to)
    if samePoint(from,to) then return 0 end
    local cost = leg(from,to)
    if cost == math.huge then invalid = true end
    -- The stone may cool while travelling. Decline if a future
    -- cast can undercut this leg, even if it is unavailable now.
    if bind then
      if not bind.zoneId or not bind.x or not bind.y then invalid = true return math.huge end
      local tail,_,fx,risk = legSeconds(bind,to,nil,ctx,true)
      if not tail or fx or (risk or 0)>0 or t.hearthCastSeconds+tail < cost then invalid = true return math.huge end
    end
    return cost
  end
  local function score(f,dest)
    invalid = false
    local approach = leg(pos,f)
    if approach > t.tacticalDetourSeconds then return end
    local before,after = price(pos,lead),price(f,lead)
    if math.max(before,after) == math.huge or approach+after-before > t.softDetourSeconds then return end
    local drop = price(f,dest)
    local separate,combined = math.huge,math.huge
    local worst = 0
    -- Evaluate every payment order. Compare through the same
    -- endpoint even if the combined trip finishes elsewhere.
    local function pay(a,b,c)
      local cost = approach + price(f,a) + price(a,b)
      if c then cost = cost + price(b,c) end
      combined = math.min(combined,cost)
      local last = c or b
      local finish = price(last,dest)
      if other then
        finish = math.max(finish,price(last,lead),price(last,other))
      end
      worst = math.max(worst,cost+finish)
    end
    local function order(a,b)
      local prefix = price(pos,a)
      if b then
        -- With two held jobs, allow a free return after either.
        separate = math.min(separate,prefix+price(f,b)+price(b,dest),
          prefix+drop+price(dest,b),prefix+price(a,b)+drop)
        pay(a,b,dest)
        pay(a,dest,b)
        pay(dest,a,b)
      else
        separate = prefix+drop
        pay(a,dest)
        pay(dest,a)
      end
    end
    if invalid or drop == math.huge then return end
    order(lead,other)
    if other then order(other,lead) end
    if invalid then return end
    local single = before+lead.completion
    local trip = combined+work+f.completion
    if (rewards+f.xpValue)*single <= lead.xpValue*trip then return end
    local gain = separate-worst
    if gain >= t.turnInReturnSweepMinSavingsSeconds then return gain end
  end
  local best,saved,n = nil,nil,0
  for _,id in ipairs(candidates) do
    local f = facts[id]
    if f.kind == "Accept" and not f.logEntry and f.zoneId == pos.zoneId and f.travelMethod == "ground"
        and f.travel and f.travel <= t.tacticalDetourSeconds and capacity(f) then
      local dest = destination(f)
      if dest and p.xp+rewards+f.xpValue < p.xpMax then
        n = n+1
        if n > t.tripPickupLimit then return end
        local gain = score(f,dest)
        if gain and (not best or f.travel < best.travel or (f.travel == best.travel and id < best.questId)) then
          best,saved = f,gain
        end
      end
    end
  end
  if best then best.finishCamp = true end
  return circuitChoice(best,lead,saved)
end

-- A short stop at one giver can combine two jobs in the same field
-- before a remote hand-in. Compare through the last payment in
-- either order. Reconstruct the trip from the live log at each stop.
local function fieldPair(lead, facts, pos, ctx, capacity, blocked, slots, credit, bridges)
  if lead.kind ~= "TurnIn" or not lead.logEntry or not lead.logEntry.readyToTurnIn
      or not pos or not pos.zoneId or not pos.x or not pos.y or ctx.hasClassShortcuts then return end
  local s,t = ctx.snapshot,ctx.tuning
  local p,log,bind = s.player,s.questLog or {},s.hearthstoneLocation
  if #log < 1 or #log > 3 or not p.xp or not p.xpMax or p.xp >= p.xpMax
      or (t.tripPickupLimit or 0) < 2 or t.horizonMaxNextSteps < 4 or slots - (3 - #log) <= t.questLogTightSlots
      or (bind and (s.hearthAvailable ~= true or s.hearthCooldownSeconds ~= 0)) then return end
  local remote
  for _,entry in ipairs(log) do
    local f = facts[entry.questId]
    if not f or not f.logEntry then return end
    if f.kind == "TurnIn" and f.travelMethod == "flight" and f.zoneId ~= pos.zoneId
        and f.bridgeValue > 0 and f.logEntry.readyToTurnIn then
      if remote then return end
      remote = f
    end
  end
  if not flightWork(remote,blocked) or not remote.quest.turnin_npc_id
      or remote.quest.class_id or remote.travel <= t.protectedPickupDetourSeconds
      or (lead ~= remote and #log ~= 3) then return end

  local function job(f)
    local q = f.quest
    local o = q.objectives or {}
    if (#o ~= 1 and #o ~= 2) or q.giver_kind ~= "npc" or not q.giver_npc_id
        or q.giver_npc_id ~= q.turnin_npc_id or not q.giver_x or not q.giver_y
        or q.giver_x ~= q.turnin_x or q.giver_y ~= q.turnin_y
        or (q.giver_zone_id or q.zone_id) ~= (q.turnin_zone_id or q.zone_id)
        or q.class_id or f.bridgeValue > 0 or not flightWork(f,blocked) then return end
    local home = {zoneId=q.giver_zone_id or q.zone_id,x=q.giver_x,y=q.giver_y}
    local field = o[1].zone_id or q.zone_id
    if not field or not home.zoneId or field == home.zoneId or field == remote.zoneId
        or home.zoneId == remote.zoneId or (bind and (bind.zoneId == field
          or bind.zoneId == home.zoneId or bind.zoneId == remote.zoneId)) then return end
    local sites = {}
    for i,a in ipairs(o) do
      if (a.zone_id or q.zone_id) ~= field or not a.x or not a.y or a.source_quest_id
          or (a.kind ~= "kill" and a.kind ~= "collect") then return end
      sites[i] = {zoneId=field,x=a.x,y=a.y}
    end
    local tail = f.remainingPoints
    if f.logEntry then
      if f.kind == "TurnIn" then
        if not f.logEntry.readyToTurnIn or not samePoint(f,home) then return end
      elseif not f.isField or not sites[f.objectiveIndex]
          or not samePoint(f,sites[f.objectiveIndex]) or #tail ~= #o-f.objectiveIndex+1
          or not samePoint(tail[#tail],home) then return end
      if f.kind ~= "TurnIn" then
        for i = f.objectiveIndex + 1,#o do
          if not samePoint(sites[i],tail[i - f.objectiveIndex]) then return end
        end
      end
      for i,a in ipairs(o) do
        local done = f.kind == "TurnIn" or i < f.objectiveIndex
        if done ~= objectiveComplete(f.logEntry,a,i) then return end
      end
    else
      if f.kind ~= "Accept" or not capacity(f) or not samePoint(f,home)
          or #tail ~= #o+1 or not samePoint(tail[#tail],home) then return end
      for i,a in ipairs(sites) do if not samePoint(a,tail[i]) then return end end
    end
    return home,sites
  end

  -- No speculative choice among competing camps. At most one
  -- single-site job and one two-site job at the same NPC.
  local single,pair,home,mid,a,b
  for _,f in pairs(facts) do
    if f ~= remote and (f.logEntry or (#log < 3 and f.kind == "Accept"
        and f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.travel < remote.travel)) then
      local h,sites = job(f)
      if h then
        if home and (not samePoint(h,home) or f.quest.giver_npc_id ~= (single or pair).quest.giver_npc_id) then return end
        home = h
        if #sites == 1 then
          if single then return end
          single,mid = f,sites[1]
        else
          if pair then return end
          pair,a,b = f,sites[1],sites[2]
        end
      elseif f.logEntry then return end
    end
  end
  if not single or not pair or a.zoneId ~= mid.zoneId then return end
  local leg,margin = circuitLegs(ctx),t.turnInReturnSweepMinSavingsSeconds
  -- Once in the field, finish the insertion only if it still
  -- beats leaving now. The nearer job can already be payable.
  if pos.zoneId == a.zoneId and #log == 3 and pair.objectiveIndex == 2 then
    local first = single.kind == "TurnIn" and pair or single
    local finish = leg(b,home)
    local via = leg(pos,b)
    if first == single then
      via = leg(pos,mid) + leg(mid,b)
      if via > leg(pos,b) + t.protectedPickupDetourSeconds then return end
    end
    local split = leg(pos,lead) + leg(lead,b) + finish
    local joint = via + finish
    if lead == remote then joint = joint + leg(home,remote) end
    if split < math.huge and joint + first.completion + credit(lead) + margin < split then
      first.fieldPairNext = (first == single and pair or single).questId
      return circuitChoice(first,lead,split-joint)
    end
    return
  end
  if lead ~= remote or home.zoneId ~= pos.zoneId or single.kind == "TurnIn"
      or (pair.logEntry and pair.objectiveIndex ~= 1) or credit(remote) > 0 then return end

  -- The two payments must buy the next level together with the
  -- remote reward and its immediate, co-located follow-up. Neither
  -- field job alone may suffice. No movement after a projected level.
  local need = p.xpMax - p.xp
  local x,y = single.xpValue + (single.fieldXp or 0),pair.xpValue + (pair.fieldXp or 0)
  local due = remote.xpValue + x + y
  if due >= need then return end
  local bridge = bridges[remote.questId]
  local child = bridge and bridge.targets and #bridge.targets == 1 and bridge.targets[1]
  if not child or child.hop ~= 1 or facts[child.questId] then return end
  local q = ctx.quests[child.questId]
  local o = q and #(q.objectives or {}) == 1 and q.objectives[1]
  local band = t.maxBandLevel or ((ctx.data.manifest or {}).band == "1-60" and 60 or 10)
  if not o or q.excluded_by_hint or q.in_band == false or (q.level or q.quest_level or 1) > band
      or o.kind ~= "talk" or o.source_quest_id or q.prev_quest_id ~= remote.questId
      or q.giver_kind ~= "npc" or q.giver_npc_id ~= remote.quest.turnin_npc_id
      or q.turnin_npc_id ~= q.giver_npc_id or q.class_id or q.dungeon_id or q.exclusive_group_id
      or not q.xp_known or not q.xp or q.giver_x ~= remote.x or q.giver_y ~= remote.y
      or (q.giver_zone_id or q.zone_id) ~= remote.zoneId or (o.zone_id or q.zone_id) ~= remote.zoneId
      or (q.turnin_zone_id or q.zone_id) ~= remote.zoneId or o.x ~= remote.x or o.y ~= remote.y
      or q.turnin_x ~= remote.x or q.turnin_y ~= remote.y
      or (q.quest_level or q.level or 1) > p.level + combatWindowFor(p.level,false,t) then return end
  local eligibility = getEligibility()
  if not eligibility or not eligibility.CanPickUpAfter then return end
  local total = due + eligibility.DecayXp(q.xp,q.level or q.quest_level or 1,p.level)
  if total < need or total - math.min(x,y) >= need
      or not eligibility.CanPickUpAfter(s,ctx.data,t,remote.questId,child.questId) then return end

  local pickup = not single.logEntry and single or (not pair.logEntry and pair)
  local start = pickup and home or pos
  local through = leg(a,mid) + leg(mid,b)
  if through > leg(a,b) + t.protectedPickupDetourSeconds then return end
  local function loop(from)
    return math.min(leg(from,a) + through + leg(b,home),
      leg(from,mid) + leg(mid,a) + leg(a,b) + leg(b,home),
      leg(from,a) + leg(a,b) + leg(b,mid) + leg(mid,home))
  end
  -- The inserted site must fit the chosen order. Charge every
  -- crossing, even if the alternative ends at the nearer NPC.
  local work = leg(start,a) + through + leg(b,home)
  local separate = leg(home,mid) + leg(mid,home) + leg(home,a) + leg(a,b) + leg(b,home)
  local first = leg(pos,remote) + (pickup and leg(remote,home) + loop(home) or loop(remote))
  local joint = leg(pos,start) + work + leg(home,remote)
  if math.max(first,joint,separate) == math.huge or work > loop(start)
      or leg(pos,start) + leg(start,remote) > leg(pos,remote) + (t.softDetourSeconds or 0)
      or separate - loop(home) < single.completion + pair.completion + margin
      or first - joint < margin then return end
  -- Only preview work already actionable in this snapshot. After
  -- the last pickup the next objective needs a fresh log read.
  local chosen = pickup or pair
  if not pickup then
    chosen.fieldPairNext = single.questId
  elseif not single.logEntry and not pair.logEntry then
    chosen.fieldPairNext = pair.questId
  else
    chosen.fieldPairNext = false
  end
  return circuitChoice(chosen,remote,first-joint)
end

local function flightRecipient(remote,pos,ctx,blocked)
  local s,t = ctx.snapshot,ctx.tuning
  if not flightWork(remote,blocked) or not remote.logEntry or not remote.isField or remote.zoneId == pos.zoneId
      or (remote.kind ~= "Collect" and remote.kind ~= "Kill")
      or remote.travelMethod ~= "flight" or remote.travel <= t.protectedPickupDetourSeconds
      or #remote.remainingPoints ~= 1 then return end
  local finish = remote.remainingPoints[1]
  local q = remote.quest
  local target = (q.objectives or {})[remote.objectiveIndex]
  if not target or target.source_quest_id or (target.zone_id or q.zone_id) ~= remote.zoneId
      or target.x ~= remote.x or target.y ~= remote.y then return end
  for i,o in ipairs(q.objectives) do
    if i ~= remote.objectiveIndex and not objectiveComplete(remote.logEntry,o,i) then return end
  end
  if not finish.x or not finish.y or finish.dungeonId or not q.turnin_npc_id
      or finish.zoneId == pos.zoneId or finish.zoneId ~= (q.turnin_zone_id or q.zone_id)
      or finish.x ~= q.turnin_x or finish.y ~= q.turnin_y then return end
  local bind = s.hearthstoneLocation
  if bind and (bind.zoneId == pos.zoneId or bind.zoneId == remote.zoneId or bind.zoneId == finish.zoneId) then return end
  return finish
end

-- A collection paid back at its giver can open a delivery there.
-- Another collection offered across the map can share this return
-- when its field lies in the delivery zone. Compare complete trips
-- ending at that second giver. Rebuild the proof on each decision.
local function returnPickup(lead, facts, pos, ctx, capacity, blocked, slots, bridges)
  if not lead.logEntry or (lead.kind ~= "Collect" and lead.kind ~= "TurnIn")
      or (lead.travelMethod ~= "flight" and lead.travelMethod ~= "ground") then return end
  local s,t = ctx.snapshot,ctx.tuning
  local log,p,bind = s.questLog or {},s.player,s.hearthstoneLocation
  -- The cost comparison has one travel state. A stone coming
  -- off cooldown between stops can invalidate the shared trip.
  if bind and (s.hearthAvailable ~= true or s.hearthCooldownSeconds ~= 0) then return end
  local ready = lead.kind == "TurnIn"
  local localField = lead.kind == "Collect" and lead.travelMethod == "ground"
  if #log ~= (ready and 2 or 1) or not p.xp or not p.xpMax or p.xp >= p.xpMax
      or not pos or not pos.x or not pos.y or not pos.zoneId or ctx.hasClassShortcuts
      or t.horizonMaxNextSteps < 4 or slots - 1 <= t.questLogTightSlots
      or (bind and bind.zoneId == pos.zoneId) or not flightWork(lead,blocked)
      or (not localField and (lead.protectedWork or lead.bridgeValue <= 0))
      or (localField and (lead.zoneId ~= pos.zoneId or lead.bridgeValue > 0)) then return end

  local function camp(q)
    if not q or q.giver_kind ~= "npc" or not q.giver_npc_id or not q.giver_x or not q.giver_y
        or q.giver_npc_id ~= q.turnin_npc_id or q.giver_x ~= q.turnin_x or q.giver_y ~= q.turnin_y
        or (q.giver_zone_id or q.zone_id) ~= (q.turnin_zone_id or q.zone_id) then return end
    return {zoneId=q.giver_zone_id or q.zone_id,x=q.giver_x,y=q.giver_y}
  end
  local function collection(f)
    local q = f.quest
    local home = camp(q)
    local o = #(q.objectives or {}) == 1 and q.objectives[1]
    if not home or not home.zoneId or (bind and bind.zoneId == home.zoneId)
        or not o or o.kind ~= "collect" or o.source_quest_id or not o.x or not o.y
        or not (o.zone_id or q.zone_id) or (o.zone_id or q.zone_id) == home.zoneId
        or (bind and bind.zoneId == (o.zone_id or q.zone_id)) then return end
    local site = {zoneId=o.zone_id or q.zone_id,x=o.x,y=o.y}
    local r = circuitStops(f)
    if not r or not samePoint(home,r[#r]) then return end
    if f.kind == "TurnIn" then
      if not f.logEntry.readyToTurnIn or #r ~= 1 then return end
    elseif #r ~= (f.logEntry and 2 or 3) or not samePoint(site,r[#r-1])
        or (not f.logEntry and not samePoint(f,home)) then return end
    return home,site
  end
  local function delivery(q,source,home)
    local a = ctx.quests[source]
    local o = q and #(q.objectives or {}) == 1 and q.objectives[1]
    if not a or not o or o.kind ~= "talk" or o.source_quest_id or not q.turnin_npc_id
        or q.prev_quest_id ~= source or q.giver_kind ~= "npc" or q.giver_npc_id ~= a.turnin_npc_id
        or q.giver_x ~= home.x or q.giver_y ~= home.y or (q.giver_zone_id or q.zone_id) ~= home.zoneId
        or (q.turnin_zone_id or q.zone_id) ~= home.zoneId or (o.zone_id or q.zone_id) ~= home.zoneId
        or not o.x or not o.y or o.x ~= q.turnin_x or o.y ~= q.turnin_y
        or q.exclusive_group_id or q.dungeon_id or q.class_id or not q.xp_known or not q.xp then return end
    return {zoneId=home.zoneId,x=o.x,y=o.y}
  end
  local home,field = collection(lead)
  if not home then return end
  local margin,limit = t.turnInReturnSweepMinSavingsSeconds,t.protectedPickupDetourSeconds
  local need = p.xpMax - p.xp
  local reward = lead.xpValue + (lead.fieldXp or 0)
  local leg = circuitLegs(ctx)
  -- Field XP can put the player near a level after departure.
  -- Continue only if the next level preserves movement speed and
  -- the collection reward. Never project beyond a single level.
  local function afterLevel(f,earned)
    local router,eligible = getTravelRouter(),getEligibility()
    if not p.level or p.level >= 59 or earned - need >= p.xpMax
        or not router or not router.EffectiveGroundSpeed or not eligible then return end
    local nextState = copySet(s)
    nextState.player = copySet(p)
    local player = nextState.player
    player.level,player.xp,player.xpMax = p.level + 1,earned - need,nil
    local q = f.quest
    if eligible.DecayXp(q.xp,q.level or q.quest_level or 1,player.level) == f.xpValue
        and router.EffectiveGroundSpeed(s,t) == router.EffectiveGroundSpeed(nextState,t) then
      return nextState
    end
  end
  -- Use the same comparison before and after the delivery opens.
  -- Include the trip back to the giver if the field goes first.
  local function deliveryGain(from,giver,drop,site,port,work,xp,fieldCost,fieldXP)
    local approach = leg(from,giver)
    local direct = leg(from,site) + leg(site,port)
    if approach > limit or approach + leg(giver,site) - leg(from,site) > limit then return end
    local early = approach + leg(giver,drop) + leg(drop,site) + leg(site,port)
    local later = leg(from,site) + leg(site,giver) + leg(giver,drop) + leg(drop,port)
    if math.max(early,later,direct) < math.huge and later - early >= margin + work
        and xp * (direct + fieldCost) > fieldXP * (approach + leg(giver,drop) + work) then
      return later - early
    end
  end
  if localField then
    -- After payment only use a real, currently offered follow-up.
    -- Allow at most the protected pickup detour to reach its giver.
    local job,drop
    for _,f in pairs(facts) do
      local prev = f.quest.prev_quest_id
      if prev and f.kind == "Accept" and not f.logEntry and f.zoneId == pos.zoneId
          and f.travelMethod == "ground" and f.travel and f.travel <= limit
          and f.bridgeValue == 0 and capacity(f) and flightWork(f,blocked)
          and cachedNumberKeys(s.completedQuests)[prev] then
        local dest = delivery(f.quest,prev,f)
        local start = camp(ctx.quests[prev])
        local parent = ctx.quests[prev]
        local obj = parent and #(parent.objectives or {}) == 1 and parent.objectives[1]
        if dest and start and samePoint(start,f) and #f.remainingPoints == 2
            and obj and obj.kind == "collect" and (obj.zone_id or parent.zone_id) ~= pos.zoneId
            and samePoint(dest,f.remainingPoints[1]) and samePoint(dest,f.remainingPoints[2]) then
          if job then return end
          job,drop = f,dest
        end
      end
    end
    if not job or (job.xpValue >= need and not afterLevel(lead,job.xpValue)) then return end
    local saving = deliveryGain(pos,job,drop,field,home,job.completion,job.xpValue,
      lead.completion,reward)
    if saving then return circuitChoice(job,lead,saving) end
    return
  end

  local b = bridges[lead.questId]
  local target = b and b.targets and #b.targets == 1 and b.targets[1]
  if not target or target.hop ~= 1 or target.xp <= 0 or facts[target.questId] then return end
  local q = ctx.quests[target.questId]
  local drop = delivery(q,lead.questId,home)
  if not drop or (ready and pos.zoneId ~= field.zoneId) then return end
  local eligibility = getEligibility()
  if not eligibility or not eligibility.CanPickUpAfter then return end
  local deliveryXP = eligibility.DecayXp(q.xp,q.level or q.quest_level or 1,p.level)
  local due = reward + deliveryXP
  if due >= need and pos.zoneId == home.zoneId then return end
  local pick,port,site
  for _,f in pairs(facts) do
    if f ~= lead and f.bridgeValue == 0 and not f.protectedWork and ((ready and f.kind == "Collect" and f.logEntry)
        or (not ready and f.kind == "Accept" and not f.logEntry and f.travel and f.travel < lead.travel
          and f.zoneId ~= pos.zoneId and capacity(f))) and flightWork(f,blocked) then
      local dest,work = collection(f)
      if dest and work.zoneId == home.zoneId and dest.zoneId ~= field.zoneId then
        if pick then return end
        pick,port,site = f,dest,work
      end
    end
  end
  if not pick or not eligibility.CanPickUpAfter(s,ctx.data,t,lead.questId,target.questId) then return end
  if due >= need then
    local later = afterLevel(pick,due)
    if not later then return end
    if reward >= need then
      later.player.xp = reward - need
      if eligibility.DecayXp(q.xp,q.level or q.quest_level or 1,p.level + 1) ~= deliveryXP
          or not eligibility.CanPickUpAfter(later,ctx.data,t,lead.questId,target.questId) then return end
    end
  end
  -- Paying before the field is valuable only with this delivery.
  -- Compare both ways through the field from the actual collection.
  local function close(from)
    local early = leg(from,home) + leg(home,drop) + leg(drop,site) + leg(site,port)
    local later = leg(from,site) + leg(site,home) + leg(home,drop) + leg(drop,port)
    if math.max(early,later) < math.huge and later - early >= margin then return later - early end
  end
  local gain = close(ready and pos or field)
  if not gain then return end
  local samples = t.soloObservations
  if samples and (p.class ~= samples.class or p.race ~= samples.race) then samples = nil end
  local deliver = remainingObjectiveSeconds(q,nil,t,1,samples,target.questId,p.level)
    + (q.turnin_seconds or t.turninSeconds)
  local function pickup(from)
    local direct = leg(from,field) + leg(field,home)
    local approach = leg(from,port)
    local extra = math.max(0,approach + leg(port,field) - leg(from,field))
    local separate = direct + leg(home,drop)
    local later = separate + leg(drop,port) + leg(port,site) + leg(site,port)
    local joint = approach + leg(port,field) + leg(field,home) + leg(home,drop)
      + leg(drop,site) + leg(site,port)
    if math.max(later,joint) == math.huge or approach >= leg(from,field)
        or leg(port,field) >= leg(from,field) or later - joint < margin + extra + pick.completion
        or (pick.xpValue + (pick.fieldXp or 0)) * (direct + lead.completion)
          <= (reward + lead.bridgeValue) * (math.max(0,joint - separate) + pick.completion) then return end
    return later - joint,joint
  end
  -- Check that a real follow-up is worthwhile at its giver, before
  -- relying on the stop to justify either of the two flight choices.
  if not deliveryGain(home,home,drop,site,port,deliver,deliveryXP,
      pick.completion,pick.xpValue + (pick.fieldXp or 0)) then return end
  if ready then return circuitChoice(lead,pick,gain) end
  if pos.zoneId ~= home.zoneId then
    local saving = pickup(pos)
    if saving then return circuitChoice(pick,lead,saving) end
    return
  end

  -- At the first giver, a third camp can fit before both jobs.
  -- Work inside this camp costs the same in both orders. Its own
  -- reward has to justify the visit without any downstream credit.
  if leg(pos,home) > limit then return end
  local approach = leg(pos,port)
  local stop
  for _,f in pairs(facts) do
    if f.kind == "Accept" and not f.logEntry and f.travelMethod == "flight" and f.travel
        and f.zoneId ~= home.zoneId and f.zoneId ~= field.zoneId and f.zoneId ~= port.zoneId
        and f.travel < approach and capacity(f) and flightWork(f,blocked)
        and f.xpValue + (f.fieldXp or 0) + due < need then
      local start = camp(f.quest)
      local r = f.remainingPoints
      if start and samePoint(start,f) and #r >= 2 and #r <= t.horizonMaxNextSteps
          and samePoint(start,r[#r]) and not (bind and bind.zoneId == start.zoneId) then
        local localWork = true
        for _,v in ipairs(r) do
          if v.zoneId ~= start.zoneId or v.dungeonId or not v.x or not v.y then localWork = false end
        end
        if localWork then
          if stop then return end
          stop = f
        end
      end
    end
  end
  if not stop then return end
  local saving,joint = pickup(stop)
  if not saving then return end
  local direct = leg(pos,field) + leg(field,home)
  local via = leg(pos,stop) + leg(stop,port)
  local combined = leg(pos,stop) + joint
  local usual = direct + leg(home,drop) + leg(drop,stop) + leg(stop,port)
    + leg(port,site) + leg(site,port)
  local work = stop.completion + stop.remainingTravel
  if math.max(combined,usual,approach) < math.huge and usual - combined >= margin + math.max(0,via - approach)
      and stop.xpValue * (direct + lead.completion) > reward * (leg(pos,stop) + work) then
    return circuitChoice(stop,lead,usual - combined)
  end
end

-- Two local jobs can pay together near a better departure point.
-- Recheck the delivery when the collection becomes ready. A distant
-- objective must still be the only other unfinished job.
local function payBeforeFlight(lead, facts, pos, ctx, capacity, blocked, slots, age)
  local s,t = ctx.snapshot,ctx.tuning
  local log,p = s.questLog or {},s.player
  local ready = lead.kind == "TurnIn"
  if not lead.logEntry or (ready and (#log ~= 2 or lead.quest.giver_kind ~= "object"))
      or (not ready and (#log ~= 1 or not lead.isField or lead.travelMethod ~= "flight"))
      or not pos or not pos.zoneId or not pos.x or not pos.y or ctx.hasClassShortcuts
      or not p.xp or not p.xpMax or t.horizonMaxNextSteps < 4
      or slots - (ready and 1 or 2) <= t.questLogTightSlots then return end
  local remote = lead
  if ready then
    if not lead.logEntry.readyToTurnIn or (age(lead) or 0) >= t.turnInStalenessAgeSeconds then return end
    remote = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
  end
  local finish = flightRecipient(remote,pos,ctx,blocked)
  if not finish then return end
  local work,site,home,message,dest
  for _,f in pairs(facts) do
    if f.zoneId == pos.zoneId and f.quest.giver_kind == "object" and f.travelMethod == "ground"
        and (f == lead or (f.kind == "Accept" and not f.logEntry and capacity(f)))
        and f.bridgeValue == 0 and flightWork(f,blocked) then
      local job,r = f.quest,f.remainingPoints
      local o = #(job.objectives or {}) == 1 and job.objectives[1]
      local pay = f == lead and f or r[2]
      if o and not o.source_quest_id and o.x and o.y and (o.zone_id or job.zone_id) == pos.zoneId
          and job.giver_entity_name and job.turnin_npc_id and pay and not pay.dungeonId
          and (job.turnin_zone_id or job.zone_id) == pos.zoneId and pay.zoneId == pos.zoneId
          and pay.x and pay.y and pay.x == job.turnin_x and pay.y == job.turnin_y
          and (f == lead or (#r == 2 and not r[1].dungeonId and r[1].zoneId == pos.zoneId
            and r[1].x == o.x and r[1].y == o.y)) then
        if o.kind == "collect" and (not ready or f == lead) then
          if work then return end
          work,site,home = f,r[1],pay
        elseif o.kind == "talk" and f ~= lead and samePoint(r[1],pay) then
          if message then return end
          message,dest = f,pay
        end
      end
    end
  end
  if not work or not message or not samePoint(home,dest)
      or work.quest.turnin_npc_id ~= message.quest.turnin_npc_id then return end
  local xp = work.xpValue + (work.fieldXp or 0) + message.xpValue
  local awayXp = remote.xpValue + (remote.fieldXp or 0)
  if p.xp + xp + awayXp >= p.xpMax then return end
  local leg = circuitLegs(ctx)
  -- The same ground approach must still be available from the
  -- field site when the log changes and the message is repriced.
  local function walk(a,b)
    if samePoint(a,b) then return 0 end
    local sec,mode,fx,risk = legSeconds(a,b,nil,ctx,true)
    if sec and mode == "ground" and not fx and (risk or 0) == 0 then return sec end
    return math.huge
  end
  local function delivery(from)
    if yardsInZone(pos.zoneId,from.x,from.y,message.x,message.y,ctx.zoneDims,t)
        > t.localFieldSweepRadiusYards then return end
    local direct,approach,tail = walk(from,home),walk(from,message),walk(message,home)
    local via = approach + tail
    local separate = direct + leg(home,message) + tail
    if math.max(via,separate) == math.huge or approach >= direct or tail >= direct then return end
    local delay = math.max(0,via - direct) + message.completion
    local wait = ready and (age(lead) or 0) or 0
    local payTime = work.quest.turnin_seconds or t.turninSeconds
    if via + message.completion + wait >= t.turnInStalenessAgeSeconds then return end
    if separate - via < delay + t.turnInReturnSweepMinSavingsSeconds
        or message.xpValue * (direct + payTime) <= work.xpValue * delay then return end
    return via,separate - via
  end
  if ready then
    local _,gain = delivery(pos)
    if gain then return circuitChoice(message,lead,gain) end
    return
  end
  local via = delivery(site)
  if not via then return end
  local approach,field = leg(pos,work),walk(work,site)
  local direct,onward = leg(pos,remote),leg(home,remote)
  local localTrip = approach + field + via
  local effort = work.completion + message.completion
  local margin = t.turnInReturnSweepMinSavingsSeconds
  local awayTime = direct + leg(remote,finish) + remote.completion
  if math.max(localTrip,onward,awayTime) == math.huge or onward + margin > direct
      or localTrip >= direct
      or localTrip + effort > awayTime then return end
  local extra = math.max(0,localTrip + onward - direct) + effort
  if xp * awayTime <= (awayXp + remote.bridgeValue) * extra then return end
  -- Reach the same remote objective and local recipient in both
  -- orders. Let the late trip collect the message at either end
  -- of the field job. Charge the early trip for returning to town.
  local later = math.min(leg(remote,work) + field + via,
    leg(remote,message) + leg(message,work) + field + leg(site,home),
    leg(remote,work) + leg(work,message) + leg(message,site) + leg(site,home))
  local gain = direct + later - localTrip - onward - leg(remote,home)
  if later < math.huge and gain >= margin then
    return circuitChoice(work, lead, gain)
  end
end

-- Two deliveries lead to the town beside a held collection. One
-- continues back to that same field. Compare doing both collections
-- in one visit against leaving now and flying back for the chain.
local function convergingDeliveries(lead, facts, pos, ctx, capacity, blocked, slots, bridges)
  local held = lead.kind == "Interact"
  if not lead.logEntry or lead.travelMethod ~= "flight" or lead.protectedWork
      or (not held and lead.kind ~= "Collect") then return end
  local s,t = ctx.snapshot,ctx.tuning
  local p,log = s.player,s.questLog or {}
  if #log ~= (held and 2 or 1) or not p.xp or not p.xpMax or ctx.hasClassShortcuts
      or not pos or not pos.zoneId or not pos.x or not pos.y or t.horizonMaxNextSteps < 4
      or slots - (held and 1 or 2) <= t.questLogTightSlots then return end
  local field = lead
  if held then field = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId] end
  if not field or field.protectedWork or field.kind ~= "Collect" or field.bridgeValue <= 0 then return end
  local away = flightRecipient(field,pos,ctx,blocked)
  if not away or away.zoneId == field.zoneId then return end
  local z,bind = field.zoneId,s.hearthstoneLocation
  local function near(a,b,r)
    return yardsInZone(z,a.x,a.y,b.x,b.y,ctx.zoneDims,t) <= r
  end
  local a,b,town,other
  for _,f in pairs(facts) do
    if f.bridgeValue > 0 and ((held and f == lead)
        or (f.kind == "Accept" and not f.logEntry and capacity(f))) and flightWork(f,blocked) then
      local q,r = f.quest,f.remainingPoints
      local pay = r[#r]
      local o = #(q.objectives or {}) == 1 and q.objectives[1]
      local talk = held and f == lead and f or r[1]
      if o and o.kind == "talk" and not o.source_quest_id and q.turnin_npc_id
          and #r == (talk == f and 1 or 2) and not talk.dungeonId and not pay.dungeonId
          and pay.zoneId == z and pay.x and pay.y and samePoint(talk,pay)
          and (o.zone_id or q.zone_id) == z and o.x == pay.x and o.y == pay.y
          and (q.turnin_zone_id or q.zone_id) == z and q.turnin_x == pay.x and q.turnin_y == pay.y
          and near(field,pay,t.localFieldSweepRadiusYards) then
        if q.giver_kind == "npc" and q.giver_npc_id and q.giver_x and q.giver_y
            and f.travelMethod == "flight" and (not held or f == lead) then
          if a then return end
          a,town = f,pay
        elseif q.giver_kind == "object" and q.giver_entity_name and f.zoneId == z
            and f.travelMethod == (held and "ground" or "flight") then
          if b then return end
          b,other = f,pay
        end
      end
    end
  end
  if not a or not b or not near(town,other,t.campOverlapRadiusYards) then return end
  local start = {zoneId=a.quest.giver_zone_id or a.quest.zone_id,x=a.quest.giver_x,y=a.quest.giver_y}
  if not start.zoneId or start.zoneId == z or start.zoneId == away.zoneId
      or (bind and bind.zoneId == start.zoneId)
      or (held and (pos.zoneId ~= start.zoneId or yardsInZone(start.zoneId,pos.x,pos.y,start.x,start.y,
        ctx.zoneDims,t) > t.townStopRadiusYards)) or (not held and not samePoint(a,start)) then return end
  local leg = circuitLegs(ctx)
  local from = held and pos or a
  -- The second comparison must still be possible after accepting
  -- the first delivery. Its own recipient and the held collection
  -- are both flights from there, while the other pickup is on foot.
  if not held then
    local _,delivery = legSeconds(a,town,nil,ctx,true)
    local _,collection = legSeconds(a,field,nil,ctx,true)
    local _,pickup = legSeconds(a,b,nil,ctx,true)
    if delivery ~= "flight" or collection ~= "flight" or pickup ~= "ground"
        or leg(a,field) == math.huge then return end
  end
  local margin = t.turnInReturnSweepMinSavingsSeconds
  -- Reprice the second pickup from the live position. Allow either
  -- hand-in order, closing both alternatives at the field.
  local direct = leg(from,town)
  local separate = direct + leg(town,b) + leg(b,other) + leg(other,field)
  local joint = leg(from,b) + math.max(leg(b,other) + leg(other,town) + leg(town,field),
    leg(b,town) + leg(town,other) + leg(other,field))
  local saved = separate - joint
  if math.max(separate,joint) == math.huge or saved < margin + b.completion then return end
  local extra = leg(from,b) + leg(b,other) + leg(other,town) - direct + b.completion
  if b.xpValue * (direct + a.completion + saved) <= a.xpValue * extra then return end

  -- Require an unbroken chain of town conversations ending in
  -- one collection beside the held work. Reserve room on the XP
  -- bar for every live follow-up, including the other two chains.
  local eligibility = getEligibility()
  if not eligibility or not eligibility.CanPickUpAfter then return end
  local xp = p.xp + field.xpValue + (field.fieldXp or 0) + a.xpValue + b.xpValue
  local work,site,home = a.completion + b.completion
  local samples = t.soloObservations
  if samples and (p.class ~= samples.class or p.race ~= samples.race) then samples = nil end
  for _,f in ipairs({field,b,a}) do
    local br = bridges[f.questId]
    if not br or not br.targets or not br.targets[1] then return end
    local parent,id = f.quest,f.questId
    for n,target in ipairs(br.targets) do
      local q = ctx.quests[target.questId]
      if not q or target.hop ~= n or target.xp <= 0 or not q.xp_known or not q.xp
          or q.prev_quest_id ~= id or q.dungeon_id or q.exclusive_group_id or q.class_id
          or q.giver_kind ~= "npc" or q.giver_npc_id ~= parent.turnin_npc_id
          or q.giver_x ~= parent.turnin_x or q.giver_y ~= parent.turnin_y
          or (q.giver_zone_id or q.zone_id) ~= (parent.turnin_zone_id or parent.zone_id)
          or not eligibility.CanPickUpAfter(s,ctx.data,t,id,target.questId) then return end
      xp = xp + eligibility.DecayXp(q.xp,q.level or q.quest_level or 1,p.level)
      if xp >= p.xpMax then return end
      if f ~= field then
        local o = #(q.objectives or {}) == 1 and q.objectives[1]
        if not o or not o.x or not o.y or o.source_quest_id or (o.zone_id or q.zone_id) ~= z
            or (q.turnin_zone_id or q.zone_id) ~= z or not q.turnin_npc_id
            or not q.turnin_x or not q.turnin_y then return end
        local pay = {zoneId=z,x=q.turnin_x,y=q.turnin_y}
        if not near(town,pay,t.campOverlapRadiusYards) then return end
        if f == a and n == #br.targets then
          if o.kind ~= "collect" or not near(field,o,t.campOverlapRadiusYards) then return end
          site,home = {zoneId=z,x=o.x,y=o.y},pay
        elseif o.kind ~= "talk" or o.x ~= pay.x or o.y ~= pay.y then return end
        work = work + remainingObjectiveSeconds(q,nil,t,1,samples,target.questId,p.level)
          + (q.turnin_seconds or t.turninSeconds)
      end
      parent,id = q,target.questId
    end
  end
  if not site or work > t.turnInStalenessAgeSeconds then return end
  if held then return circuitChoice(b,lead,saved) end

  -- For either town entry require the same cheaper pickup order
  -- on both approaches. Cancel the identical middle of the trip.
  -- Compare at both recipients, charging a return to town even
  -- when the player could continue from the distant hand-in.
  local early,late = leg(pos,a) + leg(a,b),leg(away,a) + leg(a,b)
  local reverse,back = leg(pos,b) + leg(b,a),leg(away,b) + leg(b,a)
  for _,pay in ipairs({town,other}) do
    local delta = leg(a,pay) - leg(b,pay)
    if math.max(reverse,back,leg(a,pay),leg(b,pay)) == math.huge
        or early + margin > reverse + delta or late > back + delta then return end
  end
  local first = leg(pos,field) + leg(field,away)
  local old = first + late + leg(site,home)
  local via = early + leg(site,field) + leg(field,home) + leg(home,away)
  if math.max(old,via,leg(away,home)) == math.huge then return end
  local gain = old - via
  if gain < work + margin or gain - leg(away,home) < margin
      or early + math.max(leg(b,town),leg(b,other)) + math.max(a.completion,b.completion)
        > first + field.completion + t.turnInStalenessAgeSeconds then return end
  return circuitChoice(a,lead,gain - leg(away,home))
end

-- Carry a message out from a field job's home town, then collect
-- on the return with a second message. Reconstruct each comparison
-- from eligible offers and held work, including after either pickup.
local function deliveryLoop(lead, facts, pos, ctx, capacity, blocked, slots)
  local s,t = ctx.snapshot,ctx.tuning
  local log,p = s.questLog or {},s.player
  local message = lead.kind == "Interact" and lead.travelMethod == "flight" and lead.logEntry
  local outward = #log == 0 or (#log == 1 and message)
  if not ((message and (#log == 1 or #log == 2))
      or (lead.travelMethod == "ground" and ((#log == 0 and lead.kind == "Accept")
        or (#log == 1 and lead.kind == "Collect" and lead.logEntry))))
      or not pos or not pos.zoneId or not pos.x or not pos.y or lead.zoneId ~= pos.zoneId
      or ctx.hasClassShortcuts or not p.xp or not p.xpMax or t.horizonMaxNextSteps < 4
      or slots - (2 - #log) <= t.questLogTightSlots
      or (s.hearthstoneLocation and s.hearthstoneLocation.zoneId == pos.zoneId) then return end
  local z = pos.zoneId
  local function near(a,b,r)
    return yardsInZone(z,a.x,a.y,b.x,b.y,ctx.zoneDims,t) <= r
  end
  local function job(f)
    if not f or f.zoneId ~= z or f.travelMethod ~= "ground" or not flightWork(f,blocked)
        or (outward and (f.kind ~= "Accept" or f.logEntry or not capacity(f)))
        or (not outward and (f.kind ~= "Collect" or not f.logEntry)) then return end
    local q = f.quest
    local o = #(q.objectives or {}) == 1 and q.objectives[1]
    if not o or o.kind ~= "collect" or o.source_quest_id or not q.giver_npc_id
        or q.giver_npc_id ~= q.turnin_npc_id or q.giver_x ~= q.turnin_x or q.giver_y ~= q.turnin_y
        or (q.giver_zone_id or q.zone_id) ~= z or (o.zone_id or q.zone_id) ~= z then return end
    local r = circuitStops(f)
    if not r or #r ~= (outward and 3 or 2) then return end
    local site,home = r[#r-1],r[#r]
    if home.zoneId ~= z or site.zoneId ~= z or site.x ~= o.x or site.y ~= o.y
        or (outward and (not samePoint(f,home) or not near(pos,home,t.townBatchRadiusYards))) then return end
    return site,home
  end
  local field,site,home
  if message and outward then
    if lead.bridgeValue > 0 then return end
    for _,f in pairs(facts) do
      local a,b = job(f)
      if a then
        if field then return end
        field,site,home = f,a,b
      end
    end
  else
    field = message and facts[log[1].questId == lead.questId and log[2].questId or log[1].questId] or lead
    site,home = job(field)
  end
  if not site then return end
  local out,port,town,back,origin,pay
  for _,f in pairs(facts) do
    if f.zoneId == z and ((message and f == lead) or (f.kind == "Accept" and not f.logEntry and capacity(f)))
        and flightWork(f,blocked) then
      local q,r = f.quest,f.remainingPoints
      local o = #(q.objectives or {}) == 1 and q.objectives[1]
      local dest,talk = r[#r],f.logEntry and f or r[1]
      if q.giver_kind == "npc" and q.giver_npc_id and q.giver_x and q.giver_y and q.turnin_npc_id
          and (q.giver_zone_id or q.zone_id) == z and (q.turnin_zone_id or q.zone_id) == z
          and o and o.kind == "talk" and not o.source_quest_id and (o.zone_id or q.zone_id) == z
          and #r == (f.logEntry and 1 or 2) and not dest.dungeonId and not talk.dungeonId
          and dest.zoneId == z and dest.x and dest.y and samePoint(dest,talk)
          and dest.x == q.turnin_x and dest.y == q.turnin_y and dest.x == o.x and dest.y == o.y then
        local giver = {zoneId=z,x=q.giver_x,y=q.giver_y}
        if (f.logEntry and near(pos,giver,t.townBatchRadiusYards)) or (not f.logEntry and samePoint(f,giver)) then
          if outward and f.bridgeValue == 0 and (not message or f == lead)
              and near(home,giver,t.townBatchRadiusYards) and not near(home,dest,t.localFieldSweepRadiusYards) then
            if out then return end
            out,port,town = f,giver,dest
          elseif f.bridgeValue > 0 and (outward or not message or f == lead)
              and near(home,dest,t.townBatchRadiusYards) and not near(home,giver,t.localFieldSweepRadiusYards)
              and (outward or near(pos,giver,t.localFieldSweepRadiusYards)) then
            if back then return end
            back,origin,pay = f,giver,dest
          end
        end
      end
    end
  end
  if not back or (outward and (not out or not samePoint(port,pay)
      or out.quest.giver_npc_id ~= back.quest.turnin_npc_id
      or not near(town,origin,t.localFieldSweepRadiusYards))) then return end
  local xp = field.xpValue + (field.fieldXp or 0)
  if p.xp + xp + back.xpValue + (out and out.xpValue or 0) >= p.xpMax then return end
  local leg,margin = circuitLegs(ctx),t.turnInReturnSweepMinSavingsSeconds
  -- Price the field before the return flight, even at departure.
  -- End at the field recipient in both orders. Pay for returning
  -- there after the delivery and also cover the delayed message.
  local from = not outward and message and pos or origin
  -- Both later replans need a real flight alternative and a
  -- ground approach to the collection from the second pickup.
  local _,ride = legSeconds(from,pay,nil,ctx,true)
  local _,walk = legSeconds(from,site,nil,ctx,true)
  if ride ~= "flight" or walk ~= "ground" then return end
  local direct = leg(from,pay)
  local joint = leg(from,site) + leg(site,home) + leg(home,pay)
  local separate = direct + leg(pay,site) + leg(site,home)
  local gain = separate - joint - leg(pay,home)
  local delay = math.max(0,joint - direct) + field.completion
  if math.max(joint,separate) == math.huge or gain < margin + delay
      or xp * (direct + back.completion) <= (back.xpValue + back.bridgeValue) * delay then return end
  if not outward and message then return circuitChoice(field,lead,gain) end

  -- A protected collection can take the return message only if
  -- the extra approach is small and removes a whole repeat trip.
  local start = outward and town or pos
  local approach = leg(start,origin)
  local work = leg(start,site) + leg(site,home)
  local later = work + leg(home,origin) + direct
  local via = approach + joint
  local extra = math.max(0,approach + leg(origin,site) - leg(start,site))
  if math.max(later,via) == math.huge or extra > t.softDetourSeconds
      or later - via < margin + extra + back.completion
      or back.xpValue * (work + field.completion) <= (xp + field.bridgeValue) * (extra + back.completion) then return end
  if not outward then return circuitChoice(back,lead,later - via) end

  -- Both outbound pickups must be cheap at the current position.
  -- Compare the separate field trip with the complete loop through
  -- the same final recipient. Check time to first XP independently.
  local first = message and pos or port
  local pickup = leg(pos,first) + leg(first,home)
  local _,departure = legSeconds(home,town,nil,ctx,true)
  local _,current = legSeconds(pos,town,nil,ctx,true)
  if departure ~= "flight" or current ~= "flight" or leg(pos,town) == math.huge then return end
  local flight = leg(home,town)
  local fieldOnly = leg(pos,home) + leg(home,site) + leg(site,home)
  local combined = pickup + flight + via
  local old = fieldOnly + leg(home,port) + leg(port,town) + approach + direct
  if math.max(old,combined) == math.huge or pickup > leg(pos,home) + t.protectedPickupDetourSeconds
      or pickup + flight > leg(pos,town) + t.protectedPickupDetourSeconds
      or pickup + flight + out.completion > fieldOnly + field.completion then return end
  local cost = math.max(0,combined - fieldOnly) + out.completion + back.completion
  if old - combined < margin + cost
      or (out.xpValue + back.xpValue) * (fieldOnly + field.completion) <= (xp + field.bridgeValue) * cost then return end
  return circuitChoice(message and field or out,lead,old - combined)
end

-- A message found on the way to a collection can unlock work
-- right beside the field stop. Price the message on its own XP.
-- Count no speculative reward or saving from the unlocked work.
local function messageToCamp(lead, facts, pos, ctx, capacity, blocked, slots, bridges)
  if lead.quest.giver_kind ~= "object" then return end
  local s, t = ctx.snapshot, ctx.tuning
  local held = lead.kind == "Interact" and lead.logEntry and lead.bridgeValue > 0
  if not (held or (lead.kind == "Accept" and lead.bridgeValue == 0))
      or #(s.questLog or {}) ~= (held and 1 or 0)
      or not pos or not pos.x or not pos.y or not pos.zoneId
      or ctx.hasClassShortcuts or t.horizonMaxNextSteps < 4 or slots - (held and 1 or 2) <= t.questLogTightSlots
      or not s.player.xp or not s.player.xpMax or not capacity(lead) then return end
  local z = pos.zoneId
  if s.hearthstoneLocation and s.hearthstoneLocation.zoneId == z then return end
  local function stop(f, kind)
    local q, r = f.quest, f.remainingPoints
    local carried = held and f == lead
    if (not carried and (f.kind ~= "Accept" or f.logEntry)) or f.trivial or f.unconfirmed or f.isClassMilestone
        or f.directFinish or f.exhaustedAwaitingReady or f.dropDungeonId or blocked(f)
        or f.travelMethod ~= "ground" or not f.travel or f.travelPenalty > 0
        or f.zoneId ~= z or not f.x or not f.y or q.dungeon_id or q.exclusive_group_id
        or not f.xpValue or f.xpValue <= 0 or not q.xp_known or not q.turnin_npc_id
        or q.giver_kind ~= "object" or not q.giver_entity_name or not q.turnin_x or not q.turnin_y
        or #(q.objectives or {}) ~= 1 or #r ~= (carried and 1 or 2) then return end
    local o, work, pay = q.objectives[1], carried and f or r[1], r[#r]
    if o.kind ~= kind or o.source_quest_id or not o.x or not o.y or work.dungeonId or pay.dungeonId
        or work.zoneId ~= z or pay.zoneId ~= z or work.x ~= o.x or work.y ~= o.y
        or q.turnin_x ~= pay.x or q.turnin_y ~= pay.y then return end
    return work, pay
  end
  local function near(a,b,r)
    return yardsInZone(z,a.x,a.y,b.x,b.y,ctx.zoneDims,t) <= r
  end
  -- The delivery now leads. Pick up the collection en route only
  -- if this removes a return walk and barely delays the message.
  if held then
    local a,b = stop(lead,"talk")
    if not a or not samePoint(a,b) or lead.logEntry.isFailed or lead.protectedWork then return end
    local job
    for _, f in pairs(facts) do
      if f.kind == "Accept" and f.bridgeValue == 0 and f.travel and f.travel < lead.travel and capacity(f) then
        local site,home = stop(f,"collect")
        if site and near(lead,f,t.townBatchRadiusYards) and near(lead,home,t.townBatchRadiusYards)
            and near(site,home,t.localFieldSweepRadiusYards) then
          if job then return end
          job = f
        end
      end
    end
    if not job or s.player.xp + lead.xpValue + job.xpValue + (job.fieldXp or 0) >= s.player.xpMax then return end
    local leg = circuitLegs(ctx)
    local direct, via, back = leg(pos,lead), leg(pos,job) + leg(job,lead), leg(lead,job)
    if math.max(direct,via,back) == math.huge then return end
    -- Compare both orders through the same collection site.
    local site = job.remainingPoints[1]
    local separate = direct + back + leg(job,site)
    local joint = via + leg(lead,site)
    if math.max(separate,joint) == math.huge then return end
    local gain = separate - joint
    if via - direct <= t.protectedPickupDetourSeconds and gain >= t.turnInReturnSweepMinSavingsSeconds then
      return circuitChoice(job,lead,gain)
    end
    return
  end
  local site, home = stop(lead, "collect")
  if not site then return end
  if not near(lead,home,t.townBatchRadiusYards) or not near(site,home,t.localFieldSweepRadiusYards) then return end
  local pick, dest
  for id, f in pairs(facts) do
    if f.kind == "Accept" and f.bridgeValue > 0 and f.travel and f.travel < lead.travel and capacity(f) then
      local a,b = stop(f,"talk")
      if a and samePoint(a,b) and near(b,lead,t.townBatchRadiusYards)
          and near(b,home,t.townBatchRadiusYards) and near(f,lead,t.localFieldSweepRadiusYards) then
        if pick then return end
        pick, dest = f,b
      end
    end
  end
  if not pick then return end
  local xp = lead.xpValue + (lead.fieldXp or 0)
  if s.player.xp + xp + pick.xpValue >= s.player.xpMax then return end
  local leg = circuitLegs(ctx)
  local toCamp = leg(pos,pick) + leg(pick,lead)
  local direct = leg(pos,lead)
  if direct == math.huge or toCamp - direct > t.protectedPickupDetourSeconds then return end
  -- Close both routes at the message recipient. Cover either order
  -- of the two hand-ins, including a return after the bounty.
  local field = leg(lead,site) + leg(site,home)
  local old = direct + field + leg(home,pick) + leg(pick,dest)
  local early = leg(lead,dest) + leg(dest,site) + leg(site,home)
  local joint = toCamp + math.max(field,early) + leg(home,dest)
  if math.max(old,joint) == math.huge then return end
  local extra = math.max(0,joint - direct - field) + pick.completion
  local gain = old - joint
  if gain < extra + t.turnInReturnSweepMinSavingsSeconds
      or pick.xpValue * (direct + field + lead.completion) <= xp * extra then return end
  local br = bridges[pick.questId]
  local target = br and br.targets and br.targets[1]
  local q = target and ctx.quests[target.questId]
  if not q or target.hop ~= 1 or target.xp <= 0 or q.prev_quest_id ~= pick.questId
      or q.giver_kind ~= "npc" or q.giver_npc_id ~= pick.quest.turnin_npc_id
      or q.giver_x ~= dest.x or q.giver_y ~= dest.y or (q.giver_zone_id or q.zone_id) ~= z
      or q.dungeon_id or q.exclusive_group_id or q.class_id or not q.xp_known then return end
  local eligibility = getEligibility()
  if eligibility and eligibility.CanPickUpAfter
      and eligibility.CanPickUpAfter(s,ctx.data,t,pick.questId,target.questId) then
    return circuitChoice(pick,lead,gain)
  end
end

-- A fourth job can already be in the selected camp, with just
-- its starter and one target left on this side of a zone boundary.
-- Reprice after accepting. Never presume the item has dropped.
local function fieldBeforeReturn(lead, facts, pos, ctx, capacity, blocked, candidates, slots, age, credit)
  local s,t = ctx.snapshot, ctx.tuning
  local p,log = s.player, s.questLog or {}
  if lead.kind ~= "TurnIn" or not lead.logEntry or not pos or not pos.x or not pos.y
      or not pos.zoneId or not lead.zoneId or pos.zoneId == lead.zoneId or ctx.hasClassShortcuts
      or (#log ~= 3 and #log ~= 4) or slots - (4 - #log) <= t.questLogTightSlots
      or not p.xp or not p.xpMax or t.horizonMaxNextSteps < 4 then return end
  local function near(a,b,r)
    return a.zoneId == b.zoneId and a.x and a.y and b.x and b.y
      and yardsInZone(a.zoneId,a.x,a.y,b.x,b.y,ctx.zoneDims,t) <= r
  end
  local function usable(f)
    return f and f.travel and f.travelMethod == "ground" and f.travelPenalty == 0
      and not f.trivial and not f.isClassMilestone and not f.directFinish
      and not f.exhaustedAwaitingReady and not f.unconfirmed and not f.dropDungeonId
      and not f.quest.dungeon_id and not f.quest.exclusive_group_id and f.bridgeValue == 0
      and f.quest.xp_known and f.xpValue and f.xpValue > 0 and not blocked(f)
  end
  local ready,work,xp,oldest,waiting = {},nil,p.xp,0,0
  for _,entry in ipairs(log) do
    local f = facts[entry.questId]
    if not usable(f) or not f.logEntry or entry.isFailed then return end
    if f.kind == "TurnIn" and entry.readyToTurnIn then
      if not near(f,lead,t.campOverlapRadiusYards) then return end
      ready[#ready+1] = f
      xp = xp + f.xpValue
      oldest = math.max(oldest,age(f) or 0)
      waiting = math.max(waiting,credit(f))
    elseif not work and f.isField then work = f
    else return end
  end
  if #ready ~= 3 or xp >= p.xpMax then return end
  local function stops(f)
    local q,r = f.quest,f.remainingPoints
    if q.giver_kind ~= "item" or not q.giver_npc_id or not q.giver_entity_name
        or not q.turnin_npc_id or not q.giver_x or not q.giver_y
        or (q.giver_zone_id or q.zone_id) ~= pos.zoneId or #(q.objectives or {}) ~= 1
        or #r ~= (f.logEntry and 1 or 2) then return end
    local o,site,pay = q.objectives[1],f.logEntry and f or r[1],r[#r]
    if o.kind ~= "kill" or o.count ~= 1 or o.source_quest_id or not o.target_npc_id
        or not o.x or not o.y or site.x ~= o.x or site.y ~= o.y or site.dungeonId or pay.dungeonId
        or pay.x ~= q.turnin_x or pay.y ~= q.turnin_y or pay.zoneId ~= (q.turnin_zone_id or q.zone_id)
        or not near(pos,site,t.localFieldSweepRadiusYards) then return end
    for _,h in ipairs(ready) do
      if not near(h,pay,t.campOverlapRadiusYards) then return end
    end
    return site,pay
  end
  local site,pay
  if work then
    site,pay = stops(work)
  else
    for id in pairs(candidates) do
      local f = facts[id]
      if f and f.kind == "Accept" and not f.logEntry and usable(f) and capacity(f)
          and near(pos,f,t.townSweepRadiusYards) then
        local a,b = stops(f)
        if a and near(f,a,t.localFieldSweepRadiusYards) then
          if work then return end
          work,site,pay = f,a,b
        end
      end
    end
  end
  if not site or xp + work.xpValue + (work.fieldXp or 0) >= p.xpMax then return end
  local bind = s.hearthstoneLocation
  if bind and (bind.zoneId == pos.zoneId or bind.zoneId == lead.zoneId) then return end
  local leg = circuitLegs(ctx)
  local direct,back,across = math.huge,math.huge,0
  for _,h in ipairs(ready) do
    direct = math.min(direct,leg(pos,h))
    back = math.min(back,leg(h,work))
  end
  local approach = leg(pos,work)
  local field = leg(work,site)
  if direct == math.huge or back == math.huge or approach >= direct or field == math.huge then return end
  ready[#ready+1] = pay
  local first,last = math.huge,0
  for _,h in ipairs(ready) do
    local cost = leg(site,h)
    first,last = math.min(first,cost),math.max(last,cost)
    for _,other in ipairs(ready) do across = math.max(across,leg(h,other)) end
  end
  if math.max(last,across) == math.huge then return end
  -- Give the separate trip free travel in town. Charge this trip
  -- for any order of the four rewards and a return to the recipient.
  local joint = approach + field + last
  local gain = direct + back + field + first - joint - #ready * across
  local delay = math.max(0,joint - direct) + work.completion
  -- A drop can take longer than predicted. Once the quest is
  -- held, its starter time is sunk. Charge the strongest existing
  -- staleness credit instead of abruptly sending the player back.
  if not work.logEntry and oldest + delay >= t.turnInStalenessAgeSeconds then return end
  if gain >= delay + waiting + t.turnInReturnSweepMinSavingsSeconds
      and work.xpValue * (direct + lead.completion) > lead.xpValue * delay then
    return circuitChoice(work,lead,gain)
  end
end

-- Two ready rewards in one town can share a return with a short
-- field job and its follow-up. Rebuild the comparison on each step.
-- Only the currently eligible action can be taken.
local function returnChain(lead, facts, pos, ctx, capacity, blocked, slots, credit, bridges)
  local s, t = ctx.snapshot, ctx.tuning
  local p, log = s.player, s.questLog or {}
  if lead.kind ~= "TurnIn" or not lead.logEntry or #log < 2 or #log > 3
      or not pos or not pos.zoneId or not pos.x or not pos.y or ctx.hasClassShortcuts
      or not p.xp or not p.xpMax or t.horizonMaxNextSteps < 4
      or slots - (3 - #log) <= t.questLogTightSlots then return end
  local z, bind = pos.zoneId, s.hearthstoneLocation
  if bind and bind.zoneId == z then return end
  local function near(x, y, radius)
    return yardsInZone(z, x.x, x.y, y.x, y.y, ctx.zoneDims, t) <= radius
  end
  local function safe(f)
    return f and f.zoneId == z and f.x and f.y and f.travel and f.travelPenalty == 0
      and (f.travelMethod == "ground" or f.travelMethod == "flight")
      and f.xpValue and f.xpValue > 0 and f.quest.xp_known and not f.unconfirmed
      and not f.dropDungeonId and not f.quest.dungeon_id and not f.isClassMilestone
      and not f.directFinish and not f.exhaustedAwaitingReady and not f.trivial
      and not (f.logEntry and f.logEntry.isFailed) and not blocked(f)
  end
  local a, b, held
  for _, entry in ipairs(log) do
    local f = facts[entry.questId]
    if not safe(f) or not f.logEntry then return end
    if f.kind == "TurnIn" and entry.readyToTurnIn and f.bridgeValue == 0
        and not near(pos, f, t.localFieldSweepRadiusYards) then
      if not a then a = f elseif not b then b = f else return end
    elseif held then return
    else held = f end
  end
  if not b or not near(a, b, t.townBatchRadiusYards) then return end
  local reward = a.xpValue + b.xpValue
  if p.xp + reward >= p.xpMax then return end
  local function site(q)
    if not q or q.dungeon_id or q.exclusive_group_id or q.class_id or not q.xp_known or not q.xp
        or q.giver_kind ~= "npc" or not q.giver_npc_id or not q.turnin_npc_id
        or not q.giver_x or not q.giver_y or not q.turnin_x or not q.turnin_y
        or (q.giver_zone_id or q.zone_id) ~= z or (q.turnin_zone_id or q.zone_id) ~= z
        or #(q.objectives or {}) ~= 1 then return end
    local o = q.objectives[1]
    if o.x and o.y and (o.zone_id or q.zone_id) == z and not o.source_quest_id then return o end
  end
  local function chain(f)
    if f == a or f == b or not safe(f)
        or (not f.logEntry and (f.kind ~= "Accept" or not capacity(f))) then return end
    local id, job = f.questId, f.quest
    local first = f.bridgeValue > 0
    local source = first and id or job.prev_quest_id
    local parent = ctx.quests[source]
    local o = site(parent)
    if not o or o.kind ~= "collect" or #(parent.downstream_ids or {}) ~= 1
        or parent.giver_npc_id ~= parent.turnin_npc_id
        or parent.giver_x ~= parent.turnin_x or parent.giver_y ~= parent.turnin_y then return end
    local nextId = parent.downstream_ids[1]
    local child = ctx.quests[nextId]
    local step = site(child)
    if not step or step.kind ~= "explore" or child.prev_quest_id ~= source
        or child.giver_npc_id ~= parent.turnin_npc_id
        or child.giver_x ~= parent.turnin_x or child.giver_y ~= parent.turnin_y then return end
    local giver = {zoneId=z,x=child.giver_x,y=child.giver_y}
    local field = {zoneId=z,x=step.x,y=step.y}
    local pay = {zoneId=z,x=child.turnin_x,y=child.turnin_y}
    if not near(giver, o, t.turnInBlockRadiusYards) or not near(giver, field, t.localFieldSweepRadiusYards)
        or not near(pay, a, t.townSweepRadiusYards) or not near(pay, b, t.townSweepRadiusYards) then return end
    local done = cachedNumberKeys(s.completedQuests)
    if first then
      local br = bridges[id]
      local nextJob = br and br.targets and br.targets[1]
      if not nextJob or nextJob.hop ~= 1 or nextJob.questId ~= nextId
          or nextJob.xp <= 0 or child.xp <= 0 or done[nextId] or facts[nextId]
          or not f.remainingTravel or (f.kind == "TurnIn" and not f.logEntry.readyToTurnIn) then return end
      local eligibility = getEligibility()
      if not eligibility or not eligibility.CanPickUpAfter
          or not eligibility.CanPickUpAfter(s, ctx.data, t, id, nextId) then return end
      local early = f.travel + f.completion + f.remainingTravel
      for _, r in ipairs({a,b}) do
        local now = r.travel + r.completion - credit(r)
        if early >= now or f.xpValue * now < r.xpValue * early then return end
      end
    elseif id ~= nextId or not done[source] or f.kind == "TurnIn"
        or not near(pos, giver, t.localFieldSweepRadiusYards) then return end
    if p.xp + reward + f.xpValue + (first and child.xp or 0) >= p.xpMax then return end
    return field, pay, giver, nextId
  end
  local pick, last, pay, giver, nextId
  if held then
    pick = held
    last, pay, giver, nextId = chain(held)
  else
    for _, f in pairs(facts) do
      local field, dest, camp, follow = chain(f)
      if field then
        if pick then return end
        pick, last, pay, giver, nextId = f, field, dest, camp, follow
      end
    end
  end
  if not last then return end
  local price = circuitLegs(ctx)
  local uncertain = false
  local tails = {}
  local function leg(x, y)
    local cost = price(x, y)
    if cost == math.huge then uncertain = true end
    -- A cooling stone may recover. Refuse a comparison whose
    -- legs could depend on that boundary or the opportunity cost.
    if bind and bind.zoneId and bind.x and bind.y and cost >= (t.hearthSaveThresholdSeconds or 120) then
      local tail = tails[y]
      if tail == nil then
        tail = routerLegSeconds(ctx, bind, y)
        tails[y] = tail or false
      end
      if tail and cost >= (t.hearthCastSeconds or 10) + tail + (t.hearthSaveThresholdSeconds or 120) then uncertain = true end
    end
    return cost
  end
  -- The field work is identical in both orders. Compare its approach
  -- and return, pricing all six hand-in orders back to the same point.
  local ab, ba = leg(pos, a) + leg(a, b), leg(pos, b) + leg(b, a)
  local separate = math.min(ab + leg(b,pick), ba + leg(a,pick)) + leg(last,pay)
  local function via(x,y,w)
    return leg(last,x) + leg(x,y) + leg(y,w) + leg(w,pay)
  end
  local finish = math.max(via(a,b,pay), via(b,a,pay), via(pay,a,b),
    via(pay,b,a), via(a,pay,b), via(b,pay,a))
  local approach = leg(pos,pick)
  local gain = separate - approach - finish
  -- Check the follow-up rate before starting the first job, too.
  -- A slow observed objective can otherwise split the trip as soon
  -- as the second pickup becomes eligible.
  local direct, detour, work, xp
  if pick.questId ~= nextId then
    local q, samples = ctx.quests[nextId], t.soloObservations
    if samples and (p.class ~= samples.class or p.race ~= samples.race) then samples = nil end
    work = remainingObjectiveSeconds(q, nil, t, 1, samples, nextId, p.level)
      + (q.turnin_seconds or t.turninSeconds)
    xp = getEligibility().DecayXp(q.xp, q.level or q.quest_level or 1, p.level)
    direct = math.min(leg(giver,a) + leg(a,b), leg(giver,b) + leg(b,a))
    detour = leg(giver,last)
  else
    direct, detour = math.min(ab, ba), approach + leg(pick,last)
    work, xp = pick.completion, pick.xpValue
  end
  local extra = detour + finish - direct + work
  if xp * (direct + a.completion + b.completion) <= reward * extra then return end
  local margin = t.turnInReturnSweepMinSavingsSeconds + math.max(credit(a), credit(b))
  if uncertain or gain < margin then return end
  return circuitChoice(pick, pick == lead and a or lead, gain)
end

-- A field interaction returns to its own giver. A second camp
-- farther along the same route can justify taking two messages
-- out and bringing a collection back with the first reward.
local function campRoundTrip(lead, facts, pos, ctx, capacity, blocked, slots, credit, bridges)
  local t, s = ctx.tuning, ctx.snapshot
  local log, p = s.questLog or {}, s.player
  if not lead.logEntry or (lead.kind ~= "Interact" and lead.kind ~= "TurnIn")
      or #log < 1 or #log > 2 or not pos or not pos.zoneId or not pos.x or not pos.y
      or ctx.hasClassShortcuts or not p.xp or not p.xpMax or t.horizonMaxNextSteps < 4
      or slots - (3 - #log) <= t.questLogTightSlots then return end
  local z = pos.zoneId
  local held
  if #log == 2 then
    held = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
    if not held or not held.logEntry then return end
  end
  local home, out = lead, lead.kind == "Interact"
  if not out and held and held.kind == "TurnIn" and (held.travel or 0) > (lead.travel or 0) then
    home, held = held, lead
  end
  local q = home.quest
  if not q.objectives or #q.objectives ~= 1 or q.objectives[1].kind ~= "interact"
      or q.giver_npc_id ~= q.turnin_npc_id or q.giver_x ~= q.turnin_x or q.giver_y ~= q.turnin_y
      or home.bridgeValue <= 0 or not home.travel or home.travel <= t.protectedPickupDetourSeconds
      or (not out and not home.logEntry.readyToTurnIn) then return end
  local function near(a, b, radius)
    return yardsInZone(z, a.x, a.y, b.x, b.y, ctx.zoneDims, t) <= radius
  end
  local function localJob(f)
    if not f or f.zoneId ~= z or not f.x or not f.y or f.travelMethod ~= "ground"
        or not f.travel or not f.remainingPoints or f.travelPenalty > 0 or f.unconfirmed or f.trivial or f.isClassMilestone
        or f.directFinish or f.exhaustedAwaitingReady or f.dropDungeonId or blocked(f)
        or not f.xpValue or f.xpValue <= 0 or (f.logEntry and f.logEntry.isFailed)
        or (not f.logEntry and (f.kind ~= "Accept" or not capacity(f))) then return end
    local job = f.quest
    if not job.xp_known or job.class_id or job.dungeon_id or job.exclusive_group_id
        or job.giver_kind ~= "npc" or not job.giver_npc_id or not job.turnin_npc_id
        or not job.giver_x or not job.giver_y or not job.turnin_x or not job.turnin_y
        or (job.giver_zone_id or job.zone_id) ~= z or (job.turnin_zone_id or job.zone_id) ~= z
        or not job.objectives or #job.objectives == 0 or #job.objectives > t.horizonMaxNextSteps then return end
    for _, o in ipairs(job.objectives) do
      if not o.x or not o.y or o.source_quest_id or (o.zone_id or job.zone_id) ~= z then return end
    end
    for _, v in ipairs(f.remainingPoints) do
      if not v.x or not v.y or v.zoneId ~= z or v.dungeonId then return end
    end
    return true
  end
  if not localJob(home) or (held and not localJob(held)) then return end
  local town = {zoneId=z, x=q.turnin_x, y=q.turnin_y}
  if out then
    if #home.remainingPoints ~= 1 or not samePoint(home.remainingPoints[1], town)
        or not near(pos, town, t.townBatchRadiusYards) then return end
  elseif not samePoint(home, town) or near(pos, town, t.localFieldSweepRadiusYards) then return end
  local bind = s.hearthstoneLocation
  if bind and bind.zoneId == z then return end
  if bind and bind.zoneId and not s.hearthAvailable then return end
  local function leg(a, b)
    if samePoint(a, b) then return 0 end
    local seconds, mode, fx, risk = legSeconds(a, b, nil, ctx)
    if seconds and mode == "ground" and not fx and (risk or 0) == 0 then return seconds end
    return math.huge
  end
  local limit = t.protectedPickupDetourSeconds
  local margin = t.turnInReturnSweepMinSavingsSeconds
  local function reward(f) return f.xpValue + (f.fieldXp or 0) end
  local bridge = bridges[home.questId]
  if not bridge or not bridge.time or bridge.time <= 0 then return end
  local function worth(f, seconds)
    return reward(f) * (home.travel + home.completion + bridge.time)
      > (home.xpValue + home.bridgeValue) * (seconds + f.completion)
  end
  if out then
    -- One pickup at the starting town and one negligible
    -- insertion en route to the current interaction. Require an
    -- independent field job at the second recipient.
    local function message(f)
      local job = f.quest
      if (f.logEntry and f ~= held) or #(job.objectives or {}) ~= 1
          or (job.giver_zone_id or job.zone_id) ~= z or not f.travel
          or (f ~= held and f.travel >= home.travel) then return end
      local o = job.objectives[1]
      if o.kind ~= "talk" or o.x ~= job.turnin_x or o.y ~= job.turnin_y or not localJob(f)
          or #f.remainingPoints ~= (f.logEntry and 1 or 2) then return end
      local dest = f.remainingPoints[1]
      if samePoint(dest, f.remainingPoints[#f.remainingPoints])
          and dest.x == o.x and dest.y == o.y then return dest end
    end
    local first, second, a, b
    for _, f in pairs(facts) do
      local dest = message(f)
      if dest and f.bridgeValue > 0 and (f == held or f.travel <= limit) then
        if first then return end
        first, a = f, dest
      elseif dest and f.bridgeValue == 0 and not f.logEntry then
        if second then return end
        second, b = f, dest
      end
    end
    if not first or not second or (held and first ~= held)
        or not near(a, b, t.localFieldSweepRadiusYards)
        or near(town, a, t.localFieldSweepRadiusYards) then return end
    local anchor
    for _, f in pairs(facts) do
      if f.kind == "Accept" and f.quest.giver_npc_id == second.quest.turnin_npc_id
          and localJob(f) and samePoint(f, b) and f.quest.turnin_npc_id == f.quest.giver_npc_id
          and hasCombatObjective(f.quest) and #f.remainingPoints > 0
          and samePoint(f.remainingPoints[#f.remainingPoints], b) then
        if anchor then return end
        anchor = f
      end
    end
    if not anchor or p.xp + reward(home) + reward(first) + reward(second) + reward(anchor)
        >= p.xpMax then return end
    if not anchor.remainingTravel or not home.remainingTravel then return end
    local start = held and pos or first
    local pickup = held and 0 or first.travel
    local approach, onward = leg(start, second), leg(second, home)
    local outward, back = leg(home, b), leg(b, town)
    local join, finish = leg(b, a), leg(a, town)
    local late, retry = leg(home, second), leg(second, b)
    local nextStop = leg(start, home)
    if math.max(approach, onward, outward, back, join, finish, late, retry, nextStop) == math.huge
        or approach + onward - nextStop > limit
        or join + finish - back > limit or outward >= back then return end
    local added = math.max(0, pickup + approach + onward - home.travel)
    local time = home.travel + home.completion + home.remainingTravel + bridge.time
    local cost = added + outward + join + finish + anchor.remainingTravel - home.remainingTravel
      + anchor.completion + first.completion + second.completion
    if (reward(anchor) + reward(first) + reward(second)) * time
          <= (home.xpValue + home.bridgeValue) * cost
        or not worth(first, pickup + math.max(0, join + finish - back))
        or not worth(second, added) then return end
    -- Give the other order the first pickup for free. Compare
    -- through the camp, where both routes can resume the same work.
    local gain = home.travel + late + retry - pickup - approach - onward - outward
    if gain >= margin then return circuitChoice(held and second or first, home, gain) end
    return
  end
  -- On the return, require a confirmed collection near the camp
  -- that pays out at the original town. Check the route again as
  -- local work advances. Only one local loop may compete.
  local ret, work
  local camp = held and {x=held.quest.turnin_x, y=held.quest.turnin_y} or pos
  for _, f in pairs(facts) do
    if f ~= home and (f.quest.giver_zone_id or f.quest.zone_id) == z
        and f.travel and f.travel < home.travel
        and localJob(f) then
      local job = f.quest
      local o = job.objectives[1]
      local finish = {zoneId=z,x=job.turnin_x,y=job.turnin_y}
      if #job.objectives == 1 and o.kind == "collect" and f.bridgeValue > 0
          and (f.kind == "Accept" or f.kind == "Collect")
          and near(f, f == held and pos or camp, t.localFieldSweepRadiusYards)
          and near(finish, town, t.townBatchRadiusYards)
          and near({x=job.giver_x,y=job.giver_y}, o, t.turnInBlockRadiusYards) then
        if ret then return end
        ret = f
      elseif f.bridgeValue == 0 and job.giver_npc_id == job.turnin_npc_id
          and job.giver_x == job.turnin_x and job.giver_y == job.turnin_y
          and #job.objectives >= 2 and (f == held or (not held and near(pos, f, t.townBatchRadiusYards))) then
        for _, obj in ipairs(job.objectives) do if obj.kind ~= "kill" then return end end
        if work then return end
        work = f
      end
    end
  end
  if not ret or (held and held ~= ret and held ~= work)
      or p.xp + reward(home) + reward(ret) + (work and reward(work) or 0) >= p.xpMax then return end
  local pick = work or ret
  if pick.kind == "TurnIn" and not pick.logEntry.readyToTurnIn then return end
  local direct, back, approach = leg(pos, home), leg(home, pick), leg(pos, pick)
  if math.max(direct, back, approach) == math.huge then return end
  -- The collection finishes beside the original recipient. Price
  -- the final walk between them, even if they can be handed in
  -- together. Credit the ready quest for the time already waited.
  local pay = ret.remainingPoints[#ret.remainingPoints]
  if not pay or pay.x ~= ret.quest.turnin_x or pay.y ~= ret.quest.turnin_y
      or not pick.remainingTravel then return end
  local finish = leg(pay, town)
  if finish == math.huge then return end
  if not worth(pick, approach + pick.remainingTravel + finish)
      or (work and (not ret.remainingTravel or not worth(ret, ret.travel + ret.remainingTravel + finish))) then return end
  local gain = direct + back - approach - finish
  if gain < credit(home) + margin then return end
  return circuitChoice(pick, home, gain)
end

-- Before a long delivery, take another message for the same
-- continent if either delivery order gets the next level sooner
-- than returning for the second pickup. Compare through the unlock.
local function outgoingMessages(lead, facts, pos, ctx, capacity, blocked, candidates, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local log, p, q = s.questLog or {}, s.player, lead.quest
  if lead.kind ~= "Interact" or not lead.logEntry or lead.logEntry.isFailed
      or #log < 1 or #log > 2 or ctx.hasClassShortcuts
      or (#log == 1 and lead.bridgeValue ~= 0) or (#log == 2 and lead.bridgeValue <= 0)
      or not pos or not pos.zoneId or not pos.x or not pos.y
      or not lead.travel or (lead.travelMethod ~= "hearth" and lead.travelMethod ~= "flight")
      or not p.xp or not p.xpMax or not q.cluster_id or t.horizonMaxNextSteps < 4
      or slots - 1 <= t.questLogTightSlots then return end
  local continents = ctx.data.zones and ctx.data.zones.zone_continents
  local away = continents and continents[lead.zoneId]
  if not s.hearthAvailable or not away or not continents[pos.zoneId]
      or away == continents[pos.zoneId] then return end
  local gap = p.xpMax - p.xp
  local function destination(f, count)
    local job = f.quest
    if f.travelPenalty > 0 or f.unconfirmed or f.trivial or f.isClassMilestone
        or f.directFinish or f.exhaustedAwaitingReady or f.dropDungeonId
        or not job.xp_known or not f.xpValue or f.xpValue <= 0 or f.xpValue >= gap
        or job.class_id or job.dungeon_id or job.exclusive_group_id
        or job.giver_kind ~= "npc" or not job.giver_npc_id or not job.turnin_npc_id
        or (job.giver_zone_id or job.zone_id) ~= pos.zoneId
        or #(job.objectives or {}) ~= 1 or #f.remainingPoints ~= count then return end
    local o, dest = job.objectives[1], f.remainingPoints[count]
    if not o.x or not o.y or o.kind ~= "talk" or o.source_quest_id
        or o.x ~= job.turnin_x or o.y ~= job.turnin_y or dest.x ~= o.x or dest.y ~= o.y
        or dest.zoneId ~= (job.turnin_zone_id or job.zone_id)
        or dest.zoneId ~= (o.zone_id or job.zone_id) or continents[dest.zoneId] ~= away
        or dest.dungeonId or f.remainingPoints[1].dungeonId
        or not samePoint(dest, f.remainingPoints[1]) then return end
    if f.bridgeValue > 0 then
      -- Credit an onward stop only for an unambiguous local unlock.
      if #(job.downstream_ids or {}) ~= 1 then return end
      local child = ctx.data.quests[job.downstream_ids[1]]
      if not child or child.giver_kind ~= "npc" or child.giver_npc_id ~= job.turnin_npc_id
          or (child.giver_zone_id or child.zone_id) ~= dest.zoneId
          or child.giver_x ~= dest.x or child.giver_y ~= dest.y then return end
    end
    return dest
  end
  local target = destination(lead, 1)
  if not target or not samePoint(lead, target) then return end
  local leg = circuitLegs(ctx)
  local function readyLeg(a, b)
    local cost, method, fx, penalty = legSeconds(a, b, nil, ctx)
    if cost and not fx and (penalty or 0) == 0 and
        (method == "flight" or method == "ground" or method == "hearth") then return cost end
  end
  -- Use the same hurdle before and after the second accept. A long
  -- hearth departure must still save a regional trip below a level.
  local function requiredSaving(hearthJob,other)
    if hearthJob.xpValue + other.xpValue >= gap then return t.turnInReturnSweepMinSavingsSeconds end
    if t.outingRegionMinSavingsSeconds and hearthJob.travelMethod == "hearth"
        and hearthJob.travel >= t.outingRegionMinSavingsSeconds
        and s.questLogStatus=="trusted" and s.hearthWasRead and not ctx.carryTrip and not ctx.carried then
      return math.max(t.outingRegionMinSavingsSeconds,t.turnInReturnSweepMinSavingsSeconds)
    end
  end
  -- With both accepted, finish where the next job opens. Require
  -- a known follow-up at that NPC and compare at that exact point.
  if #log == 2 then
    local f = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
    if not f or f.kind ~= "Interact" or not f.logEntry or f.logEntry.isFailed
        or f.quest.cluster_id ~= q.cluster_id or f.bridgeValue ~= 0 or blocked(f)
        or f.zoneId == lead.zoneId or not f.travel or not q.giver_x or not q.giver_y
        or (f.travelMethod ~= "hearth" and f.travelMethod ~= "flight") then return end
    local dest = destination(f, 1)
    local minimum = dest and requiredSaving(f,lead)
    if not minimum or not samePoint(f, dest)
        or leg(pos, {zoneId=pos.zoneId, x=q.giver_x, y=q.giver_y}) > t.protectedPickupDetourSeconds then return end
    local back, finish = readyLeg(lead, f), readyLeg(f, lead)
    local direct = leg(f, lead)
    if not back or not finish or direct == math.huge then return end
    local both = f.travel + direct + f.completion + lead.completion
    if (lead.xpValue + f.xpValue) * (lead.travel + lead.completion)
        <= lead.xpValue * both then return end
    -- Favor the existing order with an unused hearth on the return.
    local gain = lead.travel + back + finish - f.travel - direct
    if gain >= minimum then return circuitChoice(f, lead, gain) end
    return
  end
  local function saving(f, dest)
    local onward, back, drop = readyLeg(f, lead), readyLeg(lead, f), readyLeg(f, dest)
    if not onward or not back or not drop
        or f.travel + onward - lead.travel > t.protectedPickupDetourSeconds then return end
    -- Let the separate trip use the ready hearth on every leg.
    -- On the joint trip only the first crossing may spend it.
    -- Charge a return to the unlock if the other order wins.
    local across, reverse = leg(lead, dest), leg(dest, lead)
    local both = f.travel + math.max(onward + across, drop + reverse)
      + lead.completion + f.completion
    if (lead.xpValue + f.xpValue) * (lead.travel + lead.completion)
        <= lead.xpValue * both then return end
    -- Recheck the rate the next snapshot will need in order to
    -- finish at the unlock after accepting both messages.
    local forward = onward + across + lead.completion + f.completion
    if (lead.xpValue + f.xpValue) * (drop + f.completion)
        <= f.xpValue * forward then return end
    local joint = f.travel + math.max(onward, drop + reverse) + across
    local gain = lead.travel + back + drop - joint
    if gain >= t.turnInReturnSweepMinSavingsSeconds then return gain end
  end
  local best, saved, n = nil, nil, 0
  for _, id in ipairs(candidates) do
    local f = facts[id]
    if f.kind == "Accept" and not f.logEntry and f.quest.cluster_id == q.cluster_id
        and f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.travel
        and f.travel <= t.protectedPickupDetourSeconds and f.bridgeValue > 0
        and f.xpValue and capacity(f) and not blocked(f) then
      local minimum = requiredSaving(lead,f)
      local dest = minimum and destination(f, 2)
      if dest and dest.zoneId ~= lead.zoneId then
        n = n + 1
        if n > t.tripPickupLimit then return end
        local gain = saving(f, dest)
        if gain and gain >= minimum and (not saved or gain > saved or (gain == saved and id < best.questId)) then
          best, saved = f, gain
        end
      end
    end
  end
  return circuitChoice(best, lead, saved)
end

-- A delivery opening the next hub can pass another recipient.
-- Charge the extra giver and drop separately. Compare the rate on
-- that added time with the lead including the cost of its unlocks.
local function passingMessage(lead, facts, pos, ctx, bridge, capacity, blocked, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local p = s.player
  if lead.kind ~= "Interact" or not lead.logEntry or lead.logEntry.isFailed
      or #(s.questLog or {}) ~= 1 or ctx.hasClassShortcuts or lead.protectedWork
      or not pos or not pos.x or not pos.y or not pos.zoneId
      or not bridge or bridge.value <= 0 or not bridge.time or bridge.time <= 0
      or not p.xp or not p.xpMax or not lead.travel or t.horizonMaxNextSteps < 4
      or slots - 1 <= (t.questLogTightSlots or 3) then return end
  local function recipient(f, n)
    local q = f.quest
    if f.zoneId ~= pos.zoneId or not f.x or not f.y or f.travelMethod ~= "ground"
        or f.travelPenalty > 0 or f.trivial or f.isClassMilestone or f.unconfirmed
        or f.directFinish or f.exhaustedAwaitingReady or f.dropDungeonId
        or not q.xp_known or not f.xpValue or f.xpValue <= 0
        or q.dungeon_id or q.exclusive_group_id or q.giver_kind ~= "npc"
        or not q.giver_npc_id or not q.turnin_npc_id or #(q.objectives or {}) ~= 1
        or (q.giver_zone_id or q.zone_id) ~= pos.zoneId
        or (q.turnin_zone_id or q.zone_id) ~= pos.zoneId
        or #f.remainingPoints ~= n then return end
    local o, dest = q.objectives[1], f.remainingPoints[n]
    if o.kind ~= "talk" or o.source_quest_id or (o.zone_id or q.zone_id) ~= pos.zoneId
        or not o.x or not o.y or o.x ~= q.turnin_x or o.y ~= q.turnin_y
        or dest.zoneId ~= pos.zoneId or dest.x ~= o.x or dest.y ~= o.y or dest.dungeonId
        or f.remainingPoints[1].dungeonId or not samePoint(dest, f.remainingPoints[1]) then return end
    return dest
  end
  local dest = recipient(lead, 1)
  if not dest or not samePoint(dest, lead) or p.xp + lead.xpValue >= p.xpMax then return end
  local leg = circuitLegs(ctx)
  local function saving(f, drop)
    local direct, onward = leg(pos, lead), leg(f, lead)
    local carry, finish = leg(f, drop), leg(drop, lead)
    local back, reverse = leg(lead, f), leg(lead, drop)
    if math.max(direct, onward, carry, finish, back, reverse) == math.huge
        or carry >= onward or finish >= onward
        or f.travel + onward - direct > t.protectedPickupDetourSeconds
        or carry + finish - onward > t.protectedPickupDetourSeconds then return end
    local extra = math.max(0, f.travel + carry + finish - direct) + f.completion
    if f.xpValue * (direct + lead.completion + bridge.time)
        <= (lead.xpValue + bridge.value) * extra then return end
    -- Even if a replan delivers the lead first, cover returning to
    -- its recipient. Let a later separate trip end at either stop.
    local together = f.travel + math.max(carry, onward + reverse) + finish
    local separate = direct + back + carry
    local bind = s.hearthstoneLocation
    if bind and bind.zoneId and bind.x and bind.y
        and type(s.hearthCooldownSeconds) == "number" and s.hearthCooldownSeconds > 0 then
      -- A cast to the original recipient after accepting could
      -- strand the new delivery behind us.
      if t.hearthCastSeconds + leg(bind, lead) < onward then return end
      separate = separate - math.max(0, back - t.hearthCastSeconds - leg(bind, f),
        carry - t.hearthCastSeconds - leg(bind, drop))
    end
    local gain = separate - together
    if gain >= extra + t.turnInReturnSweepMinSavingsSeconds then return gain end
  end
  local best, saved, n = nil, nil, 0
  for id, f in pairs(facts) do
    if f.kind == "Accept" and not f.logEntry and f.bridgeValue == 0
        and f.travel and f.travel < lead.travel and f.x and f.y and f.zoneId == pos.zoneId
        and yardsInZone(pos.zoneId, pos.x, pos.y, f.x, f.y, ctx.zoneDims, t) <= t.townStopRadiusYards
        and f.xpValue and p.xp + lead.xpValue + f.xpValue < p.xpMax
        and #(f.quest.downstream_ids or {}) == 0 and capacity(f) and not blocked(f) then
      local drop = recipient(f, 2)
      if drop then
        n = n + 1
        if n > t.tripPickupLimit then return end
        local gain = saving(f, drop)
        if gain and (not saved or gain > saved or (gain == saved and id < best.questId)) then
          best, saved = f, gain
        end
      end
    end
  end
  return circuitChoice(best, lead, saved)
end

-- A noncombat task and two kill quests can open together at one
-- NPC. Only collect them together if either kill route independently
-- passes the task and all three can be completed before the next level.
local function campOffers(lead, facts, pos, ctx, capacity, blocked, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local log, p, q = s.questLog or {}, s.player, lead.quest
  if lead.kind ~= "Interact" or not lead.logEntry or lead.logEntry.isFailed
      or #log < 1 or #log > 2 or not pos or not pos.zoneId or not pos.x or not pos.y
      or ctx.hasClassShortcuts or not p.xp or not p.xpMax or t.horizonMaxNextSteps < 4
      or slots - (3 - #log) <= (t.questLogTightSlots or 3)
      or not q.giver_npc_id or not q.giver_x or not q.giver_y
      or #(q.objectives or {}) ~= 1 or q.objectives[1].kind ~= "interact"
      or q.objectives[1].source_quest_id or #lead.remainingPoints ~= 1
      or not lead.travel or lead.travel <= t.turnInReturnSweepMinSavingsSeconds then return end
  local home = lead.remainingPoints[1]
  if home.zoneId ~= pos.zoneId or home.dungeonId or home.x ~= q.giver_x or home.y ~= q.giver_y
      or yardsInZone(pos.zoneId, pos.x, pos.y, home.x, home.y, ctx.zoneDims, t) > t.townBatchRadiusYards then return end
  local bind = s.hearthstoneLocation
  if bind and bind.zoneId == home.zoneId and s.hearthCooldownSeconds
      and s.hearthCooldownSeconds > 0 then return end
  local function localJob(f)
    local job = f.quest
    return f.x and f.y and f.zoneId == home.zoneId and f.travelMethod == "ground"
      and f.travelPenalty == 0 and not f.directFinish and not f.exhaustedAwaitingReady
      and not f.dropDungeonId and not f.isClassMilestone and not f.unconfirmed and not f.trivial
      and f.xpValue and f.xpValue > 0 and job.xp_known and f.bridgeValue == 0
      and not job.exclusive_group_id and not job.dungeon_id and job.giver_kind == "npc"
      and job.giver_npc_id == q.giver_npc_id and job.turnin_npc_id == q.giver_npc_id
      and job.giver_x == home.x and job.giver_y == home.y
      and job.turnin_x == home.x and job.turnin_y == home.y
      and (job.giver_zone_id or job.zone_id) == home.zoneId
      and (job.turnin_zone_id or job.zone_id) == home.zoneId
  end
  if not localJob(lead) then return end
  local leg = circuitLegs(ctx)
  local out, back, pickup = leg(home, lead), leg(lead, home), leg(pos, home)
  if math.max(out, back, pickup) == math.huge or pickup > t.protectedPickupDetourSeconds
      or pickup + out - lead.travel > t.protectedPickupDetourSeconds then return end
  local priced = 0
  local function saving(f)
    local job, entry = f.quest, f.logEntry
    local count = #(job.objectives or {})
    if count < 2 or count > 3 or not localJob(f) or blocked(f)
        or not f.remainingPoints or #f.remainingPoints == 0
        or not samePoint(f.remainingPoints[#f.remainingPoints], home) then return end
    if entry then
      if entry.isFailed or f.kind ~= "Kill" or #f.remainingPoints ~= count then return end
    elseif f.kind ~= "Accept" or not samePoint(f, home)
        or #f.remainingPoints ~= count + 1 or not capacity(f) then return end
    priced = priced + 1
    if priced > t.tripPickupLimit then return end
    -- Inserting the task from a kill site and walking back costs
    -- no more than this out-and-back, in any order of the kills.
    local extra = math.huge
    for i, o in ipairs(job.objectives) do
      if o.kind ~= "kill" or o.source_quest_id or not o.x or not o.y
          or (o.zone_id or job.zone_id) ~= home.zoneId
          or (entry and objectiveComplete(entry, o, i))
          or yardsInZone(home.zoneId, o.x, o.y, lead.x, lead.y, ctx.zoneDims, t)
            > t.localFieldSweepRadiusYards then return end
      local site = {zoneId=home.zoneId, x=o.x, y=o.y}
      extra = math.min(extra, leg(site, lead) + leg(lead, site))
    end
    local gain = lead.travel + back - pickup - extra
    if gain >= t.turnInReturnSweepMinSavingsSeconds then return gain end
  end
  local best, saved, count, held, reward = nil, nil, 0, 1, lead.xpValue
  for id, f in pairs(facts) do
    if f ~= lead and f.quest.giver_npc_id == q.giver_npc_id
        and (f.logEntry or f.kind == "Accept") then
      local gain = saving(f)
      if priced > t.tripPickupLimit then return end
      if gain then
        count = count + 1
        if count > 2 then return end
        reward = reward + f.xpValue + (f.fieldXp or 0)
        if f.logEntry then
          held = held + 1
        elseif not saved or gain > saved or (gain == saved and id < best.questId) then
          best, saved = f, gain
        end
      elseif f.logEntry then return end
    end
  end
  if held == #log and count == 2 and p.xp + reward < p.xpMax then
    return circuitChoice(best, lead, saved)
  end
end

-- One local job remains before a flight to deliver a message.
-- Compare both orders through the same onward pickup. The two
-- orders end in different zones, so insist on a saving across
-- several eligible exits, without committing to any of them.
local function fieldBeforeFlight(lead, facts, pos, ctx, capacity, blocked, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local p, log = s.player, s.questLog or {}
  if lead.kind ~= "Interact" or not lead.logEntry or lead.travelMethod ~= "flight"
      or not pos or not pos.zoneId or not pos.x or not pos.y or pos.zoneId == lead.zoneId
      or #log < 1 or #log > 2 or ctx.hasClassShortcuts or lead.bridgeValue > 0
      or not p.xpMax or not p.xp or t.horizonMaxNextSteps < 4
      or slots - 1 <= (t.questLogTightSlots or 3) then return end
  local function usable(f)
    local q = f.quest
    return f.zoneId and f.x and f.y and f.travel and f.travelPenalty == 0
      and not f.trivial and not f.unconfirmed and not f.directFinish
      and not f.isClassMilestone and not f.dropDungeonId and not f.exhaustedAwaitingReady
      and not (f.logEntry and f.logEntry.isFailed) and f.xpValue and f.xpValue > 0
      and not q.dungeon_id and not q.exclusive_group_id and not blocked(f)
      and (q.giver_kind == "npc" or q.giver_kind == "object")
  end
  local q = lead.quest
  if not usable(lead) or #(q.objectives or {}) ~= 1 or q.objectives[1].kind ~= "talk"
      or q.objectives[1].source_quest_id or not q.turnin_npc_id or lead.x ~= q.turnin_x or lead.y ~= q.turnin_y
      or (q.giver_zone_id or q.zone_id) ~= pos.zoneId
      or #lead.remainingPoints ~= 1 or not samePoint(lead, lead.remainingPoints[1]) then return end
  local work
  for _, f in pairs(facts) do
    if f.zoneId == pos.zoneId and usable(f) and (f.logEntry or capacity(f)) then
      if work then return end
      work = f
    end
  end
  if not work or (work.kind ~= "Accept" and not work.isField) or work.travelMethod ~= "ground" or work.travel >= lead.travel
      or work.bridgeValue > 0 or #(work.quest.objectives or {}) ~= 1
      or p.xp + lead.xpValue + work.xpValue + (work.fieldXp or 0) >= p.xpMax then return end
  local o = work.quest.objectives[1]
  if (o.kind ~= "collect" and o.kind ~= "kill") or o.source_quest_id
      or not o.x or not o.y or (o.zone_id or work.quest.zone_id) ~= pos.zoneId then return end
  local points = work.remainingPoints
  local last = points[#points]
  if not last or last.zoneId ~= pos.zoneId or last.dungeonId or not last.x or not last.y
      or last.x ~= work.quest.turnin_x or last.y ~= work.quest.turnin_y then return end
  local pickup = work.kind == "Accept"
  if pickup then
    if #log ~= 1 or work.logEntry or #points ~= 2 or points[1].dungeonId
        or points[1].zoneId ~= pos.zoneId or not points[1].x or not points[1].y then return end
  elseif not work.isField or #log ~= 2 or not work.logEntry or #points ~= 1 then return end
  local exits = {}
  for _, f in pairs(facts) do
    if f.kind == "Accept" and not f.logEntry and f.travelMethod == "flight"
        and f.zoneId ~= pos.zoneId and f.remainingTravel and usable(f) and capacity(f) then
      exits[#exits+1] = f
    end
  end
  local count = math.min(#exits, t.tripPickupLimit or 0)
  if count < 2 then return end
  table.sort(exits, function(a, b)
    if a.travel == b.travel then return a.questId < b.questId end
    return a.travel < b.travel
  end)
  local leg = circuitLegs(ctx)
  local site = pickup and points[1] or work
  local field = leg(work, site) + leg(site, last)
  local direct, approach = leg(pos, lead), leg(pos, work)
  -- The return flight is avoidable if the player skips this job.
  -- For a new offer, limit the work to the time it would take
  -- to deliver the message and fly back to the field site.
  if pickup then
    local back = leg(lead, site)
    if back == math.huge or work.completion > direct + back then return end
  end
  local localFirst = approach + field + leg(last, lead)
  local sendFirst = direct + leg(lead, work) + field
  if pickup then
    sendFirst = math.min(sendFirst, approach + leg(work, lead) + leg(lead, site) + leg(site, last))
  end
  if math.max(localFirst, sendFirst, direct) == math.huge then return end
  local delay = math.max(0, localFirst - direct) + work.completion
  local saving = math.huge
  for i=1,count do
    local f = exits[i]
    local after, before = leg(lead, f), leg(last, f)
    if math.max(after, before) == math.huge then return end
    local gain = sendFirst + before - localFirst - after
    if gain < t.turnInReturnSweepMinSavingsSeconds
        or work.xpValue * (after + f.remainingTravel + f.completion)
          <= (f.xpValue + f.bridgeValue) * delay then return end
    saving = math.min(saving, gain)
  end
  return circuitChoice(work, lead, saving)
end

-- A flight to a field quest can also carry a local message to
-- the town where the quest starts and ends. Compare both orders
-- through the recipient, including the walk between the NPCs.
local function flightDelivery(lead, facts, pos, ctx, capacity, blocked, candidates, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local player = s.player
  if lead.kind ~= "Accept" or lead.travelMethod ~= "flight" or not lead.travel
      or not lead.remainingTravel or not pos or not pos.zoneId or not pos.x or not pos.y
      or pos.zoneId == lead.zoneId or ctx.hasClassShortcuts or #(s.questLog or {}) > 0
      or slots - 2 <= t.questLogTightSlots or t.horizonMaxNextSteps < 4
      or not player.xp or not player.xpMax or player.xpMax <= 0 then return end
  local stops = circuitStops(lead)
  if not stops or #stops ~= 3 or not samePoint(stops[3], lead) then return end
  local job, obj = lead.quest, lead.quest.objectives[1]
  if not job.giver_npc_id or job.giver_npc_id ~= job.turnin_npc_id or job.xp_known == false
      or obj.source_quest_id or (obj.kind ~= "kill" and obj.kind ~= "collect") then return end
  local reward = lead.xpValue + (lead.fieldXp or 0)
  local cost = lead.travel + lead.remainingTravel + lead.completion
  local function offer(f)
    local q = f.quest
    if f.kind ~= "Accept" or f.zoneId ~= pos.zoneId or f.travelMethod ~= "ground" or not f.travel
        or f.logEntry or f.travel >= lead.travel or f.travelPenalty > 0 or not f.x or not f.y
        or f.trivial or f.unconfirmed or f.isClassMilestone or f.dropDungeonId
        or q.dungeon_id or q.exclusive_group_id or q.giver_kind ~= "npc"
        or not q.giver_npc_id or not q.turnin_npc_id or not q.turnin_x or not q.turnin_y
        or (q.turnin_zone_id or q.zone_id) ~= lead.zoneId or q.xp_known == false
        or not f.xpValue or f.xpValue <= 0 or player.xp + reward + f.xpValue >= player.xpMax
        or #(q.objectives or {}) ~= 1 or q.objectives[1].kind ~= "talk"
        or q.objectives[1].source_quest_id or #f.remainingPoints ~= 2
        or not capacity(f) or blocked(f)
        or yardsInZone(pos.zoneId, pos.x, pos.y, f.x, f.y, ctx.zoneDims, t)
          > t.townSweepRadiusYards then return end
    local dest = {zoneId=lead.zoneId, x=q.turnin_x, y=q.turnin_y}
    for _, point in ipairs(f.remainingPoints) do
      if point.dungeonId or not samePoint(point, dest) then return end
    end
    if yardsInZone(lead.zoneId, dest.x, dest.y, lead.x, lead.y, ctx.zoneDims, t)
        <= t.townSweepRadiusYards then return dest end
  end
  local leg = circuitLegs(ctx)
  local function saving(f, dest)
    local via, method, fx, risk = legSeconds(f, lead, nil, ctx, true)
    if not via or method ~= "flight" or fx or (risk or 0) > 0 then return end
    local walk, back, onward = leg(lead, dest), leg(lead, f), leg(f, dest)
    local field, home = leg(lead, stops[2]), leg(stops[2], lead)
    if math.max(walk, back, onward, field, home) == math.huge then return end
    -- The message must beat the field job's rate on the added
    -- time for the planned trip, without credit for any unlock.
    local delay = math.max(0, f.travel + via + walk - lead.travel) + f.completion
    if f.xpValue * cost <= (reward + lead.bridgeValue) * delay then return end
    -- Replanning may deliver before accepting the field job,
    -- before doing it, or after the return. Even the slowest
    -- of these orders must win through the same final recipient.
    local loop = field + home
    local separate = lead.travel + loop + back + onward
    -- A cooling hearth can return during the field trip. Give
    -- the separate route its best later use, without promising
    -- a cast or repricing on each tick of the cooldown.
    local bind = s.hearthstoneLocation
    if bind and bind.zoneId and bind.x and bind.y
        and type(s.hearthCooldownSeconds) == "number" and s.hearthCooldownSeconds > 0 then
      local function credit(seconds, target)
        local tail = leg(bind, target)
        return seconds - t.hearthCastSeconds - tail
      end
      separate = separate - math.max(0, credit(field, stops[2]), credit(home, lead),
        credit(back, f), credit(onward, dest))
    end
    local together = f.travel + math.max(
      onward + leg(dest, lead) + loop,
      via + walk + leg(dest, stops[2]) + home,
      via + loop) + walk
    local gain = separate - together
    if gain >= delay + t.turnInReturnSweepMinSavingsSeconds then return gain end
  end
  local best, saved, priced = nil, nil, 0
  for _, id in ipairs(candidates) do
    local f = facts[id]
    local dest = offer(f)
    if dest then
      priced = priced + 1
      if priced > t.tripPickupLimit then return end
      local gain = saving(f, dest)
      if gain and (not saved or gain > saved or (gain == saved and id < best.questId)) then
        best, saved = f, gain
      end
    end
  end
  return circuitChoice(best, lead, saved)
end

-- On a long crossing, a flight to a courier before departure can
-- avoid a second round trip from the destination. Compare routes
-- to the original giver. Charge the full onward trip even if the
-- hearth is ready now. A later return may use it instead.
local function crossingDelivery(lead, facts, pos, ctx, capacity, blocked, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local p = s.player
  if lead.kind ~= "Accept" or (lead.travelMethod ~= "boat" and lead.travelMethod ~= "zeppelin")
      or not pos or not pos.x or not pos.y or lead.zoneId == pos.zoneId
      or not lead.travel or not lead.remainingTravel or not p.xp or not p.xpMax
      or #(s.questLog or {}) > 0 or ctx.hasClassShortcuts
      or slots - 2 <= (t.questLogTightSlots or 3) or t.horizonMaxNextSteps < 3 then return end

  -- Only cancel out the field job in both orders if it returns to
  -- this giver and needs no shortcut. Otherwise doing it first
  -- might already take the player toward the courier.
  local stops = circuitStops(lead)
  if not stops or #stops ~= 3 or stops[2].zoneId ~= lead.zoneId
      or not samePoint(stops[3], lead) then return end
  local leg = circuitLegs(ctx)
  if leg(lead, stops[2]) == math.huge or leg(stops[2], lead) == math.huge then return end
  local reward = lead.xpValue + (lead.fieldXp or 0)
  local cost = lead.travel + lead.completion + lead.remainingTravel
  local function recipient(f)
    local q = f.quest
    if f.kind ~= "Accept" or f.travelMethod ~= "flight" or not f.travel
        or f.travel >= lead.travel or f.travelPenalty > 0 or not f.x or not f.y
        or f.zoneId == pos.zoneId or f.zoneId == lead.zoneId
        or f.trivial or f.unconfirmed or f.isClassMilestone or f.dropDungeonId
        or q.dungeon_id or q.exclusive_group_id or q.giver_kind ~= "npc"
        or not q.turnin_x or not q.turnin_y or (q.turnin_zone_id or q.zone_id) ~= lead.zoneId
        or not f.xpValue or f.xpValue <= 0 or (f.bridgeValue or 0) <= 0
        or p.xp + reward + f.xpValue >= p.xpMax
        or #(q.objectives or {}) ~= 1 or q.objectives[1].kind ~= "talk"
        or #f.remainingPoints ~= 2 or not capacity(f) or blocked(f) then return end
    local dest = {zoneId=lead.zoneId, x=q.turnin_x, y=q.turnin_y}
    for _,pt in ipairs(f.remainingPoints) do
      if pt.dungeonId or not samePoint(pt, dest) then return end
    end
    if yardsInZone(dest.zoneId, dest.x, dest.y, lead.x, lead.y, ctx.zoneDims, t)
        <= t.clusterRadiusYards then return dest end
  end
  local function gain(f, dest)
    local onward, _, fx, _, risk = splitLeg(f, dest, nil, ctx, true, false)
    local transfer, method, tf, tr = legSeconds(dest, lead, nil, ctx, true)
    local back, _, bf, br = legSeconds(lead, f, nil, ctx, true)
    if not onward or not transfer or not back or method ~= "ground"
        or fx or tf or bf or (risk or 0)>0 or (tr or 0)>0 or (br or 0)>0
        or transfer > t.protectedPickupDetourSeconds then return end
    local joint = f.travel + onward + transfer
    local delay = math.max(0, joint - lead.travel) + f.completion
    local value = reward + lead.bridgeValue
    if f.xpValue * cost <= value * delay or joint + f.completion >= cost then return end
    -- Favor the original order by counting only the trip back to
    -- the courier. Give it the onward crossing for free.
    local saving = lead.travel + back - joint
    if saving >= delay + t.turnInReturnSweepMinSavingsSeconds then return saving end
  end
  local best, saved, n = nil, nil, 0
  for id, f in pairs(facts) do
    local dest = recipient(f)
    if dest then
      n = n + 1
      if n > t.tripPickupLimit then return end
      local win = gain(f, dest)
      if win and (not saved or win > saved or (win == saved and id < best.questId)) then
        best, saved = f, win
      end
    end
  end
  return circuitChoice(best, lead, saved)
end

-- Take a local field quest before making a remote delivery if the
-- delivery sets up the field trip. Price the return to the giver and
-- allow either order of the two sites after the hand-in.
local function fieldOnReturn(lead, facts, pos, ctx, capacity, blocked, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local p = s.player
  if not lead.logEntry or lead.kind ~= "Interact" or #(s.questLog or {}) ~= 1
      or not pos or not pos.x or not pos.y or pos.zoneId == lead.zoneId
      or lead.trivial or lead.unconfirmed or lead.directFinish or lead.exhaustedAwaitingReady
      or lead.isClassMilestone or lead.quest.dungeon_id or lead.dropDungeonId
      or not lead.xpValue or lead.xpValue <= 0 or lead.bridgeValue > 0
      or lead.travelPenalty > 0 or not lead.travel or not lead.x or not lead.y
      or not p.xpMax or not p.xp or p.xp + lead.xpValue >= p.xpMax
      or not lead.quest.turnin_x or not lead.quest.turnin_y
      or lead.x ~= lead.quest.turnin_x or lead.y ~= lead.quest.turnin_y
      or lead.zoneId ~= (lead.quest.turnin_zone_id or lead.quest.zone_id)
      or #lead.remainingPoints ~= 1 or not samePoint(lead, lead.remainingPoints[1])
      or lead.remainingPoints[1].dungeonId or t.horizonMaxNextSteps < 4
      or slots - 1 <= (t.questLogTightSlots or 3) then return end
  local function price(a, b)
    local cost, mode, spent, risk = legSeconds(a, b, nil, ctx, true)
    if cost and not spent and (risk or 0) == 0
        and (mode == "ground" or mode == "flight" or mode == "portal") then
      return cost
    end
    return math.huge
  end
  local function saving(f, a, b)
    local direct, pickup, send = price(pos, lead), price(pos, f), price(f, lead)
    local back = price(lead, f)
    if math.max(direct, pickup, send, back) == math.huge then return end
    local delay = math.max(0, pickup + send - direct)
    if delay > f.completion or delay + t.turnInReturnSweepMinSavingsSeconds >= direct then return end
    local fromA, fromB = price(a, b) + price(b, f), price(b, a) + price(a, f)
    local toA, toB = price(f, a), price(f, b)
    local viaA, viaB = price(lead, a), price(lead, b)
    if math.max(fromA, fromB, toA, toB, viaA, viaB) == math.huge
        or (viaA >= toA and viaB >= toB) then return end
    -- Compare the cheapest separate loop to the costlier of the
    -- two orders after delivery. Both end back at the field giver.
    local separate = back + math.min(toA + fromA, toB + fromB)
    local joint = delay + math.max(viaA + fromA, viaB + fromB)
    local gain = separate - joint
    if gain >= delay + t.turnInReturnSweepMinSavingsSeconds then return gain end
  end
  local best, saved, n = nil, nil, 0
  for id, f in pairs(facts) do
    local q = f.quest
    if f.kind == "Accept" and not f.logEntry and f.zoneId == pos.zoneId
        and not f.trivial and not f.unconfirmed and not f.isClassMilestone
        and not f.directFinish and not f.dropDungeonId and not f.exhaustedAwaitingReady
        and not q.dungeon_id and not q.exclusive_group_id and q.giver_kind == "npc"
        and f.travelMethod == "ground" and f.travelPenalty == 0 and f.travel and f.travel < lead.travel
        and f.x and f.y and f.xpValue and f.xpValue >= lead.xpValue
        and p.xp + f.xpValue + (f.fieldXp or 0) + lead.xpValue < p.xpMax
        and yardsInZone(pos.zoneId, pos.x, pos.y, f.x, f.y, ctx.zoneDims, t) <= t.townSweepRadiusYards
        and q.turnin_x == f.x and q.turnin_y == f.y and (q.turnin_zone_id or q.zone_id) == f.zoneId
        and #f.remainingPoints == 3 and samePoint(f, f.remainingPoints[3])
        and not f.remainingPoints[3].dungeonId and #(q.objectives or {}) == 2
        and capacity(f) and not blocked(f) then
      local a, b = f.remainingPoints[1], f.remainingPoints[2]
      local function site(x, o)
        return o.x and o.y and x.zoneId and x.zoneId ~= pos.zoneId and x.x and x.y and not x.dungeonId
          and (o.kind == "kill" or o.kind == "collect")
      end
      if site(a, q.objectives[1]) and site(b, q.objectives[2]) and a.zoneId ~= b.zoneId then
        n = n + 1
        if n > t.tripPickupLimit then return end
        local gain = saving(f, a, b)
        if gain and (not saved or gain > saved or (gain == saved and id < best.questId)) then
          best, saved = f, gain
        end
      end
    end
  end
  return circuitChoice(best, lead, saved)
end

-- One open field job, all payments in the same town. An immediate
-- return must still leave town and come back. Give it free travel
-- within both groups. Charge the field pass for every possible
-- objective order and enough travel to finish at any recipient.
local function campBounds(jobs, sites, lead, count, pos, ctx, leg, credit, reward)
  local snap, t = ctx.snapshot, ctx.tuning
  local bind = snap.hearthstoneLocation
  if count ~= #sites - 1 or not credit or (bind and (bind.zoneId == pos.zoneId
      or not snap.hearthAvailable or snap.hearthCooldownSeconds ~= 0)) then return end
  local work, player = sites[1], snap.player
  local observations = work.fieldXp and t.soloObservations
  local samples = observations and observations.killXp
  local unknown = 0
  local kind
  for i,o in ipairs(work.quest.objectives) do
    if not objectiveComplete(work.logEntry,o,i) then
      if o.source_quest_id or (kind and kind ~= o.kind) then return end
      kind = o.kind
      if kind == "kill" then
        local progress = (work.logEntry.objectives or {})[i]
        local need = progress and progress.need
        if not need or need <= 0 or not player.level then return end
        if need ~= o.count or not samples
            or not samples[table.concat({work.questId,i,player.level}, ":")] then
          unknown = unknown + math.max(0,need - (progress.have or 0))
        end
      end
    end
  end
  -- With no samples, a level gained mid-camp can promote the
  -- same return we just deferred. Leave room for Classic same-level
  -- kill XP and available rest. This never adds XP to the score.
  if unknown > 0 then
    local earned = unknown * (45 + 5 * player.level)
    local rest = math.min(earned, player.restedXp or 0)
    if player.xp + reward + earned + rest >= player.xpMax then return end
  end
  local out, back, across, waiting = math.huge, math.huge, 0, 0
  for _,job in ipairs(jobs) do
    local f,town = job[1],job[#job]
    if not f.quest.xp_known or f.logEntry.isFailed
        or yardsInZone(pos.zoneId,lead.x,lead.y,town.x,town.y,ctx.zoneDims,t)
          > t.turnInBlockRadiusYards then return end
    if f ~= work then waiting = math.max(waiting,credit(f)) end
    for _,other in ipairs(jobs) do
      across = math.max(across,leg(town,other[#other]))
    end
    for i=1,count do
      out = math.min(out,leg(town,sites[i]))
      back = math.min(back,leg(sites[i],town))
    end
  end
  -- The next site is fixed. At most three more can follow, so
  -- check at most six orders. Only the temporary array is permuted.
  local function longest(at,depth)
    local cost = 0
    if depth == count then
      for _,job in ipairs(jobs) do cost = math.max(cost,leg(at,job[#job])) end
    else
      for i=depth+1,count do
        sites[i],sites[depth+1] = sites[depth+1],sites[i]
        local v = sites[depth+1]
        cost = math.max(cost,leg(at,v)+longest(v,depth+1))
        sites[i],sites[depth+1] = sites[depth+1],sites[i]
      end
    end
    return cost
  end
  local usual = leg(pos,lead) + out + back
  -- Include the walk back to the original recipient even if
  -- all payments happen in the least convenient order.
  local joint = leg(pos,work) + longest(work,1) + #jobs * across + waiting
  return usual,joint
end

-- A ready hand-in can outrank every higher-level field objective.
-- Compare finishing the held jobs at one town with going back now.
-- Keep each job's chosen objective first. Re-evaluate after progress.
local function townReturn(lead, facts, pos, ctx, protected, candidates, levelReturn, credit)
  local tuning, snap = ctx.tuning, ctx.snapshot
  local log, player = snap.questLog or {}, snap.player
  -- Polishing only sees the next action of each quest. An already
  -- selected field job can lose to a short walk to town even when
  -- that creates a second trip. Test that alternative too.
  local preserve
  if lead.isField and not levelReturn and #log == 2 and lead.logEntry
      and #(lead.quest.objectives or {}) >= 3 and #lead.remainingPoints >= 2 then
    local other = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
    if not other or other.kind ~= "TurnIn" then return end
    preserve, lead = lead, other
  end
  if lead.kind ~= "TurnIn" or not pos or not pos.x or not pos.y or not lead.travel
      or lead.travel <= tuning.turnInReturnSweepMinSavingsSeconds
      or #log < 2 or #log > math.min(4, tuning.horizonMaxNextSteps)
      or not lead.x or not lead.y or lead.zoneId ~= pos.zoneId
      or yardsInZone(pos.zoneId, pos.x, pos.y, lead.x, lead.y, ctx.zoneDims, tuning) <= tuning.townBatchRadiusYards
      or not player.xp or not player.xpMax or player.xpMax <= 0 then return end
  -- Only delay a level for one last protected site right here,
  -- with either hand-in sufficient to level at the same town.
  if levelReturn and (not protected or #log ~= 2 or lead.bridgeValue > 0
      or player.xp + (lead.xpValue or 0) < player.xpMax) then return end
  -- With just two jobs, the field work can still be a single
  -- camp even if the hand-ins fall outside the normal block. Keep
  -- the same price, level and faster-offer tests below.
  local priceLeg
  local function heldCamp(f, left, stops)
    if #log ~= 2 or levelReturn or ctx.hasClassShortcuts or not f.isField
        or not lead.logEntry or lead.logEntry.isFailed or f.logEntry.isFailed
        or left + 1 > tuning.horizonMaxNextSteps or f.travel >= lead.travel then return end
    local a, b = lead.quest, f.quest
    if (a.giver_kind ~= "npc" and a.giver_kind ~= "object")
        or (b.giver_kind ~= "npc" and b.giver_kind ~= "object")
        or a.xp_known == false or b.xp_known == false or not hasCombatObjective(a) then return end
    if left == 1 then
      -- Object starters are confirmed in the log. Unlike a new
      -- pickup, neither giver requires a visit on this trip.
      if a.giver_kind ~= "object" and b.giver_kind ~= "object" then return end
    elseif yardsInZone(pos.zoneId, lead.x, lead.y, b.turnin_x, b.turnin_y,
        ctx.zoneDims, tuning) > tuning.townSweepRadiusYards then
      -- Separate recipients can still share one return when the
      -- field job pays out directly on the way to the ready reward.
      if left ~= 2 or #(a.downstream_ids or {}) > 0 or #(b.downstream_ids or {}) > 0
          or not (a.xp_known and b.xp_known) then return end
      priceLeg = circuitLegs(ctx)
      local last, pay = stops[left], stops[left+1]
      local direct = priceLeg(last, lead)
      local via = priceLeg(last, pay) + priceLeg(pay, lead)
      if direct == math.huge or via - direct > tuning.protectedPickupDetourSeconds then return end
      -- A hearth that comes back between objectives can make the
      -- ready reward win mid-camp. Check the best later cast now.
      local bind = snap.hearthstoneLocation
      if bind and bind.zoneId and bind.x and bind.y
          and type(snap.hearthCooldownSeconds) == "number" and snap.hearthCooldownSeconds > 0 then
        local home = tuning.hearthCastSeconds + priceLeg(bind, lead)
        if home < math.max(lead.travel, priceLeg(f, lead), direct) then return end
      end
    end
    local kind
    for i, obj in ipairs(b.objectives or {}) do
      if not objectiveComplete(f.logEntry, obj, i) then
        if obj.source_quest_id or (kind and kind ~= obj.kind)
            or yardsInZone(pos.zoneId, f.x, f.y, obj.x, obj.y, ctx.zoneDims, tuning)
              > tuning.campOverlapRadiusYards then return end
        -- With two objectives the next one is determined. With
        -- more, require one location regardless of their order.
        if left > 2 and (obj.x ~= f.x or obj.y ~= f.y) then return end
        kind = obj.kind
      end
    end
    return true
  end
  local fieldStops, spread
  local jobs, at, stride = {}, {}, {}
  -- Mixed-radix progress key. Each job has a digit for its next
  -- stop, including the state after its last stop.
  local states, count, reward, ready = 1, 0, 0, nil
  for i, entry in ipairs(log) do
    local f = facts[entry.questId]
    if not f or not f.logEntry or f.trivial or f.unconfirmed or f.isClassMilestone
        or f.directFinish or f.dropDungeonId or f.exhaustedAwaitingReady
        or f.travelPenalty > 0 or f.travelMethod ~= "ground"
        or not f.xpValue or f.xpValue <= 0 then return end
    local q = f.quest
    -- A held, payable branch can be the witness for keeping
    -- independent field work first. Neither job is a pickup.
    if q.dungeon_id or (q.exclusive_group_id and not (preserve and f == lead))
        or not q.turnin_x or not q.turnin_y
        or (q.turnin_zone_id or q.zone_id) ~= pos.zoneId then return end
    local stops, left = {f}, 0
    if f.kind == "TurnIn" then
      if not entry.readyToTurnIn then return end
    else
      if not f.isField or not f.travel or (protected and not f.protectedWork) then return end
      for k, obj in ipairs(q.objectives or {}) do
        if not objectiveComplete(entry, obj, k) then
          if (obj.kind ~= "kill" and obj.kind ~= "collect")
              or not obj.x or not obj.y or (obj.zone_id or q.zone_id) ~= pos.zoneId then return end
          left = left + 1
        end
      end
      if left < 1 or left ~= #f.remainingPoints then return end
      for _, p in ipairs(f.remainingPoints) do stops[#stops+1] = p end
      count = count + left
    end
    for _, p in ipairs(stops) do
      if p.zoneId ~= pos.zoneId or not p.x or not p.y or p.dungeonId then return end
    end
    local finish = stops[#stops]
    if finish.x ~= q.turnin_x or finish.y ~= q.turnin_y then return end
    local inBlock = samePoint(finish, lead) or (protected
      and yardsInZone(pos.zoneId, lead.x, lead.y, finish.x, finish.y,
        ctx.zoneDims, tuning) <= tuning.turnInBlockRadiusYards)
    if left == 0 and not inBlock then
      -- A short last objective can fall below the protected block
      -- threshold. Nearby recipients still qualify if the full
      -- comparison below pays for the spread between them.
      spread = true
    elseif f == preserve or ((not inBlock or left > 2) and not heldCamp(f, left, stops)) then
      -- The remaining sites can change order after each objective.
      -- Require a saving even for the worst continuation.
      if fieldStops or left == 0 or #(q.objectives or {}) < 3 or levelReturn
          or ctx.hasClassShortcuts then return end
      fieldStops = stops
    end
    reward = reward + f.xpValue + (f.fieldXp or 0)
    if f == lead then ready = i end
    jobs[i], at[i], stride[i] = stops, 1, states
    states = states * (#stops + 1)
  end
  if spread and not fieldStops then return end
  if not ready or count == 0 or count > math.min(4, tuning.horizonMaxNextSteps) then return end
  if not levelReturn and player.xp + reward >= player.xpMax then
    -- The log can level us but the ready reward alone cannot.
    -- Try one last nearby job for this same NPC. Compare through
    -- both payments, even giving the separate trip a ready stone
    -- on every leg. Replan after the field action.
    if #jobs < 3 or not protected or snap.questLogStatus ~= "trusted"
        or not snap.hearthWasRead or not snap.hearthstoneLocation
        or not FG or not FG.TravelRouter or not FG.TravelRouter.PriceLeg
        or not FG.TravelRouter.FlightSetSignature or ctx.hasClassShortcuts
        or fieldStops or count ~= #jobs - 1 or lead.bridgeValue > 0
        or player.xp + lead.xpValue >= player.xpMax or not credit or credit(lead) > 0 then return end
    local best, shortest, saved
    local price, direct = carryPrice(ctx)
    for _, stops in ipairs(jobs) do
      local f = stops[1]
      local q = f.quest
      if f.logEntry.isFailed or not q.xp_known or f.dropReserve or q.class_id or q.class_ids
          or q.giver_kind ~= "npc" or not q.turnin_npc_id or (f.fieldXp or 0) > 0 or q.is_group
          or (f ~= lead and #stops ~= 2) then return end
      local obj = q.objectives and q.objectives[f.objectiveIndex]
      if f ~= lead and obj and not obj.source_quest_id and obj.verb ~= "buy"
          and q.turnin_npc_id == lead.quest.turnin_npc_id and samePoint(stops[2], lead)
          and f.travel < lead.travel and player.xp + lead.xpValue + f.xpValue >= player.xpMax then
        local joint = price(pos, f) + price(f, lead)
        local apart = direct(pos, lead) + direct(lead, f) + direct(f, lead)
        local gain = apart - joint
        local time = joint + f.completion + lead.completion
        if apart < math.huge and gain >= tuning.tacticalDetourSeconds + f.completion
            and (not best or time < shortest or (time == shortest and f.questId < best.questId)) then
          best, shortest, saved = f, time, gain
        end
      end
    end
    if best then
      best.finishCamp = true
      return circuitChoice(best, lead, saved)
    end
    return
  end
  if levelReturn then
    local field = jobs[3 - ready][1]
    local function atLevel(job)
      local level = job.quest.quest_level or job.quest.level
      return level and level >= player.level
    end
    if count ~= 1 or not atLevel(lead) or not atLevel(field)
        or field.travel > tuning.protectedPickupDetourSeconds
        or player.xp + field.xpValue < player.xpMax
        or (field.fieldXp or 0) > 0 then return end
  end

  -- Cache the cheapest continuation by current stop and progress
  -- through each quest. Charge the field-first order for reaching
  -- any possible final recipient. Allow the immediate return to
  -- finish anywhere for free.
  priceLeg = priceLeg or circuitLegs(ctx)
  local uncertain = false
  local function leg(a, b)
    local cost = priceLeg(a, b)
    if cost == math.huge then uncertain = true end
    return cost
  end
  local function price(first, cover)
    local memo = {}
    local function advance(i, code)
      local k = at[i]
      local x = jobs[i][k]
      local row = memo[x]
      if not row then row = {} memo[x] = row end
      if row[code] then return row[code] end
      at[i] = k + 1
      local best, done = math.huge, true
      for j, job in ipairs(jobs) do
        local y = job[at[j]]
        if y then
          done = false
          best = math.min(best, leg(x, y) + advance(j, code + stride[j]))
        end
      end
      if done then
        best = 0
        if cover then
          for _, job in ipairs(jobs) do best = math.max(best, leg(x, job[#job])) end
        end
      end
      at[i] = k
      row[code] = best
      return best
    end
    local cost, pick = math.huge, nil
    for i, job in ipairs(jobs) do
      local f = job[1]
      if first == i or (not first and f.isField and f.travel < lead.travel) then
        local t = leg(pos, f) + advance(i, stride[i])
        if t < cost or (t == cost and pick and f.questId < pick.questId) then
          cost, pick = t, f
        end
      end
    end
    return cost, pick
  end
  local usual, joint, first
  if fieldStops then
    usual, joint = campBounds(jobs, fieldStops, lead, count, pos, ctx, leg, credit, reward)
    if not usual then return end
    first = fieldStops[1]
  else
    usual = price(ready, false)
    if uncertain or usual == math.huge then return end
    joint, first = price(nil, true)
  end
  if uncertain or not first or usual - joint < tuning.turnInReturnSweepMinSavingsSeconds then return end
  -- Even charging all the field time again at the current level,
  -- the saved return must cover the delay with margin.
  if levelReturn and usual - joint < first.completion + tuning.turnInReturnSweepMinSavingsSeconds then return end
  -- Even a shorter route can delay a level when the return gives
  -- access to an easier job. Charge the town option its full trip
  -- and give the held job free travel plus all its unlock credit.
  local level = first.quest.quest_level or first.quest.level
  if level and level >= player.level + 2 then
    local rate = (first.xpValue + (first.fieldXp or 0) + first.bridgeValue)
      / math.max(1, first.completion)
    local priced = 0
    for _, id in ipairs(candidates) do
      local offer = facts[id]
      if offer.kind == "Accept" and offer.zoneId == lead.zoneId
          and (offer.quest.quest_level or offer.quest.level or math.huge) < level
          and offer.xpValue and offer.xpValue > 0 and not offer.trivial
          and not offer.unconfirmed and not offer.quest.exclusive_group_id
          and not offer.quest.dungeon_id and offer.quest.giver_kind == "npc"
          and offer.x and offer.y and offer.remainingTravel
          and offer.xpValue / math.max(1, offer.completion + offer.remainingTravel) > rate
          and yardsInZone(pos.zoneId, lead.x, lead.y, offer.x, offer.y,
            ctx.zoneDims, tuning) <= tuning.townBatchRadiusYards then
        local trip = circuitStops(offer)
        if trip then
          priced = priced + 1
          if priced > tuning.tripPickupLimit then return end
          local cost, prev = offer.completion, lead
          for _, point in ipairs(trip) do
            if point.zoneId ~= pos.zoneId then cost = math.huge break end
            cost, prev = cost + priceLeg(prev, point), point
          end
          if offer.xpValue / math.max(1, cost) > rate then return end
        end
      end
    end
  end
  if #first.remainingPoints > 1 and #(first.quest.objectives or {}) >= 3 then
    first.finishCamp = true
  end
  return circuitChoice(first, lead, usual - joint)
end

-- A second courier can use a scheduled crossing already justified by
-- the selected hub or a held delivery. Price both orders through the
-- second recipient, including the walk back if it is served first.
local function sharedSailing(lead, facts, pos, ctx, capacity, blocked, candidates, slots)
  local snap, tuning = ctx.snapshot, ctx.tuning
  local log, p = snap.questLog or {}, snap.player
  if #log > 1 or not pos or not pos.x or not pos.y or not p.xp
      or not p.xpMax or p.xpMax <= 0 or tuning.horizonMaxNextSteps < 1 then return end
  local start = #log == 0
  if slots - (start and 2 or 1) <= (tuning.questLogTightSlots or 3) then return end
  if start then
    if lead.kind ~= "Accept"
        or lead.zoneId ~= pos.zoneId or lead.travelMethod ~= "ground"
        or not lead.travel or lead.isClassMilestone or lead.quest.dungeon_id
        or not lead.xpValue or p.xp + lead.xpValue >= p.xpMax
        or not capacity(lead) or blocked(lead) then return end
  elseif not lead.logEntry or lead.kind ~= "Interact"
      or (lead.travelMethod ~= "boat" and lead.travelMethod ~= "zeppelin") then return end
  local function near(a, b, radius)
    return a.zoneId == b.zoneId and a.x and a.y and b.x and b.y
      and yardsInZone(a.zoneId, a.x, a.y, b.x, b.y, ctx.zoneDims, tuning) <= radius
  end
  local function recipient(f)
    local q = f.quest
    if f.unconfirmed or f.trivial or f.isClassMilestone or f.dropDungeonId
        or f.exhaustedAwaitingReady or f.directFinish or f.travelPenalty > 0
        or not f.xpValue or f.xpValue <= 0 or q.dungeon_id or q.exclusive_group_id
        or q.giver_kind ~= "npc" or not q.turnin_x or not q.turnin_y
        or not q.objectives or #q.objectives ~= 1 or q.objectives[1].kind ~= "talk"
        or (q.giver_zone_id or q.zone_id) ~= pos.zoneId then return end
    local dest = {zoneId=q.turnin_zone_id or q.zone_id, x=q.turnin_x, y=q.turnin_y}
    if not dest.zoneId or dest.zoneId == pos.zoneId then return end
    if #f.remainingPoints ~= (f.kind == "Accept" and 2 or 1) then return end
    for _, point in ipairs(f.remainingPoints) do
      if not samePoint(point, dest) or point.dungeonId then return end
    end
    return dest
  end
  local a = recipient(lead)
  if start and not a then
    -- The travel polish can lead with a closer member of the same
    -- hub. Require a unique nearby delivery in the selected slice.
    local localJob
    for _, id in ipairs(candidates) do
      local f = facts[id]
      if f.cluster == lead.cluster and f.kind == "Accept" and f.travelMethod == "ground"
          and f.travel and f.travel < lead.travel and not blocked(f) and capacity(f)
          and near(pos, f, tuning.townBatchRadiusYards) then
        local dest = recipient(f)
        if dest then
          if localJob then return end
          localJob, a = f, dest
        end
      end
    end
    if localJob then lead = localJob end
  end
  if not a or (not start and not samePoint(lead, a))
      or (start and not near(pos, lead, tuning.townBatchRadiusYards)) then return end
  local function price(x, y, method)
    if samePoint(x, y) and method == "ground" then return 0 end
    local t, m, fx, risk = legSeconds(x, y, nil, ctx, true)
    if t and m and not fx and (risk or 0) == 0
        and (m == method or (not method and (m == "boat" or m == "zeppelin"))) then
      return t, m
    end
  end
  local from = start and lead or pos
  local direct, mode = price(from, a)
  if not direct or (not start and mode ~= lead.travelMethod) then return end
  local limit = tuning.protectedPickupDetourSeconds
  local rate = (lead.xpValue + lead.bridgeValue) / math.max(1, direct + lead.completion)
  local best, saved, n = nil, nil, 0
  for id, f in pairs(facts) do
    if f ~= lead and f.kind == "Accept" and not f.logEntry and f.travelMethod == "ground"
        and near(f, pos, tuning.townBatchRadiusYards) and capacity(f) and not blocked(f)
        and (not start or (f.travel and f.travel < lead.travel and f.travel <= limit)) then
      local b = recipient(f)
      if b and near(a, b, tuning.turnInBlockRadiusYards)
          and p.xp + lead.xpValue + f.xpValue < p.xpMax then
        n = n + 1
        if n > tuning.tripPickupLimit then return end
        local via = start and lead or f
        local approach = price(pos, f, "ground")
        local link = 0
        if start then link = price(f, lead, "ground") end
        local first, second = price(via, a, mode), price(via, b, mode)
        local across, back = price(a, b, "ground"), price(b, a, "ground")
        local later = price(f, b, mode)
        -- Before either accept, both the insertion and the next
        -- pickup from the new giver must pass the detour test.
        local detour = approach and link and approach + link - (start and lead.travel or 0)
        if detour and first and second and across and back and later
            and detour + first <= direct + limit and link + second <= later + limit then
          local reverse = price(a, f, mode)
          local joint = detour + math.max(first + across, second + back + across)
          local gain = reverse and direct + reverse + later - joint
          local extra = math.max(0, joint - direct)
          local value = f.xpValue / math.max(1, extra + f.completion)
          -- At the first giver, also check that the other offer
          -- can still pay its way from here after this acceptance.
          local reciprocal = true
          if start then
            local returnToLead = price(b, lead, mode)
            local otherCost = link + math.max(second + back, first + across + back)
            reciprocal = returnToLead
              and later + returnToLead + direct - otherCost >= tuning.turnInReturnSweepMinSavingsSeconds
              and lead.xpValue / math.max(1, math.max(0, otherCost - later) + lead.completion)
                > (f.xpValue + f.bridgeValue) / math.max(1, later + f.completion)
          end
          if reciprocal and gain and gain >= tuning.turnInReturnSweepMinSavingsSeconds
              and (value > rate or (value == rate and best and id < best.questId)) then
            best, rate, saved = f, value, gain
          end
        end
      end
    end
  end
  if best and not start then best.boardingZone = a.zoneId end
  return circuitChoice(best, lead, saved)
end

local function soloCircuit(lead, facts, pos, ctx, capacity, blocked)
  local tuning, snap = ctx.tuning, ctx.snapshot
  local log, player = snap.questLog or {}, snap.player
  local limit = tuning.protectedPickupDetourSeconds
  local threshold = tuning.turnInReturnSweepMinSavingsSeconds
  if #log < 1 or #log > 2 or not pos or not pos.x or not pos.y or not lead.logEntry
      or not (lead.isField or lead.kind == "TurnIn")
      or not lead.travel or lead.travel <= limit then return end
  local a = circuitStops(lead)
  if not a then return end
  local reward = lead.xpValue + (lead.fieldXp or 0)
  if player.xp and player.xpMax and player.xpMax > 0
      and player.xp + reward >= player.xpMax then return end

  local pickup = #log == 1
  if pickup and not lead.isField then return end
  local ids = {}
  if pickup then
    for id, f in pairs(facts) do
      if f.kind == "Accept" and f.zoneId == pos.zoneId and f.travelMethod == "ground"
          and f.travel and f.travel < lead.travel and not f.logEntry
          and capacity(f) and not blocked(f) then
        ids[#ids + 1] = id
      end
    end
    table.sort(ids, function(i, j)
      if facts[i].travel == facts[j].travel then return i < j end
      return facts[i].travel < facts[j].travel
    end)
  else
    for _, entry in ipairs(log) do
      if entry.questId ~= lead.questId then ids[1] = entry.questId end
    end
  end
  if #ids == 0 then return end

  local leg = circuitLegs(ctx)
  local direct = leg(pos, lead)
  if direct == math.huge then return end

  local function saving(f, b)
    if #a + #b > 1 + (tuning.horizonMaxNextSteps or 4) then return end
    if not pickup and lead.protectedWork and f.kind == "TurnIn" then return end
    local approach = leg(pos, f)
    if approach == math.huge then return end
    if pickup then
      local onward = leg(f, lead)
      if approach + onward - direct > limit then return end
      -- Allow a step away only at departure. Both jobs must come
      -- back to this camp and the extra field stop must be closer.
      if approach > 0 and onward >= direct then
        local q = lead.quest
        local home = a[#a]
        if approach > limit or home.zoneId ~= pos.zoneId or not samePoint(f, b[#b])
            or home.zoneId ~= (q.giver_zone_id or q.zone_id)
            or home.x ~= q.giver_x or home.y ~= q.giver_y
            or leg(pos, home) > approach or leg(home, f) > limit
            or leg(f, f.remainingPoints[1]) >= direct then return end
      end
      -- A giver on the way is insufficient. The second objective
      -- must share the outing, even in the opposite visiting order.
      -- Use the priced field legs, never straight-line proximity.
      local site = f.remainingPoints[1]
      if leg(lead, site) >= direct or leg(site, lead) >= direct then return end
    end

    -- Five sites give at most ten interleavings. Charge any final
    -- repositioning so two prices being compared end at the same NPC.
    local function merge(x, i, j, finish)
      if i > #a and j > #b then return finish and leg(x, finish) or 0 end
      local left, right = math.huge, math.huge
      if i <= #a then left = leg(x, a[i]) + merge(a[i], i+1, j, finish) end
      if j <= #b then right = leg(x, b[j]) + merge(b[j], i, j+1, finish) end
      return math.min(left, right)
    end
    local joint = approach + merge(f, 1, 2, b[#b])
    if joint == math.huge then return end
    if pickup then
      local solo = direct + merge(lead, 2, #b+1)
      local later = leg(a[#a], f) + merge(f, #a+1, 2)
      if solo == math.huge or later == math.huge then return end
      -- A saving over two separate outings is insufficient by itself.
      -- The new job must also beat the existing job's rate on added time.
      local extra = math.max(0, joint - solo)
      local rate = (reward + lead.bridgeValue) / math.max(1, solo + lead.completion)
      if (f.xpValue + (f.fieldXp or 0)) / math.max(1, extra + f.completion) > rate then
        return solo + later - joint
      end
    else
      -- When both jobs are already held, require the other first
      -- step to win at both endpoints, regardless of the next hub.
      local normal = direct + merge(lead, 2, 1, b[#b])
      local other = direct + merge(lead, 2, 1, a[#a])
      local both = approach + merge(f, 1, 2, a[#a])
      if normal < math.huge and other < math.huge and both < math.huge then
        return math.min(normal - joint, other - both)
      end
    end
  end
  local best, saved
  for i = 1, math.min(tuning.tripPickupLimit or 0, #ids) do
    local f = facts[ids[i]]
    local b = circuitStops(f)
    if b and (pickup or (f.logEntry and (f.isField or f.kind == "TurnIn")
        and not blocked(f))) then
      local gain = saving(f, b)
      if gain and gain >= threshold and (not saved or gain > saved) then
        best, saved = f, gain
      end
    end
  end
  return circuitChoice(best, lead, saved)
end

-- A single field objective outside the giver's zone with a return
-- to that same NPC. Only the current log can establish readiness.
local function returningFrom(f, zone)
  if f.kind ~= "TurnIn" or not f.logEntry or not circuitStops(f) then return false end
  local q = f.quest
  local o = q.objectives[1]
  return #q.objectives == 1 and (o.zone_id or q.zone_id) == zone and o.x and o.y
    and (q.giver_zone_id or q.zone_id) == f.zoneId
    and q.giver_x == f.x and q.giver_y == f.y
end

local function earnsLevel(f, player)
  return player.xp and player.xpMax and player.xpMax > 0
    and player.xp + f.xpValue + (f.fieldXp or 0) >= player.xpMax
end

-- A trainer can offer several class chains that all begin with
-- a message to one NPC. Consider only confirmed jobs in the live
-- frontier. A shared risky crossing must not add exposure.
local function trainerMessages(lead, facts, pos, ctx, capacity, blocked, slots)
  local t, s = ctx.tuning, ctx.snapshot
  local log, p = s.questLog or {}, s.player
  local q = lead.quest
  if not lead.logEntry or not q.class_id or not q.giver_npc_id or not q.turnin_npc_id
      or not pos or not pos.x or not pos.y or not lead.x or not lead.y
      or lead.zoneId == pos.zoneId or (lead.kind ~= "Interact" and lead.kind ~= "TurnIn")
      or not lead.travel or (lead.travelMethod ~= "flight" and lead.travelMethod ~= "ground")
      or #log < 1 or #log >= t.horizonMaxNextSteps or not p.xp or not p.xpMax
      or slots - 1 <= t.questLogTightSlots or not q.giver_x or not q.giver_y then return end
  -- Some trainer chains are paired only with the other faction's
  -- version. Never resolve a choice between playable branches here.
  local function noChoice(job)
    local group = job.exclusive_group_id
    if not group then return true end
    local prereqs = ctx.data.prereqs
    local members = prereqs and prereqs.exclusive_groups and prereqs.exclusive_groups[group]
    local opposite = p.faction == "Alliance" and "Horde" or p.faction == "Horde" and "Alliance"
    if not opposite or not members or #members ~= 2 or job.faction ~= p.faction then return false end
    local a, b = ctx.quests[members[1]], ctx.quests[members[2]]
    return a and b and ((a == job and b.faction == opposite) or (b == job and a.faction == opposite))
  end
  local function matches(f)
    if not f or f.unconfirmed or f.directFinish or f.exhaustedAwaitingReady or f.dropDungeonId
        or f.isClassMilestone or not f.xpValue or f.xpValue <= 0 or blocked(f)
        or (f.trivial and f.bridgeValue <= 0) then return false end
    local other = f.quest
    if other.class_id ~= q.class_id or other.giver_kind ~= "npc" or other.dungeon_id
        or not noChoice(other) or other.giver_npc_id ~= q.giver_npc_id or other.turnin_npc_id ~= q.turnin_npc_id
        or (other.giver_zone_id or other.zone_id) ~= pos.zoneId
        or other.giver_x ~= q.giver_x or other.giver_y ~= q.giver_y
        or (other.turnin_zone_id or other.zone_id) ~= lead.zoneId
        or other.turnin_x ~= lead.x or other.turnin_y ~= lead.y
        or #(other.objectives or {}) ~= 1 then return false end
    local o = other.objectives[1]
    if o.kind ~= "talk" or o.source_quest_id or (o.zone_id or other.zone_id) ~= lead.zoneId
        or o.x ~= lead.x or o.y ~= lead.y then return false end
    for _, point in ipairs(f.remainingPoints) do
      if point.dungeonId or not samePoint(lead, point) then return false end
    end
    return true
  end
  local xp = p.xp
  for _, entry in ipairs(log) do
    local f = facts[entry.questId]
    if entry.isFailed or not matches(f) or not f.logEntry or not samePoint(f, lead)
        or (f.kind ~= "Interact" and (f.kind ~= "TurnIn" or not entry.readyToTurnIn)) then return end
    xp = xp + f.xpValue
  end
  if xp >= p.xpMax then return end
  local giver = {zoneId=pos.zoneId, x=q.giver_x, y=q.giver_y}
  local approach, method, spend, risk = legSeconds(pos, giver, nil, ctx, true)
  if not approach or approach > t.protectedPickupDetourSeconds or method ~= "ground"
      or spend or (risk or 0) > 0 then return end
  local direct = lead.travel - lead.travelPenalty
  local rate = (lead.xpValue + lead.bridgeValue) / math.max(1, direct + lead.completion)
  local best
  for id, f in pairs(facts) do
    if f.kind == "Accept" and not f.logEntry and samePoint(giver, f) and matches(f)
        and #f.remainingPoints == 2 and xp + f.xpValue < p.xpMax and capacity(f)
        and f.xpValue / math.max(1, t.protectedPickupDetourSeconds + f.completion) > rate
        and (not best or id < best.questId) then best = f end
  end
  if not best then return end
  local out, mode, fx, penalty = legSeconds(giver, lead, nil, ctx, true)
  if not out or mode ~= lead.travelMethod or fx or (penalty or 0) > lead.travelPenalty
      or approach + out - lead.travel > t.protectedPickupDetourSeconds then return end
  local back, how, cost, danger = legSeconds(lead, giver, nil, ctx, true)
  if not back or (how ~= "ground" and how ~= "flight") or cost then return end
  -- The second outbound leg cancels. Only count actual travel,
  -- never convert a lethal-zone penalty to seconds saved.
  local gain = direct + back - (danger or 0) - approach
  if gain >= t.turnInReturnSweepMinSavingsSeconds then return circuitChoice(best, lead, gain) end
end

-- Keep the local class hand-in selected by the greedy pass when
-- the only other held job would take the player across a dangerous
-- border for field work and a hand-in on the far side.
local function trainerReturn(lead, facts, pos, ctx)
  local log = ctx.snapshot.questLog or {}
  local q = lead.quest
  if #log ~= 2 or not q.class_id or lead.kind ~= "TurnIn" or not lead.logEntry
      or not lead.logEntry.readyToTurnIn or lead.logEntry.isFailed or not pos
      or lead.zoneId ~= pos.zoneId or lead.travelMethod ~= "ground" or lead.travelPenalty > 0
      or not lead.travel or lead.unconfirmed or lead.dropDungeonId or q.dungeon_id
      or not lead.x or not lead.y or not lead.xpValue or lead.xpValue <= 0 then return end
  local other = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
  if not other or not other.isField or not other.logEntry or other.logEntry.isFailed
      or other.quest.class_id ~= q.class_id or other.zoneId == pos.zoneId
      or other.unconfirmed or other.dropDungeonId or other.quest.dungeon_id
      or not other.travel or other.travelPenalty <= 0 or #other.remainingPoints ~= 1
      or other.remainingPoints[1].zoneId ~= other.zoneId or other.remainingPoints[1].dungeonId
      or earnsLevel(other, ctx.snapshot.player) then return end
  local via, method, fx, risk = legSeconds(lead, other, nil, ctx, true)
  if not via or fx or method ~= other.travelMethod or (risk or 0) > other.travelPenalty then return end
  local back, how, spend, danger = legSeconds(other.remainingPoints[1], lead, nil, ctx, true)
  if not back or spend or (how ~= "ground" and how ~= "flight") then return end
  local added = lead.travel + via - (risk or 0) - (other.travel - other.travelPenalty)
  if added + ctx.tuning.turnInReturnSweepMinSavingsSeconds <= back - (danger or 0) then return lead end
end

-- Price a nearby courier on the way back to town. Its giver can
-- also be next to a field job that starts and ends at this camp.
-- Compare the complete trips to the same town, even after a pickup.
local function deliveryOnReturn(lead, facts, candidateSet, pos, ctx, capacity, blocked, slots, age)
  local snap, t = ctx.snapshot, ctx.tuning
  local p, log = snap.player, snap.questLog or {}
  if lead.kind ~= "TurnIn" or not lead.logEntry or not lead.logEntry.readyToTurnIn
      or #log < 1 or #log > 2 or ctx.hasClassShortcuts or not pos or not pos.zoneId or not pos.x or not pos.y
      or not p.xp or not p.xpMax or p.xpMax <= 0 or t.horizonMaxNextSteps < 4
      or slots - 1 <= (t.questLogTightSlots or 3) or not lead.travel
      or lead.travelMethod ~= "ground" then return end
  local zone = pos.zoneId
  local function near(a, b, radius)
    return a.zoneId == zone and b.zoneId == zone and a.x and a.y and b.x and b.y
      and yardsInZone(zone, a.x, a.y, b.x, b.y, ctx.zoneDims, t) <= radius
  end
  local function localJob(f)
    if not f or f.zoneId ~= zone or (f.logEntry and f.logEntry.isFailed)
        or not f.x or not f.y or f.travelMethod ~= "ground"
        or not f.travel or f.travelPenalty > 0 or f.trivial or f.unconfirmed
        or f.isClassMilestone or f.dropDungeonId or f.directFinish or f.exhaustedAwaitingReady
        or not f.xpValue or f.xpValue <= 0 or blocked(f) then return end
    local q = f.quest
    if q.giver_kind ~= "npc" or not q.giver_npc_id or not q.turnin_npc_id
        or q.dungeon_id or (q.exclusive_group_id and not f.logEntry)
        or not q.giver_x or not q.giver_y
        or not q.turnin_x or not q.turnin_y or (q.giver_zone_id or q.zone_id) ~= zone
        or (q.turnin_zone_id or q.zone_id) ~= zone or #(q.objectives or {}) ~= 1 then return end
    local o = q.objectives[1]
    if o.source_quest_id or not o.x or not o.y or (o.zone_id or q.zone_id) ~= zone then return end
    if o.kind == "talk" and f.kind == "Accept" and #f.remainingPoints == 2
        and samePoint(f.remainingPoints[1], f.remainingPoints[2])
        and o.x == q.turnin_x and o.y == q.turnin_y then
      return "delivery", f.remainingPoints[2]
    end
    if (o.kind == "collect" or o.kind == "kill") and q.giver_npc_id == q.turnin_npc_id
        and q.giver_x == q.turnin_x and q.giver_y == q.turnin_y then
      return "field", {zoneId=zone, x=q.turnin_x, y=q.turnin_y}
    end
  end
  -- The greedy order can already start with the nearer hand-in.
  -- Protect that choice from a polish that ends at a pickup.
  local home, work, camp = lead
  if #log == 2 then
    local id = log[1].questId == lead.questId and log[2].questId or log[1].questId
    work = facts[id]
    if not work or not work.logEntry then return end
    if work.kind == "TurnIn" and work.travel and work.travel > home.travel then
      home, work = work, home
    end
  end
  if not home.logEntry.readyToTurnIn or near(pos, home, t.localFieldSweepRadiusYards)
      or (age(home) or 0) >= t.turnInStalenessAgeSeconds or localJob(home) ~= "field" then return end
  local function closeJob(f, giver)
    local o = f.quest.objectives[1]
    return near(pos, giver, t.localFieldSweepRadiusYards)
      and near(giver, {zoneId=zone, x=o.x, y=o.y}, t.localFieldSweepRadiusYards)
  end
  if work then
    local kind, giver = localJob(work)
    if kind ~= "field" or not closeJob(work, giver) then return end
    if work.kind == "TurnIn" then
      if not work.logEntry.readyToTurnIn or (age(work) or 0) >= t.turnInStalenessAgeSeconds then return end
    elseif not work.isField or #work.remainingPoints ~= 1 or not samePoint(giver, work.remainingPoints[1]) then return end
    camp = giver
  end
  -- At the edge of a hub either nearby giver can fall outside
  -- the shortlist. Scan eligible offers for the other half of the
  -- trip. Never assume either survives a log update.
  local delivery, dest, offer
  for _, f in pairs(facts) do
    if f.kind == "Accept" and not f.logEntry and f.travel and f.travel < home.travel
        and near(camp or pos, f, t.campOverlapRadiusYards) and capacity(f) then
      local kind, to = localJob(f)
      if kind == "delivery" and f.bridgeValue > 0 and near(home, to, t.townSweepRadiusYards) then
        if delivery then return end
        delivery, dest = f, to
      elseif not work and kind == "field" and f.travel <= t.protectedPickupDetourSeconds
          and #f.remainingPoints == 2 and samePoint(f, f.remainingPoints[2]) and closeJob(f, to) then
        if offer then return end
        offer = f
      end
    end
  end
  if not delivery or not (candidateSet[delivery.questId] or work
      or (offer and candidateSet[offer.questId])) then return end
  if offer then
    if not near(offer, delivery, t.campOverlapRadiusYards) then return end
    work, camp = offer, offer
  end
  local reward = delivery.xpValue + (work and (work.xpValue + (work.fieldXp or 0)) or 0)
  if p.xp + home.xpValue + reward >= p.xpMax then return end
  local leg = circuitLegs(ctx)
  local direct = leg(pos, home)
  local tail = leg(delivery, dest) + leg(dest, home)
  if direct == math.huge or tail == math.huge then return end
  local joint = leg(pos, delivery) + tail
  local separate = direct + leg(home, delivery) + tail
  local effort = delivery.completion
  if work then
    local site = offer and offer.remainingPoints[1] or work
    local first = offer or site
    local pickup = offer and leg(offer, site) or 0
    local field = pickup + leg(site, camp)
    local finish = field + leg(camp, delivery) + tail
    if leg(pos, first) >= direct then return end
    joint = leg(pos, first) + finish
    -- Favor the separate trip by letting it pick up the courier
    -- before the field job, at the site or after the local hand-in.
    local later = math.min(leg(home, first) + finish,
      leg(home, delivery) + leg(delivery, first) + field + leg(camp, dest) + leg(dest, home),
      leg(home, first) + pickup + leg(site, delivery) + leg(delivery, camp)
        + leg(camp, dest) + leg(dest, home))
    if offer then
      later = math.min(later, leg(home, offer) + leg(offer, delivery)
        + leg(delivery, site) + leg(site, camp) + leg(camp, dest) + leg(dest, home))
    end
    separate = direct + later
    effort = effort + work.completion
  end
  if joint == math.huge or separate == math.huge then return end
  local delay = math.max(0, joint - direct) + effort
  local gain = separate - joint
  -- Work already in the log is due in both orders. Charge its
  -- time to the progression and age checks, but only require
  -- travel savings to cover a new pickup's work once.
  local newCost = delay
  if work and not offer then newCost = delay - work.completion end
  local value = reward + delivery.bridgeValue
  if gain >= newCost + t.turnInReturnSweepMinSavingsSeconds
      and delay + (age(home) or 0) < t.turnInStalenessAgeSeconds
      and value * (direct + home.completion + gain) > (home.xpValue + home.bridgeValue) * delay then
    return circuitChoice(work or delivery, home, gain)
  end
end

-- A job with one local and one remote site can carry another
-- collection from the same town. Recheck the actual held jobs
-- before coming back. Never depend on a pickup still being offered.
local function sharedField(lead, facts, pos, ctx, capacity, blocked, slots, age)
  local snap, t = ctx.snapshot, ctx.tuning
  local log, player = snap.questLog or {}, snap.player
  if not lead.logEntry or not pos or not pos.x or not pos.y or not pos.zoneId
      or not player.xp or not player.xpMax or player.xpMax <= 0
      or not lead.travel or lead.travel <= t.protectedPickupDetourSeconds
      or ctx.hasClassShortcuts or #log < 1 or #log > 3 or t.horizonMaxNextSteps < 4 then return end
  local outbound = lead.isField and lead.zoneId == pos.zoneId
  if outbound then
    if #log > 2 or #(lead.remainingPoints or {}) ~= 2
        or slots - 1 <= (t.questLogTightSlots or 3) then return end
  elseif lead.kind ~= "TurnIn" or #log < 2 or lead.zoneId == pos.zoneId then
    return
  end
  local q = lead.quest
  local town = { zoneId = q.turnin_zone_id or q.zone_id, x = q.turnin_x, y = q.turnin_y }
  local field = outbound and lead.remainingPoints[1] or pos
  if not town.x or not town.y or not town.zoneId or not field.x or not field.y
      or not field.zoneId or field.zoneId == town.zoneId then return end
  -- All recipients must fit in the lead recipient's camp.
  local function nearby(p)
    return p.zoneId == town.zoneId and yardsInZone(p.zoneId, town.x, town.y,
      p.x, p.y, ctx.zoneDims, t) <= t.campOverlapRadiusYards
  end
  if outbound and not nearby(pos) then return end
  local function job(f)
    if not f or f.trivial or f.unconfirmed or f.dropDungeonId or f.isClassMilestone
        or f.exhaustedAwaitingReady or f.directFinish or f.travelPenalty > 0
        or not f.xpValue or f.xpValue <= 0 or blocked(f) then return end
    local quest = f.quest
    local objectives = quest.objectives or {}
    if quest.giver_kind ~= "npc" or quest.dungeon_id or quest.exclusive_group_id
        or not quest.giver_npc_id or quest.giver_npc_id ~= quest.turnin_npc_id
        or not quest.turnin_x or not quest.turnin_y or quest.giver_x ~= quest.turnin_x
        or quest.giver_y ~= quest.turnin_y or (quest.giver_zone_id or quest.zone_id) ~= town.zoneId
        or (quest.turnin_zone_id or quest.zone_id) ~= town.zoneId then return end
    local home = { zoneId = town.zoneId, x = quest.turnin_x, y = quest.turnin_y }
    if not nearby(home) then return end
    if #objectives ~= 1 and #objectives ~= 2 then return end
    for _, obj in ipairs(objectives) do
      if not obj.x or not obj.y or obj.source_quest_id
          or (obj.kind ~= "kill" and obj.kind ~= "collect") then return end
    end
    if (objectives[#objectives].zone_id or quest.zone_id) ~= field.zoneId then return end
    if #objectives == 2 and (objectives[1].zone_id or quest.zone_id) ~= town.zoneId then return end
    return home
  end
  local homes, work, xp, completion = {}, {}, player.xp, 0
  local twoSites
  for _, entry in ipairs(log) do
    local f = facts[entry.questId]
    local home = job(f)
    if not home or not f.logEntry or entry.isFailed then return end
    if #f.quest.objectives == 2 then
      if twoSites then return end
      twoSites = f
    end
    if f.kind == "TurnIn" then
      if outbound or (age(f) or 0) >= t.turnInStalenessAgeSeconds then return end
    elseif f.isField and f.zoneId == field.zoneId and #f.remainingPoints == 1
        and samePoint(home, f.remainingPoints[1]) then
      work[#work+1] = f
    elseif not (outbound and f == lead and f.objectiveIndex == 1
        and samePoint(home, f.remainingPoints[2])) then return end
    xp = xp + f.xpValue + (f.fieldXp or 0)
    completion = completion + f.completion
    homes[#homes+1] = home
  end
  if not twoSites or xp >= player.xpMax then return end
  -- Work in the field has to earn more per extra second than the
  -- pending return. Check this before taking a new quest as well.
  local function worthFinishing(reward, effort, direct, joint)
    local delay = math.max(0, joint - direct) + effort
    return reward * (direct + (q.turnin_seconds or t.turninSeconds))
      > (lead.xpValue + lead.bridgeValue) * delay
  end
  local leg = circuitLegs(ctx)
  local margin = t.turnInReturnSweepMinSavingsSeconds
  if not outbound then
    if #work == 0 then return end
    -- Give the early return free travel between all field sites
    -- and all recipients. Charge the joint trip even for a final
    -- repositioning anywhere in town.
    local away, back, across, reward, effort = math.huge, math.huge, 0, 0, 0
    for _, f in ipairs(work) do
      reward = reward + f.xpValue
      effort = effort + f.completion
      away = math.min(away, leg(lead, f))
      for _, h in ipairs(homes) do back = math.min(back, leg(f, h)) end
    end
    for _, a in ipairs(homes) do
      for _, b in ipairs(homes) do across = math.max(across, leg(a, b)) end
    end
    local first, joint
    for i, f in ipairs(work) do
      local other = work[3-i] or f
      local cost = leg(pos, f) + leg(f, other) + leg(other, lead)
      if not joint or cost < joint or (cost == joint and f.questId < first.questId) then
        first, joint = f, cost
      end
    end
    local direct = leg(pos, lead)
    local separate = direct + away + back
    local gain = separate - joint - #homes * across
    if separate < math.huge and gain >= margin and leg(pos, first) < direct
        and worthFinishing(reward, effort, direct, joint) then
      return circuitChoice(first, lead, gain)
    end
    return
  end

  if twoSites ~= lead then return end
  local ids = {}
  for id, f in pairs(facts) do
    if f.kind == "Accept" and f.zoneId == town.zoneId and not f.logEntry
        and f.travelMethod == "ground" and f.travel and f.travel < lead.travel and capacity(f)
        and #f.remainingPoints == 2 and f.remainingPoints[1].zoneId == field.zoneId
        and samePoint(f, f.remainingPoints[2]) and #f.quest.objectives == 1 and job(f)
        and xp + f.xpValue + (f.fieldXp or 0) < player.xpMax then
      ids[#ids+1] = id
      if #ids > (t.tripPickupLimit or 0) then return end
    end
  end
  if #ids == 0 then return end
  table.sort(ids)
  local last = work[1] or field
  local home = work[1] and work[1].remainingPoints[1] or town
  -- Cost both orders to the same final recipient. If another
  -- collection is held, keep its stop in both comparisons.
  local direct = leg(field, town)
  local common = leg(lead, field) + leg(field, last)
  local current = leg(pos, lead) + common + leg(last, town) + leg(town, home)
  if current == math.huge or direct == math.huge then return end
  local best, saved
  for _, id in ipairs(ids) do
    local f = facts[id]
    local site = f.remainingPoints[1]
    local approach = leg(pos, f) + leg(f, lead)
    local finish = leg(field, last) + leg(last, site) + leg(site, town)
    local joint = approach + leg(lead, field) + finish
      + leg(town, home) + leg(home, f)
    local separate = current + leg(home, f) + leg(f, site) + leg(site, f)
    local gain = separate - joint
    local delay = math.max(0, joint - current) + f.completion
    -- A pickup outside the protected block has to pay for the
    -- entire added time, including the new work and the turn-in.
    local reward = f.xpValue + (work[1] and work[1].xpValue or 0)
    local effort = f.completion + (work[1] and work[1].completion or 0)
    if separate < math.huge and joint < math.huge and gain >= delay + margin
        and worthFinishing(reward, effort, direct, finish)
        and approach < 2 * leg(pos, lead)
        and f.xpValue * (current + completion) > delay * (xp - player.xp + lead.bridgeValue)
        and (not saved or gain > saved) then
      best, saved = f, gain
    end
  end
  return circuitChoice(best, lead, saved)
end

-- A pickup in another town may share the destination of the
-- selected camp. On the return pass require fresh evidence that
-- the camp still has work. Never rely on a remembered intention.
local function zoneLoop(lead, facts, pos, ctx, capacity, blocked)
  local snap, tuning = ctx.snapshot, ctx.tuning
  local n = #(snap.questLog or {})
  if n > 1 or not pos or not pos.x or not pos.y or lead.zoneId == pos.zoneId
      or not lead.travel or lead.travel <= tuning.protectedPickupDetourSeconds then return end
  local outbound = n == 0
  local function loop(f, zone)
    if f.kind ~= "Accept" or f.logEntry or not capacity(f) or blocked(f) then return end
    local points = circuitStops(f)
    if points and #points == 3 and points[2].zoneId == zone and samePoint(f, points[3]) then
      return points[2]
    end
  end
  local field
  if outbound then
    field = loop(lead, lead.zoneId)
    if not field then return end
  elseif not returningFrom(lead, pos.zoneId) then
    return
  end
  if earnsLevel(lead, snap.player) then return end

  local zone = outbound and lead.zoneId or pos.zoneId
  local ids = {}
  for id, f in pairs(facts) do
    if f.zoneId ~= lead.zoneId and (outbound or f.zoneId == zone)
        and f.travel and f.travel < lead.travel and loop(f, zone) then
      ids[#ids + 1] = id
    end
  end
  if #ids == 0 then return end
  -- The second offer establishes an independently useful visit.
  -- It contributes no speculative reward or travel saving.
  local function hasCamp(anchor)
    for _, f in pairs(facts) do
      if f ~= anchor and f.zoneId == zone and f.kind == "Accept" and f.x and f.y
          and yardsInZone(zone, anchor.x, anchor.y, f.x, f.y, ctx.zoneDims, tuning)
            <= tuning.turnInBlockRadiusYards and loop(f, zone) then return true end
    end
    return false
  end
  if outbound and not hasCamp(lead) then return end
  table.sort(ids, function(i, j)
    if facts[i].travel == facts[j].travel then return i < j end
    return facts[i].travel < facts[j].travel
  end)
  local leg = circuitLegs(ctx)
  local direct = leg(pos, lead)
  if direct == math.huge then return end
  local function saving(f)
    if not outbound and not hasCamp(f) then return end
    local site = f.remainingPoints[1]
    local approach, work, back = leg(pos, f), leg(f, site), leg(site, f)
    local enter, leave = leg(lead, f), leg(f, lead)
    if math.max(approach, work, back, enter, leave) == math.huge then return end
    if outbound then
      -- Usual route: camp loop, second giver, field, second giver.
      -- Joint route: second giver, field, camp loop, second giver.
      -- The camp loop, field approach and final crossing cancel.
      local link = leg(site, lead)
      local camp = leg(lead, field) + leg(field, lead)
      if link >= back or camp == math.huge then return end
      local added = math.max(0, approach + work + link + enter - direct)
      local rate = (lead.xpValue + (lead.fieldXp or 0) + lead.bridgeValue)
        / math.max(1, direct + camp + lead.completion)
      if (f.xpValue + (f.fieldXp or 0)) / math.max(1, added + f.completion) > rate then
        return direct + back - approach - link
      end
    elseif work + back + f.completion < direct + lead.completion then
      -- The field job must fit inside the time of the pending return.
      -- Give the immediate return full credit for ending at the camp.
      return direct + enter - approach - leave
    end
  end
  local best, saved
  for i = 1, math.min(#ids, tuning.tripPickupLimit or 0) do
    local f = facts[ids[i]]
    local gain = saving(f)
    if gain and gain >= tuning.turnInReturnSweepMinSavingsSeconds and (not saved or gain > saved) then
      best, saved = f, gain
    end
  end
  return circuitChoice(best, lead, saved)
end

-- A distant return can get pulled forward by a later pickup in the
-- preview. Compare only actual held work. One remote recipient and
-- up to three local quests, each with at most one field stop left.
local function finishLocal(lead, facts, pos, ctx, blocked)
  local log = ctx.snapshot.questLog or {}
  if #log < 2 or #log > math.min(4, ctx.tuning.horizonMaxNextSteps or 0)
      or not lead.logEntry or not pos or not pos.x or not pos.y then return end
  local away
  for _, entry in ipairs(log) do
    local f = facts[entry.questId]
    if not f then return end
    if f.zoneId ~= pos.zoneId then
      if away or not returningFrom(f, pos.zoneId) then return end
      away = f
    end
  end
  if not away or earnsLevel(away, ctx.snapshot.player) then return end
  local jobs = {}
  for _, entry in ipairs(log) do
    local f = facts[entry.questId]
    if not f.logEntry or blocked(f) then return end
    if f ~= away then
      local points = circuitStops(f)
      if not points then return end
      for _, point in ipairs(points) do
        if point.zoneId ~= pos.zoneId then return end
      end
      jobs[#jobs + 1] = points
    end
  end
  local leg = circuitLegs(ctx)
  local at = {1, 1, 1}
  -- Interleave complete local jobs in at most 6! / (2!)^3 orders.
  -- Each quest's objective always precedes its recipient.
  local function visit(x, last)
    local best, first, done = math.huge, nil, true
    for i, job in ipairs(jobs) do
      local k = at[i]
      local y = job[k]
      if y then
        done = false
        at[i] = k + 1
        local cost = leg(x, y) + visit(y, last)
        at[i] = k
        if cost < best or (cost == best and first and job[1].questId < first.questId) then
          best, first = cost, job[1]
        end
      end
    end
    if done then return last and leg(x, last) or 0 end
    return best, first
  end
  -- A remote-first order may finish anywhere in the camp for free.
  local joint, first = visit(pos, away)
  local separate = leg(pos, away) + visit(away, nil)
  if first and separate < math.huge and separate - joint >= ctx.tuning.turnInReturnSweepMinSavingsSeconds then
    return circuitChoice(first, away, separate - joint)
  end
end

-- A local quest can be expensive from town yet nearly free on the
-- route to an independently selected departure. Compare its incremental
-- time through the remote giver. Never credit an unproved future visit.
local function beforeDeparture(lead, facts, pos, ctx, capacity)
  local tuning = ctx.tuning
  if not pos or not pos.x or not pos.y or lead.kind ~= "Accept"
      or lead.zoneId == pos.zoneId or not lead.x or not lead.y
      or lead.isClassMilestone or lead.quest.dungeon_id or lead.unconfirmed
      or not lead.xpValue or lead.xpValue <= 0 or not lead.travel
      or lead.travel <= tuning.protectedPickupDetourSeconds
      or (lead.travelMethod ~= "ground" and lead.travelMethod ~= "flight")
      or lead.travelPenalty > 0 or #(ctx.snapshot.questLog or {}) > 0 then return end
  local ids = {}
  for id,f in pairs(facts) do
    local q = f.quest
    if f.kind=="Accept" and f.zoneId==pos.zoneId and f.travelMethod=="ground"
        and f.travel and f.travel < lead.travel and f.x and f.y and f.travelPenalty==0
        and not f.isClassMilestone and not f.trivial and not f.unconfirmed
        and not q.dungeon_id and not q.exclusive_group_id and q.giver_kind=="npc"
        and f.xpValue and f.xpValue>0 and q.turnin_x and q.turnin_y
        and (q.turnin_zone_id or q.zone_id)==pos.zoneId and capacity(f)
        and #f.remainingPoints==1+#(q.objectives or {}) and #f.remainingPoints<=3 then
      ids[#ids+1]=id
    end
  end
  table.sort(ids,function(a,b)
    if facts[a].travel==facts[b].travel then return a<b end
    return facts[a].travel<facts[b].travel
  end)
  local best
  local rate=(lead.xpValue+(lead.fieldXp or 0)+lead.bridgeValue)/math.max(1,lead.travel+lead.completion+lead.remainingTravel)
  local departureRate = rate
  local player = ctx.snapshot.player
  local needed = player.xpMax and player.xp and player.xpMax - player.xp
  for i=1,math.min(tuning.tripPickupLimit or 0,#ids) do
    local f=facts[ids[i]]
    local at,elapsed=f,f.travel
    for _,point in ipairs(f.remainingPoints) do
      if point.zoneId~=pos.zoneId or point.dungeonId or not point.x or not point.y then
        elapsed=nil
        break
      end
      local t,m,fx,risk=legSeconds(at,point,f.quest,ctx,true)
      if not t or m~="ground" or fx or (risk or 0)>0 then elapsed=nil break end
      at,elapsed=point,elapsed+t
    end
    if elapsed and elapsed<=lead.travel+tuning.protectedPickupDetourSeconds then
      local t,m,fx,risk=legSeconds(at,lead,lead.quest,ctx,true)
      if t and m==lead.travelMethod and not fx and (risk or 0)==0 then
        local detour=math.max(0,elapsed+t-lead.travel)
        local value=(f.xpValue+(f.fieldXp or 0))/math.max(1,detour+f.completion)
        -- A paid stop must finish materially closer in travel time.
        -- Its own reward must beat the outbound rate even if an unlock
        -- changes our next destination and we lose the onward saving.
        -- Protect a faster level from the already selected job.
        local reward = f.xpValue + (f.fieldXp or 0)
        local cost = elapsed + f.completion
        local winsLevel = not needed or needed <= 0 or lead.xpValue < needed
          or (f.xpValue >= needed and cost <= lead.travel + lead.completion + lead.remainingTravel)
        local paid = winsLevel and t + tuning.turnInReturnSweepMinSavingsSeconds <= lead.travel
          and reward / math.max(1, cost) > departureRate
        if value > rate and (detour <= tuning.protectedPickupDetourSeconds or paid) then
          best,rate=f,value
        end
      end
    end
  end
  return best
end

-- The preview pairs two pickups, but accepting the first rebuilds the
-- frontier and can split the trip. Re-evaluate both complete chains from
-- the live position. The old preview identifies a candidate, never a price.
local function continueOuting(lead, facts, pos, ctx, capacity, blocked)
  local s, t = ctx.snapshot, ctx.tuning
  local h = s.committedHorizon
  local prev, nextStop = h and h.currentStep, h and h.nextSteps and h.nextSteps[1]
  if not prev or prev.stepKind ~= "Accept" or prev.questId ~= lead.questId
      or not nextStop or nextStop.stepKind ~= "Accept" or #(s.questLog or {}) ~= 1
      or not lead.logEntry or not lead.isField or not lead.travel
      or lead.travel <= t.protectedPickupDetourSeconds or #lead.remainingPoints < 2
      or not s.player.xpMax or not s.player.xp or not ctx.zoneDims then return end
  local f = facts[nextStop.questId]
  if not f or f.kind ~= "Accept" or not capacity(f) or not f.travel
      or f.travel > t.tacticalDetourSeconds then return end
  local reward = lead.xpValue and lead.xpValue + (lead.fieldXp or 0)
  if not reward or reward >= s.player.xpMax - s.player.xp then return end
  local function stops(job)
    if not flightWork(job, blocked) or job.travelMethod ~= "ground"
        or job.zoneId ~= pos.zoneId or job.quest.giver_kind ~= "npc"
        or job.quest.class_id or not job.quest.turnin_x or not job.quest.turnin_y
        or #job.remainingPoints > t.tripPickupLimit then return end
    local path = {job}
    for _, point in ipairs(job.remainingPoints) do
      if point.zoneId ~= pos.zoneId or point.dungeonId or not point.x or not point.y then return end
      if not samePoint(path[#path], point) then path[#path+1] = point end
    end
    return path
  end
  local a, b = stops(lead), stops(f)
  if not a or not b or #a < 2 or #b < 3 then return end
  local leg, home = circuitLegs(ctx), a[#a]
  if leg(b[#b], home) > t.tacticalDetourSeconds
      or leg(pos,f) + leg(f,lead) - lead.travel > t.tacticalDetourSeconds then return end
  local function walk(at, path)
    local cost = 0
    for _, x in ipairs(path) do cost, at = cost + leg(at,x), x end
    return cost
  end
  local solo = walk(pos,a)
  local separate = solo + walk(home,b) + leg(b[#b],home)
  if separate == math.huge then return end
  -- Shortest interleaving of the two ordered chains. At most five
  -- stops each. Include repositioning to the same final recipient.
  local memo = {}
  local function merge(at, i, j)
    if i > #a and j > #b then return leg(at,home) end
    local key = i * (#b+2) + j
    local row = memo[at]
    if not row then row = {} memo[at] = row end
    if not row[key] then
      local left, right = math.huge, math.huge
      if a[i] then left = leg(at,a[i]) + merge(a[i],i+1,j) end
      if b[j] then right = leg(at,b[j]) + merge(b[j],i,j+1) end
      row[key] = math.min(left,right)
    end
    return row[key]
  end
  local joint = leg(pos,f) + merge(f,1,2)
  if separate - joint < t.outingFieldMinSavingsSeconds
      or f.xpValue * (solo + lead.completion) <= reward * (f.completion + math.max(0,joint-solo)) then return end
  f.finishCamp, f.outingKind = true, "field"
  return circuitChoice(f, lead, separate - joint)
end

-- Evaluate an intermediate pickup before committing to the destination.
-- A delivery must open useful work there. Credit only the delivery itself.
local function inboundTrip(lead, facts, pos, ctx, capacity, blocked, land)
  local s, t, dest = ctx.snapshot, ctx.tuning, lead.zoneId
  local jobs = {}
  for _, f in pairs(facts) do
    local points, q = f.remainingPoints, f.quest
    if f.kind == "Accept" and f.zoneId ~= dest and f.zoneId ~= pos.zoneId
        and land[f.zoneId] == land[pos.zoneId] and flightWork(f,blocked)
        and f.travel < lead.travel and q.giver_kind == "npc" and not q.class_id
        and q.turnin_x and q.turnin_y and #(q.objectives or {}) == 1
        and q.objectives[1].kind == "talk" and #points == 2
        and not points[1].dungeonId and points[1].zoneId == dest
        and points[1].x and points[1].y and samePoint(points[1],points[2])
        and #(q.downstream_ids or {}) > 0 and capacity(f) then
      jobs[#jobs+1] = f
    end
  end
  if #jobs == 0 then return end
  table.sort(jobs,function(a,b)
    if a.travel == b.travel then return a.questId < b.questId end
    return a.travel < b.travel
  end)
  local leg, direct = carryPrice(ctx,{})
  local finish = lead.remainingPoints[#lead.remainingPoints]
  local best, saving, witness
  local limit = s.player.level + combatWindowFor(s.player.level,false,t)
  for i=1,math.min(t.tripPickupLimit,#jobs) do
    local f = jobs[i]
    local endAt = f.remainingPoints[1]
    local onward = leg(endAt,lead)
    if onward <= t.tacticalDetourSeconds then
      -- The field work is common. Finish both options at the delivery
      -- recipient. Give even a cooling hearth to each leg of the return.
      local extra = math.max(0,leg(pos,f) + leg(f,endAt) + onward - lead.travel)
      local back = direct(finish,f) + direct(f,endAt)
      local gain = back - extra - leg(finish,endAt)
      if back < math.huge and gain >= t.outingRegionMinSavingsSeconds
          and (not best or gain > saving)
          and f.xpValue * (lead.travel + lead.completion + lead.remainingTravel)
            >= (lead.xpValue + (lead.fieldXp or 0)) * (extra + f.completion) then
        for _, id in ipairs(f.quest.downstream_ids) do
          local q = ctx.data.quests[id]
          if q and not facts[id] and q.giver_zone_id == dest and q.giver_x and q.giver_y
              and q.level and q.level <= limit and q.giver_kind == "npc"
              and (q.turnin_zone_id or q.zone_id) == dest and q.turnin_x and q.turnin_y
              and not q.dungeon_id and not q.exclusive_group_id and not q.class_id
              and q.xp_known and (q.xp or 0) > 0 and not hasUnplacedObjective(id,q,ctx)
              and getEligibility().CanPickUpAfter(s,ctx.data,t,f.questId,id) then
            best, saving, witness = f, gain, id
            break
          end
        end
      end
    end
  end
  if best then best.finishCamp, best.outingKind, best.outingWitness = true, "inbound", witness end
  return circuitChoice(best,lead,saving)
end

-- A lone field job can share a pass with next-level work at the
-- identical site. Require an independent route to that level. A future
-- job is evidence only, never a candidate, hold or source of level XP.
local function levelOuting(lead, facts, pos, ctx, capacity, blocked, land)
  local s, t, data = ctx.snapshot, ctx.tuning, ctx.data
  local p, eligibility = s.player, getEligibility()
  if land[lead.zoneId] ~= land[pos.zoneId] or not hasCombatObjective(lead.quest)
      or not lead.quest.level or not lead.quest.xp or lead.bridgeValue > 0
      or lead.travel < t.outingRegionMinSavingsSeconds or #lead.remainingPoints ~= 2
      or not samePoint(lead, lead.remainingPoints[2]) then return end
  local need = p.xpMax - p.xp
  local site = lead.remainingPoints[1]
  if not site.x or not site.y or site.zoneId ~= lead.zoneId or site.dungeonId
      or lead.xpValue + (lead.fieldXp or 0) >= need
      or eligibility.DecayXp(lead.quest.xp, lead.quest.level, p.level+1) ~= lead.xpValue then return end
  for _, f in pairs(facts) do
    if f ~= lead and f.zoneId == lead.zoneId and flightWork(f, blocked) then return end
  end
  local limit = p.level + 1 + combatWindowFor(p.level+1, false, t)
  local witness, check, offset, localLeg
  for _, b in ipairs(ctx.outingFrontier.blocked or {}) do
    if b.reason == "quest level too high" or b.reason == "below min level" then
      local q = data.quests[b.questId]
      if q and q.giver_zone_id == lead.zoneId and q.turnin_zone_id == lead.zoneId
          and q.giver_kind == "npc" and q.giver_x and q.giver_y and q.turnin_x and q.turnin_y
          and q.level and q.level <= limit and not q.dungeon_id and not q.exclusive_group_id
          and not q.class_id and not hasUnplacedObjective(b.questId, q, ctx) then
        for _, o in ipairs(q.objectives or {}) do
          if o.zone_id == site.zoneId and o.x and o.y then
            local extra = 0
            if o.x ~= site.x or o.y ~= site.y then
              -- Nearby is a price test. Charge a directed round trip
              -- from the future objective, including the return to it.
              localLeg = localLeg or circuitLegs(ctx)
              local point = {zoneId=o.zone_id, x=o.x, y=o.y}
              extra = localLeg(point,site) + localLeg(site,point)
            end
            if extra <= t.protectedPickupDetourSeconds and (not offset or extra < offset) then
              check = check or eligibility.NextLevelPickupCheck(s, data, t)
              if check(b.questId) then witness, offset = b.questId, extra end
            end
          end
        end
        if offset == 0 then break end
      end
    end
  end
  if not witness then return end
  -- The tram is a static portal edge. The pricing view has no hearth
  -- or class cooldowns for the proposed trip. Give the competing trip
  -- an optimistic hearth for each leg, even if still on cooldown.
  local leg, direct = carryPrice(ctx, {}, true)
  local oldField = direct(pos,lead) + direct(lead,site) + direct(site,lead)
  -- On reaching the site later, charge for going to the giver to
  -- accept, doing the work, handing in and returning to the site.
  local insertion = offset + 2 * (leg(site,lead) + leg(lead,site))
  if oldField == math.huge or insertion == math.huge then return end
  local jobs = {}
  for _, f in pairs(facts) do
    local q, side = f.quest, land[f.zoneId]
    if f.kind == "Accept" and side and side ~= land[pos.zoneId] and flightWork(f,blocked)
        and not q.class_id and (q.giver_kind == "npc" or q.giver_kind == "object")
        and #f.remainingPoints == #(q.objectives or {}) + 1 and #f.remainingPoints <= 3
        and q.turnin_x and q.turnin_y and capacity(f) then
      local ok = true
      for _, x in ipairs(f.remainingPoints) do
        if not x.x or not x.y or x.dungeonId or land[x.zoneId] ~= side then ok = false end
      end
      if ok then jobs[#jobs+1] = f end
    end
  end
  table.sort(jobs, function(a,b)
    if a.xpValue == b.xpValue then return a.questId < b.questId end
    return a.xpValue > b.xpValue
  end)
  local function finish(f) return f.remainingPoints[#f.remainingPoints] end
  local function message(f)
    local o = f.quest.objectives[1]
    return o and #f.quest.objectives == 1 and o.kind == "talk"
      and samePoint(f.remainingPoints[1], finish(f))
  end
  -- A single mandatory parent prevents counting the same OR child twice.
  -- Include at most one direct follow-up per reward. The full gate
  -- must pass after that parent alone. Do not add discounted bridge
  -- values, bonus kill XP or a speculative level to these totals.
  local function reward(f)
    local xp, at, time = f.xpValue, finish(f), f.completion
    local children = f.quest.downstream_ids or {}
    local id = #children == 1 and children[1]
    local q = id and data.quests[id]
    local o = q and q.objectives and q.objectives[1]
    local groups = q and q.prereq_groups
    if o and o.kind == "talk" and #q.objectives == 1 and not facts[id]
        and groups and #groups == 1 and #groups[1] == 1 and groups[1][1] == f.questId
        and q.giver_zone_id == at.zoneId and q.giver_x == at.x and q.giver_y == at.y
        and q.giver_kind == "npc" and q.turnin_zone_id == at.zoneId
        and q.turnin_x and q.turnin_y and o.x == q.turnin_x and o.y == q.turnin_y
        and o.zone_id == at.zoneId and not q.exclusive_group_id and not q.dungeon_id
        and q.xp_known and q.xp and q.objective_seconds and q.turnin_seconds
        and not q.class_id and q.level and q.level <= p.level + combatWindowFor(p.level,false,t)
        and eligibility.CanPickUpAfter(s,data,t,f.questId,id) then
      local tail = {zoneId=at.zoneId,x=q.turnin_x,y=q.turnin_y}
      time = time + leg(at,tail) + q.objective_seconds + q.turnin_seconds
      xp, at = xp + eligibility.DecayXp(q.xp,q.level,p.level), tail
    end
    return xp, at, time
  end
  -- Compare shared departures. A message and a returning field job
  -- start in town. Price both field orders through the reward, then
  -- check additional jobs in the visited zones until the level is paid.
  local bound = math.min(#jobs, t.tripPickupLimit)
  local best, bestCost, gain
  for i=1,bound do
    local a = jobs[i]
    local pts = a.remainingPoints
    if #pts == 3 and samePoint(a,finish(a)) and pts[1].zoneId ~= pts[2].zoneId then
      for j=1,bound do
        local b = jobs[j]
        if message(b) and b.zoneId == a.zoneId and b.travel <= a.travel
            and leg(b,a) <= t.tacticalDetourSeconds then
          local back = oldField + direct(lead,b)
          local saved = back - leg(pos,b) - insertion
          if back < math.huge and saved >= t.outingRegionMinSavingsSeconds then
            local xp, at, cost = reward(a)
            local x,y,z = finish(b),pts[1],pts[2]
            cost = cost + leg(pos,b) + leg(b,a) + leg(a,x) + b.completion
              + math.min(leg(x,y) + leg(y,z) + leg(z,a),leg(x,z) + leg(z,y) + leg(y,a))
            xp = xp + b.xpValue
            local attempts = 2
            for _, c in ipairs(jobs) do
              if xp >= need or attempts >= t.tripPickupLimit then break end
              if c ~= a and c ~= b and (c.zoneId == y.zoneId or c.zoneId == z.zoneId)
                  and (finish(c).zoneId == a.zoneId or finish(c).zoneId == c.zoneId) then
                attempts = attempts + 1
                local v, tail, work = reward(c)
                local delta = leg(at,c) + work
                local here = c
                for _, stop in ipairs(c.remainingPoints) do
                  delta, here = delta + leg(here,stop), stop
                end
                if delta < math.huge then
                  xp, cost, at = xp + v, cost + delta, tail
                end
              end
            end
            if xp >= need and cost < (bestCost or math.huge)
                and xp * (lead.travel + lead.remainingTravel + lead.completion + saved)
                  >= lead.xpValue * cost then
              best, bestCost, gain = b,cost,saved
            end
          end
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind, best.outingWitness = true, "level", witness
  end
  return circuitChoice(best,lead,gain)
end

-- A prior preview can disappear after an intervening hand-in. A
-- fresh job at another giver may still be on our way to the field.
-- Restrict the extra pickup to a negligible priced detour.
local function localPair(lead,facts,pos,ctx,capacity,blocked,slots,protected)
  local s,t = ctx.snapshot,ctx.tuning
  -- A nearby pickup can win selection, then lose to the held field
  -- stop when the short horizon prices only the walk to its giver.
  -- Check that specific pickup against both full field loops first.
  local selected
  if not lead.logEntry then
    if protected or lead.kind~="Accept" or not s.questLog or #s.questLog~=1
        or not t.carryPickupSeconds or ctx.tripSchedule then return end
    selected,lead=lead,facts[s.questLog[1].questId]
    if not carryJob(lead) or not carryJob(selected) or lead.quest.class_ids or selected.quest.class_ids
        or not lead.quest.is_leaf or not selected.quest.is_leaf
        or not lead.quest.cluster_id or lead.quest.cluster_id~=selected.quest.cluster_id then return end
  end
  if not lead.isField or not lead.logEntry or not lead.travel or not pos or not pos.x or not pos.y
      or not t.outingFieldMinSavingsSeconds or lead.travel < t.outingFieldMinSavingsSeconds
      or not s.questLog or #s.questLog~=1 or s.questLogStatus~="trusted" or ctx.hasClassShortcuts or ctx.carried or ctx.carryTrip
      or slots-1<=t.questLogTightSlots or not s.player.xpMax or not s.player.xp
      or not lead.remainingPoints or #lead.remainingPoints~=1 or not flightWork(lead,blocked) or lead.zoneId~=pos.zoneId then return end
  local home=lead.remainingPoints[1]
  local function valid(job)
    local a=job.quest
    return a.giver_kind=="npc" and a.giver_npc_id and a.giver_npc_id==a.turnin_npc_id
      and (a.giver_zone_id or a.zone_id)==pos.zoneId and (a.turnin_zone_id or a.zone_id)==pos.zoneId
      and a.turnin_x and a.turnin_y and a.giver_x==a.turnin_x and a.giver_y==a.turnin_y
      and not a.class_id and not a.is_group and #(a.objectives or {})==1
      and not job.dropReserve and hasCombatObjective(a) and job.travelMethod=="ground"
  end
  if not valid(lead) or home.zoneId~=pos.zoneId or home.dungeonId then return end
  local ids={}
  local reach=selected and t.carryPickupSeconds or t.tacticalDetourSeconds
  for id,f in pairs(facts) do
    if (not selected or selected==f) and f.kind=="Accept" and f.zoneId==pos.zoneId
        and f.travel and f.travel<=reach
        -- A new chain can move the hub at its first hand-in. Do
        -- not delay a held leaf using only the first two jobs.
        and (not lead.quest.is_leaf or f.quest.is_leaf)
        and flightWork(f,blocked) and valid(f) and capacity(f) and #f.remainingPoints==2
        and samePoint(f,f.remainingPoints[2]) and not f.remainingPoints[1].dungeonId and f.remainingPoints[1].zoneId==pos.zoneId
        and f.remainingPoints[1].x and f.remainingPoints[1].y then ids[#ids+1]=id end
  end
  if #ids==0 then return end
  table.sort(ids)
  local leg = circuitLegs(ctx)
  local best,gain
  local solo = leg(pos,lead)+leg(lead,home)
  local value = lead.xpValue + (lead.fieldXp or 0)
  if solo==math.huge or value>=s.player.xpMax-s.player.xp then return end
  for i=1,math.min(t.tripPickupLimit,#ids) do
    local f=facts[ids[i]]
    local site=f.remainingPoints[1]
    local extra=leg(pos,f)+leg(f,lead)-leg(pos,lead)
    local detour=selected and t.tacticalDetourSeconds or t.protectedPickupDetourSeconds
    if extra<=detour and leg(home,f)<=reach then
      local usual=solo+leg(home,f)+leg(f,site)+leg(site,f)
      -- Same two hand-ins in both branches. Price both field
      -- orders and charge the longer return to the first giver.
      local joint = leg(pos,f) + math.min(leg(f,lead)+leg(lead,site), leg(f,site)+leg(site,lead))
        + math.max(leg(lead,home),leg(site,home)) + leg(home,f)
      local saving=usual-joint
      if usual<math.huge and saving>=t.outingFieldMinSavingsSeconds and (not gain or saving>gain)
          and value + f.xpValue + (f.fieldXp or 0) < s.player.xpMax - s.player.xp
          and (lead.bridgeValue==0 or f.xpValue*(solo+lead.completion)
            > value*(f.completion+math.max(0,joint-solo))) then
        best,gain=f,saving
      end
    end
  end
  if best then best.finishCamp, best.outingKind = true, "field" end
  return circuitChoice(best,lead,gain)
end

-- Finish a complete local circuit before a long sailing. Both
-- local orders finish at the original departure point. The faster
-- one must also beat the selected overseas job on its own XP rate.
-- Do not charge the overseas job for an assumed return trip.
local function portCircuit(lead,facts,pos,ctx,capacity,blocked,slots,protected)
  local t,s=ctx.tuning,ctx.snapshot
  if protected or #(s.questLog or {})>0 or lead.kind~="Accept" or lead.travelMethod~="boat" or not flightWork(lead,blocked)
      or not t.outingRegionMinSavingsSeconds or lead.travel<t.outingRegionMinSavingsSeconds or ctx.hasClassShortcuts or not s.player.xpMax or not s.player.xp
      or s.questLogStatus~="trusted" or not s.hearthWasRead or not pos or not pos.x or not pos.y or not ctx.zoneDims or ctx.carried or ctx.carryTrip then return end
  local need = s.player.xpMax - s.player.xp
  if lead.xpValue + (lead.fieldXp or 0) >= need or (t.tripPickupLimit or 0)<3
      or not lead.remainingTravel or not lead.completion or lead.bridgeValue>0 then return end
  local offers={}
  for _,f in pairs(facts) do
    local q=f.quest
    if f.kind=="Accept" and f.zoneId==pos.zoneId and f.travelMethod=="ground" and flightWork(f,blocked)
        and not q.class_id and (q.giver_kind=="npc" or q.giver_kind=="object")
        and q.turnin_x and q.turnin_y and #f.remainingPoints==2 and capacity(f)
        and #(q.objectives or {})==1 and not q.is_group and not f.dropReserve then
      local a,b=unpack(f.remainingPoints)
      if a.zoneId==pos.zoneId and b.zoneId==pos.zoneId and a.x and a.y and b.x and b.y
          and not a.dungeonId and not b.dungeonId then offers[#offers+1]=f end
    end
  end
  if #offers<3 then return end
  table.sort(offers,function(a,b)if a.travel==b.travel then return a.questId<b.questId end return a.travel<b.travel end)
  local leg=circuitLegs(ctx)
  local limit=math.min(t.tripPickupLimit,#offers)
  local best, gain, bestRate
  for i=1,limit do
    local a=offers[i]
    local x=a.remainingPoints[1]
    if a.travel<=t.tacticalDetourSeconds and a.quest.objectives[1].kind=="talk" and samePoint(x,a.remainingPoints[2]) then
      for j=1,limit do
        local b=offers[j]
        local y=b.remainingPoints[1]
        if b~=a and hasCombatObjective(b.quest) and samePoint(b,b.remainingPoints[2]) and leg(x,b)<leg(pos,b) then
          for k=1,limit do
            local c=offers[k]
            local z=c.remainingPoints[1]
            if c~=a and c~=b and c.quest.objectives[1].kind=="talk" and samePoint(z,c.remainingPoints[2])
                and leg(z,pos)<=t.tacticalDetourSeconds then
              local shared=leg(pos,a)+leg(a,x)+leg(x,b)+leg(b,y)+leg(y,b)+leg(b,c)+leg(c,z)+leg(z,pos)
              local usual=leg(pos,b)+leg(b,y)+leg(y,b)+leg(b,c)+leg(c,z)+leg(z,a)+leg(a,x)+leg(x,pos)
              local xp=a.xpValue+b.xpValue+c.xpValue
              local work=a.completion+b.completion+c.completion
              local remote=lead.travel+lead.completion+lead.remainingTravel
              if usual<math.huge and usual-shared>=t.outingFieldMinSavingsSeconds and xp<need
                 and xp*remote > (lead.xpValue+(lead.fieldXp or 0))*(shared+work)
                 and (not bestRate or xp > bestRate*(shared+work)) then
                best, gain, bestRate = a, usual-shared, xp/(shared+work)
                if ctx.combatBids and s.timeSeconds then
                  ctx.portTrip={first=a.questId,field=b.questId,last=c.questId,
                    zone=pos.zoneId,level=s.player.level,started=s.timeSeconds}
                end
              end
            end
          end
        end
      end
    end
  end
  if best then best.finishCamp, best.outingKind = true, "port" end
  return circuitChoice(best,lead,gain)
end

-- Use only independently available, fully priced work. The delivery
-- must finish at the recipient, including its talk objective.
local function simpleMessage(f, count, allowObject)
  local q, path = f.quest, f.remainingPoints
  local o = #(q.objectives or {}) == 1 and q.objectives[1]
  if not o or o.kind ~= "talk" or o.source_quest_id or not q.turnin_x or not q.turnin_y
      or (q.giver_kind ~= "npc" and not (allowObject and q.giver_kind=="object"))
      or not q.turnin_npc_id or q.class_id or q.is_group
      or not path or #path ~= count or path[1].dungeonId or path[count].dungeonId
      or not path[1].x or not path[1].y or not samePoint(path[1],path[count])
      or o.x ~= path[1].x or o.y ~= path[1].y or (o.zone_id or q.zone_id) ~= path[1].zoneId
      or path[1].x ~= q.turnin_x or path[1].y ~= q.turnin_y
      or path[1].zoneId ~= (q.turnin_zone_id or q.zone_id) then return end
  return path[1]
end

-- Price two collections through the delivery that the first one
-- unlocks. Use the same end point for both orders. A pickup at the
-- return NPC is only a forecast until it passes the live frontier.
function schedule.localCircuit(lead,facts,pos,ctx,capacity,blocked,protected,credit)
  local s,t=ctx.snapshot,ctx.tuning
  local log=s.questLog
  if not log or #log>2 or #log==0 or ctx.hasClassShortcuts or ctx.carryTrip
      or s.questLogStatus~="trusted" or not s.hearthWasRead or not s.timeSeconds
      or not pos.x or not pos.y or not s.player.xpMax or not s.player.xp
      or not carryJob(lead) or lead.zoneId~=pos.zoneId or lead.travelMethod~="ground" then return end
  local function collection(f)
    if not carryJob(f) or f.zoneId~=pos.zoneId or f.travelMethod~="ground"
        or f.dropReserve or f.quest.is_group or f.quest.class_ids or blocked(f)
        or #(f.quest.objectives or {})~=1 or not f.quest.turnin_x or not f.quest.turnin_y then return end
    local o=f.quest.objectives[1]
    return o.kind=="collect" and not o.source_quest_id and o.x and o.y
      and (o.zone_id or f.quest.zone_id)==pos.zoneId
      and (f.quest.turnin_zone_id or f.quest.zone_id)==pos.zoneId
  end
  local function choose(f,h)
    f.finishCamp,f.outingKind,f.circuitSaving=true,"localTrip",h.saving
    f.circuitQuestId=f.questId==h.item and h.first or h.item
    ctx.localTrip=h
    return f
  end
  local h=s.committedHorizon and s.committedHorizon.localTrip
  if h and h.home==pos.zoneId and h.level==s.player.level and s.timeSeconds>=h.started
      and s.timeSeconds-h.started<t.carryMaxSeconds then
    local first,item,last=facts[h.first],facts[h.item],facts[h.last]
    if not collection(item) or not item.logEntry then return end
    if first and first.logEntry and collection(first) and item.kind=="Collect" then
      if first.kind=="TurnIn" or first.kind=="Collect" and h.last then return choose(first,h) end
    elseif h.last and carryJob(last) and simpleMessage(last,last.logEntry and 1 or 2)
        and not blocked(last) and samePoint(last,h.lastPoint) and item.kind~="TurnIn" then
      if last.kind=="Accept" and capacity(last) and last.travel<=t.protectedPickupDetourSeconds then
        return choose(last,h)
      end
    end
    if h.last and last and last.kind=="Interact" and carryJob(last) and simpleMessage(last,1)
        and samePoint(last,h.recipient) and (item.kind=="TurnIn" or item.kind=="Collect") then
      return choose(item,h)
    end
    return
  end

  if not collection(lead) or not lead.logEntry then return end
  local p=s.player
  local function plan(item,first,saving,id,point)
    return {item=item.questId,first=first.questId,last=id,lastPoint=first.remainingPoints[1],
      recipient=point,home=pos.zoneId,level=p.level,started=s.timeSeconds,saving=math.floor(saving)}
  end
  if #log==2 and lead.kind=="Collect" and lead.quest.is_leaf and #lead.remainingPoints==1 then
    local first=facts[log[1].questId==lead.questId and log[2].questId or log[1].questId]
    if not collection(first) or first.kind~="Collect" or #first.remainingPoints~=1
        or first.travel>=lead.travel or first.bridgeValue<=0
        or #(first.quest.downstream_ids or {})~=1 then return end
    local id=first.quest.downstream_ids[1]
    local q=ctx.quests[id]
    local o=q and #(q.objectives or {})==1 and q.objectives[1]
    local a,b=first.remainingPoints[1],lead.remainingPoints[1]
    if not o or o.kind~="talk" or o.source_quest_id or q.giver_kind~="npc"
        or q.class_id or q.is_group or q.exclusive_group_id or q.dungeon_id or not q.xp_known
        or q.giver_x~=a.x or q.giver_y~=a.y or (q.giver_zone_id or q.zone_id)~=pos.zoneId
        or (q.turnin_zone_id or q.zone_id)~=pos.zoneId or not q.turnin_x or not q.turnin_y
        or o.x~=q.turnin_x or o.y~=q.turnin_y or (o.zone_id or q.zone_id)~=pos.zoneId
        or not q.level or q.level>p.level+getEligibility().CombatWindowFor(p.level,false,t)
        or p.xp+first.xpValue+lead.xpValue>=p.xpMax then return end
    local endAt={zoneId=pos.zoneId,x=q.turnin_x,y=q.turnin_y}
    local leg,direct=carryPrice(ctx,{},true)
    local split=direct(pos,lead)+direct(lead,b)+direct(b,first)+direct(first,a)+direct(a,endAt)
    local together=leg(pos,first)+leg(first,a)+leg(a,lead)+leg(lead,b)+leg(b,endAt)
    if split<math.huge and split-together>=t.carryMinGainSeconds
        and getEligibility().CanPickUpAfter(s,ctx.data,t,first.questId,id) then
      return choose(first,plan(lead,first,split-together,id,endAt))
    end
  elseif #log==1 and not protected and lead.kind=="TurnIn" and lead.quest.is_leaf
      and lead.travel>=t.outingFieldMinSavingsSeconds and p.xp+lead.xpValue<p.xpMax
      and (not credit or credit(lead)==0) then
    -- Pick up an object on the way out of its area. The current
    -- reward stays ahead of the new field work.
    local best
    for _,g in pairs(facts) do
      if g.kind=="Accept" and g.quest.giver_kind=="object" and g.quest.is_leaf
          and g.travel and g.travel<=t.carryPickupSeconds and g.travel<lead.travel
          and #g.remainingPoints==2 and collection(g) and capacity(g)
          and p.xp+lead.xpValue+g.xpValue>=p.xpMax
          and (not best or g.travel<best.travel or g.travel==best.travel and g.questId<best.questId) then
        best=g
      end
    end
    if not best then return end
    local leg,direct=carryPrice(ctx,{},true)
    local site=best.remainingPoints[1]
    local old=direct(pos,lead)+direct(lead,best)+direct(best,site)
    local new=leg(pos,best)+leg(best,lead)+leg(lead,site)
    if old<math.huge and old-new>=t.outingFieldMinSavingsSeconds then
      return choose(best,plan(best,lead,old-new))
    end
  end
end

-- A reservation is a priced complete trip, separate from the short
-- executable horizon. Forecast levels are opportunities, never eligibility
-- overrides. Keep at most tripReservedSlots actual pickups in flight.
function schedule.offer(f,allowHearth,factionPair)
  if not carryJob(f,factionPair) or f.kind~="Accept" or f.dropReserve or f.quest.class_ids
      or f.quest.is_group or not f.quest.turnin_x or not f.quest.turnin_y
      or (f.quest.giver_kind~="npc" and f.quest.giver_kind~="object")
      or #f.remainingPoints==0 or (not allowHearth and f.travelMethod=="hearth") then return end
  for _,pt in ipairs(f.remainingPoints) do
    if pt.dungeonId or not pt.zoneId or not pt.x or not pt.y then return end
  end
  return true
end

function schedule.contained(f,allowHearth,factionPair)
  if not schedule.offer(f,allowHearth,factionPair) then return end
  for _,pt in ipairs(f.remainingPoints) do if pt.zoneId~=f.zoneId then return end end
  return true
end

-- The winning cluster can spread a long portal approach over its whole
-- preview, even when the first quest is a poor use of that trip. Recheck
-- that actual departure against a ready hearth and a compact pickup hub.
-- The first job must win on its own. A small batch of available quest
-- rewards must also cover the next level without assuming any kill XP.
function schedule.hearthHub(lead, facts, pos, ctx, capacity, blocked, slots)
  local s, t = ctx.snapshot, ctx.tuning
  local bind = s.hearthstoneLocation
  if not ctx.priceVisits or not ctx.combatBids or #s.questLog ~= 0
      or ctx.hasClassShortcuts or ctx.carryTrip or ctx.tripSchedule or ctx.portTrip or ctx.localTrip
      or not s.hearthWasRead or not s.hearthAvailable or s.hearthCooldownSeconds ~= 0
      or not bind or not bind.zoneId or not bind.x or not bind.y or not pos.x or not pos.y
      or not s.player.xp or not s.player.xpMax or s.player.xp >= s.player.xpMax
      or slots <= t.visitBatchMinOffers or lead.travelMethod ~= "portal" or lead.zoneId == pos.zoneId
      or not schedule.contained(lead) or lead.travel < t.carryMinLegSeconds then return end

  local offers, starts = {}, {}
  local firstTime = lead.travel + lead.completion + lead.remainingTravel
  for _, f in pairs(facts) do
    if f.zoneId ~= pos.zoneId and f.zoneId ~= lead.zoneId and schedule.contained(f,true)
        and capacity(f) and not blocked(f) and f.quest.level
        and f.quest.level >= s.player.level - t.visitBatchLevelGap then
      offers[#offers+1] = f
      if f.travelMethod == "hearth" and f.travel <= lead.travel * t.carryLocalFraction
          and lead.travel - f.travel >= t.carryMinLegSeconds
          and f.xpValue >= lead.xpValue + (lead.bridgeValue or 0)
          and f.travel + f.completion + f.remainingTravel < firstTime then
        starts[#starts+1] = f
      end
    end
  end
  if #starts == 0 then return end
  table.sort(starts,function(a,b)
    if a.travel == b.travel then return a.questId < b.questId end
    return a.travel < b.travel
  end)
  -- The approach already spent the stone. Price nearby pickups without it.
  local leg = carryPrice(ctx, {}, true, ctx.data.terrainWorld)
  local need = s.player.xpMax - s.player.xp
  for i = 1, math.min(#starts, t.tripPickupLimit) do
    local start, rewards = starts[i], {}
    for _, other in ipairs(offers) do
      if other ~= start and other.zoneId == start.zoneId and leg(start,other) <= t.carryPickupSeconds then
        rewards[#rewards+1] = other.xpValue
      end
    end
    table.sort(rewards)
    local count = math.min(#rewards, slots-1, t.tripPickupLimit-1)
    local xp = start.xpValue
    for j = 1, count do xp = xp + rewards[#rewards-j+1] end
    if count >= t.visitBatchMinOffers and xp >= need then
      start.finishCamp, start.outingKind = true, "hearthHub"
      return circuitChoice(start, lead, lead.travel - start.travel)
    end
  end
end

-- A nearby letter can pay as much as the first job after a hearth.
-- Compare the complete frontier itineraries. Each may use the stone
-- once, on the approach or after picking up the letter.
function schedule.beforeHearth(lead, facts, pos, ctx, capacity, blocked)
  local s, t = ctx.snapshot, ctx.tuning
  if not ctx.priceVisits or ctx.combatBids or #s.questLog ~= 0
      or ctx.hasClassShortcuts or ctx.carryTrip or ctx.tripSchedule or ctx.portTrip or ctx.localTrip
      or not s.hearthWasRead or not s.hearthAvailable or s.hearthCooldownSeconds ~= 0
      or lead.travelMethod ~= "hearth" or lead.travel < t.carryMinLegSeconds
      or lead.zoneId == pos.zoneId or not schedule.contained(lead,true) then return end
  local firstTime = lead.travel + lead.completion + lead.remainingTravel
  local best, gain
  for _, f in pairs(facts) do
    if f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.travel <= t.tacticalDetourSeconds
        and schedule.offer(f) and f.xpValue >= lead.xpValue and capacity(f) and not blocked(f) then
      local reward = simpleMessage(f,2)
      if reward and reward.zoneId ~= pos.zoneId and reward.zoneId ~= lead.zoneId then
        local travel = f.travel + f.remainingTravel
        local saved = firstTime - (travel + f.completion)
        if travel < lead.travel and saved >= t.outingRegionMinSavingsSeconds
            and (not best or saved > gain or saved == gain and f.questId < best.questId) then
          best, gain = f, saved
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, "beforeHearth"
    return circuitChoice(best, lead, gain)
  end
end

-- Check field objects on the way out and back. Leave NPC pickups to
-- the hub scheduler, which can value other work at the same camp.
-- Recheck the log after each action. A proposed pickup earns no XP.
function schedule.sharedReturn(lead, facts, pos, ctx, capacity, blocked, credit)
  local s, t = ctx.snapshot, ctx.tuning
  if not ctx.priceVisits or not ctx.combatBids or ctx.hasClassShortcuts or ctx.tripSchedule
      or ctx.carryTrip or not s.hearthWasRead or not pos.x or not pos.y
      or not carryJob(lead) or not lead.logEntry or lead.zoneId ~= pos.zoneId
      or lead.travelMethod ~= "ground" or lead.quest.is_group or lead.quest.class_ids
      or lead.dropReserve or blocked(lead) or earnsLevel(lead,s.player) then return end
  local log, pickup = s.questLog, t.carryPickupSeconds
  local ready = lead.kind == "TurnIn" and lead.logEntry.readyToTurnIn
  local message = lead.kind == "Interact" and simpleMessage(lead,1,true)
  local collection = lead.kind == "Collect" and #lead.remainingPoints == 1
    and lead.remainingPoints[1].zoneId == pos.zoneId
  if not (ready or collection or message) or lead.travel < (message and pickup or 2*pickup)
      or (#log ~= 1 and not (ready and #log == 2)) then return end

  local leg, direct = carryPrice(ctx, {}, true, ctx.data.terrainWorld)
  local best, gain
  local function compare(f, split, joined)
    if split == math.huge or joined == math.huge then return end
    local saved = split - joined
    if saved < t.outingFieldMinSavingsSeconds + (ready and credit(lead) or 0) then return end
    if not best or saved > gain or saved == gain and f.questId < best.questId then
      best, gain = f, saved
    end
  end
  if #log == 2 then
    -- The second collection pays out here. Its field-to-reward leg
    -- is common to both orders, but still has to be traversable.
    local f = facts[log[1].questId == lead.questId and log[2].questId or log[1].questId]
    if carryJob(f) and f.logEntry and f.kind == "Collect" and f.quest.giver_kind == "object"
        and not f.dropReserve
        and not f.quest.is_group and not f.quest.class_ids and not blocked(f)
        and f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.travel < lead.travel
        and #f.remainingPoints == 1 then
      local reward = f.remainingPoints[1]
      if reward.zoneId == pos.zoneId and leg(reward,pos) <= t.tacticalDetourSeconds
          and leg(f,reward) < math.huge then
        compare(f, direct(pos,lead) + direct(lead,f), leg(pos,f) + leg(reward,lead))
      end
    end
  else
    for _, f in pairs(facts) do
      if f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.quest.giver_kind == "object"
          and schedule.contained(f)
          and #f.remainingPoints == 2 and capacity(f) and not blocked(f) then
        local field, reward = f.remainingPoints[1], f.remainingPoints[2]
        if collection and f.travel <= lead.travel and #(f.quest.objectives or {}) == 1
            and f.quest.objectives[1].kind == "collect"
            and leg(reward,lead) <= t.tacticalDetourSeconds
            and leg(f,field) < math.huge and leg(field,reward) < math.huge then
          -- The new job ends beside the original objective. Its internal
          -- legs are identical whichever job goes first.
          local finish = lead.remainingPoints[1]
          compare(f, direct(pos,lead) + direct(lead,finish) + direct(finish,f),
            leg(pos,f) + leg(reward,lead) + leg(lead,finish))
        elseif not collection and f.travel <= pickup and simpleMessage(f,2,true)
            and (message and samePoint(reward,lead) or ready and leg(reward,lead) <= pickup) then
          compare(f, direct(pos,lead) + direct(lead,f) + direct(f,reward),
            leg(pos,f) + leg(f,reward) + leg(reward,lead))
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, "fieldCircuit"
    return circuitChoice(best, lead, gain)
  end
end

-- A message can outrank field work solely because the latter is
-- orange. Before leaving, compare the two active jobs including the
-- remaining objective and reward. A scheduled pickup is never used
-- as evidence of progress or an extra slot.
function schedule.beforeDelivery(lead, facts, pos, ctx, blocked, protected)
  local s, t = ctx.snapshot, ctx.tuning
  local log = s.questLog
  if not log or #log ~= 2 or s.questLogStatus ~= "trusted" or not s.hearthWasRead
      or ctx.hasClassShortcuts or not pos.zoneId or not pos.x or not pos.y
      or not carryJob(lead) or not lead.logEntry or lead.zoneId == pos.zoneId
      or lead.quest.is_group or lead.quest.class_ids or blocked(lead)
      or lead.kind ~= "Interact" or not lead.remainingPoints or #lead.remainingPoints ~= 1
      or not samePoint(lead, lead.remainingPoints[1]) or earnsLevel(lead, s.player) then return end

  local id = log[1].questId
  if id == lead.questId then id = log[2].questId end
  local f = facts[id]
  if not carryJob(f) or not f.logEntry or f.logEntry.readyToTurnIn or blocked(f)
      or f.quest.is_group or f.quest.class_ids or f.dropReserve or not f.isField
      or f.zoneId ~= pos.zoneId or f.travelMethod ~= "ground"
      or not f.remainingPoints or #f.remainingPoints < 1 or #f.remainingPoints > 2 then return end
  local reward = f.remainingPoints[#f.remainingPoints]
  if not reward.x or not reward.y or reward.dungeonId
      or reward.zoneId ~= (f.quest.turnin_zone_id or f.quest.zone_id)
      or reward.x ~= f.quest.turnin_x or reward.y ~= f.quest.turnin_y then return end

  -- Give the separate trips every possible hearth. Require the
  -- combined trip to win with normal travel and no risk surcharge.
  local leg, direct = carryPrice(ctx, {}, true, ctx.data.terrainWorld)
  local together, split, threshold
  if reward.zoneId == pos.zoneId then
    -- Both orders traverse the same field stops. Check their access
    -- and cancel that cost. Give the delivery-first order a free exit
    -- from the local reward, as in finishLocal.
    local prev = f
    for _, point in ipairs(f.remainingPoints) do
      if point.zoneId ~= pos.zoneId or point.dungeonId or not point.x or not point.y
          or leg(prev, point) == math.huge then return end
      prev = point
    end
    together = leg(pos, f) + leg(reward, lead)
    split = direct(pos, lead) + direct(lead, f)
    threshold = t.outingFieldMinSavingsSeconds
  elseif reward.zoneId == lead.zoneId and #f.remainingPoints == 1 and f.kind == "Collect"
      and not protected and not ctx.carryTrip and not ctx.tripSchedule then
    -- Both rewards are across the border. Compare to the same endpoint
    -- and only advance a collection without a vendor or combat source.
    local o = (f.quest.objectives or {})[f.objectiveIndex]
    if not o or o.kind ~= "collect" or o.target_npc_id or o.source_quest_id
        or o.verb == "buy" or lead.travel < t.outingRegionMinSavingsSeconds then return end
    together = leg(pos, f) + leg(f, lead) + leg(lead, reward)
    split = direct(pos, lead) + direct(lead, f) + direct(f, reward)
    threshold = t.outingRegionMinSavingsSeconds
  else
    return
  end
  if split < math.huge and split - together >= threshold then
    f.finishCamp, f.outingKind = true, "beforeDelivery"
    return circuitChoice(f, lead, split - together)
  end
end

-- Evaluate complete jobs at either end of a long approach. Keep
-- the original giver as the exit so a detour must pay its return.
function schedule.visitAt(zone,lead,facts,pos,ctx,capacity,blocked,leg,rate)
  local s,t = ctx.snapshot,ctx.tuning
  local p = s.player
  local live, future, seen = {}, {}, {}
  for _,f in pairs(facts) do
    if f ~= lead and f.zoneId == zone and schedule.contained(f) and capacity(f) and not blocked(f)
        and not f.bagDelivery and f.quest.level and f.quest.level >= p.level-t.visitBatchLevelGap
        and (zone == lead.zoneId or f.travelMethod == "ground") and #f.remainingPoints <= 4 then
      live[#live+1] = f
    end
  end
  if #live == 0 then return end
  table.sort(live,function(a,b)
    if a.travel ~= b.travel then return a.travel < b.travel end
    return a.questId < b.questId
  end)
  local e, jobs, checks = getEligibility(), {}, {}
  local function add(id,q,origin,points,opens,f)
    local at,travel = origin,0
    for _,pt in ipairs(points) do
      travel,at = travel+leg(at,pt),pt
    end
    if travel == math.huge or not q.xp then return end
    local cache = {}
    local function value(level)
      if cache[level] then return unpack(cache[level]) end
      if level ~= p.level then
        checks[level] = checks[level] or e.ForecastPickupCheck(s,ctx.data,t,level)
        if not checks[level](id) then cache[level]={0,0} return end
      end
      local mult = combatDifficultyMultiplier(q,level,false,t)
      local work,_,_,estimate = remainingObjectiveSeconds(q,nil,t,mult,nil,id,level,true)
      local xp = e.DecayXp(q.xp,q.level,level) + (estimate or 0)
      local time = work + (q.turnin_seconds or t.turninSeconds)
      if f and level == p.level then time = math.max(time,f.completion) end
      cache[level] = {xp,time}
      return xp,time
    end
    jobs[#jobs+1] = {live=f, origin=origin, last=at, travel=travel, value=value,
      opens=opens, closes=q.max_useful_level or p.level}
  end
  for i=1,math.min(#live,8) do
    local f=live[i]
    add(f.questId,f.quest,f,f.remainingPoints,p.level,f)
  end
  local function consider(id)
    if seen[id] or facts[id] then return end
    seen[id] = true
    local q = ctx.quests[id]
    if not q or not q.xp_known or not q.xp or not q.level or not q.max_useful_level
        or q.is_group or q.class_id or q.class_ids or q.dungeon_id or q.exclusive_group_id
        or q.giver_kind ~= "npc" or (q.giver_zone_id or q.zone_id) ~= zone
        or (q.turnin_zone_id or q.zone_id) ~= zone or not q.turnin_x or not q.turnin_y
        or not q.giver_x or not q.giver_y or #(q.objectives or {}) > 3 then return end
    local level = math.max(p.level+1, q.min_level or 1)
    while level <= p.level+t.tripScheduleLevels and
        (q.quest_level or q.level) > level+e.CombatWindowFor(level,false,t) do level=level+1 end
    if level > math.min(q.max_useful_level,59,p.level+t.tripScheduleLevels) then return end
    local points = {}
    for _,o in ipairs(q.objectives or {}) do
      if not o.x or not o.y or (o.zone_id or q.zone_id) ~= zone or o.source_quest_id
          or o.verb == "buy" or o.dungeon_id then return end
      points[#points+1] = {x=o.x,y=o.y,zoneId=zone}
    end
    points[#points+1] = {x=q.turnin_x,y=q.turnin_y,zoneId=zone}
    future[#future+1] = {id=id,level=level,points=points,
      origin={x=q.giver_x,y=q.giver_y,zoneId=zone}}
  end
  for _,list in ipairs({ctx.outingFrontier.blocked,ctx.outingExcluded}) do
    for _,b in ipairs(list) do
      if b.reason=="quest level too high" or b.reason=="below min level"
          or b.reason=="pickup above level bound" then consider(b.questId) end
    end
  end
  table.sort(future,function(a,b)
    if a.level~=b.level then return a.level<b.level end
    return a.id<b.id
  end)
  for i=1,math.min(#future,4) do
    local v=future[i]
    add(v.id,ctx.quests[v.id],v.origin,v.points,v.level)
  end
  local plan = FG.Terrain.Visit(pos,p,jobs,lead,leg,rate,t.visitBeamWidth,t.tripScheduleLevels,t.zoneVisitSavings)
  if not plan then return end
  -- Delaying a pickup past its useful window invalidates the comparison.
  if plan.level > p.level then
    checks[plan.level] = checks[plan.level] or e.ForecastPickupCheck(s,ctx.data,t,plan.level)
    if not checks[plan.level](lead.questId) then return end
  end
  return plan
end

function schedule.zoneVisit(lead, facts, pos, ctx, capacity, blocked)
  local s,t = ctx.snapshot,ctx.tuning
  local p = s.player
  if not ctx.priceVisits or not FG.Terrain or not t.zoneVisitSavings or t.zoneVisitSavings <= 0
      or (t.tripScheduleLevels or 0) < 1 or #s.questLog ~= 0 or ctx.hasClassShortcuts
      or ctx.tripSchedule or ctx.carryTrip or ctx.portTrip or ctx.localTrip
      or not p.xp or not p.xpMax or p.xp >= p.xpMax or not pos.x or not pos.y
      or not schedule.contained(lead) or lead.zoneId == pos.zoneId
      or lead.travel < t.outingRegionMinSavingsSeconds or lead.bagDelivery
      or lead.isExitBreadcrumb or not s.hearthWasRead or not s.timeSeconds then return end
  local leg = carryPrice(ctx,{},true,ctx.data.terrainWorld)
  local xp = lead.xpValue + math.max(lead.fieldXp or 0,lead.fieldEstimate or 0)
  local function rate(approach)
    local secs = approach + lead.remainingTravel + lead.completion
    if secs <= 0 then return math.huge end
    return math.max(xp/secs,(xp+(lead.bridgeValue or 0))/(secs+(lead.bridgeTime or 0)))
  end
  local plan = schedule.visitAt(pos.zoneId,lead,facts,pos,ctx,capacity,blocked,leg,rate(lead.travel))
  -- Both arrival orders already pay to enter the next zone. Remove
  -- the shared approach from the benchmark XP rate for that comparison.
  -- A chain can unlock work in the same field as the proposed
  -- detour. Start the chain before spending that visit.
  local arrival
  if lead.quest.is_leaf then
    arrival = schedule.visitAt(lead.zoneId,lead,facts,pos,ctx,capacity,blocked,leg,rate(0))
  end
  if arrival and (not plan or arrival.gain > plan.gain) then plan=arrival end
  if plan then
    local f=plan.first
    -- The margin includes XP value. It is not a travel-time saving.
    f.finishCamp, f.outingKind, f.circuitQuestId = true, "zoneVisit", lead.questId
    return f
  end
end

-- An immediate hand-off can get stranded when a distant stack of
-- rewards wins. Price the later trip back, including the same exit.
function schedule.returnVisit(lead,facts,pos,ctx,capacity,blocked,slots,credit,protected,candidates)
  local t,s=ctx.tuning,ctx.snapshot
  local world=ctx.data.terrainWorld
  local rect=world and world.zones.zone_dimensions[pos.zoneId]
  if not rect or not rect.walks or not rect.walks[travellerFaction(ctx)]
      or not ctx.combatBids or not ctx.batchVisits or #s.questLog<2
      or ctx.carryTrip or ctx.tripSchedule or ctx.portTrip or ctx.localTrip or ctx.hasClassShortcuts
      or not s.hearthWasRead or not s.timeSeconds or not pos.x or not pos.y
      or not s.player.xp or not carryJob(lead) or lead.kind~="TurnIn" or not lead.logEntry
      or lead.zoneId~=pos.zoneId or lead.travel<t.outingRegionMinSavingsSeconds
      or lead.travelMethod~="ground" and lead.travelMethod~="flight"
      or not s.player.xpMax or blocked(lead) or not lead.logEntry.readyToTurnIn
      or lead.quest.is_group or lead.quest.class_ids
      or earnsLevel(lead,s.player) then return end
  local leg,direct=carryPrice(ctx,{},true,world)
  local age=credit(lead)
  local ready,letter,close=0,nil,nil
  for _,entry in ipairs(s.questLog) do
    local f=facts[entry.questId]
    if entry.isFailed then return end
    if carryJob(f) and f.logEntry and f.zoneId==pos.zoneId and not blocked(f) then
      if f.kind=="TurnIn" and f.travel>=t.outingRegionMinSavingsSeconds
          and leg(f,lead)<=t.carryPickupSeconds then
        ready=ready+1
        age=math.max(age,credit(f))
      elseif f.kind=="Interact" and simpleMessage(f,1) and samePoint(f,f.remainingPoints[1]) then
        if f.travel<=t.protectedPickupDetourSeconds and f.travelMethod=="ground"
            and candidates[f.questId] and (not protected or f.protectedWork)
            and (not close or f.travel<close.travel or f.travel==close.travel and f.questId<close.questId) then
          close=f
        elseif f.travel>=t.outingRegionMinSavingsSeconds and leg(f,lead)<=t.carryPickupSeconds
            and (not letter or f.questId<letter.questId) then letter=f end
      end
    end
  end
  local function chooseVisit(f,gain,h)
    f.finishCamp,f.outingKind=true,"returnVisit"
    ctx.returnVisit=h
    return circuitChoice(f,lead,gain)
  end
  if close then
    local old=direct(pos,lead)+direct(lead,close)+direct(close,lead)
    local gain=old-leg(pos,close)-leg(close,lead)
    if old<math.huge and gain-age>=t.outingFieldMinSavingsSeconds then return chooseVisit(close,gain) end
  end
  if not letter or ready<t.visitBatchMinOffers or slots<=t.questLogTightSlots+t.tripFreeSlots then return end
  -- A held delivery identifies the planned return to this cluster.
  -- Consider two independent loops that each pay at their own giver.
  local function collection(f)
    if not carryJob(f) or f.zoneId~=pos.zoneId or f.travelMethod~="ground" or f.quest.is_group
        or f.quest.class_ids or f.dropReserve or blocked(f) or (f.logEntry and not candidates[f.questId])
        or #(f.quest.objectives or {})~=1 or not f.quest.turnin_x or not f.quest.turnin_y then return end
    local q,o=f.quest,f.quest.objectives[1]
    if o.kind~="collect" or o.source_quest_id or o.dungeon_id or not o.x or not o.y or o.verb=="buy"
        or (o.zone_id or q.zone_id)~=pos.zoneId or q.giver_kind~="npc"
        or q.giver_x~=q.turnin_x or q.giver_y~=q.turnin_y
        or (q.giver_zone_id or q.zone_id)~=pos.zoneId or (q.turnin_zone_id or q.zone_id)~=pos.zoneId then return end
    if f.kind=="Accept" then return schedule.contained(f) and #f.remainingPoints==2 and capacity(f) end
    return f.logEntry and (f.kind=="Collect" and #f.remainingPoints==1 or f.kind=="TurnIn" and f.logEntry.readyToTurnIn)
  end
  -- Revalidate both legs before continuing. No log, progress, level
  -- or transport availability is inferred from the prior recommendation.
  local h=s.committedHorizon and s.committedHorizon.returnVisit
  if h and h.exit==lead.questId and h.letter==letter.questId and h.level==s.player.level and h.zone==pos.zoneId
      and s.timeSeconds>=h.start and s.timeSeconds-h.start<t.carryMaxSeconds then
    local f=facts[h.a]
    if cachedNumberKeys(s.completedQuests)[h.a] then
      f=facts[h.b]
    elseif not collection(facts[h.b]) then return end
    if not collection(f) or (protected and not f.protectedWork)
        or (f.kind=="Accept" and earnsLevel(f,s.player)) then return end
    local endAt=f.remainingPoints[#f.remainingPoints] or f
    if f.kind=="Accept" and (leg(f,f.remainingPoints[1])==math.huge
        or leg(f.remainingPoints[1],endAt)==math.huge) then return end
    if f.kind=="Collect" and leg(f,endAt)==math.huge then return end
    local old=direct(pos,lead)+direct(lead,f)+direct(endAt,lead)
    local gain=old-leg(pos,f)-leg(endAt,lead)
    if old<math.huge and gain>=t.outingFieldMinSavingsSeconds and h.saving-age>=t.outingFieldMinSavingsSeconds then
      return chooseVisit(f,gain,h)
    end
    return
  end
  if protected or ready+1~=#s.questLog or not ctx.priceVisits then return end
  local directReturn = direct(pos,lead)
  if directReturn==math.huge then return end
  local jobs={}
  for _,f in pairs(facts) do
    if f.kind=="Accept" and f.zoneId==pos.zoneId and f.travel and f.travel<lead.travel
        and f.quest.level and f.quest.level>=s.player.level-t.visitBatchLevelGap and collection(f) then
      jobs[#jobs+1]=f
      if #jobs>t.tripPickupLimit then return end
    end
  end
  -- Equal endpoints, equal work. Give the separate trip the
  -- cheaper order and a cooled stone. Both loops' internal walks
  -- cancel in the travel delta, but count against the XP rate.
  local effort={}
  for _,f in ipairs(jobs) do
    local site=f.remainingPoints[1]
    effort[f]=leg(f,site)+leg(site,f)+f.completion
  end
  local best
  for _,a in ipairs(jobs) do
    if a.travel<=t.carryPickupSeconds and candidates[a.questId] then
      for _,b in ipairs(jobs) do
        if a~=b and s.player.xp+a.xpValue+b.xpValue<s.player.xpMax then
          local old=directReturn+math.min(
            direct(lead,a)+direct(a,b)+direct(b,lead),
            direct(lead,b)+direct(b,a)+direct(a,lead))
          local joint=leg(pos,a)+leg(a,b)+leg(b,lead)
          local delay=joint+effort[a]+effort[b]-directReturn
          local allowance=(a.xpValue+b.xpValue)*(directReturn+lead.completion)/lead.xpValue
          local gain=old-joint-math.max(0,delay-allowance)
          if old<math.huge and gain-age>=t.outingFieldMinSavingsSeconds
              and (not best or gain>best.saving or gain==best.saving and (a.questId<best.a
              or a.questId==best.a and b.questId<best.b)) then
            best={a=a.questId,b=b.questId,exit=lead.questId,letter=letter.questId,
              zone=pos.zoneId,start=s.timeSeconds,level=s.player.level,saving=gain}
          end
        end
      end
    end
  end
  if best then return chooseVisit(facts[best.a],best.saving,best) end
end

-- After choosing an actual field destination, check whether a giver
-- on the approach sends us straight back to that same site. The
-- protected leg ends at the original field, not the new objective.
function schedule.giverBeforeField(field,facts,pos,ctx,capacity,blocked,slots)
  local t,s=ctx.tuning,ctx.snapshot
  if not ctx.priceVisits or not ctx.combatBids then return end
  -- The greedy choice can still change in ordering polish. Require
  -- either the selected terrain step or a single field job in town.
  local town = field.kind=="Accept" and schedule.contained(field) and simpleMessage(field,2)
    and field.zoneId==pos.zoneId and field.travelMethod=="ground"
    and field.travel<=t.protectedPickupDetourSeconds and #s.questLog==1
  if town then field=facts[s.questLog[1].questId] end
  if not carryJob(field) or (not town and field.outingKind~="terrainTrip") or not field.isField or not field.logEntry
      or field.zoneId~=pos.zoneId or field.travelMethod~="ground" or field.travel<t.carryPickupSeconds
      or slots<=t.questLogTightSlots+t.tripFreeSlots or not s.hearthWasRead or not s.timeSeconds
      or ctx.hasClassShortcuts or ctx.tripSchedule or ctx.carryTrip or ctx.localTrip or ctx.portTrip
      or not ctx.data.terrainWorld or field.dropReserve
      or not pos.x or not pos.y or field.quest.is_group or field.quest.class_ids or not field.remainingPoints
      or not (field.kind=="Kill" or field.kind=="Collect") or blocked(field) then return end
  local leg,direct=carryPrice(ctx,{},false,ctx.data.terrainWorld)
  local travel=leg(pos,field)
  if travel==math.huge then return end
  local offers={}
  for _,g in pairs(facts) do
    if g.kind=="Accept" and g.zoneId==pos.zoneId and g.travelMethod=="ground" and g.travel
        and g.travel<=field.travel and g.quest.giver_kind=="npc" and schedule.contained(g)
        and #g.remainingPoints>=2 and #g.remainingPoints<=3 and samePoint(g,g.remainingPoints[#g.remainingPoints])
        and g.quest.level and g.quest.level>=s.player.level-t.visitBatchLevelGap and capacity(g) and not blocked(g) then
      local match=#(g.quest.objectives or {})==#g.remainingPoints-1
      for _,o in ipairs(g.quest.objectives or {}) do
        if o.source_quest_id or (o.kind~="kill" and o.kind~="collect") or o.verb=="buy" then match=false end
      end
      if match then
        offers[#offers+1]=g
        if #offers>t.tripPickupLimit then return end
      end
    end
  end
  local best,saving
  for _,g in ipairs(offers) do
    local site=g.remainingPoints[1]
    local via=leg(pos,g)+leg(g,field)
    local reach=leg(field,site)
    local pay=field.remainingPoints[1]
    -- Compare two complete outings when both rewards are in town.
    if town and #field.remainingPoints==1 and pay and pay.zoneId==pos.zoneId and pay.x and pay.y
        and not pay.dungeonId and #g.remainingPoints==2
        and leg(pay,g)<=t.tacticalDetourSeconds and leg(pos,g)<=t.tacticalDetourSeconds
        and via-travel<=t.protectedPickupDetourSeconds and reach<travel then
      local old=direct(pos,field)+direct(field,pay)+direct(pay,g)+direct(g,site)+direct(site,g)+direct(g,pay)
      local gain=old-via-reach-leg(site,g)-leg(g,pay)
      if old<math.huge and gain>=t.outingRegionMinSavingsSeconds and
          (not best or gain>saving or gain==saving and g.questId<best.questId) then
        best,saving=g,gain
      end
    -- In the field, compare through the first shared work site.
    elseif not town and via-travel<=t.protectedPickupDetourSeconds and reach<=t.tacticalDetourSeconds
        and (#g.remainingPoints==2 or leg(site,g.remainingPoints[2])<=t.tacticalDetourSeconds) then
      local old=direct(pos,field)+direct(field,g)+direct(g,site)
      local gain=old-via-reach
      if old<math.huge and gain>=t.outingFieldMinSavingsSeconds and
          (not best or gain>saving or gain==saving and g.questId<best.questId) then
        best,saving=g,gain
      end
    end
  end
  if best then
    best.finishCamp,best.outingKind=true,"fieldGiver"
    return circuitChoice(best,field,saving)
  end
end

-- Compare departures with the same unfinished work and exit. Keep only
-- the first action, including when the original lead needs protection
-- from the short horizon's subsequent reordering.
function schedule.visitExit(lead, facts, pos, ctx, capacity, blocked, candidates, slots, credit, protected)
  local s,t = ctx.snapshot,ctx.tuning
  local log = ctx.activeLog or s.questLog
  local world = ctx.data.terrainWorld
  local rect = world and world.zones.zone_dimensions[pos.zoneId]
  if not rect or not rect.walks or not rect.walks[travellerFaction(ctx)]
      or not pos.x or not pos.y or ctx.hasClassShortcuts or ctx.carryTrip or ctx.localTrip or ctx.portTrip
      or not s.hearthWasRead or not s.timeSeconds or not s.player.xp or not s.player.xpMax
      or slots <= t.questLogTightSlots + t.tripFreeSlots or #log > 3 then return end
  local function localJob(f)
    return carryJob(f) and f.zoneId == pos.zoneId and not f.dropReserve
      and not f.quest.is_group and not f.quest.class_ids and not blocked(f)
  end
  if not localJob(lead) or (protected and lead.travelMethod ~= "hearth") then return end
  for _,entry in ipairs(log) do if entry.isFailed then return end end
  -- The player can stand a few yards off a giver's recorded position.
  -- Quest-to-quest matches still require the exact destination.
  local function here(point)
    return point and point.zoneId == pos.zoneId and point.x and point.y
      and yardsInZone(pos.zoneId,pos.x,pos.y,point.x,point.y,ctx.zoneDims,t) <= 5
  end
  local function offer(f)
    return f.kind == "Accept" and f.zoneId == pos.zoneId and f.travelMethod == "ground"
      and schedule.contained(f) and f.quest.giver_kind == "npc" and capacity(f) and not blocked(f)
  end
  local function choose(f,other,gain)
    if gain < t.outingFieldMinSavingsSeconds or not (gain < math.huge) then return end
    f.finishCamp, f.outingKind = true, "terrainTrip"
    return circuitChoice(f,other,gain)
  end
  local leg,direct = carryPrice(ctx,{},false,world)
  if lead.kind == "TurnIn" then
    if not lead.logEntry or not lead.logEntry.readyToTurnIn or earnsLevel(lead,s.player) then return end
    local other
    for _,entry in ipairs(log) do
      local f = facts[entry.questId]
      if f ~= lead and candidates[entry.questId] and localJob(f) and f.logEntry then
        if f.kind == "TurnIn" and f.logEntry.readyToTurnIn and not earnsLevel(f,s.player) then
          if other then return end
          other = f
        elseif #log == 2 and f.isField then
          other = f
        end
      end
    end
    if not other then return end
    -- Before spending a ready stone, take an on-the-spot message only
    -- when its recipient is on the path between two confirmed rewards.
    if lead.travelMethod == "hearth" then
      if other.kind ~= "TurnIn" or not s.hearthAvailable or s.hearthCooldownSeconds ~= 0
          or ctx.tripSchedule or not s.hearthstoneLocation then return end
      local best,saved
      for _,f in pairs(facts) do
        if offer(f) and here(f) then
          local dest = simpleMessage(f,2)
          if dest and leg(lead,dest) <= t.carryPickupSeconds and leg(dest,other) <= t.carryPickupSeconds then
            local extra = leg(lead,dest) + leg(dest,other) - leg(lead,other)
            local gain = direct(lead,f) + direct(f,dest) - leg(lead,dest) - leg(pos,f)
            if leg(lead,other) < math.huge and extra <= t.tacticalDetourSeconds and gain < math.huge and (not best or gain > saved
                or gain == saved and f.questId < best.questId) then best,saved = f,gain end
          end
        end
      end
      if best then return choose(best,lead,saved) end
      return
    end
    if #log ~= 2 or lead.travelMethod ~= "ground" or other.travelMethod ~= "ground"
        or lead.travel <= t.tacticalDetourSeconds then return end
    if other.kind == "TurnIn" then
      if ctx.tripSchedule or s.player.xp + lead.xpValue + other.xpValue >= s.player.xpMax then return end
      -- End both orders at the same available pickup. Select that offer
      -- by its complete cost per XP from the nearer of the two rewards.
      local exit,rate
      local count = 0
      for _,f in pairs(facts) do
        if offer(f) and #f.remainingPoints == 2 and f.completion and f.remainingTravel then
          count = count + 1
          if count > t.tripPickupLimit then return end
          local approach = math.min(leg(lead,f),leg(other,f))
          local cost = (approach + f.completion + f.remainingTravel) / (f.xpValue + (f.bridgeValue or 0))
          if cost < math.huge and (not exit or cost < rate or cost == rate and f.questId < exit.questId) then
            exit,rate = f,cost
          end
        end
      end
      if not exit then return end
      local a = leg(pos,lead) + leg(lead,other) + leg(other,exit) + credit(other)
      local b = leg(pos,other) + leg(other,lead) + leg(lead,exit) + credit(lead)
      if a < b then return choose(lead,other,b-a) end
      return choose(other,lead,a-b)
    end
    -- A local field job unlocks a return to the waiting reward.
    -- Both orders finish with the same child, whose cost cancels.
    local path,ids = other.remainingPoints,other.quest.downstream_ids
    if other.isField and path and #path == 1 and here(path[1]) and not path[1].dungeonId
        and other.travel <= t.tacticalDetourSeconds and ids and #ids == 1 and (other.bridgeValue or 0) > 0 then
      local child,e = ctx.data.quests[ids[1]],getEligibility()
      if child and child.giver_zone_id == pos.zoneId and child.giver_x == path[1].x and child.giver_y == path[1].y
          and child.turnin_zone_id == lead.zoneId and child.turnin_x == lead.x and child.turnin_y == lead.y
          and child.xp_known and child.xp and child.xp > 0 and not child.is_group and not child.dungeon_id
          and not child.class_id and not child.class_ids and not child.exclusive_group_id
          and e and e.CanPickUpAfter and e.CanPickUpAfter(s,ctx.data,t,other.questId,ids[1]) then
        return choose(other,lead,direct(pos,lead) + direct(lead,other) - leg(pos,other) - credit(lead))
      end
    end
    return
  end
  if lead.travelMethod ~= "ground" then return end
  local path = lead.remainingPoints
  if #log == 0 and offer(lead) and lead.travel <= t.protectedPickupDetourSeconds
      and #path >= 3 and #path <= 5 and samePoint(path[#path],lead) then
    -- Keep a nearby multi-stop round trip when a second offer here
    -- delivers to its field. Compare the insertion with a second outing.
    local best,saved
    for _,f in pairs(facts) do
      -- A competing loop from a neighboring giver can bring us back
      -- here first. Do not protect this departure against that option.
      if offer(f) and f.travel <= t.protectedPickupDetourSeconds and not samePoint(f,lead)
          and #f.remainingPoints >= 2 and samePoint(f,f.remainingPoints[#f.remainingPoints]) then return end
      if f ~= lead and samePoint(f,lead) and offer(f) and (f.bridgeValue or 0) > 0 then
        local dest = simpleMessage(f,2)
        if dest and leg(path[#path-1],dest) <= t.tacticalDetourSeconds then
          local last = path[#path-1]
          local gain = direct(lead,dest) + direct(dest,lead) + leg(last,lead)
            - leg(last,dest) - leg(dest,lead)
          if gain < math.huge and (not best or gain > saved or gain == saved and f.questId < best.questId) then
            best,saved = f,gain
          end
        end
      end
    end
    if best then return choose(lead,best,saved) end
  elseif #log == 1 and lead.kind == "Interact" and lead.logEntry and path and #path == 1
      and here(path[1]) and not path[1].dungeonId and not ctx.tripSchedule
      and lead.travel > t.carryPickupSeconds and not earnsLevel(lead,s.player) then
    -- Two nearby givers on the way out can share the return to the
    -- current hub. Compare both pickup orders and both field orders.
    local pair = {}
    for _,f in pairs(facts) do
      if offer(f) and f.travel <= t.carryPickupSeconds and #f.remainingPoints == 2
          and samePoint(f,f.remainingPoints[2]) and #(f.quest.objectives or {}) == 1
          and (f.quest.objectives[1].kind == "explore" or f.quest.objectives[1].kind == "interact") then
        if #pair == 2 then return end
        pair[#pair+1] = f
      end
    end
    if #pair ~= 2 or leg(pair[1],pair[2]) > t.protectedPickupDetourSeconds
        or leg(pair[2],pair[1]) > t.protectedPickupDetourSeconds then return end
    local old,new,best = math.huge,math.huge
    for i,a in ipairs(pair) do
      local b = pair[3-i]
      local pay = path[1]
      for j,c in ipairs(pair) do
        local x,y = c.remainingPoints[1],pair[3-j].remainingPoints[1]
        local common = leg(a,b) + leg(x,y) + leg(y,pay)
        old = math.min(old,direct(pos,lead) + direct(lead,pay) + leg(pay,a) + common + leg(b,x))
        local joined = leg(pos,a) + common + leg(b,lead) + leg(lead,x)
        if joined < new or joined == new and best and a.questId < best.questId then
          new,best = joined,a
        end
      end
    end
    if best then return choose(best,lead,old-new) end
  end
end

-- Read the next field or delivery at the current reward only after
-- checking that the prerequisite would make it available.
-- The projected child never enters the live frontier or the quest log.
function schedule.nextStop(f, pay, kind, ctx)
  local ids = f.quest.downstream_ids
  if not ids or #ids ~= 1 then return end
  local q = ctx.data.quests[ids[1]]
  local o = q and #(q.objectives or {}) == 1 and q.objectives[1]
  if not o or o.kind ~= kind or o.source_quest_id or not o.x or not o.y
      or (o.zone_id or q.zone_id) ~= pay.zoneId or q.giver_kind ~= "npc"
      or q.giver_zone_id ~= pay.zoneId or q.giver_x ~= pay.x or q.giver_y ~= pay.y
      or q.turnin_zone_id ~= pay.zoneId or not q.turnin_x or not q.turnin_y
      or not q.xp_known or not q.xp or q.xp <= 0 or q.is_group or q.dungeon_id
      or q.class_id or q.class_ids or q.exclusive_group_id then return end
  local e = getEligibility()
  if e and e.CanPickUpAfter and e.CanPickUpAfter(ctx.snapshot,ctx.data,ctx.tuning,f.questId,ids[1]) then
    return {zoneId=pay.zoneId,x=o.x,y=o.y}, {zoneId=pay.zoneId,x=q.turnin_x,y=q.turnin_y},
      {questId=ids[1],quest=q}
  end
end

-- Before overriding a chain, compare both first steps with its
-- continuation priced to one fixed endpoint. At most four stops per
-- job. No projected pickup is executable until the next replan.
function schedule.finishChainFirst(lead,other,jobs,pos,ctx,leg)
  local t,p = ctx.tuning,ctx.snapshot.player
  local exit
  if lead.kind=="Collect" and #jobs>=4 and #jobs[1]==3 and #(lead.quest.objectives or {})>2
      and lead.protectedWork and other.travel>=t.outingRegionMinSavingsSeconds and simpleMessage(other,1) then
    local site,pay = schedule.nextStop(lead,jobs[1][3],"collect",ctx)
    if not site then return end
    jobs[1][4],exit = site,pay
  elseif lead.kind=="TurnIn" and #jobs==3 and #ctx.snapshot.questLog==3 and lead.travel<=t.carryPickupSeconds
      and p.xp and p.xpMax and ctx.snapshot.questLogStatus=="trusted" then
    -- Both field jobs come back to this hub. A short conversation
    -- here can open another collection on the very same outing.
    for i=2,3 do
      local job = jobs[i]
      if #job~=3 or not job[1].isField or leg(lead,job[3])>t.tacticalDetourSeconds then return end
    end
    local talk,drop,child = schedule.nextStop(lead,lead,"talk",ctx)
    if not talk or not samePoint(talk,drop) or leg(lead,drop)>t.protectedPickupDetourSeconds
        or p.xp+lead.xpValue+child.quest.xp>=p.xpMax then return end
    local site,pay = schedule.nextStop(child,drop,"collect",ctx)
    if not site or leg(drop,site)<=t.carryPickupSeconds then return end
    jobs[1],exit = {lead,drop,site,pay},lead
  else
    return
  end
  local index
  for i,j in ipairs(jobs) do if j[1]==other then index=i end end
  if not index then return end
  local first = FG.Terrain.BeamTrip(pos,jobs,leg,t.visitBeamWidth,1,exit)
  local away = FG.Terrain.BeamTrip(pos,jobs,leg,t.visitBeamWidth,index,exit)
  return first and away and away.cost - first.cost >= t.visitBeamSavings
end

-- Check whether a pickup and a held job can use the same approach.
-- Keep the comparison local, with an explicit exit and fresh prices.
function schedule.sharedApproach(lead,facts,pos,ctx,capacity,blocked,candidates,slots,credit,protected)
  local t,s,world = ctx.tuning,ctx.snapshot,ctx.data.terrainWorld
  local log = s.questLog
  local rect = world and world.zones.zone_dimensions[pos.zoneId]
  if not rect or not rect.walks or not rect.walks[travellerFaction(ctx)]
      or ctx.tripSchedule or ctx.carryTrip or ctx.localTrip or ctx.portTrip or ctx.hasClassShortcuts
      or not pos.x or not pos.y or not s.hearthWasRead or not s.timeSeconds
      or not s.player.xp or not s.player.xpMax or slots <= t.questLogTightSlots + t.tripFreeSlots
      or #log > 4 or #log == 1 then return end
  if (#log==0 and lead.kind~="Accept") or (#log>0 and not lead.logEntry) then return end
  -- Some shared hunts have exactly one version per faction. Only
  -- allow a confirmed frontier member with an opposite-faction twin.
  -- Never choose between branches available to the same character.
  local function factionPair(f)
    local gid = f.quest.exclusive_group_id
    if not gid then return false end
    local groups = ctx.data.prereqs and ctx.data.prereqs.exclusive_groups
    local ids = groups and groups[gid]
    if not ids or #ids ~= 2 or not candidates[f.questId] or f.quest.faction ~= s.player.faction then return false end
    local id = ids[1]==f.questId and ids[2] or ids[2]==f.questId and ids[1]
    local twin = id and ctx.data.quests[id]
    return twin and twin.exclusive_group_id == gid and not facts[id]
      and twin.faction == (s.player.faction == "Alliance" and "Horde" or "Alliance")
  end
  local function localJob(f)
    return f and carryJob(f,factionPair(f)) and f.zoneId == pos.zoneId and not blocked(f) and not f.dropReserve
      and not f.quest.is_group and not f.quest.class_ids
  end
  if not localJob(lead) then return end
  local function offer(f)
    return f.zoneId == pos.zoneId and f.kind == "Accept" and f.quest.giver_kind == "npc"
      and schedule.contained(f,false,factionPair(f)) and capacity(f) and not blocked(f)
  end
  local function choose(f,other,gain,minimum)
    if gain < (minimum or t.outingFieldMinSavingsSeconds) or not (gain < math.huge) then return end
    f.finishCamp,f.outingKind = true,"terrainTrip"
    return circuitChoice(f,other,gain)
  end
  local leg,direct = carryPrice(ctx,{},false,world)
  if #log == 0 then
    -- When a shared giver and a second message are both on the
    -- approach, pick up before passing them. Compare through the
    -- same recipient, visiting the nearer field on the way.
    if not protected and offer(lead) and lead.travelMethod=="ground" and lead.travel>t.carryPickupSeconds then
      local dest = simpleMessage(lead,2)
      if not dest then return end
      local pair,out = {},nil
      for _,f in pairs(facts) do
        if f.travelMethod=="ground" and f.travel and f.travel<lead.travel and offer(f) then
          if #f.remainingPoints==2 and samePoint(f,f.remainingPoints[2])
              and #(f.quest.objectives or {})==1 and f.quest.objectives[1].kind=="collect" then
            if #pair==2 then return end
            pair[#pair+1]=f
          elseif simpleMessage(f,2) then
            if out then return end
            out=f
          end
        end
      end
      if #pair~=2 or not samePoint(pair[1],pair[2]) or not out then return end
      local pick = pair[1].questId<pair[2].questId and pair[1] or pair[2]
      if leg(pick,out)>t.tacticalDetourSeconds then return end
      local a,b,exit=pair[1].remainingPoints[1],pair[2].remainingPoints[1],out.remainingPoints[1]
      local function approach(from)
        return math.min(leg(from,a)+leg(a,exit),leg(from,b)+leg(b,exit))
      end
      -- Both orders include pick to out and lead to dest.
      local split = direct(pos,lead)+direct(dest,pick)+approach(out)
      local joint = leg(pos,pick)+leg(out,lead)+approach(dest)
      return choose(pick,lead,split-joint)
    end
    -- Two flight destinations can share a field. Collect the hunt
    -- before its first target, then do both jobs on the way back.
    if protected or not offer(lead) or lead.travelMethod ~= "flight" or lead.travel < t.outingRegionMinSavingsSeconds
        or #lead.remainingPoints ~= 3 or not samePoint(lead,lead.remainingPoints[3]) then return end
    local p,q = lead.remainingPoints[1],lead.remainingPoints[2]
    local best,saved,count = nil,nil,0
    for _,f in pairs(facts) do
      if f ~= lead and f.travelMethod == "flight" and offer(f) and #f.remainingPoints == 3
          and #(f.quest.objectives or {}) == 2 and f.quest.objectives[1].kind == "kill"
          and f.quest.objectives[2].kind == "kill" then
        count = count + 1
        if count > t.tripPickupLimit then return end
        local x,y,pay = f.remainingPoints[1],f.remainingPoints[2],f.remainingPoints[3]
        if leg(x,lead) <= t.protectedPickupDetourSeconds and leg(y,q) <= t.tacticalDetourSeconds
            and leg(f,pay) <= t.protectedPickupDetourSeconds then
          local split = direct(pos,lead)+leg(lead,p)+leg(p,q)+leg(q,lead)+direct(lead,f)
            +leg(f,x)+leg(x,y)+leg(y,pay)
          local joint = leg(pos,f)+leg(f,x)+leg(x,lead)+leg(lead,y)+leg(y,p)+leg(p,q)+leg(q,lead)+leg(lead,pay)
          local gain = split-joint
          if split < math.huge and joint < math.huge and (not best or gain > saved
              or gain == saved and f.questId < best.questId) then best,saved = f,gain end
        end
      end
    end
    if best then return choose(best,lead,saved) end
    return
  end
  if lead.travelMethod ~= "ground" or not lead.logEntry then return end
  local fields,rewards = {},{}
  for _,entry in ipairs(log) do
    local f = facts[entry.questId]
    if entry.isFailed or not localJob(f) or not f.logEntry or not candidates[f.questId]
        or f.travelMethod ~= "ground" then return end
    if f.kind == "TurnIn" and entry.readyToTurnIn and not earnsLevel(f,s.player) then
      rewards[#rewards+1] = f
    elseif f.isField and f.remainingPoints and #f.remainingPoints > 0 then
      for _,point in ipairs(f.remainingPoints) do
        if point.zoneId ~= pos.zoneId or not point.x or not point.y or point.dungeonId then return end
      end
      fields[#fields+1] = f
    else
      return
    end
  end
  if #rewards == 2 and #fields == 0 and not protected then
    -- Two close rewards are followed by a round trip. Compare the
    -- pickup on approach with walking back for it after both rewards.
    local a,b = rewards[1],rewards[2]
    if s.player.xp + a.xpValue + b.xpValue >= s.player.xpMax or leg(a,b)>t.protectedPickupDetourSeconds
        or leg(b,a)>t.protectedPickupDetourSeconds or lead.travel<=t.carryPickupSeconds then return end
    local function via(start,finish)
      return math.min(leg(start,a)+leg(a,b)+leg(b,finish),leg(start,b)+leg(b,a)+leg(a,finish))
    end
    local best,saved,count = nil,nil,0
    for _,f in pairs(facts) do
      if offer(f) and f.travelMethod=="ground" and f.travel<lead.travel and #f.remainingPoints==3
          and samePoint(f,f.remainingPoints[3]) and #(f.quest.objectives or {})==2
          and f.quest.objectives[1].kind=="kill" and f.quest.objectives[2].kind=="kill" then
        count=count+1
        if count>t.tripPickupLimit then return end
        local x,y=f.remainingPoints[1],f.remainingPoints[2]
        local xy,yx=leg(x,y)+leg(y,f),leg(y,x)+leg(x,f)
        local split=via(pos,f)+math.min(leg(f,x)+xy,leg(f,y)+yx)
        local joint=leg(pos,f)+math.min(via(f,x)+xy,via(f,y)+yx)
        local gain=split-joint-math.max(credit(a),credit(b))
        if split<math.huge and joint<math.huge and (not best or gain>saved
            or gain==saved and f.questId<best.questId) then best,saved=f,gain end
      end
    end
    if best then return choose(best,lead,saved,t.tacticalDetourSeconds) end
    return
  end
  if #fields == 3 and #rewards == 0 and lead.kind == "Interact" and simpleMessage(lead,1) then
    -- Two collections end at the same giver. Price the detour via
    -- each site through the delivery and back to their reward.
    local a,b
    for _,f in ipairs(fields) do
      if f ~= lead then
        if f.kind ~= "Collect" or #f.remainingPoints ~= 1 then return end
        if not a then a=f else b=f end
      end
    end
    local pay = a.remainingPoints[1]
    if not samePoint(pay,b.remainingPoints[1]) then return end
    local pickup
    for _,f in pairs(facts) do
      if samePoint(f,lead) and offer(f) and #f.remainingPoints == 2 and samePoint(f,f.remainingPoints[2])
          and #(f.quest.objectives or {})==1 and f.quest.objectives[1].kind=="collect" then
        if pickup then return end
        pickup = f
      end
    end
    if not pickup then return end
    local site = pickup.remainingPoints[1]
    local function route(x,y,z) return leg(lead,x)+leg(x,y)+leg(y,z)+leg(z,pay) end
    local split = leg(pos,lead)+math.min(route(a,b,site),route(a,site,b),route(b,a,site),
      route(b,site,a),route(site,a,b),route(site,b,a))
    local function before(from,x,y)
      return leg(from,x)+leg(x,lead)+math.min(leg(lead,site)+leg(site,y)+leg(y,pay),
        leg(lead,y)+leg(y,site)+leg(site,pay))
    end
    -- One short message can also use this approach. Include the
    -- walk back to the hub if it would need a separate outing.
    if leg(pos,pay)<=t.tacticalDetourSeconds then
      local best,saved,count=nil,nil,0
      for _,g in pairs(facts) do
        if offer(g) and g.travelMethod=="ground" and g.travel<lead.travel then
          local dest = simpleMessage(g,2)
          if dest then
            count=count+1
            if count>t.tripPickupLimit then return end
            local old=split+direct(pay,g)+direct(g,dest)+direct(dest,pay)
            local joint=leg(pos,g)+leg(g,dest)+math.min(before(dest,a,b),before(dest,b,a))
            local gain=old-joint
            if old<math.huge and joint<math.huge and (not best or gain>saved
                or gain==saved and g.questId<best.questId) then best,saved=g,gain end
          end
        end
      end
      if best then return choose(best,lead,saved) end
    end
    local first,second=before(pos,a,b),before(pos,b,a)
    local pick = (first<second or first==second and a.questId<b.questId) and a or b
    return choose(pick,lead,split-math.min(first,second),t.turnInReturnSweepMinSavingsSeconds)
  end
  if lead.kind=="Collect" and #rewards==1 and #fields>=2 and credit(rewards[1])==0 then
    local pay = lead.remainingPoints[#lead.remainingPoints]
    local single,group
    for _,f in ipairs(fields) do
      if f ~= lead then
        if f.kind=="Collect" and #f.remainingPoints==1 and samePoint(pay,f.remainingPoints[1]) then
          single=f
        elseif #f.remainingPoints==3 then
          group=f
        end
      end
    end
    if not single or single.travel <= t.carryPickupSeconds then return end
    if #fields==2 and #lead.remainingPoints==3 and leg(pos,pay) <= t.protectedPickupDetourSeconds then
      -- A second quest has all of its tasks at the isolated field.
      -- Take it before the trip out there, while passing its giver.
      local best,saved,count=nil,nil,0
      for _,f in pairs(facts) do
        if offer(f) and f.travelMethod=="ground" and f.travel <= t.carryPickupSeconds
            and #f.remainingPoints==4 and samePoint(f,f.remainingPoints[4]) then
          count = count+1
          if count>t.tripPickupLimit then return end
          local x,y,z = f.remainingPoints[1],f.remainingPoints[2],f.remainingPoints[3]
          if leg(single,x)<=t.tacticalDetourSeconds and leg(single,y)<=t.tacticalDetourSeconds
              and leg(single,z)<=t.tacticalDetourSeconds then
            local separate = direct(pos,single)+direct(single,f)+direct(f,x)
            local joint = leg(pos,f)+leg(f,single)+leg(single,x)
            local gain = separate-joint
            if separate < math.huge and joint < math.huge and (not best or gain>saved
                or gain==saved and f.questId<best.questId) then best,saved=f,gain end
          end
        end
      end
      if best then return choose(best,lead,saved) end
    elseif #fields==3 and group and #lead.remainingPoints <= 3 and group.travel > t.carryPickupSeconds then
      if leg(group,single) <= t.tacticalDetourSeconds and leg(single,group.remainingPoints[1])<=t.tacticalDetourSeconds
          and leg(single,group.remainingPoints[2])<=t.tacticalDetourSeconds then
        -- Both collections return to the same NPC. Price a second
        -- visit to that NPC against finishing the scattered sites
        -- before the shared field. Try both remaining site orders.
        local path = lead.remainingPoints
        local function finish(exit)
          if #path==1 then return leg(lead,exit) end
          if #path==2 then return leg(lead,path[1])+leg(path[1],exit) end
          local a,b=path[1],path[2]
          return math.min(leg(lead,a)+leg(a,b)+leg(b,exit), leg(lead,b)+leg(b,a)+leg(a,exit))
        end
        local split=direct(pos,group)+direct(pay,lead)+finish(pay)
        local joint=leg(pos,lead)+finish(group)
        local gain=split-joint
        return choose(lead,group,gain)
      end
    end
  end
end

-- Compare complete local trips before starting a new pass. Only the lead
-- can be a pickup. All other work must already be available in the log.
function schedule.terrainTrip(lead, facts, pos, ctx, capacity, blocked, candidates, credit, protected)
  local s, t = ctx.snapshot, ctx.tuning
  local world = ctx.data.terrainWorld
  local rect = world and world.zones.zone_dimensions[pos.zoneId]
  if not rect or not rect.walks or not rect.walks[travellerFaction(ctx)]
      or not ctx.batchVisits or ctx.carryTrip or ctx.tripSchedule or ctx.hasClassShortcuts
      or not pos.x or not pos.y or not carryJob(lead) or lead.zoneId ~= pos.zoneId
      or lead.travel <= t.tacticalDetourSeconds or lead.travelMethod ~= "ground"
      or lead.quest.is_group or lead.quest.class_ids or blocked(lead) then return end
  if lead.kind == "Accept" and (not schedule.contained(lead) or not capacity(lead)) then return end
  local function stops(f)
    local job = { f }
    if f.kind == "TurnIn" then
      if not f.logEntry or not f.logEntry.readyToTurnIn or earnsLevel(f,s.player)
          or credit(f) > 0 then return end
    elseif (f.logEntry and f.isField) or (f == lead and f.kind == "Accept") then
      if not f.remainingPoints or #f.remainingPoints == 0 or #f.remainingPoints > 2 then return end
      for _, point in ipairs(f.remainingPoints) do
        if point.zoneId ~= pos.zoneId or not point.x or not point.y or point.dungeonId then return end
        job[#job+1] = point
      end
      local last, q = job[#job], f.quest
      if last.x ~= q.turnin_x or last.y ~= q.turnin_y then return end
    else
      return
    end
    return job
  end
  if protected and (not lead.logEntry or ctx.localTrip or ctx.portTrip or ctx.readyBatch
      or not s.hearthWasRead or not s.timeSeconds or not t.visitBeamSavings) then return end
  local first = stops(lead)
  if not first then return end
  local jobs = { first }
  for _,entry in ipairs(s.questLog) do
    if entry.isFailed then return end
    local f = facts[entry.questId]
    if f ~= lead and candidates[entry.questId] and carryJob(f) and f.logEntry
        and f.zoneId == pos.zoneId and f.travelMethod == "ground" and not blocked(f)
        and not f.quest.is_group and not f.quest.class_ids and not f.dropReserve then
      local job = stops(f)
      if job then
        if #jobs == 6 then return end
        jobs[#jobs+1] = job
      end
    end
  end
  if not protected and #jobs > 3 then
    -- A lone field job among a stack of rewards belongs to the
    -- existing return and chain checks. No field order to optimize.
    local fields = 0
    for _,job in ipairs(jobs) do
      if job[1].isField then fields=fields+1 end
    end
    if fields < 2 then return end
  end
  if #jobs < 2 then return end
  local legs = {}
  local view = {player=s.player, flightPaths=ctx.flightPaths, knownSpells=s.knownSpells, hearthAvailable=false}
  local function leg(a,b)
    if samePoint(a,b) then return 0 end
    if not legs[a] then legs[a]={} end
    if not legs[a][b] then
      local sec, mode, fx, risk = FG.TravelRouter.PriceLeg(a,b,view,world,t)
      legs[a][b] = sec and not fx and (risk or 0)==0
        and (mode=="ground" or mode=="flight") and sec or math.huge
    end
    return legs[a][b]
  end
  local best, gain
  if #jobs <= 3 then
    best,gain = FG.Terrain.BestFirst(pos,jobs,leg,t.turnInReturnSweepMinSavingsSeconds or 10)
  elseif not ctx.readyBatch and not ctx.localTrip and not ctx.portTrip then
    if lead.kind=="TurnIn" then
      best,gain=FG.Terrain.SharedReturn(pos,jobs,leg,t.visitBeamWidth,t.visitBeamSavings)
    end
    if not best then
      best,gain=FG.Terrain.BeamFirst(pos,jobs,leg,t.visitBeamWidth,t.visitBeamSavings)
    end
  end
  -- A protected block may advance only its own unfinished work.
  if protected then
    if not best or not best.protectedWork or gain < t.visitBeamSavings then return end
    -- A second unfinished objective can change after the first kill.
    -- Require the full field-trip margin before splitting this work.
    if #best.remainingPoints > 1 and gain < t.outingFieldMinSavingsSeconds then return end
    if ctx.priceVisits and ctx.combatBids and lead.logEntry and #jobs >= 3
        and schedule.finishChainFirst(lead,best,jobs,pos,ctx,leg) then return end
  end
  if best then
    best.finishCamp, best.outingKind = true, "terrainTrip"
    return circuitChoice(best, lead, gain)
  end
end

-- A single board can fill the entire horizon with remote objectives.
-- Compare a local delivery and its reward with the first outbound leg.
-- The recipient must unlock further work and beat the outbound rate
-- even before counting that unlock.
function schedule.beforeBoardTrip(lead, facts, pos, ctx, capacity, blocked)
  local s, t = ctx.snapshot, ctx.tuning
  local giver = lead.quest.giver_npc_id
  if not giver or not lead.logEntry or not lead.isField or lead.zoneId == pos.zoneId
      or lead.travelMethod ~= "ground" or lead.travelPenalty ~= 0 or not lead.xpValue
      or #s.questLog < 1 + t.horizonMaxNextSteps then return end
  local localJob
  for _, entry in ipairs(s.questLog) do
    local f = facts[entry.questId]
    if not f or entry.isFailed then return end
    if f.zoneId == pos.zoneId then
      if localJob or f.kind ~= "Interact" or not carryJob(f) or not simpleMessage(f, 1) then return end
      localJob = f
    elseif not f.isField or f.quest.giver_npc_id ~= giver then return end
  end
  -- After accepting the letter, check it again before following
  -- the board out of town. Never infer acceptance from the preview.
  if localJob then
    if #s.questLog > 1 + t.horizonMaxNextSteps and localJob.travelMethod == "ground"
        and localJob.travel + localJob.completion < lead.travel then return localJob end
    return
  end
  local best
  local rate = (lead.xpValue + (lead.fieldXp or 0)) /
    math.max(1, lead.travel + lead.completion + lead.remainingTravel)
  for _, f in pairs(facts) do
    if f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.bridgeValue > 0
        and schedule.contained(f) and simpleMessage(f, 2) and capacity(f) and not blocked(f) then
      local seconds = f.travel + f.completion + f.remainingTravel
      local value = f.xpValue / math.max(1, seconds)
      if seconds < lead.travel and (value > rate or best and value == rate and f.questId < best.questId) then
        best, rate = f, value
      end
    end
  end
  return best
end

-- Last useful level for two deliveries from the same NPC. One more
-- level reduces both rewards. Compare both recipient orders against
-- separate pickups. The onward leg is common and must be reachable.
function schedule.expiringPair(lead, facts, pos, ctx, capacity, blocked, slots)
  local s, t = ctx.snapshot, ctx.tuning
  local p, log = s.player, s.questLog
  if not p.xp or #log < 1 or #log > 2 or not lead.logEntry
      or lead.kind ~= "Interact" or lead.zoneId == pos.zoneId
      or not simpleMessage(lead, 1) or not carryJob(lead) or lead.travelMethod ~= "flight"
      or slots - (3 - #log) < t.tripFreeSlots + t.questLogTightSlots then return end
  local letters = {}
  for _, f in pairs(facts) do
    local q = f.quest
    if q.max_useful_level == p.level and q.giver_npc_id and q.giver_zone_id == pos.zoneId
        and f.bridgeValue == 0 and f.xpValue and f.xpValue > lead.xpValue
        and q.turnin_zone_id ~= pos.zoneId and q.turnin_zone_id ~= lead.zoneId
        and not blocked(f) and capacity(f) then
      local held = f.kind == "Interact" and f.logEntry and carryJob(f)
      if (held or f.travel <= t.protectedPickupDetourSeconds and f.travelMethod == "ground"
          and schedule.offer(f)) and simpleMessage(f, held and 1 or 2) then
        letters[#letters+1] = f
        if #letters > 2 then return end
      end
    end
  end
  if #letters ~= 2 then return end
  local a, b = letters[1], letters[2]
  if a.logEntry or not b.logEntry and a.questId > b.questId then a,b = b,a end
  if a.logEntry or (#log == 2 and not b.logEntry) or a.quest.giver_npc_id ~= b.quest.giver_npc_id
      or a.quest.giver_x ~= b.quest.giver_x or a.quest.giver_y ~= b.quest.giver_y
      or a.quest.turnin_zone_id == b.quest.turnin_zone_id
      or p.xp + lead.xpValue + a.xpValue + b.xpValue >= p.xpMax then return end
  local leg, direct = carryPrice(ctx, {}, true)
  local x, y = a.remainingPoints[1], b.remainingPoints[1]
  local approach = leg(pos, a)
  if approach + leg(a, lead) - lead.travel > t.tacticalDetourSeconds then return end
  local function gain(u, v)
    local apart = direct(a, u) + direct(u, a) + direct(a, v)
    local together = leg(a, u) + leg(u, v)
    if apart == math.huge or together == math.huge or leg(v, lead) == math.huge then return 0 end
    return apart - together - approach
  end
  if math.min(gain(x,y), gain(y,x)) < t.outingRegionMinSavingsSeconds then return end
  a.finishCamp, a.outingKind, a.outingWitness = true, "expiringPair", b.questId
  return a
end

-- A delivery can travel with the next job or another stop we already
-- owe. A second unaccepted offer alone cannot establish that trip.
function schedule.onRoute(f, lead, facts, pos, ctx)
  if not ctx.crossZone then return schedule.contained(f) end
  if not schedule.offer(f) then return false end
  local zone = f.remainingPoints[1].zoneId
  if zone == pos.zoneId then return schedule.contained(f) end
  if zone == lead.zoneId and (ctx.forecastVisits or lead.logEntry) then return true end
  for _, entry in ipairs(ctx.snapshot.questLog) do
    local g = facts[entry.questId]
    if carryJob(g) and (g.zoneId == zone or g.quest.turnin_zone_id == zone) then
      return true
    end
  end
  return false
end

-- A selected flight can pay for a letter even with no held jobs.
-- Require the recipient to be at the arrival stop. The next replan
-- can visit either NPC first, so price both orders to like endpoints.
function schedule.flightDelivery(lead, facts, pos, ctx, capacity, blocked, slots)
  local s, t = ctx.snapshot, ctx.tuning
  if not ctx.priceVisits or #s.questLog ~= 0 or ctx.hasClassShortcuts or ctx.tripSchedule or ctx.carryTrip
      or not s.timeSeconds or not s.hearthWasRead or not pos.x or not pos.y or not s.player.xp
      or slots < t.tripFreeSlots + t.questLogTightSlots + 2
      or lead.kind ~= "Accept" or lead.zoneId == pos.zoneId or lead.travelMethod ~= "flight"
      or not carryJob(lead) or lead.travel == math.huge then return end

  local offers
  for _, f in pairs(facts) do
    if f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.quest.turnin_zone_id == lead.zoneId
        and schedule.offer(f) and simpleMessage(f, 2) and capacity(f) and not blocked(f) then
      offers = offers or {}
      offers[#offers + 1] = f
    end
  end
  if not offers then return end
  if #offers > t.tripPickupLimit then
    table.sort(offers, function(a, b)
      if a.travel ~= b.travel then return a.travel < b.travel end
      return a.questId < b.questId
    end)
  end

  local leg, direct = carryPrice(ctx, {}, true)
  local best, saving
  for i = 1, math.min(#offers, t.tripPickupLimit) do
    local f = offers[i]
    local recipient = f.remainingPoints[1]
    local finish, start = leg(lead, recipient), leg(recipient, lead)
    if math.max(finish, start) <= t.protectedPickupDetourSeconds then
      local approach = leg(pos, f)
      local pickupFirst = approach + leg(f, lead) + finish
      local deliveryFirst = approach + leg(f, recipient) + start
      -- Cap the added travel at one outbound fare. Give a separate
      -- trip the benefit of a possible hearth on the return legs.
      if math.max(pickupFirst, deliveryFirst) <= 2 * lead.travel then
        local apart = lead.travel + direct(lead, f) + direct(f, recipient)
        local back = direct(recipient, lead)
        local gain = math.min(apart - pickupFirst, apart + back - deliveryFirst)
        if apart < math.huge and back < math.huge and gain >= t.outingFieldMinSavingsSeconds
            and (not best or gain > saving or gain == saving and f.questId < best.questId) then
          best, saving = f, gain
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind, best.outingWitness = true, "flightDelivery", lead.questId
    best.circuitQuestId, best.circuitSaving = lead.questId, math.floor(saving)
    return best
  end
end

-- For more distant trips, require a separate job near the recipient.
-- Compare delivering now and returning for the lead with delivering
-- after the lead. Both orders finish at the same independent stop.
function schedule.transfer(lead, facts, pos, ctx, capacity, blocked, slots, protected)
  local s, t = ctx.snapshot, ctx.tuning
  local p = s.player
  if not ctx.forecastVisits
      or not p.xp or not s.timeSeconds or not s.hearthWasRead or not pos.x or not pos.y
      or slots <= t.tripFreeSlots + t.questLogTightSlots or ctx.hasClassShortcuts or ctx.carryTrip
      or (t.tripScheduleLevels or 0) <= 0 or (ctx.tripSchedule and #ctx.tripSchedule >= t.tripReservedSlots)
      or lead.travelMethod == "hearth" or not carryJob(lead)
      or lead.travel <= t.protectedPickupDetourSeconds then return end

  local offers
  for _, f in pairs(facts) do
    if f ~= lead and f.zoneId == pos.zoneId and f.travelMethod == "ground"
        and f.travel <= t.tacticalDetourSeconds and f.quest.turnin_zone_id ~= pos.zoneId
        and f.quest.max_useful_level and f.quest.max_useful_level > p.level
        and schedule.offer(f) and simpleMessage(f, 2) and capacity(f) and not blocked(f) then
      offers = offers or {}
      offers[#offers+1] = f
    end
  end
  if not offers then return end
  if #offers > t.tripPickupLimit then
    table.sort(offers, function(a, b)
      if a.travel ~= b.travel then return a.travel < b.travel end
      return a.questId < b.questId
    end)
  end

  local leg, direct = carryPrice(ctx, {}, true)
  local limit = protected and t.protectedPickupDetourSeconds or t.tacticalDetourSeconds
  local best, visit, saving
  for i = 1, math.min(#offers, t.tripPickupLimit) do
    local f = offers[i]
    local via = leg(pos, f) + leg(f, lead)
    if via - lead.travel <= limit then
      local pt = f.remainingPoints[1]
      local stop, nearest
      -- Coordinates only shortlist a stop on the same map. Price the
      -- detour and both orders with the travel router.
      for _, g in pairs(facts) do
        if g.zoneId == pt.zoneId and carryJob(g) and (g.logEntry or schedule.contained(g))
            and g.quest.level and g.quest.level >= p.level - t.visitBatchLevelGap then
          local d = math.abs(g.x - pt.x) + math.abs(g.y - pt.y)
          if not nearest or d < nearest or d == nearest and g.questId < stop.questId then
            stop, nearest = g, d
          end
        end
      end
      if stop and stop ~= lead and leg(pt, stop) <= t.tacticalDetourSeconds then
        local apart = direct(pos, f) + direct(f, pt) + direct(pt, lead) + direct(lead, stop)
        local together = via + leg(lead, pt) + leg(pt, stop)
        local gain = apart - together
        if apart < math.huge and gain >= t.outingRegionMinSavingsSeconds
            and (not best or gain > saving or gain == saving and f.questId < best.questId) then
          best, visit, saving = f, stop, gain
        end
      end
    end
  end
  if not best then return end
  local target = best.remainingPoints[1]
  ctx.tripSchedule = ctx.tripSchedule or {}
  local plan = {
    region = "transfer", questId = best.questId, zoneId = target.zoneId, x = target.x, y = target.y,
    visit = visit.questId, visitLevel = p.level, level = p.level, saving = math.floor(saving),
    expiry = math.min(p.level + t.tripScheduleLevels, best.quest.max_useful_level), started = s.timeSeconds,
  }
  table.insert(ctx.tripSchedule, plan)
  best.finishCamp, best.outingKind, best.outingWitness = true, "stock", visit.questId
  best.circuitQuestId, best.circuitSaving = visit.questId, plan.saving
  return best
end

-- Match a known target as well as its location. Sharing a spawn is
-- useful even if only one item drops. Only the real log grants credit.
function schedule.sameTarget(f, other)
  local o = (f.quest.objectives or {})[f.objectiveIndex]
  if not o or not o.target_npc_id or o.source_quest_id then return false end
  for _, v in ipairs(other.quest.objectives or {}) do
    if v.target_npc_id == o.target_npc_id and not v.source_quest_id
        and (not o.target_item_id or o.target_item_id ~= v.target_item_id)
        and (v.zone_id or other.quest.zone_id) == f.zoneId
        and v.x == f.x and v.y == f.y then return true end
  end
  return false
end

-- Price a nearby offer against a field stop already in the log. Compare
-- both orders through the extra reward. The common middle of the trip
-- cancels. Charge an out-and-back insertion at the field even if the
-- player could continue straight on to the next stop.
function schedule.fieldPickup(lead, work, facts, pos, ctx, capacity, blocked, leg, direct)
  local t = ctx.tuning
  local offers = {}
  for _, g in pairs(facts) do
    if g.zoneId == pos.zoneId and g.travelMethod == "ground"
        and g.travel <= t.tacticalDetourSeconds and schedule.contained(g)
        and #g.remainingPoints == 2 and #(g.quest.objectives or {}) == 1
        and not g.quest.objectives[1].source_quest_id and capacity(g) and not blocked(g) then
      offers[#offers+1] = g
      if #offers > t.tripPickupLimit then return end
    end
  end
  local best, witness, saving, shared
  for _, g in ipairs(offers) do
    local site, finish = g.remainingPoints[1], g.remainingPoints[2]
    local extra = math.max(0, leg(pos, g) + leg(g, lead) - lead.travel)
    if extra <= t.tacticalDetourSeconds then
      for _, f in ipairs(work) do
        local pay = f.remainingPoints[1]
        local overlap = schedule.sameTarget(f, g)
        if (f.travel >= t.outingRegionMinSavingsSeconds
              or overlap and extra <= t.protectedPickupDetourSeconds)
            and (leg(f, site) <= t.tacticalDetourSeconds
              or #ctx.snapshot.questLog == 1 and f.travel >= t.outingRegionMinSavingsSeconds
                and f.quest.is_leaf and g.quest.is_leaf
                and leg(pay,finish) <= t.tacticalDetourSeconds and leg(f,site) <= t.carryPickupSeconds)
            and leg(pay, g) <= t.carryPickupSeconds then
          local separate = direct(pay, g) + direct(g, site) + direct(site, finish)
          local joint = extra + leg(f, site) + leg(site, f) + leg(pay, finish)
          local gain = separate - joint
          if separate < math.huge and gain >= t.outingFieldMinSavingsSeconds
              and (not best or gain > saving or gain == saving and (g.questId < best.questId
                or g == best and f.questId < witness.questId)) then
            best, witness, saving, shared = g, f, gain, overlap
          end
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, shared and "sharedTarget" or "field"
    best.circuitQuestId, best.circuitSaving = witness.questId, math.floor(saving)
    return best
  end
end

-- A nearby hand-in can unlock an interaction right beside the field
-- stop we would otherwise visit first. Price both loops back to the
-- unlock NPC. The new quest must pass its actual gates after hand-in.
function schedule.fieldUnlock(lead, work, pos, ctx, leg, direct)
  local s, t = ctx.snapshot, ctx.tuning
  if lead.travel < t.carryPickupSeconds or #work < 2 or #lead.remainingPoints ~= 1 then return end
  local home = lead.remainingPoints[1]
  if not home.x or not home.y or home.zoneId ~= pos.zoneId or home.dungeonId then return end
  local best, saving
  for _, f in ipairs(work) do
    local ids = f.quest.downstream_ids or {}
    local q = #ids == 1 and ctx.quests[ids[1]]
    local o = q and #(q.objectives or {}) == 1 and q.objectives[1]
    local pay = f.remainingPoints[1]
    if f ~= lead and f.travel <= t.outingFieldMinSavingsSeconds and not earnsLevel(f, s.player)
        and o and o.kind == "interact" and o.x and o.y and not o.source_quest_id
        and (o.zone_id or q.zone_id) == pos.zoneId and not q.is_group and not q.dungeon_id
        and not q.class_id and not q.class_ids and not q.exclusive_group_id
        and q.xp_known and q.xp and q.xp > 0 and q.giver_kind == "npc"
        and q.giver_zone_id == pay.zoneId and q.giver_x == pay.x and q.giver_y == pay.y
        and q.turnin_zone_id == pay.zoneId and q.turnin_x == pay.x and q.turnin_y == pay.y
        and leg(f, pay) <= t.outingFieldMinSavingsSeconds then
      local site = {zoneId=pos.zoneId, x=o.x, y=o.y}
      if leg(lead, site) <= t.tacticalDetourSeconds then
        local split = direct(pos, lead) + direct(lead, home) + direct(home, f)
          + direct(f, pay) + direct(pay, site) + direct(site, pay)
        local joint = leg(pos, f) + leg(f, pay) + leg(pay, lead)
          + leg(lead, site) + leg(site, home) + leg(home, pay)
        local gain = split - joint
        if split < math.huge and gain >= t.outingFieldMinSavingsSeconds
            and (not best or gain > saving or gain == saving and f.questId < best.questId)
            and getEligibility().CanPickUpAfter(s, ctx.data, t, f.questId, ids[1]) then
          best, saving = f, gain
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, "fieldUnlock"
    best.circuitQuestId, best.circuitSaving = lead.questId, math.floor(saving)
    return best
  end
end

-- Compare the remaining stops through the same final reward. A job
-- with two nearby objectives must pay for both before the return.
function schedule.fieldReturns(lead, work, ready, pos, ctx, leg, direct, credit)
  local t = ctx.tuning
  local function choose(item, witness, gain, kind)
    item.finishCamp, item.outingKind = true, kind or "fieldSweep"
    item.circuitQuestId, item.circuitSaving = witness.questId, math.floor(gain)
    return item
  end
  local a, b = ready[1], ready[2]
  if #ready == 1 and #work == 2 and a == lead and a.travel >= t.carryPickupSeconds then
    -- One field job pays in town, the other near its objective. Include
    -- both payouts and let the town-first trip take either field order.
    for i, f in ipairs(work) do
      local g = work[3-i]
      local pay, near = f.remainingPoints[1], g.remainingPoints[1]
      if f.travel <= g.travel and g.travel <= t.carryPickupSeconds
          and leg(pay,a) <= t.tacticalDetourSeconds and leg(g,near) <= t.carryPickupSeconds
          and leg(near,a) >= t.carryPickupSeconds and leg(f,g) <= t.outingFieldMinSavingsSeconds then
        local split = direct(pos,a) + math.min(direct(a,f) + direct(f,g) + direct(g,near) + direct(near,pay),
          direct(a,g) + direct(g,near) + direct(near,f) + direct(f,pay))
        local joint = leg(pos,f) + leg(f,g) + leg(g,near) + leg(near,a) + leg(a,pay)
        local gain = split - joint - credit(a)
        if split < math.huge and gain >= t.carryPickupSeconds then return choose(f,a,gain) end
      end
    end
  end
  if #ready == 1 and lead.isField and #lead.remainingPoints == 2 and not lead.quest.is_group
      and lead.travel <= t.outingFieldMinSavingsSeconds and a.travel >= t.carryPickupSeconds then
    local site, pay = lead.remainingPoints[1], lead.remainingPoints[2]
    if site.zoneId ~= pos.zoneId or pay.zoneId ~= pos.zoneId or site.dungeonId or pay.dungeonId
        or not site.x or not site.y or not pay.x or not pay.y or not lead.quest.turnin_x
        or not lead.quest.turnin_y or leg(lead, site) > t.tacticalDetourSeconds
        or leg(a, pay) > t.tacticalDetourSeconds then return end
    local split = direct(pos, a) + direct(a, lead) + direct(lead, site) + direct(site, pay)
    local joint = leg(pos, lead) + leg(lead, site) + leg(site, a) + leg(a, pay)
    local gain = split - joint - credit(a)
    if split < math.huge and gain >= t.outingFieldMinSavingsSeconds then
      return choose(lead, a, gain)
    end
  elseif #ready == 2 and #work == 2 and lead.kind == "Interact" and simpleMessage(lead, 1)
      and lead.travel > t.tacticalDetourSeconds then
    -- Two rewards in town and a delivery on the next outbound route.
    -- Leave the chain giver last so the player is there for its pickup.
    if a.travel > b.travel or a.travel == b.travel and a.questId > b.questId then a, b = b, a end
    local f = work[1] == lead and work[2] or work[1]
    if (lead ~= work[1] and lead ~= work[2]) or not a.quest.is_leaf or b.quest.is_leaf
        or a.travel < t.carryPickupSeconds or leg(a, b) > t.tacticalDetourSeconds
        or leg(a, f.remainingPoints[1]) > t.tacticalDetourSeconds then return end
    local split = direct(pos, lead) + direct(lead, a) + direct(a, b) + direct(b, f) + direct(f, f.remainingPoints[1])
    local joint = leg(pos, a) + leg(a, b) + leg(b, lead) + leg(lead, f) + leg(f, f.remainingPoints[1])
    if split < math.huge and split - joint >= t.outingFieldMinSavingsSeconds then
      return choose(a, lead, split - joint, "outboundMessage")
    end
  elseif #ready == 1 and #work == 2 and a == lead and a.travel >= t.outingRegionMinSavingsSeconds then
    -- The two jobs pay at a second hub. Even if the player returns
    -- after just one, require a win against either order after town.
    local f, g = work[1], work[2]
    if g.travel < f.travel or g.travel == f.travel and g.questId < f.questId then f, g = g, f end
    local pay = f.remainingPoints[1]
    if f.travel > t.carryPickupSeconds or not samePoint(pay, g.remainingPoints[1])
        or leg(pay, a) < t.carryPickupSeconds then return end
    local split = direct(pos, a) + math.min(direct(a, f) + direct(f, g) + direct(g, pay),
      direct(a, g) + direct(g, f) + direct(f, pay))
    local joint = leg(pos, f) + leg(f, pay) + leg(pay, a) + leg(a, g) + leg(g, pay)
    local gain = split - joint - credit(a)
    if split < math.huge and gain >= t.outingFieldMinSavingsSeconds then return choose(f, a, gain) end
  elseif #ready == 2 and #work == 1 and lead.kind == "TurnIn" and samePoint(lead, work[1].remainingPoints[1]) then
    -- Once the first job finishes, compare going to the shared NPC
    -- twice with collecting both rewards on the way out.
    local f, far = work[1], a == lead and b or a
    if far.travel < t.outingRegionMinSavingsSeconds or f.travel >= far.travel then return end
    local split = direct(pos, lead) + direct(lead, f) + direct(f, lead)
    local gain = split - leg(pos, f) - leg(f, lead) - credit(lead) - credit(far)
    if split < math.huge and gain >= t.tacticalDetourSeconds then return choose(f, lead, gain) end
  end
end

-- A confirmed delivery back to the reward hub supplies the return
-- leg. Finish one nearby job or short delivery chain before leaving.
-- The player must still collect each offer and make real progress.
function schedule.returnDelivery(work, ready, facts, pos, ctx, capacity, blocked, slots, credit, leg, direct)
  local s, t = ctx.snapshot, ctx.tuning
  if #ready < 3 or #work > 1 or #ready + #work ~= #s.questLog
      or slots <= t.questLogTightSlots + t.tripFreeSlots then return end
  local hub, age = ready[1], 0
  for _, r in ipairs(ready) do
    if r.questId < hub.questId then hub = r end
    age = math.max(age, credit(r))
  end
  for _, r in ipairs(ready) do
    if r.travel < t.outingRegionMinSavingsSeconds or leg(r, hub) > t.tacticalDetourSeconds then return end
  end
  local mail, dest, side, count = nil, nil, nil, 0
  for _, g in pairs(facts) do
    if g.zoneId == pos.zoneId and g.travelMethod == "ground" and g.travel <= 2 * t.carryPickupSeconds
        and schedule.contained(g) and capacity(g) and not blocked(g) and #g.remainingPoints == 2
        and #(g.quest.objectives or {}) == 1 and g.quest.objectives[1].kind == "talk"
        and not g.quest.objectives[1].source_quest_id and samePoint(g.remainingPoints[1], g.remainingPoints[2]) then
      count = count + 1
      if count > t.tripPickupLimit then return end
      local pay = g.remainingPoints[2]
      if leg(pay, hub) <= t.tacticalDetourSeconds and simpleMessage(g, 2) then
        if mail then return end
        mail, dest = g, pay
      elseif not work[1] and not g.quest.is_leaf and g.travel <= t.carryPickupSeconds
          and leg(g, pay) <= t.carryPickupSeconds then
        if side then return end
        side = g
      end
    end
  end
  local f = work[1] or side
  if not mail or not f then return end
  local pay = f.remainingPoints[#f.remainingPoints]
  if f.travel > 2 * t.carryPickupSeconds or leg(pay, mail) > 2 * t.carryPickupSeconds then return end
  local split = direct(pos, hub) + direct(hub, f) + direct(f, pay) + direct(pay, mail) + direct(mail, dest)
  local joint = leg(pos, f) + leg(f, pay) + leg(pay, mail) + leg(mail, hub) + leg(hub, dest)
  local gain = split - joint - age
  if split < math.huge and gain >= t.outingRegionMinSavingsSeconds then
    f.finishCamp, f.outingKind = true, "returnDelivery"
    f.circuitQuestId, f.circuitSaving, f.outingWitness = hub.questId, math.floor(gain), mail.questId
    return f
  end
end

-- With three ready rewards and no other held work, compare both
-- directions through a nearby stop and a distant pair before considering
-- a fresh pickup. The price ends at the last of the three rewards.
function schedule.rewardOrder(ready, pos, ctx, credit)
  local t = ctx.tuning
  table.sort(ready, function(a,b)
    return a.travel < b.travel or a.travel == b.travel and a.questId < b.questId
  end)
  local near, a, b = ready[1], ready[2], ready[3]
  if near.travel > t.carryPickupSeconds or a.travel < 2*t.carryPickupSeconds then return end
  local leg, direct = carryPrice(ctx, {})
  if leg(a,b) > t.tacticalDetourSeconds then return end
  local late = math.min(direct(pos,a) + direct(a,b) + direct(b,near),
    direct(pos,b) + direct(b,a) + direct(a,near))
  local early = leg(pos,near) + math.min(leg(near,a) + leg(a,b), leg(near,b) + leg(b,a))
  local gain = late - early - credit(a) - credit(b)
  if late < math.huge and gain >= t.outingFieldMinSavingsSeconds then
    near.finishCamp, near.outingKind = true, "rewardOrder"
    near.circuitQuestId, near.circuitSaving = a.questId, math.floor(gain)
    return near
  end
end

-- Two letters to the same town can disappear from the shortlist
-- when a distant hub opens. Price the detour through the second
-- recipient and check that their reply ends beside the first.
function schedule.pairedLetters(lead, facts, pos, ctx, capacity, blocked)
  local t = ctx.tuning
  if lead.kind ~= "Accept" or lead.travel < 2*t.carryPickupSeconds then return end
  local letters = {}
  for _, g in pairs(facts) do
    if g.zoneId == pos.zoneId and g.travel <= t.tacticalDetourSeconds and schedule.offer(g)
        and simpleMessage(g, 2) and g.remainingPoints[1].zoneId ~= pos.zoneId
        and capacity(g) and not blocked(g) then
      letters[#letters+1] = g
      if #letters > t.tripPickupLimit then return end
    end
  end
  if #letters < 2 then return end
  local leg, direct = carryPrice(ctx, {}, true)
  local best, witness, saving
  for _, a in ipairs(letters) do
    if a.travel <= t.protectedPickupDetourSeconds and a.quest.is_leaf then
      local dest = a.remainingPoints[1]
      for _, b in ipairs(letters) do
        local stop = b.remainingPoints[1]
        if b ~= a and stop.zoneId == dest.zoneId and leg(a,b) <= t.tacticalDetourSeconds then
          local q = schedule.followup(ctx,b,stop,dest.zoneId)
          if q then
            local reply = {zoneId=dest.zoneId, x=q.turnin_x, y=q.turnin_y}
            local split = direct(pos,a) + direct(a,dest) + direct(dest,b) + direct(b,stop) + direct(stop,reply)
            local joint = leg(pos,a) + leg(a,b) + leg(b,stop) + leg(stop,reply) + leg(reply,dest)
            local gain = split - joint
            if leg(reply,dest) <= t.tacticalDetourSeconds and split < math.huge
                and gain >= t.outingRegionMinSavingsSeconds and (not best or gain > saving
                or gain == saving and (a.questId < best.questId or a == best and b.questId < witness.questId)) then
              best, witness, saving = a, b, gain
            end
          end
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, "pairedLetters"
    best.circuitQuestId, best.circuitSaving = witness.questId, math.floor(saving)
    return best
  end
end

-- A lone distant reward can leave an entire short delivery behind.
-- Charge the combined trip for reaching town even if the separate
-- trip could stop at the delivery destination.
function schedule.onReturn(lead, facts, pos, ctx, capacity, blocked, credit)
  local s, t = ctx.snapshot, ctx.tuning
  if #s.questLog ~= 1 or lead.travel < 2*t.carryPickupSeconds then return end
  local best, saving
  local leg,direct = carryPrice(ctx, {})
  local count = 0
  for _, g in pairs(facts) do
    if g.zoneId == pos.zoneId and g.travelMethod == "ground" and g.travel <= t.carryPickupSeconds
        and schedule.contained(g) and g.quest.is_leaf and g.quest.giver_kind == "npc"
        and #g.remainingPoints == 2 and #(g.quest.objectives or {}) == 1
        and g.quest.objectives[1].kind == "explore" and not g.quest.objectives[1].source_quest_id
        and capacity(g) and not blocked(g) then
      count = count + 1
      if count > t.tripPickupLimit then return end
      local site, pay = g.remainingPoints[1], g.remainingPoints[2]
      local split = direct(pos,lead) + direct(lead,g) + direct(g,site) + direct(site,pay)
      local joint = leg(pos,g) + leg(g,site) + leg(site,pay) + leg(pay,lead)
      local gain = split - joint - credit(lead)
      if split < math.huge and gain >= t.carryPickupSeconds and leg(pay,lead) < lead.travel
          and joint <= lead.travel + 2*t.carryPickupSeconds
          and (not best or gain > saving or gain == saving and g.questId < best.questId) then
        best, saving = g, gain
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, "onReturn"
    best.circuitQuestId, best.circuitSaving = lead.questId, math.floor(saving)
    return best
  end
end

-- Price a hunt between two distant deliveries already in the log.
-- Give the separate trip the benefit of a cooled hearth.
function schedule.betweenDeliveries(lead, work, facts, pos, ctx, capacity, blocked, leg, direct)
  local t = ctx.tuning
  if #work < 2 or lead.travel > t.carryPickupSeconds then return end
  local deliveries = {}
  for _, f in ipairs(work) do
    if f.travel >= 2*t.carryPickupSeconds and simpleMessage(f, 1) then
      deliveries[#deliveries+1] = f
    end
  end
  if #deliveries < 2 then return end
  local best, witness, saving
  local count = 0
  for _, g in pairs(facts) do
    if g.zoneId == pos.zoneId and g.travelMethod == "ground"
        and g.travel <= t.tacticalDetourSeconds and schedule.contained(g)
        and #g.remainingPoints == 2 and #(g.quest.objectives or {}) == 1
        and g.quest.objectives[1].kind == "kill" and not g.quest.objectives[1].source_quest_id
        and capacity(g) and not blocked(g) then
      count = count + 1
      if count > t.tripPickupLimit then return end
      local site, pay = g.remainingPoints[1], g.remainingPoints[2]
      local extra = math.max(0, leg(pos, g) + leg(g, lead) - lead.travel)
      if extra <= t.tacticalDetourSeconds and leg(g, pay) <= t.tacticalDetourSeconds then
        local separate = direct(g, site) + direct(site, pay)
        for _, a in ipairs(deliveries) do
          for _, b in ipairs(deliveries) do
            if a ~= b and a.travel >= t.outingRegionMinSavingsSeconds then
              local across = direct(a,b)
              local via = leg(a,site) + leg(site,b)
              local gain = separate + across - via - extra - leg(g,pay)
              if separate + across < math.huge and via <= across + t.outingFieldMinSavingsSeconds
                  and gain >= t.outingRegionMinSavingsSeconds and (not best or gain > saving
                  or gain == saving and (g.questId < best.questId or g == best and a.questId < witness.questId)) then
                best, witness, saving = g, a, gain
              end
            end
          end
        end
      end
    end
  end
  if best then
    best.finishCamp, best.outingKind = true, "field"
    best.circuitQuestId, best.circuitSaving = witness.questId, math.floor(saving)
    return best
  end
end

-- Two ready rewards can hide a return leg. Protect the nearer hand-in
-- when it opens a delivery to the other town.
function schedule.unlockDelivery(lead, ready, pos, ctx, leg, direct, credit)
  if #ready ~= 2 or lead.kind ~= "TurnIn" then return end
  local other = ready[1] == lead and ready[2] or ready[1]
  if lead.travel >= other.travel or not other.quest.is_leaf or lead.quest.is_group then return end
  local q = schedule.followup(ctx, lead, lead, pos.zoneId)
  if not q then return end
  local dest = {zoneId=pos.zoneId, x=q.turnin_x, y=q.turnin_y}
  if leg(other, dest) > ctx.tuning.carryPickupSeconds then return end
  local late = direct(pos,other) + direct(other,lead) + direct(lead,dest)
  local early = leg(pos,lead) + leg(lead,other) + leg(other,dest)
  local gain = late - early - credit(other)
  if late < math.huge and gain >= ctx.tuning.outingFieldMinSavingsSeconds then
    lead.finishCamp, lead.outingKind = true, "unlockDelivery"
    lead.circuitQuestId, lead.circuitSaving = other.questId, math.floor(gain)
    return lead
  end
end

-- Three independent, final field jobs. Two pay at the same camp.
-- Price all six orders to that camp and the remaining reward, with
-- identical work, before committing to the first field objective.
function schedule.threeFields(lead, work, pos, t, leg, direct)
  local a, b, c = work[1], work[2], work[3]
  local function pay(f) return f.remainingPoints[1] end
  if samePoint(pay(a), pay(c)) then b, c = c, b
  elseif samePoint(pay(b), pay(c)) then a, c = c, a
  elseif not samePoint(pay(a), pay(b)) then return end
  if samePoint(pay(a), pay(c)) or (lead ~= a and lead ~= b and lead ~= c) then return end
  local function route(first, second, third, price)
    return price(pos, first) + price(first, second) + price(second, third)
      + price(third, pay(a)) + price(pay(a), pay(c))
  end
  local old, best, cost = math.huge, nil, math.huge
  for _, f in ipairs(work) do
    for _, g in ipairs(work) do
      if f ~= g then
        local h = (f ~= a and g ~= a and a) or (f ~= b and g ~= b and b) or c
        if f == lead then
          old = math.min(old, route(f, g, h, direct))
        else
          local total = route(f, g, h, leg)
          if total < cost or (total == cost and best and f.questId < best.questId) then
            best, cost = f, total
          end
        end
      end
    end
  end
  if old < math.huge and best and old - cost >= t.outingFieldMinSavingsSeconds
      and best.travel < lead.travel then
    best.finishCamp, best.outingKind = true, "fieldCircuit"
    return circuitChoice(best, lead, old - cost)
  end
end

-- A reward at one of the two camps can float ahead of field work
-- during the final ordering pass. Compare both remaining orders with
-- a visit to that camp now. Both alternatives pay the remote reward.
function schedule.finishCircuit(lead, work, ready, pos, t, leg, direct, credit)
  local hub = ready[1]
  if lead ~= hub and not (lead.isField and hub.travel < lead.travel) then return end
  local a, b = work[1], work[2]
  if not samePoint(a.remainingPoints[1], hub) then a, b = b, a end
  local last = b.remainingPoints[1]
  if not samePoint(a.remainingPoints[1], hub) or samePoint(last, hub) then return end
  local function cost(start, f, g, price)
    return price(start, f) + price(f, g) + price(g, hub) + price(hub, last)
  end
  local old = direct(pos, hub) + math.min(cost(hub, a, b, direct), cost(hub, b, a, direct))
  local ab, ba = cost(pos, a, b, leg), cost(pos, b, a, leg)
  local saved = old - math.min(ab, ba) - credit(hub)
  if old < math.huge and saved >= t.turnInReturnSweepMinSavingsSeconds then
    local first = ab <= ba and a or b
    first.finishCamp, first.outingKind = true, "fieldCircuit"
    return circuitChoice(first, hub, saved)
  end
end

-- A single distant reward can split a short job at the current
-- camp or a pair of field objectives that both pay at the far camp.
function schedule.beforeReturn(lead, work, pos, t, leg, direct, credit)
  if lead.travel < t.carryPickupSeconds then return end
  local f, g = work[1], work[2]
  local split, joint
  if #work == 1 then
    local pay = f.remainingPoints[1]
    if f.travel > t.tacticalDetourSeconds or leg(pos, pay) > t.protectedPickupDetourSeconds then return end
    split = direct(pos, lead) + direct(lead, f) + direct(f, pay)
    joint = leg(pos, f) + leg(f, pay) + leg(pay, lead)
  elseif #work == 2 then
    if f.travel > g.travel or (f.travel == g.travel and f.questId > g.questId) then f, g = g, f end
    local pay, other = f.remainingPoints[1], g.remainingPoints[1]
    if leg(lead, pay) > t.tacticalDetourSeconds or leg(lead, other) > t.tacticalDetourSeconds
        or leg(f, g) > t.carryPickupSeconds then return end
    -- Give the split trip its best field order and a free walk
    -- between the two nearby reward contacts.
    local function finish(first, last)
      return direct(lead, first) + direct(first, last) + math.min(direct(last, pay), direct(last, other))
    end
    split = direct(pos, lead) + math.min(finish(f, g), finish(g, f))
    joint = leg(pos, f) + leg(f, g) + leg(g, lead) + leg(lead, pay) + leg(pay, other)
  else
    return
  end
  local saved = split - joint - credit(lead)
  if split < math.huge and saved >= t.outingFieldMinSavingsSeconds then
    f.finishCamp, f.outingKind = true, "fieldSweep"
    return circuitChoice(f, lead, saved)
  end
end

-- A distant ready reward can move ahead of unfinished field work
-- during ordering polish. Compare complete trips to the same last
-- hand-in before allowing that return. Choose one step and recalculate
-- after progress, without reserving a quest or predicting any drops.
function schedule.fieldSweep(lead, facts, pos, ctx, capacity, blocked, slots, credit, passing)
  local s, t = ctx.snapshot, ctx.tuning
  if not ctx.priceVisits or not ctx.combatBids or ctx.hasClassShortcuts
      or ctx.tripSchedule or ctx.carryTrip or not s.hearthWasRead or not s.timeSeconds
      or not pos.x or not pos.y or not s.player.xp or not carryJob(lead)
      or lead.zoneId ~= pos.zoneId
      or lead.travelMethod ~= "ground" and lead.travelMethod ~= "flight"
      or lead.kind == "TurnIn" and lead.travel <= t.protectedPickupDetourSeconds then return end
  if not lead.logEntry then
    if passing or lead.kind ~= "Accept" then return end
    if #s.questLog == 0 and slots > t.questLogTightSlots + t.tripFreeSlots then
      return schedule.pairedLetters(lead, facts, pos, ctx, capacity, blocked)
    end
    if #s.questLog ~= 3 then return end
  end

  local work, ready = {}, {}
  for _, entry in ipairs(s.questLog) do
    local f = facts[entry.questId]
    if carryJob(f) and f.logEntry and f.zoneId == pos.zoneId and not f.quest.is_group
        and (f.travelMethod == "ground" or f.travelMethod == "flight") and not blocked(f) then
      if f.kind == "TurnIn" and entry.readyToTurnIn then
        if earnsLevel(f, s.player) or f.travel <= t.protectedPickupDetourSeconds then return end
        ready[#ready+1] = f
      elseif f.isField and f.quest.turnin_x and f.quest.turnin_y and #f.remainingPoints == 1 then
        local pay = f.remainingPoints[1]
        if pay.zoneId == pos.zoneId and pay.x and pay.y and not pay.dungeonId then
          work[#work+1] = f
        end
      end
    end
  end
  if not lead.logEntry then
    if #ready == 3 then return schedule.rewardOrder(ready, pos, ctx, credit) end
    return
  end
  if lead.kind == "TurnIn" and #ready == 1 and not passing and #work == 0
      and slots > t.questLogTightSlots + t.tripFreeSlots then
    return schedule.onReturn(lead, facts, pos, ctx, capacity, blocked, credit)
  end
  if (#work == 0 and #ready < 2) or #work > t.horizonMaxNextSteps + 1 or #ready > t.horizonMaxNextSteps then return end
  local nearby = lead.travel <= t.protectedPickupDetourSeconds
  local leg, direct = carryPrice(ctx, {})
  -- A delivery at the next camp can jump ahead of the hand-in
  -- here during ordering polish. Include the trip back to this NPC.
  if #work == 2 and #ready == 0 and #s.questLog == 2 then
    local a, b = work[1], work[2]
    if a.travel > b.travel then a, b = b, a end
    if a.kind == "Interact" and b.kind == "Interact" and samePoint(a, a.remainingPoints[1])
        and samePoint(b, b.remainingPoints[1]) and a.travel <= t.protectedPickupDetourSeconds
        and b.travel >= t.carryPickupSeconds and (lead == a or lead == b) then
      local old = direct(pos, b) + direct(b, a)
      local saved = old - leg(pos, a) - leg(a, b)
      if old < math.huge and saved >= t.outingFieldMinSavingsSeconds then
        a.finishCamp, a.outingKind = true, "fieldCircuit"
        return circuitChoice(a, b, saved)
      end
    end
  end
  if nearby and #ready < 3 then return end
  if lead.kind == "TurnIn" and #work == 1 and #ready == 1 and #s.questLog == 2 then
    local f = work[1]
    if f.kind == "Interact" and samePoint(f, f.remainingPoints[1]) and f.travel > lead.travel
        and lead.xpValue > f.xpValue and leg(lead, f) >= t.carryPickupSeconds then
      local split = direct(pos, f) + direct(f, lead)
      local joined = leg(pos, lead) + leg(lead, f)
      local gain = split - joined
      if split < math.huge and gain >= t.outingFieldMinSavingsSeconds then
        lead.finishCamp, lead.outingKind = true, "nearReward"
        return circuitChoice(lead, f, gain)
      end
    end
  end
  if #work == 2 and #ready == 1 and #s.questLog == 3 then
    local first = schedule.finishCircuit(lead, work, ready, pos, t, leg, direct, credit)
    if first then return first end
  end
  if #ready == 1 and lead == ready[1] then
    local first = schedule.beforeReturn(lead, work, pos, t, leg, direct, credit)
    if first then return first end
  end
  if #ready == 0 then
    if lead.isField and lead.travelMethod == "ground"
        and slots > t.questLogTightSlots + t.tripFreeSlots then
      if #work == 3 and #s.questLog == 3 then
        local first = schedule.threeFields(lead, work, pos, t, leg, direct)
        if first then return first end
      end
      return schedule.fieldUnlock(lead, work, pos, ctx, leg, direct)
        or schedule.fieldPickup(lead, work, facts, pos, ctx, capacity, blocked, leg, direct)
        or schedule.betweenDeliveries(lead, work, facts, pos, ctx, capacity, blocked, leg, direct)
    end
    return
  end

  if passing then return end
  if #work == 0 and #ready == 2 then
    return schedule.unlockDelivery(lead, ready, pos, ctx, leg, direct, credit)
  end
  if nearby then
    return schedule.returnDelivery(work, ready, facts, pos, ctx, capacity, blocked, slots, credit, leg, direct)
  end
  local best, reward, saving
  for _, a in ipairs(ready) do
    for _, f in ipairs(work) do
      local pay = f.remainingPoints[1]
      local here = a == lead and f.travel <= t.protectedPickupDetourSeconds
      if here or ((lead.kind ~= "TurnIn" or a == lead)
          and (a.travel >= t.outingRegionMinSavingsSeconds or a == lead and a.travel >= t.carryPickupSeconds)
          and f.travel < a.travel
          and leg(pay, a) <= t.tacticalDetourSeconds) then
        -- Give the early return the benefit of a cooled hearth. The
        -- combined trip must win even after the reward's age credit.
        local separate = direct(pos, a) + direct(a, f) + direct(f, pay)
        local joint = leg(pos, f) + leg(f, a) + leg(a, pay)
        local gain = separate - joint - credit(a)
        local minimum = here and t.outingFieldMinSavingsSeconds or t.outingRegionMinSavingsSeconds
        if separate < math.huge and gain >= minimum
            and (not best or f.travel < best.travel or f.travel == best.travel
              and (f.questId < best.questId or f == best and a.questId < reward.questId)) then
          best, reward, saving = f, a, gain
        end
      end
    end
  end
  -- The field reward itself is local. Charge for finishing both stops
  -- before leaving, even if a later trip could end in the field.
  if not best and lead.kind == "TurnIn" and #ready == 2 and lead.travel >= 2*t.carryPickupSeconds then
    for _, f in ipairs(work) do
      local pay = f.remainingPoints[1]
      if f.travel <= t.carryPickupSeconds and leg(pos,pay) <= t.carryPickupSeconds
          and f.kind == "Collect" and leg(f,pay) <= t.carryPickupSeconds then
        local split = direct(pos,lead) + direct(lead,f) + direct(f,pay)
        local joint = leg(pos,f) + leg(f,pay) + leg(pay,lead)
        local gain = split - joint - credit(lead)
        if split < math.huge and gain >= t.carryPickupSeconds
            and (not best or gain > saving or gain == saving and f.questId < best.questId) then
          best, reward, saving = f, lead, gain
        end
      end
    end
  end
  -- One job returns to our current camp. A second pays in town.
  -- Price inserting it on the outbound leg before coming back here.
  if not best and lead.kind == "TurnIn" and lead.travel >= t.outingRegionMinSavingsSeconds then
    for _, g in ipairs(work) do
      if samePoint(g.remainingPoints[1], pos) then
        for _, f in ipairs(work) do
          local pay = f.remainingPoints[1]
          if f ~= g and f.travel < g.travel and leg(pay, lead) <= t.tacticalDetourSeconds
              and leg(f, g) <= t.outingFieldMinSavingsSeconds then
            local separate = direct(pos, g) + direct(g, pos) + direct(pos, lead)
              + direct(lead, f) + direct(f, pay)
            local joint = leg(pos, f) + leg(f, g) + leg(g, pos) + leg(pos, lead) + leg(lead, pay)
            local gain = separate - joint - credit(lead)
            if separate < math.huge and gain >= t.outingFieldMinSavingsSeconds
                and leg(pos,f) + leg(f,g) <= direct(pos,g) + t.tacticalDetourSeconds
                and (not best or gain > saving or gain == saving and f.questId < best.questId) then
              best, reward, saving = f, lead, gain
            end
          end
        end
      end
    end
  end
  if not best then
    return schedule.fieldReturns(lead, work, ready, pos, ctx, leg, direct, credit)
      or schedule.returnDelivery(work, ready, facts, pos, ctx, capacity, blocked, slots, credit, leg, direct)
  end
  best.finishCamp = true
  best.outingKind = schedule.sameTarget(best, reward) and "sharedDrop" or "fieldSweep"
  best.circuitQuestId, best.circuitSaving = reward.questId, math.floor(saving)
  return best
end

-- The selected hub may be a field camp. Look for inexpensive pickups
-- here even when the giver is outside that hub and away from an inn.
-- Check a longer approach along the route, retaining the same limit
-- on additional travel. Remote work needs an independent destination.
-- Commit only the pickup. Rebuild the batch from the confirmed log.
function schedule.passingBatch(lead, facts, pos, ctx, capacity, blocked, slots, protected)
  local s, t = ctx.snapshot, ctx.tuning
  if ctx.carryTrip or ctx.hasClassShortcuts
      or (ctx.tripSchedule and ctx.tripSchedule[1].region ~= "transfer"
        and ctx.tripSchedule[1].region ~= "returnHunt")
      or slots <= t.questLogTightSlots + t.tripFreeSlots
      or not s.hearthWasRead or not s.timeSeconds or not pos.x or not pos.y
      or lead.travelMethod == "hearth" or not lead.travel
      or lead.travel <= t.protectedPickupDetourSeconds then return end
  if not protected then
    local pair = schedule.expiringPair(lead, facts, pos, ctx, capacity, blocked, slots)
    if pair then return pair end
    local delivery = schedule.beforeBoardTrip(lead, facts, pos, ctx, capacity, blocked)
    if delivery then
      delivery.finishCamp, delivery.outingKind, delivery.outingWitness = true, "beforeBoard", lead.questId
      return delivery
    end
  end
  if not carryJob(lead) then return end

  -- A full horizon of ready rewards already makes a batch. Let
  -- turn-in priority and the existing age credit clear it first.
  if lead.kind == "TurnIn" then
    -- In the starter window, finish a nearby last reward before
    -- opening another job. That XP can change the combat window.
    if #s.questLog == 1 and lead.travel <= t.tacticalDetourSeconds
        and s.player.level <= t.combatWindowLowCutoff then return end
    if ctx.readyBatch then return end
  end

  -- An outbound letter can be picked up before a local round trip.
  -- Require room for both and price the same final recipient either way.
  if ctx.priceVisits and ctx.combatBids and not protected and #s.questLog == 0
      and lead.kind == "Accept" and lead.zoneId == pos.zoneId and lead.travelMethod == "ground"
      and lead.travel > t.tacticalDetourSeconds and lead.travel <= t.carryPickupSeconds
      and schedule.contained(lead) and #lead.remainingPoints == 2
      and samePoint(lead, lead.remainingPoints[2]) and capacity(lead) and not blocked(lead) then
    local leg, direct = carryPrice(ctx, {})
    local best, saving
    for _, f in pairs(facts) do
      if f ~= lead and f.zoneId == pos.zoneId and f.travelMethod == "ground"
          and schedule.offer(f) and f.travel <= t.protectedPickupDetourSeconds
          and #f.remainingPoints == 2 and f.remainingPoints[1].zoneId ~= pos.zoneId
          and samePoint(f.remainingPoints[1], f.remainingPoints[2]) and capacity(f) and not blocked(f) then
        local recipient = f.remainingPoints[1]
        local old = direct(pos, lead) + direct(lead, f) + direct(f, recipient)
        local saved = old - leg(pos, f) - leg(f, lead) - leg(lead, recipient)
        if old < math.huge and saved >= t.turnInReturnSweepMinSavingsSeconds
            and (not best or saved > saving or (saved == saving and f.questId < best.questId)) then
          best, saving = f, saved
        end
      end
    end
    if best then
      best.finishCamp, best.outingKind, best.outingWitness = true, "passingBatch", lead.questId
      return circuitChoice(best, lead, saving)
    end
  end
  local offers
  local approach = ctx.priceVisits and t.carryPickupSeconds or t.tacticalDetourSeconds
  for _, f in pairs(facts) do
    if f ~= lead and f.zoneId == pos.zoneId and f.travelMethod == "ground"
        and f.travel <= approach and schedule.onRoute(f, lead, facts, pos, ctx)
        and capacity(f) and not blocked(f) then
      offers = offers or {}
      offers[#offers + 1] = f
    end
  end
  if not offers then return end
  -- Bound leg pricing by available space without depending on table order.
  local room = slots - t.questLogTightSlots - t.tripFreeSlots
  if #offers > room then
    table.sort(offers, function(a, b)
      if a.travel ~= b.travel then return a.travel < b.travel end
      return a.questId < b.questId
    end)
  end
  local leg = carryPrice(ctx, {}, true)
  local limit = protected and t.protectedPickupDetourSeconds or t.tacticalDetourSeconds
  local best, extra
  for i = 1, math.min(room, #offers) do
    local f = offers[i]
    local cost = leg(pos, f) + leg(f, lead) - lead.travel
    -- A short pickup before a delivery can cover the exact mob
    -- and coordinates of an unfinished task. Keep the normal detour
    -- cap and do not infer that either objective has been completed.
    local budget = limit
    if cost > limit and protected and ctx.priceVisits and ctx.combatBids and lead.kind == "Interact"
        and lead.logEntry and lead.zoneId == pos.zoneId and lead.travelMethod == "ground"
        and f.travel <= t.protectedPickupDetourSeconds and cost <= t.tacticalDetourSeconds
        and schedule.contained(f) then
      for _, entry in ipairs(s.questLog) do
        local job = facts[entry.questId]
        if carryJob(job) and job.isField and job.logEntry and not blocked(job)
            and (job.kind == "Collect" or job.kind == "Kill") and schedule.sameTarget(job, f) then
          -- A single shared target does not pay for unrelated
          -- collections elsewhere. Require every field stop to be
          -- close to the held objective, excluding the final reward.
          local localWork = true
          for j = 1, #f.remainingPoints - 1 do
            if leg(job, f.remainingPoints[j]) > t.tacticalDetourSeconds then
              localWork = false
              break
            end
          end
          if localWork then
            budget = t.tacticalDetourSeconds
            break
          end
        end
      end
    end
    -- A flight across the zone can justify a pickup outside the
    -- protected radius when a held field job already buys both the
    -- outbound and the return leg. Charge the two extra stops and
    -- the diversion before boarding. Never assume shared kill credit.
    if cost > budget and cost <= t.tacticalDetourSeconds and protected
        and ctx.priceVisits and ctx.combatBids and lead.logEntry and lead.kind == "Interact"
        and lead.travelMethod == "flight" and lead.zoneId == pos.zoneId
        and lead.travel >= t.outingRegionMinSavingsSeconds
        and schedule.contained(f) and #f.remainingPoints == 2 then
      local site, pay = f.remainingPoints[1], f.remainingPoints[2]
      local _, direct = carryPrice(ctx, {})
      for _, entry in ipairs(s.questLog) do
        local g = facts[entry.questId]
        if g ~= lead and carryJob(g) and g.logEntry and g.isField and not blocked(g)
            and g.zoneId == pos.zoneId and not g.quest.is_group and #g.remainingPoints == 1
            and g.remainingPoints[1].zoneId == pos.zoneId and leg(g, site) <= t.tacticalDetourSeconds
            and leg(g.remainingPoints[1], pay) <= t.tacticalDetourSeconds then
          local back = g.remainingPoints[1]
          local split = direct(g, back) + direct(back, f) + direct(f, site) + direct(site, pay)
          local joined = leg(g, site) + leg(site, back) + leg(back, pay)
          if split < math.huge and split - joined - cost >= t.outingRegionMinSavingsSeconds then
            budget = t.tacticalDetourSeconds
            break
          end
        end
      end
    end
    if cost <= budget and f.travel > t.tacticalDetourSeconds and not ctx.forecastVisits then
      -- For a pickup further up the road, compare both orders all the
      -- way to the same field site and reward. Credit a cooled hearth
      -- to the direct return before assuming it would cost a backtrack.
      local saved = 0
      if schedule.contained(f) and #f.remainingPoints == 2 and f.travel < lead.travel
          and samePoint(lead, f.remainingPoints[1]) and samePoint(lead, f.remainingPoints[2])
          and lead.kind == "TurnIn" and lead.logEntry and lead.logEntry.readyToTurnIn
          and lead.zoneId == pos.zoneId and not earnsLevel(lead, s.player) then
        local site, pay = f.remainingPoints[1], f.remainingPoints[2]
        local _, direct = carryPrice(ctx, {})
        local old = direct(pos,lead) + direct(lead,f) + direct(f,site) + direct(site,pay)
        local via = leg(pos,f) + leg(f,lead) + leg(lead,site) + leg(site,pay)
        if old < math.huge then saved = old - via end
      end
      if saved < t.outingFieldMinSavingsSeconds then budget = -math.huge end
    end
    if cost <= budget and (not best or cost < extra
        or cost == extra and f.questId < best.questId) then
      best, extra = f, cost
    end
  end
  if best then
    best.finishCamp, best.outingKind, best.outingWitness = true, "passingBatch", lead.questId
    return best
  end
end

-- A giver can have several independent objectives near stops we
-- already hold. Reserve the existing field order and charge each
-- extra collection as a round trip from a confirmed stop. Recheck
-- the next pickup after every acceptance, without reserving slots.
function schedule.fieldBundle(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  local log,p=s.questLog,s.player
  local limit=t.tripPickupLimit
  local returning=lead.kind=="TurnIn"
  if not limit or limit<1 or not log or #log<2 or #log>3*limit
      or (not returning and lead.kind~="Interact") or not lead.logEntry or lead.zoneId~=pos.zoneId
      or ctx.tripSchedule or ctx.hasClassShortcuts or ctx.carried or ctx.carryTrip
      or s.questLogStatus~="trusted" or not s.timeSeconds or not s.hearthWasRead
      or not pos.x or not pos.y or not p.xp or not p.xpMax or not carryJob(lead) then return end
  local npc=lead.quest.giver_npc_id
  local home=returning and lead or lead.remainingPoints and lead.remainingPoints[1]
  if not npc or not home or home.zoneId~=pos.zoneId or not home.x or not home.y then return end
  local function usable(f)
    if not carryJob(f) or f.zoneId~=pos.zoneId or f.travelMethod~="ground"
        or f.dropReserve or blocked(f) then return end
    local q=f.quest
    return q.is_leaf and q.giver_kind=="npc" and q.giver_npc_id==npc and q.turnin_npc_id==npc
      and q.giver_x==home.x and q.giver_y==home.y and (q.giver_zone_id or q.zone_id)==home.zoneId
      and q.turnin_x==home.x and q.turnin_y==home.y and (q.turnin_zone_id or q.zone_id)==home.zoneId
      and not q.is_group and not q.class_ids and #(q.objectives or {})==1
      and not q.objectives[1].source_quest_id
  end
  local visits,items,xp={},{},p.xp
  for _,entry in ipairs(log) do
    local f=facts[entry.questId]
    if not usable(f) or not f.logEntry then return end
    xp=xp+f.xpValue+(f.fieldXp or 0)
    if f.kind~="TurnIn" then
      if not f.remainingPoints or #f.remainingPoints~=1 or not samePoint(f.remainingPoints[1],home)
          or f.remainingPoints[1].dungeonId then return end
      if f.kind=="Interact" then visits[#visits+1]=f
      elseif f.kind=="Collect" then items[#items+1]=f
      else return end
    end
  end
  if xp>=p.xpMax or #items>limit or #visits>2*limit then return end
  if returning and (#items==0 or lead.travel<=t.protectedPickupDetourSeconds) then return end
  local leg=circuitLegs(ctx)
  local best,gain
  if leg(pos,home)<=t.protectedPickupDetourSeconds then
    if returning or #visits<2 or #items==limit or slots<=t.questLogTightSlots+t.tripFreeSlots then return end
    local offers={}
    for _,f in pairs(facts) do
      if f.kind=="Accept" and samePoint(f,home) and usable(f) and capacity(f)
          and schedule.contained(f) and #f.remainingPoints==2 and samePoint(f.remainingPoints[2],home)
          and f.quest.objectives[1].kind=="collect" then
        if #offers>=limit then return end
        offers[#offers+1]=f
      end
    end
    if #offers==0 then return end
    local direct=leg(pos,lead)
    if direct==math.huge then return end
    local pickup=leg(pos,home)+leg(home,lead)-direct
    if pickup>t.protectedPickupDetourSeconds then return end
    for _,f in ipairs(offers) do
      local site=f.remainingPoints[1]
      local solo=leg(home,site)+leg(site,home)
      local detour=math.huge
      for _,v in ipairs(visits) do detour=math.min(detour,leg(v,site)+leg(site,v)) end
      if solo<math.huge and detour<=t.carryPickupSeconds and solo-detour-pickup>=t.outingFieldMinSavingsSeconds then
        -- Price the whole set before its first pickup. A level
        -- change during payout can replace the next field visit.
        xp=xp+f.xpValue+(f.fieldXp or 0)
        if xp>=p.xpMax then return end
        local save=math.floor(solo-detour-pickup)
        if not best or save>gain or save==gain and f.questId<best.questId then best,gain=f,save end
      end
    end
    if best then
      best.finishCamp,best.outingKind=true,"field"
      return circuitChoice(best,lead,gain)
    end
  else
    -- In the field, insert an accepted collection only on a priced
    -- leg to the selected objective. Never leave for another giver.
    if #items==0 then return end
    local direct=leg(pos,lead)
    if direct==math.huge then return end
    for _,f in ipairs(items) do
      if f.travel<=lead.travel and f.travel<=t.carryPickupSeconds then
        local extra=leg(pos,f)+leg(f,lead)-direct
        if extra<=t.tacticalDetourSeconds and (not best or extra<gain
            or extra==gain and f.questId<best.questId) then best,gain=f,extra end
      end
    end
    if best then
      best.finishCamp,best.outingKind,best.outingWitness=true,"tripStop",lead.questId
      return best
    end
  end
end

-- Check only new offers in the two relevant zones, in deterministic
-- order. A cheap coordinate filter bounds the number of routed checks.
-- Distances never substitute for a directed travel quote.
function schedule.forecast(ctx,site,source,offers,leg)
  local s,t,e=ctx.snapshot,ctx.tuning,getEligibility()
  local p=s.player
  local options={}
  local function consider(id)
    local q=ctx.quests[id]
    if not q or (q.giver_zone_id or q.zone_id)~=site.zoneId or q.giver_kind~="npc"
        or q.dungeon_id or q.class_id or q.class_ids or q.is_group or q.exclusive_group_id
        or not q.giver_x or not q.giver_y or not q.turnin_x or not q.turnin_y
        or not q.xp_known or not q.level or not q.max_useful_level then return end
    local level=p.level
    while level<=p.level+t.tripScheduleLevels and (level<(q.min_level or 1)
        or (q.quest_level or q.level)>level+e.CombatWindowFor(level,false,t)) do
      level=level+1
    end
    if level<=p.level or level>p.level+t.tripScheduleLevels or level>q.max_useful_level
        or level>(t.maxBandLevel or ((ctx.data.manifest or {}).band=="1-60" and 60 or 10)) then return end
    local dx,dy=q.giver_x-site.x,q.giver_y-site.y
    options[#options+1]={id=id,level=level,near=dx*dx+dy*dy,zoneId=site.zoneId,x=q.giver_x,y=q.giver_y}
  end
  if source then
    for _,id in ipairs(source.quest.downstream_ids or {}) do consider(id) end
  else
    for _,b in ipairs(offers or {}) do
      if b.reason=="quest level too high" or b.reason=="below min level"
          or b.reason=="pickup above level bound" then consider(b.questId) end
    end
  end
  table.sort(options,function(a,b)
    if a.near~=b.near then return a.near<b.near end
    return a.id<b.id
  end)
  local checks,best={},nil
  for i=1,math.min(#options,t.tripPickupLimit) do
    local v=options[i]
    local cost=leg(v,site)+leg(site,v)
    if cost<math.huge and (not best or cost<best.cost) then
      checks[v.level]=checks[v.level] or e.ForecastPickupCheck(s,ctx.data,t,v.level,source and source.questId)
      if checks[v.level](v.id) then best=v best.cost=cost end
    end
  end
  return best
end

-- Taking a quest and starting its field work are separate decisions.
-- Charge the slot on acceptance. Keep the original witness and deadline
-- while the player follows the independently useful trip.
function schedule.book(ctx,item,site,visit,kind,gain,expiry)
  local s=ctx.snapshot
  if (ctx.tripSchedule and #ctx.tripSchedule or 0)>=ctx.tuning.tripReservedSlots then return end
  local h={questId=item.questId,visit=visit.questId,region=kind,started=s.timeSeconds,
    visitLevel=s.player.level,level=s.player.level,expiry=expiry or s.player.level,saving=math.floor(gain),
    zoneId=site.zoneId,x=site.x,y=site.y}
  ctx.tripSchedule=ctx.tripSchedule or {}
  table.insert(ctx.tripSchedule,h)
  item.finishCamp,item.outingKind,item.outingWitness=true,"stock",h.visit
  item.circuitQuestId,item.circuitSaving=h.visit,h.saving
  return item
end

-- When leaving a camp, an eligible hunt can travel in the log until
-- the next visit. Require independent work near the hunting ground.
-- Compare both orders from that future stop through the same reward.
function schedule.returnHunt(lead, facts, pos, ctx, capacity, blocked, slots)
  local s, t = ctx.snapshot, ctx.tuning
  local p = s.player
  if not ctx.priceVisits or not ctx.combatBids or ctx.hasClassShortcuts or ctx.tripSchedule
      or ctx.carryTrip or not ctx.outingFrontier or not s.timeSeconds or not s.hearthWasRead
      or not pos.x or not pos.y or not p.xp or (t.tripScheduleLevels or 0) <= 0
      or slots < t.tripFreeSlots + t.questLogTightSlots + 2
      or not carryJob(lead) or lead.zoneId == pos.zoneId or lead.kind ~= "Accept"
      or lead.travelMethod == "hearth" or lead.travel < t.outingRegionMinSavingsSeconds then return end

  local offers
  for _, f in pairs(facts) do
    local q = f.quest
    if f.zoneId == pos.zoneId and f.travelMethod == "ground" and f.travel <= t.protectedPickupDetourSeconds
        and q.level and q.level >= p.level + t.visitBatchLevelGap and q.max_useful_level
        and q.giver_npc_id and q.giver_npc_id == q.turnin_npc_id and schedule.contained(f)
        and #f.remainingPoints == 2 and samePoint(f, f.remainingPoints[2])
        and q.objectives[1].kind == "kill" and not q.objectives[1].source_quest_id
        and capacity(f) and not blocked(f) then
      offers = offers or {}
      offers[#offers + 1] = f
      if #offers > t.tripPickupLimit then return end
    end
  end
  if not offers then return end
  local leg, direct = carryPrice(ctx, {}, true)
  local best, visit, saving
  for _, f in ipairs(offers) do
    local site = f.remainingPoints[1]
    local extra = math.max(0, leg(pos, f) + leg(f, lead) - lead.travel)
    if extra <= t.protectedPickupDetourSeconds and leg(f, site) > t.protectedPickupDetourSeconds then
      local v = schedule.forecast(ctx, site, nil, ctx.outingFrontier.blocked, leg)
      if v and v.cost <= 2 * t.carryPickupSeconds and v.level <= f.quest.max_useful_level then
        local separate = direct(v, f) + direct(f, site) + direct(site, f)
        local together = extra + leg(v, site) + leg(site, f)
        local gain = separate - together
        if separate < math.huge and gain >= t.outingFieldMinSavingsSeconds
            and (not best or gain > saving or gain == saving and f.questId < best.questId) then
          best, visit, saving = f, v, gain
        end
      end
    end
  end
  if not best then return end
  local expiry = math.min(p.level + t.tripScheduleLevels, best.quest.max_useful_level)
  local item = schedule.book(ctx, best, best.remainingPoints[1], {questId=visit.id}, "returnHunt", saving, expiry)
  if item then
    local hold = ctx.tripSchedule[1]
    hold.visitLevel, hold.departure = visit.level, lead.questId
    return item
  end
end

-- A pair of kills ends at a distant hunting camp. An independent
-- job there keeps the camp useful after both hand-ins. Compare
-- returning for the pickup from that camp with taking it en route.
function schedule.hunt(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if lead.kind~="Kill" or not lead.logEntry or not s.questLog or #s.questLog<2
      or #s.questLog>t.tripPickupLimit or lead.zoneId~=pos.zoneId
      or not carryJob(lead) or lead.travel<t.outingRegionMinSavingsSeconds
      or ctx.hasClassShortcuts or ctx.carryTrip or ctx.carried or not s.hearthWasRead
      or not pos.x or not pos.y or not s.timeSeconds or s.questLogStatus~="trusted"
      or not s.player.xp or not s.player.xpMax or slots<=t.tripFreeSlots+t.questLogTightSlots
      or (ctx.tripSchedule and #ctx.tripSchedule or 0)>=t.tripReservedSlots then return end
  for _,h in ipairs(ctx.tripSchedule or {}) do if h.region~="hunt" then return end end
  local leg,direct=carryPrice(ctx,{},true)
  local camp=lead.remainingPoints[1]
  if not camp or not camp.x or not camp.y or camp.zoneId~=pos.zoneId or camp.dungeonId then return end
  local xp=s.player.xp
  for _,entry in ipairs(s.questLog) do
    local f=facts[entry.questId]
    if not carryJob(f) or f.kind~="Kill" or #f.remainingPoints~=1 or f.quest.is_group
        or f.quest.class_ids or f.zoneId~=pos.zoneId or f.remainingPoints[1].dungeonId
        or not f.remainingPoints[1].x or not f.remainingPoints[1].y
        or leg(camp,f.remainingPoints[1])>t.protectedPickupDetourSeconds then return end
    xp=xp+f.xpValue+(f.fieldXp or 0)
  end
  local offers,visit,checks={},nil,0
  for id,f in pairs(facts) do
    if f.zoneId==pos.zoneId and schedule.contained(f) and #f.remainingPoints==2
        and samePoint(f,f.remainingPoints[2]) and capacity(f) and not blocked(f)
        and f.quest.giver_kind=="npc" and #(f.quest.objectives or {})==1
        and not f.quest.objectives[1].source_quest_id then
      if f.travel<=t.protectedPickupDetourSeconds and f.quest.objectives[1].kind=="collect" then
        if #offers>=t.tripPickupLimit then return end
        offers[#offers+1]=f
      elseif f.quest.objectives[1].kind=="kill" and f.travel>=t.outingRegionMinSavingsSeconds then
        checks=checks+1
        if checks>t.tripPickupLimit then return end
        if (not visit or id<visit.questId) and leg(camp,f)<=t.protectedPickupDetourSeconds then visit=f end
      end
    end
  end
  if not visit or #offers==0 or xp+visit.xpValue+(visit.fieldXp or 0)>=s.player.xpMax then return end
  local best,saving
  for _,f in ipairs(offers) do
    local site=f.remainingPoints[1]
    local extra=f.travel+leg(f,lead)-lead.travel
    if extra<=t.protectedPickupDetourSeconds and leg(camp,site)<=t.carryPickupSeconds then
      local later=direct(camp,f)+direct(f,site)
      local gain=later-leg(camp,site)-math.max(0,extra)
      if later<math.huge and gain>=t.carryMinGainSeconds
          and (not best or f.travel<best.travel or f.travel==best.travel and f.questId<best.questId) then
        best,saving=f,gain
      end
    end
  end
  if best then return schedule.book(ctx,best,best.remainingPoints[1],visit,"hunt",saving) end
end

-- A collection at the current giver returns here, but its field
-- work belongs to a hunt in another zone. Charge the full detour
-- from the hunt and compare both orders through the same hand-ins.
function schedule.outbound(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if ctx.tripSchedule or not s.questLog or #s.questLog~=0 or not s.player.xp or not s.player.xpMax
      or slots<=t.tripFreeSlots+t.questLogTightSlots or lead.zoneId~=pos.zoneId
      or lead.travel<t.carryPickupSeconds or not schedule.contained(lead) then return end
  local item
  for _,f in pairs(facts) do
    if f.zoneId==pos.zoneId and f.travel and f.travel<=t.protectedPickupDetourSeconds
        and schedule.offer(f) and capacity(f) and not blocked(f)
        and #f.remainingPoints==2 and samePoint(f,f.remainingPoints[2])
        and f.remainingPoints[1].zoneId~=f.zoneId and f.quest.giver_kind=="npc"
        and #(f.quest.objectives or {})==1 and f.quest.objectives[1].kind=="collect"
        and not f.quest.objectives[1].source_quest_id then
      if item then return end
      item=f
    end
  end
  if not item then return end
  local leg,direct=carryPrice(ctx,{},true)
  local extra=item.travel+leg(item,lead)-lead.travel
  if extra>t.protectedPickupDetourSeconds then return end
  local site,last=item.remainingPoints[1],lead.remainingPoints[#lead.remainingPoints]
  local best,gain,checks=nil,nil,0
  for id,g in pairs(facts) do
    if g.zoneId==site.zoneId and schedule.offer(g) and g.quest.is_leaf
        and samePoint(g,g.remainingPoints[#g.remainingPoints]) and capacity(g) and not blocked(g)
        and g.xpValue>=item.xpValue*t.carryLocalFraction and hasCombatObjective(g.quest) then
      checks=checks+1
      if checks>t.tripPickupLimit then return end
      local detour=math.huge
      for i=1,#g.remainingPoints-1 do
        local pt=g.remainingPoints[i]
        if pt.zoneId==site.zoneId then detour=math.min(detour,leg(pt,site)+leg(site,pt)) end
      end
      local old=direct(last,item)+direct(item,g)
      local saved=old-leg(last,g)-math.max(0,extra)-detour
      if old<math.huge and detour<=t.carryPickupSeconds and saved>=t.outingFieldMinSavingsSeconds
          and (not best or saved>gain or saved==gain and id<best.questId) then
        best,gain=g,saved
      end
    end
  end
  if best then return schedule.book(ctx,item,site,best,"outbound",gain) end
end

-- The recipient already has useful field work and will have a second
-- job at the same spot within the forecast. Either visit can deliver
-- the message. Price the avoided round trip from the recipient.
function schedule.recipient(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if lead.kind~="TurnIn" or not lead.logEntry or lead.zoneId~=pos.zoneId
      or lead.travelMethod~="ground" or ctx.tripSchedule or not s.player.xp or not s.player.xpMax
      or s.player.xp+lead.xpValue>=s.player.xpMax or slots<=t.tripFreeSlots+t.questLogTightSlots then return end
  local item,site
  for _,f in pairs(facts) do
    if f.zoneId==pos.zoneId and f.travel and f.travel<=t.protectedPickupDetourSeconds
        and f.quest.is_leaf and schedule.offer(f) and capacity(f) and not blocked(f) then
      local pt=simpleMessage(f,2)
      if pt and pt.zoneId~=pos.zoneId then
        if item then return end
        item,site=f,pt
      end
    end
  end
  if not item then return end
  local visit
  for id,f in pairs(facts) do
    if f.zoneId==site.zoneId and f.quest.giver_npc_id==item.quest.turnin_npc_id
        and samePoint(f,site) and schedule.contained(f) and hasCombatObjective(f.quest)
        and f.xpValue>=item.xpValue and capacity(f) and not blocked(f)
        and (not visit or id<visit.questId) then visit=f end
  end
  if not visit then return end
  local leg,direct=carryPrice(ctx,{},true)
  local extra=item.travel+leg(item,lead)-lead.travel
  if extra>t.protectedPickupDetourSeconds then return end
  local later=direct(site,item)+direct(item,site)
  if later==math.huge or later-extra<t.carryMinGainSeconds then return end
  -- The other trip must justify leaving now. A low-value message
  -- alone can push the delivery behind a whole region of work.
  local exit
  for _,g in pairs(facts) do
    if g~=item and g.zoneId==pos.zoneId and schedule.offer(g) and capacity(g) and not blocked(g)
        and g.bridgeValue>0 and g.travel<=t.tacticalDetourSeconds
        and g.xpValue>=item.xpValue*t.carryLocalFraction then
      local dest=simpleMessage(g,2)
      if dest and dest.zoneId~=pos.zoneId and dest.zoneId~=site.zoneId then exit=true break end
    end
  end
  if not exit then return end
  local nextJob=schedule.forecast(ctx,site,nil,ctx.outingFrontier.blocked,leg)
  local q=item.quest
  if not nextJob or not samePoint(nextJob,site) or ctx.quests[nextJob.id].giver_npc_id~=q.turnin_npc_id
      or not q.level or not q.max_useful_level or q.max_useful_level<nextJob.level
      or getEligibility().DecayXp(q.xp,q.level,nextJob.level)~=item.xpValue then return end
  return schedule.book(ctx,item,site,visit,"recipient",later-math.max(0,extra),nextJob.level)
end

-- A reply at the current stop can share a later visit. For the
-- onward letter require a verified follow-up paying at a hub with
-- a separate job. Never add forecast XP or steps to the live log.
function schedule.reply(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  local p=s.player
  if not ctx.combatBids or ctx.tripSchedule or not s.questLog or not p.xp or not p.xpMax
      or slots<=t.tripFreeSlots+t.questLogTightSlots then return end
  local leaving=#s.questLog==0 and lead.zoneId~=pos.zoneId and lead.travelMethod=="flight"
      and lead.travel>=t.carryMinLegSeconds and schedule.contained(lead)
  if not leaving and not (#s.questLog==1 and lead.logEntry
      and lead.zoneId==pos.zoneId and lead.travel<=t.tacticalDetourSeconds
      and (lead.kind=="TurnIn" or lead.kind=="Interact" and simpleMessage(lead,1))) then return end
  local item,site
  for _,g in pairs(facts) do
    if g.zoneId==pos.zoneId and g.travel and g.travel<=t.protectedPickupDetourSeconds
        and g.quest.giver_kind==(leaving and "object" or "npc") and g.bridgeValue>0
        and schedule.offer(g) and capacity(g) and not blocked(g)
        and g.quest.max_useful_level and g.quest.max_useful_level>p.level then
      local pt=simpleMessage(g,2,true)
      if pt and pt.zoneId~=pos.zoneId and pt.zoneId~=lead.zoneId then
        if item then return end
        item,site=g,pt
      end
    end
  end
  if not item or not item.quest.level or getEligibility().DecayXp(item.quest.xp,item.quest.level,p.level+1)~=item.xpValue then return end
  local leg,direct=carryPrice(ctx,{},true)
  local extra=math.max(0,item.travel+leg(item,lead)-lead.travel)
  if extra>t.protectedPickupDetourSeconds then return end
  local visit,gain,checks=nil,nil,0
  if leaving then
    for id,g in pairs(facts) do
      if g.zoneId==site.zoneId and g.xpValue and g.xpValue>=item.xpValue and schedule.contained(g)
          and hasCombatObjective(g.quest) and capacity(g) and not blocked(g)
          and samePoint(g,g.remainingPoints[#g.remainingPoints]) then
        checks=checks+1
        if checks>t.tripPickupLimit then return end
        if (not visit or id<visit.questId) and leg(g,site)+leg(site,g)<=t.tacticalDetourSeconds then visit=g end
      end
    end
    if not visit then return end
    local old=direct(visit,item)+direct(item,site)
    gain=old-leg(visit,site)-extra
    if old==math.huge or gain<t.carryMinGainSeconds then return end
  else
    local q=item.quest
    local id=q.downstream_ids and q.downstream_ids[1]
    local nextQuest=ctx.quests[id]
    if not nextQuest or #q.downstream_ids~=1 or not q.prev_quest_id
        or not (s.completedQuests or {})[q.prev_quest_id]
        or nextQuest.giver_npc_id~=q.turnin_npc_id or nextQuest.giver_x~=site.x or nextQuest.giver_y~=site.y
        or (nextQuest.giver_zone_id or nextQuest.zone_id)~=site.zoneId
        or nextQuest.dungeon_id or nextQuest.is_group or nextQuest.class_id or nextQuest.class_ids
        or not nextQuest.turnin_x or not nextQuest.turnin_y or not nextQuest.turnin_zone_id
        or nextQuest.turnin_zone_id==site.zoneId or nextQuest.turnin_zone_id==pos.zoneId then return end
    local endAt={zoneId=nextQuest.turnin_zone_id,x=nextQuest.turnin_x,y=nextQuest.turnin_y}
    for k,g in pairs(facts) do
      if g.zoneId==endAt.zoneId and schedule.offer(g) and g.xpValue>item.xpValue
          and hasCombatObjective(g.quest) and samePoint(g,g.remainingPoints[#g.remainingPoints])
          and capacity(g) and not blocked(g) then
        checks=checks+1
        if checks>t.tripPickupLimit then return end
        if (not visit or k<visit.questId) and leg(g,endAt)<=t.tacticalDetourSeconds then visit=g end
      end
    end
    if not visit or not getEligibility().ForecastPickupCheck(s,ctx.data,t,p.level,item.questId)(id) then return end
    -- The path from the letter to the follow-up reward is common.
    local old=direct(item,site)+direct(endAt,lead)+direct(lead,visit)
    local joint=leg(item,lead)+leg(lead,visit)+leg(visit,site)+leg(endAt,visit)
    gain=old-joint
    if old==math.huge or gain<t.outingFieldMinSavingsSeconds then return end
  end
  return schedule.book(ctx,item,site,visit,leaving and "reply" or "onward",gain,p.level+1)
end

-- A drop site can be visited during one trip and its reward paid
-- on a later one. Count neither the future rewards nor kill XP toward
-- leveling now. Require a real source of the return visit.
function schedule.collection(ctx,lead,item,leg,direct,offset)
  local s,t=ctx.snapshot,ctx.tuning
  local p,q=s.player,item.quest
  local site,last=item.remainingPoints[1],item.remainingPoints[2]
  if not schedule.contained(lead) or not q.is_leaf or not samePoint(last,item)
      or not samePoint(p,item) or not site.zoneId or site.zoneId==p.zoneId
      or #(q.objectives or {})~=1 or q.objectives[1].kind~="collect"
      or q.objectives[1].source_quest_id or not q.objectives[1].x or not q.objectives[1].y
      or not lead.quest.turnin_npc_id then return end
  local old=direct(item,site)+direct(site,last)
  if old==math.huge or old<t.carryMinLegSeconds then return end
  local back=schedule.forecast(ctx,last,lead,nil,leg)
  if not back then return end
  local field=schedule.forecast(ctx,site,nil,ctx.outingFrontier.blocked,leg)
  if not field or field.level>=back.level or back.level>q.max_useful_level
      or getEligibility().DecayXp(q.xp,q.level,back.level)~=item.xpValue then return end
  local gain=old-field.cost-back.cost-offset
  if gain<t.carryMinGainSeconds then return end
  return {visit=field.id,visitLevel=field.level,back=back.id,backLevel=back.level,
    source=lead.questId,saving=math.floor(gain),old=old,tail=back.cost}
end

-- The destination needs independent work. A trip across continents
-- needs a local reward, an exit and a future pickup there. A message
-- at the player's feet can instead ride an already busy hub visit.
function schedule.message(ctx,lead,item,facts,leg,direct,offset)
  local s,t=ctx.snapshot,ctx.tuning
  local p,q=s.player,item.quest
  local site=simpleMessage(item,2)
  if not site or site.zoneId==p.zoneId or site.zoneId==lead.zoneId then return end
  local land=ctx.data.zones and ctx.data.zones.zone_continents
  if not land or not land[p.zoneId] or not land[site.zoneId] or land[p.zoneId]~=land[lead.zoneId] then return end
  local far=land[p.zoneId]~=land[site.zoneId]
  if far then
    if not q.is_leaf or not lead.logEntry or not simpleMessage(lead,1)
        or lead.kind~="Interact" or lead.travelMethod~="flight" then return end
  elseif lead.kind~="Accept" or not samePoint(item,p) or item.bridgeValue<=0
      or not schedule.contained(lead) or not simpleMessage(lead,2) then return end
  local jobs={}
  for _,g in pairs(facts) do
    if g.zoneId==site.zoneId and schedule.offer(g) then
      jobs[#jobs+1]=g
    end
  end
  if #jobs<2 then return end
  table.sort(jobs,function(a,b)
    if a.travel~=b.travel then return a.travel<b.travel end
    return a.questId<b.questId
  end)
  local field,exit,cost
  for i=1,math.min(#jobs,t.tripPickupLimit) do
    local g=jobs[i]
    local out=simpleMessage(g,2)
    if out and out.zoneId~=site.zoneId and out.zoneId~=p.zoneId then
      local price=leg(site,g)+leg(g,site)
      if price<math.huge and (not exit or price<cost) then exit,cost=g,price end
    elseif not field and g.xpValue>=item.xpValue and (not far or schedule.contained(g)) then field=g end
  end
  if not exit or not field or cost>t.carryPickupSeconds then return end
  local visit,level
  if far then
    local nextOffer=schedule.forecast(ctx,exit,nil,ctx.outingExcluded,leg)
    if not nextOffer or nextOffer.cost>t.protectedPickupDetourSeconds
        or nextOffer.level>q.max_useful_level or not samePoint(nextOffer,exit) then return end
    visit,level=nextOffer.id,nextOffer.level
  else
    visit,level=exit.questId,p.level
  end
  if getEligibility().DecayXp(q.xp,q.level,level)~=item.xpValue then return end
  -- Charge the original lead in both orders, plus a closed insertion
  -- from the onward giver. Give an immediate detour the cheaper hearth.
  local before=direct(item,site)+direct(site,lead)
  local gain=before-leg(item,lead)-cost-offset
  if before==math.huge or gain<(far and t.carryMinGainSeconds or t.outingFieldMinSavingsSeconds) then return end
  return {visit=visit,visitLevel=level,field=field.questId,exit=exit.questId,
    saving=math.floor(gain),old=before,tail=cost}
end

function schedule.stock(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if slots<=t.tripFreeSlots+t.questLogTightSlots or not carryJob(lead)
      or not s.questLog or #s.questLog>1 or not s.player.xp or not s.player.xpMax
      or lead.travelMethod=="hearth" or (lead.kind~="Accept" and lead.kind~="Interact")
      or (lead.kind=="Accept" and #s.questLog>0)
      or (ctx.tripSchedule and #ctx.tripSchedule or 0)>=t.tripReservedSlots then return end
  local offers={}
  for _,g in pairs(facts) do
    if g~=lead and g.zoneId==pos.zoneId and g.travelMethod=="ground" and g.travel and g.travel<=t.carryPickupSeconds
        and g.quest.giver_kind=="npc" and schedule.offer(g) and #g.remainingPoints==2
        and g.remainingPoints[1].zoneId~=pos.zoneId and capacity(g) and not blocked(g)
        and g.quest.max_useful_level and g.quest.max_useful_level>s.player.level
        and g.xpValue+s.player.xp<s.player.xpMax then
      offers[#offers+1]=g
    end
  end
  if #offers==0 then return end
  table.sort(offers,function(a,b)
    if a.travel~=b.travel then return a.travel<b.travel end
    return a.questId<b.questId
  end)
  local leg,direct=carryPrice(ctx,{},true)
  local best,h
  for i=1,math.min(#offers,t.tripPickupLimit) do
    local g=offers[i]
    local offset=math.max(0,g.travel+leg(g,lead)-direct(pos,lead))
    if offset<=t.carryPickupSeconds then
      local plan
      if lead.zoneId==pos.zoneId then
        plan=schedule.collection(ctx,lead,g,leg,direct,offset)
      else
        plan=schedule.message(ctx,lead,g,facts,leg,direct,offset)
      end
      if plan and (not h or plan.saving>h.saving) then best,h=g,plan end
    end
  end
  if not best then return end
  local target=best.remainingPoints[1]
  h.questId,h.level,h.started=best.questId,s.player.level,s.timeSeconds
  h.zoneId,h.x,h.y=target.zoneId,target.x,target.y
  h.expiry=math.min(s.player.level+t.tripScheduleLevels,best.quest.max_useful_level)
  ctx.tripSchedule=ctx.tripSchedule or {}
  table.insert(ctx.tripSchedule,h)
  best.finishCamp,best.outingKind,best.outingWitness=true,"stock",h.visit
  best.circuitQuestId,best.circuitSaving=h.visit,h.saving
  return best
end

-- A short job that starts and ends at the exit's recipient can wait
-- until the return. Compare both orders through that same final stop.
-- Price the outbound job, the held delivery, the field work, the exit
-- and the local job in full. Shared legs and service costs cancel.
function schedule.circuit(ctx,h,item,lead,facts,pos,capacity,blocked)
  local t,s=ctx.tuning,ctx.snapshot
  if not h.exit or h.visit==h.exit or s.player.level<h.visitLevel or #s.questLog>0
      or not schedule.contained(lead) or lead.bridgeValue>0
      or not samePoint(lead,lead.remainingPoints[#lead.remainingPoints]) then return end
  local field,exit,visit=facts[h.field],facts[h.exit],facts[h.visit]
  if not schedule.contained(field) or not schedule.offer(exit) or not schedule.offer(visit)
      or not simpleMessage(exit,2) or not samePoint(exit.remainingPoints[1],lead)
      or not samePoint(visit,exit) then return end
  local land=ctx.data.zones and ctx.data.zones.zone_continents
  if not land or not land[pos.zoneId] or not land[item.zoneId]
      or land[pos.zoneId]==land[item.zoneId] or land[pos.zoneId]~=land[lead.zoneId] then return end
  local leg,direct=carryPrice(ctx,{},true)
  local function through(g)
    local at,total=g,0
    for _,pt in ipairs(g.remainingPoints) do
      total=total+leg(at,pt)
      at=pt
    end
    return total,at
  end
  local effort,last=through(field)
  local shared=through(lead)+leg(item,field)+effort+leg(last,exit)+through(exit)
  if shared==math.huge then return end
  local best,gain,checked=nil,nil,0
  for _,g in pairs(facts) do
    if g.zoneId~=item.zoneId and land[g.zoneId]==land[item.zoneId]
        and schedule.contained(g) and g.xpValue>=item.xpValue and capacity(g) and not blocked(g) then
      checked=checked+1
      if checked>t.tripPickupLimit then return end
      local work,tail=through(g)
      local middle=work+leg(tail,item)+shared
      local before=direct(pos,lead)+direct(lead,g)+middle
      local after=leg(pos,g)+middle
      local save=before-after
      if before<math.huge and save>=t.outingFieldMinSavingsSeconds
          and (not best or save>gain or save==gain and g.questId<best.questId) then
        best,gain=g,save
      end
    end
  end
  if best then
    best.finishCamp,best.outingKind,best.outingWitness=true,"tripStop",item.questId
    best.circuitSaving,best.circuitQuestId=math.floor(gain),item.questId
    return best
  end
end

-- A finished objective can leave a small reward behind. Only do so
-- on confirmed progress, with an outstanding field job returning to
-- a giver for the inbound trip. Check both cashing in right now and
-- coming straight back after the field job against that shared route.
function schedule.reward(ctx,build,previous)
  local s,t=ctx.snapshot,ctx.tuning
  local step=previous.currentStep
  if not step or step.stepKind=="TurnIn" or step.stepKind=="Accept" or ctx.hasClassShortcuts
      or not s.hearthWasRead or not s.timeSeconds or s.questLogStatus~="trusted"
      or build.freeLogSlots<=t.tripFreeSlots+t.questLogTightSlots then return end
  local p,facts=s.player,build.facts
  local f=facts[step.questId]
  if not carryJob(f) or not f.logEntry or f.kind~="TurnIn" or f.zoneId~=p.zoneId
      or f.travelMethod~="ground" or f.travel<=t.tacticalDetourSeconds
      or f.xpValue>(t.trivialXpCap or 100) or not p.xp or not p.xpMax
      or p.xp+f.xpValue>=p.xpMax or not p.x or not p.y or f.quest.is_group
      or getEligibility().DecayXp(f.quest.xp,f.quest.level,p.level+1)~=f.xpValue then return end
  local leg,direct=carryPrice(ctx,{},true)
  local best,jobs=nil,0
  for _,entry in ipairs(s.questLog) do
    local g=facts[entry.questId]
    if carryJob(g) and g.isField and g.zoneId~=p.zoneId and g.xpValue>f.xpValue
        and #g.remainingPoints>0 and g.remainingPoints[#g.remainingPoints].zoneId==g.zoneId then
      local hub=g.remainingPoints[#g.remainingPoints]
      local now=direct(p,f)+direct(f,g)
      local out=leg(p,g)
      if now<math.huge and now-out>t.tacticalDetourSeconds then
        for _,a in pairs(facts) do
          if a.zoneId==g.zoneId and schedule.offer(a) and a.xpValue>f.xpValue then
            local site=simpleMessage(a,2)
            if site and site.zoneId==f.zoneId then
              jobs=jobs+1
              if jobs>t.tripPickupLimit then return end
              local join=leg(site,f)+leg(f,site)
              local split=direct(hub,f)+direct(f,a)
              local gain=split-leg(hub,a)-join
              if join<=t.protectedPickupDetourSeconds and now-out-join>t.tacticalDetourSeconds
                  and split<math.huge and gain>=t.carryMinGainSeconds
                  and (not best or gain>best.saving or gain==best.saving and a.questId<best.visit) then
                best={questId=f.questId,visit=a.questId,level=p.level,visitLevel=p.level,
                  expiry=p.level+1,started=s.timeSeconds,reward=true,saving=gain,
                  zoneId=f.zoneId,x=f.x,y=f.y}
              end
            end
          end
        end
      end
    end
  end
  if best then
    best.saving=math.floor(best.saving)
    ctx.tripSchedule,ctx.parked={best},{f}
    schedule.park(ctx,build,f)
  end
end

-- Price two complete visits to a field hub against arriving with the
-- inbound delivery. The return to the recipient fixes the same endpoint.
-- Only count a chain that can really open local field work there.
function schedule.inbound(lead,facts,pos,ctx,capacity,blocked)
  local s,t=ctx.snapshot,ctx.tuning
  if not s.questLog or #s.questLog>0 or lead.zoneId==pos.zoneId or lead.travelMethod~="ground"
      or not schedule.contained(lead) or not lead.quest.is_leaf
      or lead.travel<t.carryMinLegSeconds or #lead.remainingPoints<2
      or not samePoint(lead,lead.remainingPoints[#lead.remainingPoints]) then return end
  local leg,direct=carryPrice(ctx,{},true)
  local best,gain,checks=nil,nil,0
  for _,f in pairs(facts) do
    if f.travelMethod=="boat" and f.travel<lead.travel and (f.bridgeValue or 0)>lead.xpValue
        and schedule.offer(f) and capacity(f) and not blocked(f) then
      local site=simpleMessage(f,2)
      if site and site.zoneId==lead.zoneId then
        checks=checks+1
        if checks>t.tripPickupLimit then return end
        local join=leg(site,lead)+leg(lead,site)
        local split=direct(pos,lead)+direct(lead,f)+direct(f,site)
        local saving=split-leg(pos,f)-leg(f,site)-join
        if split<math.huge and join<=t.tacticalDetourSeconds and saving>=t.carryMinGainSeconds then
          for _,id in ipairs(f.quest.downstream_ids or {}) do
            local q=ctx.quests[id]
            if q and q.giver_kind=="npc" and (q.giver_zone_id or q.zone_id)==site.zoneId
                and q.giver_x==site.x and q.giver_y==site.y and not q.is_group and not q.dungeon_id
                and not q.exclusive_group_id and q.xp_known and q.level
                and q.level<=s.player.level+getEligibility().CombatWindowFor(s.player.level,false,t)
                and getEligibility().CanPickUpAfter(s,ctx.data,t,f.questId,id)
                and (not best or saving>gain or saving==gain and f.questId<best.questId) then
              best,gain=f,saving
            end
          end
        end
      end
    end
  end
  if best then
    best.finishCamp,best.outingKind,best.outingWitness=true,"tripStop",lead.questId
    best.circuitQuestId,best.circuitSaving=lead.questId,math.floor(gain)
    return best
  end
end

-- A regional reservation always charges the log. Keep its witness
-- separate from the next executable action and never renew its clock.
function schedule.reserve(ctx,build,f,h)
  ctx.tripSchedule,ctx.parked=ctx.tripSchedule or {},ctx.parked or {}
  table.insert(ctx.tripSchedule,h)
  table.insert(ctx.parked,f)
  schedule.park(ctx,build,f)
end

-- A collection on this side of the border ends at a departure hub.
-- Charge a later insertion at a separately unlocked field giver, plus
-- both directions between the collection reward and the exit.
function schedule.border(ctx,build,item,leg,direct)
  local t,s=ctx.tuning,ctx.snapshot
  local best,saving,checks=nil,nil,0
  for _,id in ipairs(build.factIds) do
    local g=build.facts[id]
    if g.zoneId==s.player.zoneId and g.quest.giver_kind=="object" and schedule.contained(g)
        and g.quest.is_leaf and g.xpValue>item.xpValue and g.travel<item.travel
        and #g.remainingPoints==2 and g.quest.objectives and g.quest.objectives[1] and g.quest.objectives[1].kind=="collect" then
      local endAt=g.remainingPoints[2]
      for _,other in ipairs(build.factIds) do
        local a=build.facts[other]
        if a.zoneId==g.zoneId and (a.bridgeValue or 0)>0 and schedule.offer(a) then
          local site=simpleMessage(a,2)
          if site and site.zoneId~=g.zoneId and site.zoneId~=item.zoneId then
            checks=checks+1
            if checks>t.tripPickupLimit then return end
            local near=leg(endAt,a)+leg(a,endAt)
            if near<=t.tacticalDetourSeconds then
              local nextJob=schedule.forecast(ctx,item,nil,ctx.outingFrontier.blocked,leg)
              if not nextJob or nextJob.cost>t.protectedPickupDetourSeconds
                  or nextJob.level>item.quest.max_useful_level
                  or getEligibility().DecayXp(item.quest.xp,item.quest.level,nextJob.level)~=item.xpValue then return end
              local split=direct(s.player,item)+direct(item,g)
              local gain=split-leg(s.player,g)-nextJob.cost-near
              if split<math.huge and gain>=t.carryMinGainSeconds and (not best or gain>saving) then
                best={visit=nextJob.id,visitLevel=nextJob.level,expiry=nextJob.level,
                  region="border",localJob=id,onward=other,saving=math.floor(gain)}
                saving=gain
              end
            end
          end
        end
      end
    end
  end
  return best
end

-- A ready reward and a new message can share one recipient. Instead
-- of crossing twice for the other message, attach it to nearby field
-- work in its destination. Require a separate onward trip at the hub.
function schedule.rewards(ctx,build,item,ready,leg,direct)
  local t,s=ctx.tuning,ctx.snapshot
  if not carryJob(ready) or ready.kind~="TurnIn" or ready.zoneId==item.zoneId
      or ready.zoneId==s.player.zoneId or ready.travel<=t.tacticalDetourSeconds
      or ready.travelMethod~="ground" or s.player.xp+ready.xpValue>=s.player.xpMax then return end
  local field,link,join,offset
  local checks=0
  for _,id in ipairs(build.factIds) do
    local g=build.facts[id]
    if g.zoneId==item.zoneId and schedule.contained(g) and #g.remainingPoints>=2
        and samePoint(g,g.remainingPoints[#g.remainingPoints]) then
      checks=checks+1
      if checks>t.tripPickupLimit then return end
      local cost=leg(g,item)+leg(item,g)
      if cost<=t.protectedPickupDetourSeconds and (not field or cost<join) then field,join=g,cost end
    elseif g.zoneId==ready.zoneId and schedule.offer(g) then
      local endAt=simpleMessage(g,2)
      if endAt and endAt.zoneId==ready.zoneId then
        checks=checks+1
        if checks>t.tripPickupLimit then return end
        local cost=leg(endAt,ready)
        if cost<=t.protectedPickupDetourSeconds and (not link or cost<offset) then link,offset=g,cost end
      end
    end
  end
  if not field or not link or s.player.xp+item.xpValue+ready.xpValue+link.xpValue+field.xpValue>=s.player.xpMax then return end
  local split=direct(s.player,item)+direct(item,link)
  local gain=split-leg(s.player,link)-join
  if split==math.huge or gain<t.outingFieldMinSavingsSeconds then return end
  for _,id in ipairs(build.factIds) do
    local a=build.facts[id]
    if a.zoneId==link.zoneId and schedule.offer(a) and a.quest.is_leaf then
      local site=simpleMessage(a,2)
      if site and site.zoneId~=a.zoneId and site.zoneId~=item.zoneId
          and leg(link,a)<=t.tacticalDetourSeconds then
        return {region="rewardHub",visit=field.questId,visitLevel=s.player.level,expiry=s.player.level,
          localJob=link.questId,ready=ready.questId,onward=id,saving=math.floor(gain)}
      end
    end
  end
end

-- Compare visiting the port twice with taking the other outbound jobs
-- first. The unchanged field loop and port crossing cancel. Both
-- paths end at the same home recipient, including the return journey.
function schedule.port(ctx,build,item,leg,direct)
  local p,t=ctx.snapshot.player,ctx.tuning
  if item.travelMethod~="portal" or item.bridgeValue<=0
      or (ctx.tripSchedule and #ctx.tripSchedule or 0)+2>t.tripReservedSlots then return end
  local field,out,round
  for _,id in ipairs(build.factIds) do
    local g=build.facts[id]
    if g.zoneId==item.zoneId and g.quest.giver_kind=="object" and schedule.contained(g)
        and g.quest.is_leaf and #g.remainingPoints==2 and g.quest.objectives and g.quest.objectives[1] and g.quest.objectives[1].kind=="collect"
        and g.xpValue>item.xpValue then
      field=field or g
    elseif g.zoneId==p.zoneId and g.travel<=t.carryPickupSeconds
        and schedule.offer(g) and g.xpValue>item.xpValue then
      local pts=g.remainingPoints
      local site=simpleMessage(g,2)
      if site and site.zoneId~=item.zoneId and site.zoneId~=g.zoneId then
        if not out or g.travel<out.travel then out=g end
      elseif #pts==3 and samePoint(g,pts[3]) and g.quest.objectives and g.quest.objectives[1] and g.quest.objectives[1].kind=="collect"
          and g.quest.objectives[2] and g.quest.objectives[2].kind=="collect"
          and (pts[1].zoneId==item.zoneId)~=(pts[2].zoneId==item.zoneId) then
        round=round or g
      end
    end
  end
  if not field or not out or not round or p.xp+out.xpValue+field.xpValue+item.xpValue>=p.xpMax then return end
  local hub=field.remainingPoints[2]
  local letter,home,exit,dest
  local checks=0
  for _,id in ipairs(build.factIds) do
    local g=build.facts[id]
    if g.zoneId==item.zoneId and schedule.offer(g) then
      local site=simpleMessage(g,2)
      if site and site.zoneId~=item.zoneId then
        checks=checks+1
        if checks>t.tripPickupLimit then return end
        if site.zoneId==p.zoneId and samePoint(g,hub) and g.bridgeValue>0 then
          letter,home=g,site
        elseif site.zoneId~=p.zoneId and leg(hub,g)<=t.protectedPickupDetourSeconds then
          exit,dest=g,site
        end
      end
    end
  end
  if not letter or not exit or leg(hub,item)>t.tacticalDetourSeconds then return end
  local pts=round.remainingPoints
  local back=pts[1].zoneId==item.zoneId and pts[2] or pts[1]
  local split=direct(p,item)+direct(item,exit)+direct(dest,out)+direct(hub,home)
    +direct(home,back)+direct(back,round)
  local merged=leg(p,out)+leg(hub,item)+leg(item,exit)+leg(dest,back)
    +leg(back,home)+leg(home,round)
  if split<math.huge and split-merged>=t.carryMinGainSeconds then
    return {region="port",visit=field.questId,visitLevel=p.level,expiry=p.level,
      outbound=out.questId,round=round.questId,letter=letter.questId,onward=exit.questId,
      saving=math.floor(split-merged)}
  end
end

-- After the port reward, the home collection has one field stop left.
-- Carry it and the letter until the onward delivery. Recheck both
-- against the live log on every plan. The original deadline stands.
function schedule.homeward(ctx,build,h,valid)
  local facts,t=build.facts,ctx.tuning
  local round,letter=facts[h.round],facts[h.letter]
  if not carryJob(round) or not round.logEntry or round.kind~="Collect"
      or #round.remainingPoints~=1 or not carryJob(letter)
      or (ctx.tripSchedule and #ctx.tripSchedule or 0)+2>t.tripReservedSlots then return end
  local function hold(g)
    return {region="homeward",questId=g.questId,visit=h.onward,visitLevel=h.level,
      started=h.started,level=h.level,expiry=h.expiry,saving=h.saving,
      zoneId=g.zoneId,x=g.x,y=g.y,round=h.round,letter=h.letter,onward=h.onward}
  end
  local back=hold(round)
  if not valid(back,round) then return end
  if schedule.offer(letter) and letter.travel<=t.protectedPickupDetourSeconds then
    back.localJob=h.letter
    schedule.reserve(ctx,build,round,back)
  elseif letter.logEntry and letter.kind=="Interact" then
    local note=hold(letter)
    if not valid(note,letter) then return end
    schedule.reserve(ctx,build,round,back)
    schedule.reserve(ctx,build,letter,note)
  end
end

function schedule.startRegion(ctx,build,previous)
  local s,t=ctx.snapshot,ctx.tuning
  local step=previous.currentStep
  if not step or step.stepKind~="Accept" or ctx.carryTrip or ctx.hasClassShortcuts
      or not s.questLog or s.questLogStatus~="trusted" or not s.hearthWasRead or not s.timeSeconds
      or not s.player.x or not s.player.y or not s.player.xp or not s.player.xpMax
      or build.freeLogSlots<=t.tripFreeSlots+t.questLogTightSlots
      or (ctx.tripSchedule and #ctx.tripSchedule or 0)>=t.tripReservedSlots then return end
  local item=build.facts[step.questId]
  local log=ctx.activeLog or s.questLog
  for _,stored in ipairs(ctx.tripSchedule or {}) do if stored.region then return end end
  if not carryJob(item) or item.quest.is_group or item.quest.class_ids or not item.logEntry or item.kind~="Interact" or not simpleMessage(item,1)
      or item.zoneId==s.player.zoneId or item.travel<t.outingFieldMinSavingsSeconds
      or not item.quest.max_useful_level or s.player.xp+item.xpValue>=s.player.xpMax then return end
  local leg,direct=carryPrice(ctx,{},true)
  local h
  if not item.quest.is_leaf and #log==1 then
    h=schedule.port(ctx,build,item,leg,direct)
  elseif item.quest.is_leaf and item.travelMethod=="ground" then
    if #log==1 then
      h=schedule.border(ctx,build,item,leg,direct)
    elseif #log==2 then
      local other=log[1].questId==item.questId and log[2] or log[1]
      h=schedule.rewards(ctx,build,item,build.facts[other.questId],leg,direct)
    end
  end
  if h then
    h.started,h.level,h.questId=s.timeSeconds,s.player.level,item.questId
    h.zoneId,h.x,h.y=item.zoneId,item.x,item.y
    schedule.reserve(ctx,build,item,h)
  end
end

-- An offer need not become a log entry to be scheduled. A lone job
-- can wait when the reward is itself next level's field hub. Require
-- enough other available rewards to fund the level, with no assumed
-- bridge, mob, rested or partner XP.
function schedule.camp(ctx,b,previous)
  local s,t=ctx.snapshot,ctx.tuning
  local p=s.player
  local last=previous and previous.pendingCamp
  if ctx.hasClassShortcuts or not s.questLog or (#s.questLog>0 and not last) or not s.timeSeconds
      or not s.hearthWasRead or s.questLogStatus~="trusted" or not p.x or not p.y
      or not p.xp or not p.xpMax or b.freeLogSlots<=t.questLogTightSlots+t.tripFreeSlots then return end
  if last and (last.level~=p.level or not last.started or s.timeSeconds<last.started
      or s.timeSeconds-last.started>=t.tripScheduleSeconds) then return end
  -- Count only usable offers. Other regions may have exploration
  -- jobs of their own, but already support a whole visit today.
  local counts={}
  for _,id in ipairs(b.factIds) do
    local g=b.facts[id]
    if schedule.offer(g,s.hearthAvailable) then counts[g.zoneId]=(counts[g.zoneId] or 0)+1 end
  end
  local offer
  for _,id in ipairs(b.factIds) do
    local g=b.facts[id]
    local q=g.quest
    if counts[g.zoneId]==1 and (not last or id==last.questId) and g.zoneId~=p.zoneId
        and q.is_leaf and q.max_useful_level and q.max_useful_level>p.level
        and q.xp and q.level and #(q.objectives or {})==1 and q.objectives[1].kind=="explore"
        and schedule.contained(g,last and s.hearthAvailable) and #g.remainingPoints==2
        and g.travel>t.tacticalDetourSeconds
        and (last or (g.travelMethod=="ground" or g.travelMethod=="flight")
          and g.travel>=t.outingRegionMinSavingsSeconds)
        and getEligibility().DecayXp(q.xp,q.level,p.level+1)==g.xpValue then
      if offer then return end
      offer=g
    end
  end
  if not offer then return end
  local xp,need=0,p.xpMax-p.xp
  if need<=offer.xpValue then return end
  local other
  for _,id in ipairs(b.factIds) do
    local g=b.facts[id]
    if g.logEntry and carryJob(g) and g.zoneId~=offer.zoneId then xp=xp+g.xpValue end
    if g~=offer and schedule.offer(g,s.hearthAvailable) then
      xp=xp+g.xpValue
      if schedule.contained(g) and (last or g.zoneId~=p.zoneId and g.travelMethod=="flight")
          and (not other or g.travel<other.travel) then other=g end
    end
  end
  if xp<need or not other then return end
  local leg,direct=carryPrice(ctx,{},true)
  local hub=offer.remainingPoints[2]
  local nextJob=schedule.forecast(ctx,hub,nil,ctx.outingFrontier.blocked,leg)
  if not nextJob or nextJob.level~=p.level+1 or nextJob.cost>t.protectedPickupDetourSeconds
      or (last and last.visit~=nextJob.id) then return end
  -- Both orders include the work from giver to reward. Compare a
  -- separate visit now with inserting the pickup from the future hub.
  local separate=direct(p,offer)+direct(hub,other)
  local joined=leg(p,other)+leg(hub,offer)+nextJob.cost
  if separate==math.huge or separate-joined<t.outingRegionMinSavingsSeconds then return end
  ctx.pendingCamp={questId=offer.questId,visit=nextJob.id,visitLevel=nextJob.level,
    level=p.level,started=last and last.started or s.timeSeconds,
    saving=math.floor(separate-joined)}
  schedule.park(ctx,b,offer)
end

-- A field loop crosses a border and returns to its pickup camp.
-- Collect a second job on the approach if it can be performed on
-- the first leg of that loop. Both alternatives finish at its giver.
function schedule.fieldLoop(lead,facts,pos,ctx,capacity,blocked)
  local t,p=ctx.tuning,ctx.snapshot.player
  local path=lead.remainingPoints
  local threshold=ctx.combatBids and t.outingFieldMinSavingsSeconds or t.outingRegionMinSavingsSeconds
  if lead.zoneId==pos.zoneId or not lead.quest.is_leaf or #path~=3
      or path[1].zoneId~=lead.zoneId or path[2].zoneId==lead.zoneId
      or not samePoint(path[3],lead) or lead.travel<threshold then return end
  local leg,direct=carryPrice(ctx,{},true)
  local tail,checks=nil,0
  for _,g in pairs(facts) do
    if g.zoneId==lead.zoneId and g.quest.is_leaf and schedule.offer(g) and capacity(g) and not blocked(g)
        and #g.remainingPoints==2 and g.remainingPoints[1].zoneId==path[2].zoneId
        and samePoint(g,g.remainingPoints[2]) then
      checks=checks+1
      if checks>t.tripPickupLimit then return end
      if leg(lead,g)<=t.tacticalDetourSeconds and (not tail or g.questId<tail.questId) then tail=g end
    end
  end
  local item,plan
  for _,g in pairs(facts) do
    -- Picking up at the current giver needs no additional journey
    -- or second quest at the remote camp to pay for the pickup.
    local atGiver=ctx.combatBids and g.zoneId==pos.zoneId and samePoint(pos,g)
    if g.zoneId~=lead.zoneId and (atGiver or tail and g.zoneId~=pos.zoneId
        and lead.travel>=t.outingRegionMinSavingsSeconds) and schedule.offer(g)
        and capacity(g) and not blocked(g) and #g.remainingPoints==2 and samePoint(g,g.remainingPoints[2])
        and g.remainingPoints[1].zoneId==lead.zoneId and #(g.quest.objectives or {})==1
        and g.quest.objectives[1].kind=="collect" and not g.quest.objectives[1].source_quest_id
        and p.xp+lead.xpValue+(tail and tail.xpValue or 0)+g.xpValue<p.xpMax then
      checks=checks+1
      if checks>t.tripPickupLimit then return end
      local site=g.remainingPoints[1]
      local extra=leg(path[1],site)+leg(site,path[1])
      local before=direct(pos,lead)+direct(g,site)+direct(site,g)
      local after=leg(pos,g)+leg(g,lead)+extra
      local gain=before<math.huge and math.floor(before-after)
      if gain and extra<=t.carryPickupSeconds and gain>=t.outingFieldMinSavingsSeconds
          and (not plan or gain>plan.saving or gain==plan.saving and g.questId<item.questId) then
        item=g
        plan={region="field",visit=lead.questId,tailJob=tail and tail.questId,atGiver=atGiver,saving=gain}
      end
    end
  end
  return item,plan
end

-- A forecast letter must start at the reward and finish at its
-- only talk objective. Recheck prerequisites against the actual log.
function schedule.followup(ctx,source,reward,zone)
  local ids=source.quest.downstream_ids
  local id=ids and #ids==1 and ids[1]
  local q=ctx.quests[id]
  local o=q and #(q.objectives or {})==1 and q.objectives[1]
  local p=ctx.snapshot.player
  if not o or o.kind~="talk" or o.source_quest_id or q.giver_kind~="npc"
      or q.giver_zone_id~=reward.zoneId or q.giver_x~=reward.x or q.giver_y~=reward.y
      or q.turnin_zone_id~=zone or not q.turnin_x or not q.turnin_y or not q.turnin_npc_id
      or (o.zone_id or q.zone_id)~=zone or o.x~=q.turnin_x or o.y~=q.turnin_y
      or q.is_group or q.dungeon_id or q.exclusive_group_id or q.class_id or q.class_ids
      or not q.xp_known or not q.xp or (ctx.snapshot.skippedStops or {})[id]
      or (q.quest_level or q.level or 1)>p.level+combatWindowFor(p.level,false,ctx.tuning)
      or not getEligibility().CanPickUpAfter(ctx.snapshot,ctx.data,ctx.tuning,source.questId,id) then return end
  return q
end

-- Take an outbound letter on a cheap pass before a round trip.
-- Another job from the town leads away from the recipient. Price
-- the return to town that the letter would otherwise require.
function schedule.letter(lead,facts,pos,ctx,capacity,blocked)
  local t,s=ctx.tuning,ctx.snapshot
  if pos.zoneId~=lead.zoneId or lead.travel>t.tacticalDetourSeconds or lead.bridgeValue<=0 then return end
  local dest=simpleMessage(lead,2)
  if not dest or dest.zoneId==pos.zoneId then return end
  local checks,letters=0,{}
  for _,g in pairs(facts) do
    if g~=lead and not g.quest.is_leaf and g.zoneId==pos.zoneId and g.travel and g.travel<=t.tacticalDetourSeconds
        and schedule.offer(g) and not blocked(g) and capacity(g) then
      local site=simpleMessage(g,2)
      if site and site.zoneId~=dest.zoneId and site.zoneId~=pos.zoneId then
        letters[#letters+1]=g
        if #letters>t.tripPickupLimit then return end
      end
    end
  end
  if #letters~=2 or not schedule.followup(ctx,lead,dest,pos.zoneId) then return end
  local item,side=letters[1],letters[2]
  if item.xpValue<side.xpValue then item,side=side,item end
  local site=item.remainingPoints[1]
  if item.xpValue==side.xpValue or site.zoneId==side.remainingPoints[1].zoneId then return end
  local leg,direct=carryPrice(ctx,{},true)
  local extra=leg(pos,item)+leg(item,lead)-lead.travel
  if extra>t.protectedPickupDetourSeconds then return end
  local field,gain
  for _,g in pairs(facts) do
    if g.zoneId==site.zoneId and schedule.contained(g) and #g.remainingPoints>=2
        and samePoint(g,g.remainingPoints[#g.remainingPoints]) and not blocked(g) and capacity(g)
        and g.xpValue>item.xpValue and s.player.xp+g.xpValue+item.xpValue+lead.xpValue<s.player.xpMax then
      checks=checks+1
      if checks>t.tripPickupLimit then return end
      local split=direct(g,item)+direct(item,site)
      local saving=split<math.huge and math.floor(split-leg(g,site)-extra)
      if saving and saving>=t.outingFieldMinSavingsSeconds
          and (not gain or saving>gain or saving==gain and g.questId<field.questId) then
        field,gain=g,saving
      end
    end
  end
  if field then
    return item,{region="letter",visit=field.questId,side=side.questId,first=lead.questId,saving=gain}
  end
end

-- When the last useful pickup survives as a horizon member, a remote
-- field job can outrank it and send us back after just one objective.
-- Price the pickup on departure against a round trip from its recipient.
-- Require an independent field visit at that exact NPC.
function schedule.lastPickup(lead,item,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if ctx.hasClassShortcuts or ctx.tripSchedule or ctx.carryTrip or ctx.carried
      or not s.questLog or #s.questLog~=1 or s.questLogStatus~="trusted"
      or not s.hearthWasRead or not s.timeSeconds or not pos.x or not pos.y
      or not s.player.xp or not s.player.xpMax or not t.carryPickupSeconds
      or slots<=t.tripFreeSlots+t.questLogTightSlots or not carryJob(lead)
      or lead.kind~="Kill" or not lead.logEntry or lead.zoneId==pos.zoneId
      or lead.quest.is_group or lead.quest.class_ids or not lead.quest.is_leaf
      or not lead.remainingPoints or #lead.remainingPoints<2 or lead.travel<t.outingFieldMinSavingsSeconds
      or not schedule.contained(item) or item.zoneId~=pos.zoneId or item.travel>t.carryPickupSeconds
      or item.quest.max_useful_level~=s.player.level or item.bridgeValue<=0
      or not capacity(item) or blocked(item)
      or lead.xpValue+(lead.fieldXp or 0)+item.xpValue>=s.player.xpMax-s.player.xp then return end
  for _,pt in ipairs(lead.remainingPoints) do
    if pt.zoneId~=lead.zoneId or pt.dungeonId or not pt.x or not pt.y then return end
  end
  local site=simpleMessage(item,2)
  if not site then return end
  for _,g in pairs(facts) do
    if g~=item and samePoint(g,site) and g.quest.giver_npc_id==item.quest.turnin_npc_id
        and schedule.contained(g) and hasCombatObjective(g.quest) and not blocked(g) then
      local leg,direct=carryPrice(ctx,{},true)
      local base=direct(pos,lead)
      if base==math.huge then return end
      local extra=leg(pos,item)+leg(item,lead)-base
      local later=direct(site,item)+direct(item,site)
      if extra<=t.carryPickupSeconds and later<math.huge
          and later-extra>=t.protectedPickupDetourSeconds then
        item.finishCamp,item.outingKind=true,"mail"
        return circuitChoice(item,lead,later-extra)
      end
      return
    end
  end
end

-- A local message and a short collection can share a giver just
-- before an accepted field trip. Taking both now lets us approach
-- the collection directly when we return from the field reward.
function schedule.sameGiver(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  local log=s.questLog
  if not log or #log~=1 or ctx.tripSchedule or not s.player.xp or not s.player.xpMax
      or slots-2<=t.tripFreeSlots+t.questLogTightSlots
      or lead.zoneId~=pos.zoneId or lead.travelMethod~="ground" or lead.travel>t.protectedPickupDetourSeconds
      or not schedule.contained(lead) or not simpleMessage(lead,2) or not lead.quest.giver_npc_id then return end
  local away=facts[log[1].questId]
  if not carryJob(away) or not away.logEntry or not away.isField or away.zoneId==pos.zoneId
      or away.quest.is_group or away.quest.class_ids or blocked(away) or not away.remainingPoints then return end
  local last=away.remainingPoints[#away.remainingPoints]
  if not last or not last.x or not last.y or last.dungeonId or last.zoneId~=away.zoneId then return end
  local item
  for _,f in pairs(facts) do
    local q=f.quest
    if f~=lead and samePoint(f,lead) and q.giver_npc_id==lead.quest.giver_npc_id and q.is_leaf
        and q.giver_npc_id==q.turnin_npc_id and schedule.contained(f)
        and #f.remainingPoints==2 and samePoint(f.remainingPoints[2],lead)
        and #(q.objectives or {})==1 and q.objectives[1].kind=="collect"
        and not q.objectives[1].source_quest_id and capacity(f) and not blocked(f) then
      if item then return end
      item=f
    end
  end
  if not item or s.player.xp+lead.xpValue+item.xpValue+(item.fieldXp or 0)
      +away.xpValue+(away.fieldXp or 0)>=s.player.xpMax then return end
  local leg,direct=carryPrice(ctx,{},true)
  local site=item.remainingPoints[1]
  if leg(item,site)+leg(site,item)>t.carryPickupSeconds then return end
  local old=direct(last,item)+direct(item,site)
  local joint=leg(last,site)
  if old==math.huge or joint==math.huge or old-joint<t.tacticalDwellSeconds then return end
  item.finishCamp,item.outingKind,item.outingWitness=true,"sameGiver",lead.questId
  return circuitChoice(item,away,old-joint)
end

-- The last local job can disappear from the candidate cluster when
-- the next hub has several offers. Price the entire local loop now
-- and between two independent jobs at the destination. Both orders
-- include the outbound job and finish at the second giver.
function schedule.beforeFlight(lead,facts,pos,ctx,capacity,blocked)
  local s,t=ctx.snapshot,ctx.tuning
  if lead.travelMethod~="flight" or lead.zoneId==pos.zoneId or ctx.tripSchedule
      or not schedule.contained(lead) or #lead.remainingPoints~=2
      or lead.travel<t.outingFieldMinSavingsSeconds or lead.travel>=t.outingRegionMinSavingsSeconds then return end
  local item
  for _,f in pairs(facts) do
    if f.zoneId==pos.zoneId and f.travelMethod=="ground" and f.travel and f.travel<=t.carryPickupSeconds
        and f.quest.giver_kind=="npc" and f.bridgeValue==0
        and schedule.contained(f) and #f.remainingPoints==2 and capacity(f) and not blocked(f) then
      local o=f.quest.objectives and f.quest.objectives[1]
      if o and (o.kind=="kill" or o.kind=="collect") and not o.source_quest_id
          and o.x and o.y and (o.zone_id or f.quest.zone_id)==pos.zoneId
          and #(f.quest.objectives)==1 and f.remainingTravel and f.travel+f.remainingTravel<=lead.travel then
        if item then return end
        item=f
      end
    end
  end
  if not item then return end
  -- The first destination job can change on landing. Leave room
  -- for any one follow-up, including its known fights. This is a
  -- level boundary check only. No projected XP enters the live log.
  local function reward(f)
    local _,_,_,estimate=remainingObjectiveSeconds(f.quest,nil,t,1,nil,f.questId,s.player.level,true)
    return f.xpValue+math.max(f.fieldXp or 0,estimate or 0)
  end
  local room=s.player.xpMax-s.player.xp-reward(lead)-reward(item)
  if room<=0 then return end
  local endAt=lead.remainingPoints[2]
  local nextJob,nearest
  for id,f in pairs(facts) do
    if f~=lead and f.zoneId==lead.zoneId and schedule.contained(f) and not blocked(f) and capacity(f) then
      if reward(f)>=room then return end
      local d=yardsInZone(lead.zoneId,endAt.x,endAt.y,f.x,f.y,ctx.zoneDims,t)
      if d and (not nearest or d<nearest or d==nearest and id<nextJob.questId) then
        nextJob,nearest=f,d
      end
    end
  end
  if not nextJob then return end
  local leg,direct=carryPrice(ctx,{},true)
  local via=leg(endAt,nextJob)
  if via>t.carryPickupSeconds then return end
  local field,home=item.remainingPoints[1],item.remainingPoints[2]
  local work=lead.remainingPoints[1]
  local cost=leg(pos,item)+leg(item,field)+leg(field,home)
  if cost>lead.travel then return end
  local separate=direct(pos,lead)+direct(lead,work)+direct(work,endAt)+direct(endAt,item)
    +direct(item,field)+direct(field,home)+direct(home,nextJob)
  local joint=cost+leg(home,lead)+leg(lead,work)+leg(work,endAt)+via
  if separate==math.huge or joint==math.huge or separate-joint<t.outingFieldMinSavingsSeconds then return end
  item.finishCamp,item.outingKind,item.outingWitness=true,"localLoop",nextJob.questId
  return circuitChoice(item,lead,separate-joint)
end

function schedule.advance(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if not s.questLog or #s.questLog>0 or not s.player.xp or not s.player.xpMax
      or slots<=t.tripFreeSlots+t.questLogTightSlots or not schedule.offer(lead)
      or (ctx.tripSchedule and #ctx.tripSchedule or 0)>=t.tripReservedSlots then return end
  for _,h in ipairs(ctx.tripSchedule or {}) do if h.region then return end end
  local item,plan
  if lead.zoneId==pos.zoneId then
    item,plan=schedule.letter(lead,facts,pos,ctx,capacity,blocked)
  else
    item,plan=schedule.fieldLoop(lead,facts,pos,ctx,capacity,blocked)
    if not plan then
      local localJob=schedule.beforeFlight(lead,facts,pos,ctx,capacity,blocked)
      if localJob then return localJob end
    end
    -- Combat value can promote the destination above its departure
    -- errands. Check the same local round trip in either ranking.
    if not plan and ctx.departureZone and schedule.contained(lead) and hasCombatObjective(lead.quest) then
      local outbound
      for _,g in pairs(facts) do
        if g.zoneId==pos.zoneId and g.travel and g.travel<=t.tacticalDetourSeconds
            and g.bridgeValue>0 and schedule.offer(g) and capacity(g) and not blocked(g)
            and simpleMessage(g,2) then
          if outbound then return end
          outbound=g
        end
      end
      if outbound then
        item,plan=schedule.letter(outbound,facts,pos,ctx,capacity,blocked)
        if plan and plan.visit~=lead.questId then return end
      end
    end
  end
  if not plan then return end
  local target=item.remainingPoints[1]
  plan.questId,plan.zoneId,plan.x,plan.y=item.questId,target.zoneId,target.x,target.y
  plan.started,plan.level,plan.expiry,plan.visitLevel=s.timeSeconds,s.player.level,s.player.level,s.player.level
  ctx.tripSchedule=ctx.tripSchedule or {}
  table.insert(ctx.tripSchedule,plan)
  item.finishCamp,item.outingKind,item.outingWitness=true,"stock",plan.visit
  item.circuitQuestId,item.circuitSaving=plan.visit,plan.saving
  return item
end


-- A parked delivery can be close to the objective of a different
-- quest. Finish that delivery and its field visit now when the city
-- reward fits between an onward pickup and its recipient. Include
-- the city's immediate follow-up in both orders.
function schedule.exchange(ctx,b,h,item,step)
  local p,t=ctx.snapshot.player,ctx.tuning
  local ready,exit=b.facts[step.questId],b.facts[h.onward]
  if not carryJob(ready) or ready.kind~="TurnIn" or ready.zoneId==p.zoneId or p.zoneId~=item.zoneId
      or item.travel>=ready.travel or not schedule.offer(exit) or exit.zoneId==p.zoneId
      or exit.zoneId==ready.zoneId or b.freeLogSlots<=t.tripFreeSlots+t.questLogTightSlots
      or not schedule.contained(b.facts[h.visit]) then return end
  local dest=simpleMessage(exit,2)
  if not dest or dest.zoneId==ready.zoneId then return end
  local q=schedule.followup(ctx,ready,ready,ready.zoneId)
  if not q or not q.is_leaf
      or p.xp+ready.xpValue+item.xpValue+b.facts[h.visit].xpValue+q.xp>=p.xpMax then return end
  local leg,direct=carryPrice(ctx,{},true)
  local city={zoneId=ready.zoneId,x=q.turnin_x,y=q.turnin_y}
  local before=direct(p,ready)+direct(city,item)+direct(exit,dest)
  local after=leg(p,item)+leg(exit,ready)+leg(city,dest)
  if before==math.huge or before-after<t.outingFieldMinSavingsSeconds then return end
  return ready,{questId=ready.questId,region="return",visit=h.visit,visitLevel=h.level,
    level=h.level,expiry=h.expiry,started=h.started,onward=h.onward,delivery=item.questId,
    zoneId=ready.zoneId,x=ready.x,y=ready.y,saving=math.floor(before-after)}
end


-- Only a confirmed log entry can be deferred. Never extend a deadline,
-- infer completion or change capacity. A skipped or lost visit releases
-- the job to the normal frontier on this very plan.
function schedule.restore(ctx,build,previous)
  local s,t=ctx.snapshot,ctx.tuning
  local p,facts=s.player,build.facts
  if ctx.hasClassShortcuts or s.questLogStatus~="trusted" or not s.timeSeconds
      or not s.hearthWasRead or not p.x or not p.y or not p.xp or not p.xpMax
      or build.freeLogSlots<=t.questLogTightSlots then return end
  local done,skip=s.completedQuests or {},s.skippedStops or {}
  local function valid(h,f)
    if not carryJob(f) or not f.logEntry or skip[h.questId] or done[h.questId]
        or not h.level or not h.expiry or not h.started or s.timeSeconds<h.started or s.timeSeconds-h.started>=t.tripScheduleSeconds
        or p.level<h.level or p.level>h.expiry or not f.quest.max_useful_level
        or (not h.reward and p.level>f.quest.max_useful_level) then return end
    local function available(id,level)
      return id and ctx.quests[id] and not skip[id] and not done[id]
        and (p.level<level or carryJob(facts[id]))
    end
    if h.region then
      local function validJob(id)
        return not id or done[id] or available(id,h.level)
      end
      if h.region == "returnHunt" then
        local enabled = t.crossZoneBatches and t.crossZoneBatches[p.faction]
        local progress = (f.logEntry.objectives or {})[1]
        if not enabled or enabled[p.class] ~= "priced" or f.kind ~= "Kill" or not samePoint(f, h)
            or not progress or progress.finished or (progress.have or 0) > 0 or f.logEntry.readyToTurnIn
            or not validJob(h.departure) or not available(h.visit, h.visitLevel)
            or f.travel <= t.protectedPickupDetourSeconds
            or p.zoneId == f.zoneId and (p.level > h.level or done[h.departure]) then return end
        return p.level >= h.visitLevel or getEligibility().ForecastPickupCheck(s, ctx.data, t, h.visitLevel)(h.visit)
      end
      if h.region == "transfer" then
        -- Release on arrival, even if a different job led us there.
        -- Keep the original clock and require the same independent stop.
        local enabled = t.crossZoneBatches and t.crossZoneBatches[p.faction]
        return enabled and enabled[p.class] == "priced" and not ctx.combatBids
          and f.kind == "Interact" and samePoint(f, h) and p.zoneId ~= f.zoneId
          and f.travel > t.protectedPickupDetourSeconds and available(h.visit, h.level)
          and facts[h.visit].zoneId == f.zoneId
      end
      if h.region=="reply" or h.region=="onward" then
        return f.kind=="Interact" and samePoint(f,h) and available(h.visit,h.level)
          and f.travel>t.protectedPickupDetourSeconds
          and (h.region=="reply" or p.zoneId~=facts[h.visit].zoneId)
      end
      if h.region=="outbound" then
        if f.kind~="Collect" or not samePoint(f,h) or f.zoneId==p.zoneId
            or not available(h.visit,h.level) or not schedule.offer(facts[h.visit]) then return end
        -- Release as soon as there is no independent local work,
        -- including when the player has moved on to a different hub.
        for _,g in pairs(facts) do
          if g~=f and g.zoneId==p.zoneId and carryJob(g)
              and (g.logEntry or schedule.contained(g) and g.travel<f.travel) then return true end
        end
        return
      end
      if h.region=="hunt" then
        return p.zoneId==f.zoneId and f.kind=="Collect" and samePoint(f,h)
          and available(h.visit,h.level) and f.travel>t.protectedPickupDetourSeconds
      end
      if h.region=="recipient" then
        return f.kind=="Interact" and samePoint(f,h) and available(h.visit,h.level)
          and schedule.contained(facts[h.visit]) and f.travel>0
      end
      if h.region=="homeward" then return available(h.visit,h.level) end
      if h.region=="return" then
        if f.kind~="TurnIn" or not samePoint(f,h) or not validJob(h.delivery)
            or not available(h.onward,h.level) or p.xp+f.xpValue>=p.xpMax then return end
        if not done[h.visit] then return available(h.visit,h.level) end
        -- Finish any remaining local work already accepted at the
        -- field hub. Never leave town for an unconfirmed new job.
        for _,g in pairs(facts) do
          if g.logEntry and g.zoneId==p.zoneId and not g.logEntry.isFailed
              and g.quest.turnin_zone_id==p.zoneId then return true end
        end
        ctx.returnPickup=h
        return
      end
      if h.region=="letter" then
        return f.kind=="Interact" and samePoint(f,h) and available(h.visit,h.level)
          and validJob(h.first) and validJob(h.side)
      end
      if h.region=="field" then
        if not (h.atGiver or available(h.tailJob,h.level)) or not validJob(h.visit) then return end
        if f.kind=="TurnIn" then return p.zoneId~=f.zoneId end
        return f.kind=="Collect" and samePoint(f,h) and not done[h.visit]
      end
      return f.kind=="Interact" and samePoint(f,h) and available(h.visit,h.visitLevel)
        and validJob(h.outbound) and validJob(h.round) and validJob(h.letter)
        and validJob(h.localJob) and validJob(h.ready) and validJob(h.onward)
    end
    if h.reward then
      return f.kind=="TurnIn" and samePoint(f,h) and available(h.visit,h.level)
        and facts[h.visit].kind=="Accept" and p.xp+f.xpValue<p.xpMax
    end
    if h.back then
      if not available(h.back,h.backLevel) or not (done[h.source] or available(h.source,h.level)) then return end
      if f.kind=="TurnIn" then
        return f.zoneId==(f.quest.turnin_zone_id or f.quest.zone_id)
          and not (p.zoneId==f.zoneId and f.travel<=t.protectedPickupDetourSeconds)
      end
      if f.kind~="Collect" then return end
    elseif f.kind~="Interact" or not simpleMessage(f,1)
        or not available(h.exit,h.level) or not available(h.field,h.level) then return end
    return samePoint(f,h) and available(h.visit,h.visitLevel)
  end
  for i=1,math.min(#previous.tripSchedule,t.tripReservedSlots) do
    local h=previous.tripSchedule[i]
    local f=facts[h.questId]
    if h.region=="homeward" then
      if h.questId==h.round then schedule.homeward(ctx,build,h,valid) end
    elseif h.region=="port" and done[h.visit] then
      if done[h.outbound] and carryJob(f) and f.logEntry and not skip[h.questId] then
        schedule.homeward(ctx,build,h,valid)
      end
    elseif valid(h,f) then
      local ready,swap
      if h.region=="rewardHub" and previous.currentStep and previous.currentStep.stepKind=="Collect" then
        ready,swap=schedule.exchange(ctx,build,h,f,previous.currentStep)
      end
      schedule.reserve(ctx,build,ready or f,swap or h)
    end
  end
end

-- A departure can include a second delivery to the same zone even
-- when the selected giver has a faster letter to a different city.
-- Compare the same recipients and the same final stop in both orders.
-- Rebuild from the log on every pickup, including after learning a flight.
function schedule.mail(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  local p,log=s.player,s.questLog
  if not log or #log>2 or not p.xp or not p.xpMax or ctx.tripSchedule
      or (t.tripPickupLimit or 0)<3 or slots<=t.tripFreeSlots+t.questLogTightSlots
      or lead.kind~="Accept" and lead.kind~="Interact"
      or not simpleMessage(lead,lead.logEntry and 1 or 2) then return end
  local jobs,held,xp={},0,0
  for _,f in pairs(facts) do
    local q=f.quest
    local entry=f.logEntry
    if (entry and f.kind=="Interact" and carryJob(f)
        or not entry and f.kind=="Accept" and f.travel and f.travel<=t.tacticalDetourSeconds
          and f.travelMethod=="ground" and schedule.offer(f) and capacity(f))
        and (q.giver_zone_id or q.zone_id)==pos.zoneId and q.giver_x and q.giver_y
        and not q.class_ids and not blocked(f) then
      local to=simpleMessage(f,entry and 1 or 2)
      if to and to.zoneId~=pos.zoneId and (not entry or samePoint(f,to)) then
        if #jobs>=3 then return end
        jobs[#jobs+1]={f=f,to=to}
        if entry then held=held+1 end
        xp=xp+f.xpValue
      end
    end
  end
  if #jobs~=3 or held~=#log or xp>=p.xpMax-p.xp
      or slots-(#jobs-held)<=t.questLogTightSlots then return end
  table.sort(jobs,function(a,b) return a.f.questId<b.f.questId end)
  local a,b,side=jobs[1],jobs[2],jobs[3]
  if b.to.zoneId==side.to.zoneId then a,side=side,a
  elseif a.to.zoneId==side.to.zoneId then b,side=side,b end
  if a.to.zoneId~=b.to.zoneId or side.to.zoneId==a.to.zoneId or side.f.bridgeValue>0 then return end
  -- Two letters share a giver, two share a destination. Only
  -- interrupt the selected departure or the pickup we just made.
  if a.f.quest.giver_npc_id==side.f.quest.giver_npc_id then a,b=b,a end
  local q,u=b.f.quest,side.f.quest
  if b.f.logEntry or not q.giver_npc_id or q.giver_npc_id~=u.giver_npc_id
      or q.giver_x~=u.giver_x or q.giver_y~=u.giver_y then return end
  if lead~=side.f then
    if not a.f.logEntry or lead~=a.f then return end
    local prev=s.committedHorizon and s.committedHorizon.currentStep
    if not side.f.logEntry and not (prev and prev.questId==a.f.questId
        and prev.circuitQuestId==side.f.questId) then return end
  end
  local leg,direct=carryPrice(ctx,{},true)
  local first,old,batch
  if not a.f.logEntry then
    if side.f.logEntry then return end
    -- Taking both at the shared giver first still leaves a return
    -- trip for A. Compare through A's recipient in both orders.
    first=a.f
    local pickup=leg(pos,a.f)+leg(a.f,b.f)
    if pickup>t.carryPickupSeconds then return end
    old=direct(pos,b.f)+direct(b.f,side.to)+direct(side.to,b.to)+direct(b.to,a.f)+direct(a.f,a.to)
    batch=pickup+leg(b.f,side.to)+leg(side.to,b.to)+leg(b.to,a.to)
  else
    -- With A in the log, price the actual selected delivery first
    -- and compare through B's recipient. Favor the separate trip
    -- with the cheapest possible hearth on each direct leg.
    first=side.f.logEntry and b.f or side.f
    if first==lead then return end
    if lead==side.f then
      old=direct(pos,side.to)+direct(side.to,a.to)+direct(a.to,b.f)+direct(b.f,b.to)
    else
      old=direct(pos,a.to)+direct(a.to,b.f)+direct(b.f,side.to)+direct(side.to,b.to)
    end
    batch=leg(pos,b.f)+leg(b.f,side.to)+leg(side.to,a.to)+leg(a.to,b.to)
  end
  if old==math.huge or batch==math.huge or old-batch<t.outingFieldMinSavingsSeconds then return end
  first.finishCamp,first.outingKind=true,"mail"
  return circuitChoice(first,lead,old-batch)
end

function schedule.choose(lead,facts,pos,ctx,capacity,blocked,slots)
  local s,t=ctx.snapshot,ctx.tuning
  if ctx.hasClassShortcuts or s.questLogStatus~="trusted" or not s.hearthWasRead
      or not s.timeSeconds or not pos.x or not pos.y or not carryJob(lead) then return end
  local ret=ctx.returnPickup
  if ret and lead.questId==ret.questId and lead.kind=="TurnIn" and slots>t.tripFreeSlots+t.questLogTightSlots
      and (ctx.tripSchedule and #ctx.tripSchedule or 0)<t.tripReservedSlots then
    local g=facts[ret.onward]
    if schedule.offer(g) and capacity(g) and not blocked(g) then
      local site=simpleMessage(g,2)
      local leg=carryPrice(ctx,{},true)
      if site and leg(pos,g)+leg(g,lead)-lead.travel<=t.carryPickupSeconds then
        ctx.tripSchedule=ctx.tripSchedule or {}
        table.insert(ctx.tripSchedule,{region="letter",questId=g.questId,visit=lead.questId,visitLevel=ret.level,
          level=ret.level,started=ret.started,expiry=ret.expiry,saving=ret.saving,zoneId=site.zoneId,x=site.x,y=site.y})
        g.finishCamp,g.outingKind,g.outingWitness=true,"stock",lead.questId
        return g
      end
    end
  end
  for i,h in ipairs(ctx.tripSchedule or {}) do
    local f=ctx.parked[i]
    if (h.ready==lead.questId and lead.kind=="TurnIn" or h.region=="homeward" and h.localJob)
        and schedule.offer(facts[h.localJob]) then
      local g=facts[h.localJob]
      if capacity(g) and not blocked(g) then
        g.finishCamp,g.outingKind,g.outingWitness=true,"tripStop",lead.questId
        return g
      end
    end
    local early
    if h.region=="letter" and lead.questId==h.visit and pos.zoneId~=lead.zoneId then
      local g=ctx.combatBids and facts[h.first]
      if not schedule.offer(g) then g=facts[h.side] end
      if schedule.offer(g) and g.zoneId==pos.zoneId and g.travel<=t.tacticalDetourSeconds then early=g end
    elseif h.region=="field" and f.kind=="Collect" and schedule.offer(facts[h.visit])
        and lead.zoneId==f.zoneId then
      early=facts[h.visit]
    end
    if early and capacity(early) and not blocked(early) then
      early.finishCamp,early.outingKind,early.outingWitness=true,"tripStop",f.questId
      return early
    end
    local ready=f.kind=="TurnIn"
    local here=ready and pos.zoneId==f.zoneId and #s.questLog==0
    if h.reward then
      -- Never make a trip to the recipient before picking up the
      -- inbound message. Once accepted it releases the normal reward.
      here=pos.zoneId==f.zoneId and f.travel<=t.protectedPickupDetourSeconds
    end
    if not ready and pos.zoneId==f.zoneId and f.travel<=t.protectedPickupDetourSeconds then
      here=true
    elseif not ready and lead.zoneId==f.zoneId and s.player.level>=h.visitLevel then
      local leg=carryPrice(ctx,{},true)
      local extra=f.travel+leg(f,lead)-lead.travel
      here=extra<math.huge and extra<=(h.back and h.old-h.tail-t.carryMinGainSeconds or t.carryPickupSeconds)
    end
    if (h.region=="port" or h.region=="homeward" or h.region=="rewardHub" and lead.questId~=h.visit)
        and f.travel>t.protectedPickupDetourSeconds then here=false end
    if h.region=="returnHunt" then
      here=false
    elseif h.region=="letter" then
      here=pos.zoneId==f.zoneId and f.travel<=t.protectedPickupDetourSeconds
    elseif h.region=="field" then
      here=false
      if not ready and pos.zoneId==f.zoneId and f.travel<=t.carryPickupSeconds
          and lead.questId==h.visit and lead.zoneId~=f.zoneId then
        local leg=carryPrice(ctx,{},true)
        here=f.travel+leg(f,lead)-lead.travel<=t.carryPickupSeconds
      end
    end
    if h.region=="recipient" or h.region=="hunt" or h.region=="outbound"
        or h.region=="reply" or h.region=="onward" then
      -- Only interrupt an earlier job for work already on its path.
      -- At a shared giver, accept the field work before the delivery.
      here=f.travel<=lead.travel and f.travel+carryPrice(ctx)(f,lead)-lead.travel<=t.protectedPickupDetourSeconds
      if h.region=="recipient" and lead.questId==h.visit and samePoint(lead,f) then here=false end
    end
    local via=schedule.circuit(ctx,h,f,lead,facts,pos,capacity,blocked)
    if via then return via end
    if here and not blocked(f) then
      facts[f.questId]=f
      f.finishCamp,f.outingKind,f.outingWitness=true,"tripStop",lead.questId
      if f.kind~="Collect" then
        table.remove(ctx.tripSchedule,i)
        if #ctx.tripSchedule==0 then ctx.tripSchedule=nil end
      end
      return f
    end
  end
  return schedule.sameGiver(lead,facts,pos,ctx,capacity,blocked,slots)
    or schedule.mail(lead,facts,pos,ctx,capacity,blocked,slots)
    or schedule.advance(lead,facts,pos,ctx,capacity,blocked,slots)
    or schedule.inbound(lead,facts,pos,ctx,capacity,blocked)
    or schedule.stock(lead,facts,pos,ctx,capacity,blocked,slots)
    or schedule.recipient(lead,facts,pos,ctx,capacity,blocked,slots)
    or schedule.outbound(lead,facts,pos,ctx,capacity,blocked,slots)
    or schedule.reply(lead,facts,pos,ctx,capacity,blocked,slots)
end

-- Carry an accepted message across one level when local work can
-- fund the level without it. The other offer is available NOW. Its
-- recipient is a reason to visit even if we never took the first job.
function schedule.deliveries(ctx,build,previous)
  local s,t,hold = ctx.snapshot,ctx.tuning,previous.carryTrip
  local step,p,facts = previous.currentStep,s.player,build.facts
  if not s.questLog or (not hold and (not step or step.stepKind~="Accept"
      or step.zoneId~=p.zoneId or #s.questLog~=1)) then return end
  local item = facts[hold and hold.questId or step.questId]
  if not item or item.kind~="Interact" or not item.logEntry or item.zoneId==p.zoneId
      or not carryJob(item) or not simpleMessage(item,1) or item.travelMethod~="ground"
      or item.travel<=t.protectedPickupDetourSeconds or ctx.hasClassShortcuts
      or s.questLogStatus~="trusted" or not s.hearthWasRead or not s.timeSeconds
      or not p.x or not p.y or not p.zoneId or not p.xp or not p.xpMax or p.xp>=p.xpMax
      or not t.carryMaxSeconds or t.carryMaxSeconds<=0 or not t.carryMinGainSeconds
      or build.freeLogSlots<=t.questLogTightSlots+1 or #build.factIds<2 then return end
  local router,bind = FG.TravelRouter,s.hearthstoneLocation
  if not router or not router.PriceLeg or not router.FlightSetSignature or not router.EffectiveGroundSpeed then return end
  local flights,speed = router.FlightSetSignature(ctx.flightPaths),router.EffectiveGroundSpeed(s,t)
  if hold then
    if not hold.target or not hold.site or not hold.started or not hold.level
        or p.zoneId~=hold.home or p.level<hold.level or p.level>hold.level+1
        or s.timeSeconds<hold.started or s.timeSeconds-hold.started>=t.carryMaxSeconds
        or flights~=hold.flights or speed~=hold.speed or not samePoint(item,hold.target)
        or (bind or hold.bind) and not (bind and hold.bind and samePoint(bind,hold.bind)) then return end
  elseif p.xp+item.xpValue>=p.xpMax or not item.quest.max_useful_level
      or item.quest.max_useful_level<=p.level
      or FG.Eligibility.DecayXp(item.quest.xp,item.quest.level,p.level+1)~=item.xpValue then
    return
  end

  local function witness(g)
    if g and g.kind=="Accept" and g.zoneId==p.zoneId and g.travelMethod=="ground"
        and carryJob(g) and g.xpValue>=item.xpValue and not g.dropReserve then
      local site = simpleMessage(g,2)
      if site and site.zoneId==item.zoneId then return site end
    end
  end
  local function localReward(g)
    if g.zoneId~=p.zoneId or not carryJob(g) or g.quest.is_group or g.dropReserve
        or g.quest.class_ids or (g.kind=="Accept" and #g.remainingPoints==0) then return end
    for _,point in ipairs(g.remainingPoints) do
      if point.zoneId~=p.zoneId or point.dungeonId or not point.x or not point.y then return end
    end
    return true
  end
  local xp,other,site = 0
  if not hold or p.level==hold.level then
    for _,g in pairs(facts) do
      if localReward(g) then
        xp = xp+g.xpValue
      elseif not hold and g.travel and g.travel<item.travel and g.quest.max_useful_level
          and g.quest.max_useful_level>p.level and (not other or g.travel<other.travel
          or g.travel==other.travel and g.questId<other.questId) then
        local target = witness(g)
        if target then other,site = g,target end
      end
    end
    if p.xp+xp<p.xpMax then return end
  end
  if not hold then
    if not other then return end
    local leg,direct = carryPrice(ctx,{},true)
    -- Same endpoints. Favor the immediate trip with an optimistic
    -- hearth. Charge both directions at the recipient on the later trip.
    local now = direct(p,item)+direct(item,other)
    local later = leg(p,other)+leg(site,item)+leg(item,site)
    if now==math.huge or later==math.huge or leg(other,site)==math.huge
        or now-later<t.carryMinGainSeconds then return end
    hold = {questId=item.questId,delivery=other.questId,home=p.zoneId,level=p.level,
      started=s.timeSeconds,flights=flights,speed=speed,saving=math.floor(now-later),
      target={zoneId=item.zoneId,x=item.x,y=item.y},site={zoneId=site.zoneId,x=site.x,y=site.y},
      bind=bind and {zoneId=bind.zoneId,x=bind.x,y=bind.y}}
  end
  other = facts[hold.delivery]
  site = witness(other)
  if not site or not samePoint(site,hold.site) then return end

  -- One additional message can share the original deadline only
  -- at the exact same recipient. A new unrelated trip ends the hold.
  local second
  for _,entry in ipairs(s.questLog) do
    local g = facts[entry.questId]
    if not g then return end
    if g~=item and g.zoneId~=p.zoneId then
      if second or not carryJob(g) or g.kind~="Interact" or g.travelMethod~="ground"
          or g.travel<=t.protectedPickupDetourSeconds or not simpleMessage(g,1,true)
          or not samePoint(g,site) then return end
      if not hold.second then
        if not step or step.stepKind~="Accept" or step.questId~=g.questId or step.zoneId~=p.zoneId then return end
        local leg,direct = carryPrice(ctx,{},true)
        local now = direct(p,g)+direct(g,other)
        local later = leg(p,other)
        if now==math.huge or later==math.huge or now-later<t.outingFieldMinSavingsSeconds then return end
        local updated = {}
        for k,v in pairs(hold) do updated[k]=v end
        updated.second,updated.secondSaving = g.questId,math.floor(now-later)
        hold = updated
      end
      second = g
    end
  end
  if hold.second and (not second or second.questId~=hold.second) then return end
  if p.xp+item.xpValue+(second and second.xpValue or 0)>=p.xpMax then
    -- Do not postpone a level unless a faster local reward covers it.
    local faster
    for _,g in pairs(facts) do
      if localReward(g) and p.xp+g.xpValue>=p.xpMax
          and g.travel+g.remainingTravel+g.completion<math.min(item.travel,second and second.travel or math.huge) then
        faster=true
        break
      end
    end
    if not faster then return end
  end
  if second then schedule.park(ctx,build,second) end
  schedule.park(ctx,build,item)
  ctx.carryTrip,ctx.carried,ctx.secondDelivery = hold,item,second
end

-- A cheap insertion on the newly chosen leg outranks waiting.
function schedule.onPass(lead,ctx)
  local limit = ctx.tuning.protectedPickupDetourSeconds
  if not carryJob(lead) or lead.travelMethod=="hearth" then return end
  for _,g in ipairs({ctx.carried,ctx.secondDelivery}) do
    if g.travel<=lead.travel+limit and g.travel+carryPrice(ctx)(g,lead)<=lead.travel+limit then
      g.finishCamp,ctx.carryTrip = true,nil
      return g
    end
  end
end

-- A level unlock can make it cheaper to do the class work in the
-- field zone first, before taking a collection that returns to town.
function schedule.milestone(lead,facts,pos,ctx,capacity,blocked)
  local s,t = ctx.snapshot,ctx.tuning
  if lead.kind~="Accept" or lead.zoneId~=pos.zoneId or lead.travelPenalty~=0
      or lead.trivial or lead.unconfirmed or lead.isClassMilestone or not lead.quest.xp_known
      or not lead.travel or not lead.xpValue or lead.quest.class_ids or lead.travelMethod~="ground"
      or lead.dropDungeonId or lead.quest.class_id or lead.quest.dungeon_id or lead.quest.is_group
      or not lead.quest.objectives or not lead.quest.objectives[1] or blocked(lead)
      or #lead.remainingPoints~=2 or lead.remainingPoints[1].zoneId==pos.zoneId
      or lead.remainingPoints[2].zoneId~=pos.zoneId or lead.quest.objectives[1].kind~="collect"
      or ctx.carryTrip or ctx.hasClassShortcuts or s.questLogStatus~="trusted"
      or not s.questLog or #s.questLog>0 or not s.player.xp or not s.player.xpMax
      or s.player.xp+lead.xpValue>=s.player.xpMax then return end
  local base = lead.travel+lead.remainingTravel+lead.completion
  local best,rate
  for _,g in pairs(facts) do
    if g.kind=="Accept" and g.isClassMilestone and g.quest.min_level==s.player.level
        and g.zoneId==lead.remainingPoints[1].zoneId and g.travelMethod=="ground"
        and g.travelPenalty==0 and not g.unconfirmed and g.quest.xp_known and g.travel and g.xpValue
        and not g.dropDungeonId and not g.quest.dungeon_id and not g.quest.is_group and capacity(g) and not blocked(g)
        and #g.remainingPoints==2 and g.remainingPoints[1].zoneId==g.zoneId
        and samePoint(g,g.remainingPoints[2]) then
      local time = g.travel+g.remainingTravel+g.completion
      local value = time>0 and (g.xpValue+g.bridgeValue)/time or 0
      if time+t.tacticalDetourSeconds<base
          and value*base>=(lead.xpValue+lead.bridgeValue)*(1+t.tacticalImprovementPercent/100)
          and (not best or value>rate or value==rate and g.questId<best.questId) then
        best,rate = g,value
      end
    end
  end
  if best then
    best.finishCamp,best.outingKind,best.circuitQuestId = true,"milestone",lead.questId
    return best
  end
end

-- A field job here pays out at the giver of a message back to town.
-- Compare leaving now and returning later with both orders after
-- picking up the message. Finish at the same recipient in all cases.
local function departureWork(lead,facts,pos,ctx,capacity,blocked)
  local t, s = ctx.tuning,ctx.snapshot
  if not lead.isField or #lead.remainingPoints ~= 1 or not hasCombatObjective(lead.quest)
      or lead.travelMethod ~= "flight" or lead.quest.class_id then return end
  local home = lead.remainingPoints[1]
  if not home.x or not home.y or home.dungeonId or home.zoneId == pos.zoneId
      or not lead.quest.turnin_x or not lead.quest.turnin_y then return end
  local jobs, messages = {}, {}
  for _, f in pairs(facts) do
    if f.kind == "Accept" and f.zoneId == pos.zoneId and f.travelMethod == "ground"
        and flightWork(f,blocked) and not f.quest.class_id and not f.quest.is_group
        and not f.dropReserve and capacity(f) and #f.remainingPoints == 2 then
      local site, last = unpack(f.remainingPoints)
      local q = f.quest
      if last.zoneId == home.zoneId and simpleMessage(f,2) then
        messages[#messages+1] = f
      elseif q.is_leaf and (q.giver_kind=="npc" or q.giver_kind=="object")
          and q.turnin_x and q.turnin_y and #(q.objectives or {}) == 1 and hasCombatObjective(q)
          and site.zoneId == pos.zoneId and last.zoneId == pos.zoneId
          and site.x and site.y and last.x and last.y and not site.dungeonId and not last.dungeonId then
        jobs[#jobs+1] = f
      end
    end
  end
  if #messages == 0 then return end
  local function byTime(a,b)
    if a.travel == b.travel then return a.questId < b.questId end
    return a.travel < b.travel
  end
  table.sort(messages,byTime)
  table.sort(jobs,byTime)
  local leg, direct = carryPrice(ctx,{},true)
  local best, gain, witness
  local need = s.player.xpMax - s.player.xp
  for i=1,math.min(#messages,t.tripPickupLimit) do
    local msg = messages[i]
    local dest = msg.remainingPoints[1]
    local function compare(first, work, ordinary)
      local xp = lead.xpValue + (lead.fieldXp or 0) + msg.xpValue
      if first ~= msg then xp = xp + first.xpValue + (first.fieldXp or 0) end
      if xp >= need or ordinary == math.huge then return end
      local join = work + math.max(leg(msg,lead), leg(msg,dest)+leg(dest,lead))
        + leg(lead,home) + leg(home,dest)
      local saved = ordinary - join
      if saved >= t.outingRegionMinSavingsSeconds and (not gain or saved > gain) then
        best, gain, witness = first, saved, msg.questId
      end
    end
    if msg.travel <= t.protectedPickupDetourSeconds then
      compare(msg,leg(pos,msg),direct(pos,lead)+direct(lead,home)+direct(home,msg)+direct(msg,dest))
    end
    for j=1,math.min(#jobs,t.tripPickupLimit) do
      local a = jobs[j]
      local site, last = unpack(a.remainingPoints)
      if samePoint(last,msg) then
        compare(a,leg(pos,a)+leg(a,site)+leg(site,msg),
          direct(pos,lead)+direct(lead,home)+direct(home,a)+direct(a,site)+direct(site,msg)+direct(msg,dest))
      end
    end
  end
  if best then best.finishCamp,best.outingKind,best.outingWitness = true,"departure",witness end
  return circuitChoice(best,lead,gain)
end

-- A long delivery can land at a hub with independent outgoing
-- work. Complete an isolated job on that continent before arriving
-- instead of flying back out of the hub and returning for the pickup.
-- On the next event, only local work still held can continue the visit.
local function arrivalWork(lead,facts,pos,ctx,capacity,blocked,land)
  local t, s = ctx.tuning,ctx.snapshot
  local held = #s.questLog == 2
  local target = land[lead.zoneId]
  if lead.kind ~= "Interact" or not lead.quest.is_leaf or lead.travelMethod ~= "flight"
      or not target or not land[pos.zoneId] or not simpleMessage(lead,1)
      or not samePoint(lead, lead.remainingPoints[1])
      or (not held and land[pos.zoneId] == target) then return end
  local jobs, anchors = {}, {}
  for _, f in pairs(facts) do
    local q = f.quest
    if f ~= lead and not q.class_id and not q.is_group and not f.dropReserve
        and flightWork(f,blocked) and land[f.zoneId] == target then
      -- Require a chain continuing across the water. A stand-alone
      -- message is weak evidence for another departure from the hub.
      if f.kind == "Accept" and q.is_leaf == false and f.zoneId == lead.zoneId and capacity(f)
          and simpleMessage(f,2) and land[f.remainingPoints[1].zoneId]
          and land[f.remainingPoints[1].zoneId] ~= target then
        anchors[#anchors+1] = f
      elseif f.zoneId ~= lead.zoneId and q.is_leaf and q.turnin_x and q.turnin_y
          and (q.giver_kind == "npc" or q.giver_kind == "object") and hasCombatObjective(q)
          and ((held and f.logEntry and f.isField and f.zoneId==pos.zoneId and f.travelMethod=="ground")
            or (not held and f.kind=="Accept" and capacity(f) and f.travelMethod=="flight"
              and f.travel <= lead.travel and #f.remainingPoints == #(q.objectives or {})+1))
          and #f.remainingPoints > 0 and #f.remainingPoints <= t.tripPickupLimit then
        local localOnly = true
        for _,v in ipairs(f.remainingPoints) do
          if not v.x or not v.y or v.dungeonId or v.zoneId ~= f.zoneId then localOnly = false end
        end
        if localOnly then jobs[#jobs+1]=f end
      end
    end
  end
  if #jobs == 0 or #anchors == 0 then return end
  local function byId(a,b) return a.questId < b.questId end
  table.sort(jobs,byId)
  table.sort(anchors,byId)
  local leg, direct = carryPrice(ctx,{},true)
  local witness
  for i=1,math.min(#anchors,t.tripPickupLimit) do
    local a = anchors[i]
    if leg(lead,a) <= t.protectedPickupDetourSeconds then witness = a break end
  end
  if not witness then return end
  local best,gain
  for i=1,math.min(#jobs,t.tripPickupLimit) do
    local f = jobs[i]
    if lead.xpValue + f.xpValue + (f.fieldXp or 0) < s.player.xpMax - s.player.xp then
      local usual = direct(pos,lead) + direct(lead,f)
      local shared, prev = leg(pos,f), f
      for _,v in ipairs(f.remainingPoints) do
        usual,shared,prev = usual+direct(prev,v), shared+leg(prev,v), v
      end
      usual,shared = usual+direct(prev,lead), shared+leg(prev,lead)
      local saved = usual - shared
      if usual < math.huge and saved >= t.outingRegionMinSavingsSeconds and (not gain or saved > gain) then
        best,gain = f,saved
      end
    end
  end
  if best then best.finishCamp,best.outingKind,best.outingWitness = true,"arrival",witness.questId end
  return circuitChoice(best,lead,gain)
end

-- Keep the selected round trip ahead of a one-way departure.
-- A shorter walk to the other giver cannot price a second crossing.
local function keepRoundTrip(lead,facts,pos,ctx,capacity,blocked,land)
  local s,t = ctx.snapshot,ctx.tuning
  if lead.kind ~= "Accept" or lead.zoneId ~= pos.zoneId or lead.travelMethod ~= "ground"
      or lead.travel > t.tacticalDetourSeconds or not lead.quest.cluster_id
      or lead.bridgeValue <= 0 or #(lead.quest.downstream_ids or {}) ~= 1 then return end
  local dest = simpleMessage(lead,2)
  if not dest or dest.zoneId == pos.zoneId or not land[pos.zoneId] or land[dest.zoneId] ~= land[pos.zoneId] then return end
  local id = lead.quest.downstream_ids[1]
  local child = ctx.data.quests[id]
  local o = child and #(child.objectives or {}) == 1 and child.objectives[1]
  if not o or o.kind ~= "talk" or o.source_quest_id or child.giver_npc_id ~= lead.quest.turnin_npc_id
      or child.giver_zone_id ~= dest.zoneId or child.giver_x ~= dest.x or child.giver_y ~= dest.y
      or child.turnin_zone_id ~= pos.zoneId or child.turnin_x ~= lead.x or child.turnin_y ~= lead.y
      or o.x ~= lead.x or o.y ~= lead.y or (o.zone_id or child.zone_id) ~= pos.zoneId
      or not child.xp_known or not child.xp or child.xp<=0 or child.dungeon_id or child.is_group
      or child.exclusive_group_id or child.class_id then return end
  local e = getEligibility()
  if not e or not e.CanPickUpAfter or not e.CanPickUpAfter(s,ctx.data,t,lead.questId,id) then return end
  -- An available delivery from across the water to this hub
  -- already pays for returning. Do not charge for an empty return.
  for _,f in pairs(facts) do
    if f.kind=="Accept" and land[f.zoneId] and land[f.zoneId] ~= land[pos.zoneId]
        and flightWork(f,blocked) and capacity(f) and simpleMessage(f,2)
        and f.remainingPoints[1].zoneId==pos.zoneId then return end
  end
  local options = {}
  for _,f in pairs(facts) do
    if f ~= lead and f.kind=="Accept" and f.zoneId==pos.zoneId and f.travelMethod=="ground"
        and f.quest.cluster_id == lead.quest.cluster_id and f.bridgeValue==0
        and flightWork(f,blocked) and capacity(f) and f.travel <= lead.travel
        and lead.xpValue + child.xp + f.xpValue < s.player.xpMax - s.player.xp then
      local away = simpleMessage(f,2)
      if away and land[away.zoneId] and land[away.zoneId] ~= land[pos.zoneId] then
        options[#options+1] = f
      end
    end
  end
  if #options == 0 then return end
  table.sort(options,function(a,b) return a.questId < b.questId end)
  local leg,direct = carryPrice(ctx,{},true)
  for i=1,math.min(t.tripPickupLimit,#options) do
    local f = options[i]
    local away = f.remainingPoints[1]
    local loop = leg(pos,lead)+leg(lead,dest)+leg(dest,lead)+leg(lead,f)+leg(f,away)
    -- Give the competing order a free final reposition.
    local split = direct(pos,f)+direct(f,away)+direct(away,lead)+direct(lead,dest)
      + direct(dest,lead)
    if split < math.huge and split-loop >= t.outingRegionMinSavingsSeconds then
      lead.finishCamp,lead.outingKind,lead.outingWitness=true,"round",id
      return lead
    end
  end
end

local linkedVisit = (function()
  -- A pickup is evidence only after its complete itinerary, reward and
  -- log space have been checked. This list is rebuilt on every decision.
  local function visitOffer(f, capacity, blocked)
    local q = f.quest
    return f.kind == "Accept" and not f.logEntry and not f.dropReserve
      and not q.is_group and not q.class_id and q.turnin_x and q.turnin_y
      and (q.giver_kind == "npc" or q.giver_kind == "object")
      and f.remainingPoints and f.remainingTravel and f.completion and not f.unresolved
      and flightWork(f, blocked) and capacity(f)
  end

  -- Pick up a delivery before returning to a ready reward. Include the
  -- recipient in both orders. Neither the hand-in nor a future pickup
  -- has to stay in the plan after the log changes.
  local function returnMessage(lead, facts, pos, ctx, capacity, blocked, credit)
    local t, s = ctx.tuning, ctx.snapshot
    local need = s.player.xpMax - s.player.xp
    if lead.kind ~= "TurnIn" or not lead.logEntry or not lead.logEntry.readyToTurnIn
        or lead.travel <= t.tacticalDetourSeconds or lead.xpValue >= need
        or lead.quest.class_id or credit(lead) > 0 or not t.grindDroughtXpPerHourFloor then return end
    local ids = {}
    for id, f in pairs(facts) do
      if f.zoneId == pos.zoneId and f.travelMethod == "ground"
          and f.travel and f.travel <= t.carryPickupSeconds and f.travel < lead.travel
          and f.bridgeValue == 0 and visitOffer(f, capacity, blocked)
          and f.xpValue + lead.xpValue < need and simpleMessage(f, 2)
          and f.xpValue * 3600 >= (f.travel + f.remainingTravel + f.completion)
            * t.grindDroughtXpPerHourFloor then
        local dest = f.remainingPoints[1].zoneId
        if dest ~= pos.zoneId and dest ~= lead.zoneId then ids[#ids+1] = id end
      end
    end
    if #ids == 0 or #ids > t.tripPickupLimit then return end
    table.sort(ids)
    local leg, direct = carryPrice(ctx, {}, true)
    local best, saving
    for _, id in ipairs(ids) do
      local f = facts[id]
      local dest = f.remainingPoints[1]
      local old = direct(pos, lead) + direct(lead, f) + direct(f, dest)
      local via = leg(pos, f) + leg(f, lead) + leg(lead, dest)
      local gain = old - via
      if old < math.huge and gain >= t.turnInReturnSweepMinSavingsSeconds
          and gain >= leg(pos, f) and (not best or gain > saving) then
        best, saving = f, gain
      end
    end
    if best then best.finishCamp, best.outingKind = true, "returnMessage" end
    return circuitChoice(best, lead, saving)
  end

  -- Two available local deliveries meet at one recipient. Take the one
  -- at our feet first when the pair beats both orders after departure,
  -- even giving the other orders a free exit from the second delivery.
  local function messagePair(lead, facts, pos, ctx, capacity, blocked)
    local t, p = ctx.tuning, ctx.snapshot.player
    if lead.travel < t.outingRegionMinSavingsSeconds or not visitOffer(lead, capacity, blocked)
        or #lead.remainingPoints == 0 or (lead.fieldXp or 0) > 0 then return end
    for _, pt in ipairs(lead.remainingPoints) do
      if pt.zoneId ~= lead.zoneId or pt.dungeonId or not pt.x or not pt.y then return end
    end
    local ids = {}
    for id, f in pairs(facts) do
      if f.zoneId == pos.zoneId and f.bridgeValue > 0 and visitOffer(f, capacity, blocked)
          and simpleMessage(f, 2) and f.remainingPoints[1].zoneId == pos.zoneId then
        ids[#ids+1] = id
      end
    end
    if #ids < 2 or #ids > t.tripPickupLimit then return end
    table.sort(ids)
    local best, witness, saving, leg, direct
    local last, outward, onward
    for _, id in ipairs(ids) do
      local a = facts[id]
      local to = a.remainingPoints[1]
      if a.travel <= t.protectedPickupDetourSeconds and a.travelMethod == "ground" then
        for _, nextId in ipairs(ids) do
          local b = facts[nextId]
          local pay = b.remainingPoints[1]
          if a ~= b and samePoint(to,b) and not samePoint(a,to)
              and a.xpValue + b.xpValue + lead.xpValue < p.xpMax - p.xp then
            if not leg then
              leg, direct = carryPrice(ctx, {}, true)
              last, outward, onward = lead, direct(pos,lead), 0
              for _, pt in ipairs(lead.remainingPoints) do
                outward = outward + direct(last,pt)
                onward = onward + leg(last,pt)
                last = pt
              end
            end
            local via = leg(pos,a) + leg(a,to) + leg(b,pay) + leg(pay,lead) + onward
            local split = outward + math.min(
              direct(last,a) + direct(a,to) + direct(b,pay),
              direct(last,b) + direct(b,pay) + direct(pay,a) + direct(a,to))
            local gain = split - via
            if split < math.huge and gain >= t.outingRegionMinSavingsSeconds
                and (not best or gain > saving) then
              best, witness, saving = a, nextId, gain
            end
          end
        end
      end
    end
    if best then best.finishCamp, best.outingKind, best.outingWitness = true, "messages", witness end
    return circuitChoice(best, lead, saving)
  end

  -- Reach the next level during one visit. The current destination's
  -- independent jobs must leave a shortfall that one local reward can
  -- cover. No bridge credit or future XP enters that test.
  local function closeShortfall(lead, facts, pos, ctx, capacity, blocked)
    local s, t, data = ctx.snapshot, ctx.tuning, ctx.data
    local p, eligibility = s.player, getEligibility()
    local need = p.xpMax - p.xp
    if not ctx.outingFrontier or not eligibility or not eligibility.NextLevelPickupCheck
        or lead.xpValue >= need or lead.bridgeValue > 0
        or lead.travel < t.outingFieldMinSavingsSeconds or not visitOffer(lead,capacity,blocked) then return end
    local function contained(f)
      if #f.remainingPoints == 0 or (f.fieldXp or 0) > 0 then return end
      for _, pt in ipairs(f.remainingPoints) do
        if not pt.x or not pt.y or pt.zoneId ~= f.zoneId or pt.dungeonId then return end
      end
      return true
    end
    if not contained(lead) then return end
    local count, xp, here = 0, 0, {}
    for id, f in pairs(facts) do
      if (f.zoneId == pos.zoneId or f.zoneId == lead.zoneId)
          and visitOffer(f, capacity, blocked) and contained(f) then
        if f.zoneId == lead.zoneId then
          if f.bridgeValue > 0 then return end
          count, xp = count + 1, xp + f.xpValue
          if count > t.tripPickupLimit or xp >= need then return end
        elseif f.travel < lead.travel and f.travelMethod == "ground" and f.xpValue < need then
          here[#here+1] = id
        end
      end
    end
    if count < 2 or count > (t.questLogMaxSlots or 20) - t.questLogTightSlots or #here == 0 then return end
    table.sort(here, function(a,b)
      if facts[a].travel == facts[b].travel then return a < b end
      return facts[a].travel < facts[b].travel
    end)
    local leg, direct, best
    local rate = 0
    local firstReward = lead.travel + lead.remainingTravel + lead.completion
    for j = 1, math.min(#here, t.tripPickupLimit) do
      local f = facts[here[j]]
      if xp + f.xpValue >= need then
        if not leg then leg, direct = carryPrice(ctx, {}, true) end
        local at, total = f, leg(pos, f)
        for _, pt in ipairs(f.remainingPoints) do
          total, at = total + leg(at,pt), pt
        end
        local base = direct(pos,lead)
        local via = total + leg(at,lead)
        -- Get a reward sooner and add less than one more approach.
        -- Charge the full onward leg from the local hand-in.
        if base < math.huge and total + f.completion <= firstReward
            and via - base < base then
          local value = f.xpValue / math.max(1, math.max(0, via-base) + f.completion)
          if value > rate then best, rate = f, value end
        end
      end
    end
    if not best then return end
    local limit = p.level + 1 + combatWindowFor(p.level+1, false, t)
    local check
    for _, b in ipairs(ctx.outingFrontier.blocked or {}) do
      if b.reason == "quest level too high" or b.reason == "below min level" then
        local q = data.quests[b.questId]
        if q and q.giver_zone_id == lead.zoneId and q.giver_x and q.giver_y
            and (q.turnin_zone_id or q.zone_id) == lead.zoneId and q.turnin_x and q.turnin_y
            and (q.giver_kind == "npc" or q.giver_kind == "object")
            and q.level and q.level <= limit and not q.dungeon_id and not q.exclusive_group_id
            and not q.class_id and not q.is_group and q.xp_known and (q.xp or 0) > 0
            and not hasUnplacedObjective(b.questId, q, ctx) then
          check = check or eligibility.NextLevelPickupCheck(s, data, t)
          local localWork = true
          for _, o in ipairs(q.objectives or {}) do
            if (o.zone_id or q.zone_id) ~= lead.zoneId or not o.x or not o.y then
              localWork = false
              break
            end
          end
          if localWork and check(b.questId) then
            best.finishCamp, best.outingKind, best.outingWitness = true, "shortfall", b.questId
            best.circuitQuestId = lead.questId
            return best
          end
        end
      end
    end
  end

  return function(lead,facts,pos,ctx,capacity,blocked,slots,protected,credit)
    local s,t=ctx.snapshot,ctx.tuning
    if not t.outingRegionMinSavingsSeconds or not s.questLog or #s.questLog > 2
        or not lead.remainingPoints or lead.quest.is_group or lead.dropReserve
        or s.questLogStatus~="trusted" or not s.hearthWasRead or slots-2<=t.questLogTightSlots
        or not flightWork(lead,blocked) or not FG or not FG.TravelRouter
        or not FG.TravelRouter.PriceLeg or not FG.TravelRouter.FlightSetSignature then return end
    local land=ctx.data.zones and ctx.data.zones.zone_continents
    if not land then return end
    if not lead.logEntry then
      if not protected and #s.questLog==0 then
        local loop = keepRoundTrip(lead,facts,pos,ctx,capacity,blocked,land)
        if loop then return loop end
        if lead.zoneId ~= pos.zoneId and not lead.quest.class_id and lead.kind == "Accept" then
          return messagePair(lead, facts, pos, ctx, capacity, blocked)
            or closeShortfall(lead, facts, pos, ctx, capacity, blocked)
        end
      end
    elseif not protected and #s.questLog == 1 and lead.kind == "TurnIn" and lead.zoneId ~= pos.zoneId then
      return returnMessage(lead, facts, pos, ctx, capacity, blocked, credit)
    elseif lead.zoneId ~= pos.zoneId and lead.travel >= t.outingRegionMinSavingsSeconds
        and (#s.questLog==2 or not protected) then
      if #s.questLog==1 then
        local stop=departureWork(lead,facts,pos,ctx,capacity,blocked)
        if stop then return stop end
      end
      return arrivalWork(lead,facts,pos,ctx,capacity,blocked,land)
    end
  end
end)()

local function regionalOuting(lead, facts, pos, ctx, capacity, blocked, slots, protected, credit)
  local s, t = ctx.snapshot, ctx.tuning
  if ctx.carryTrip or ctx.carried or ctx.hasClassShortcuts or s.questLogStatus == "degraded"
      or not pos.x or not pos.y or not ctx.zoneDims or not t.tripPickupLimit
      or t.tripPickupLimit < 1 or not s.player.xpMax or not s.player.xp then return end
  local linked = linkedVisit(lead,facts,pos,ctx,capacity,blocked,slots,protected,credit)
  if linked then return linked end
  if lead.logEntry then
    return continueOuting(lead,facts,pos,ctx,capacity,blocked)
      or localPair(lead,facts,pos,ctx,capacity,blocked,slots)
  end
  local pair = localPair(lead,facts,pos,ctx,capacity,blocked,slots,protected)
  if pair then return pair end
  local circuit = portCircuit(lead,facts,pos,ctx,capacity,blocked,slots,protected)
  if circuit then return circuit end
  local land = ctx.data.zones and ctx.data.zones.zone_continents
  local e = getEligibility()
  if protected or s.hearthWasRead == false or #(s.questLog or {}) > 0
      or slots - 2 <= t.questLogTightSlots
      or not land or not land[pos.zoneId] or not land[lead.zoneId] or not ctx.outingFrontier
      or not (e and e.NextLevelPickupCheck and e.CanPickUpAfter)
      or not (FG and FG.TravelRouter and FG.TravelRouter.FlightSetSignature and FG.TravelRouter.PriceLeg)
      or lead.kind ~= "Accept" or lead.zoneId == pos.zoneId or not flightWork(lead,blocked)
      or lead.quest.class_id or lead.quest.giver_kind ~= "npc" or not lead.quest.turnin_x
      or not lead.quest.turnin_y or #lead.remainingPoints == 0
      or lead.xpValue + (lead.fieldXp or 0) >= s.player.xpMax - s.player.xp then return end
  for _, x in ipairs(lead.remainingPoints) do
    if x.zoneId ~= lead.zoneId or x.dungeonId or not x.x or not x.y then return end
  end
  return inboundTrip(lead,facts,pos,ctx,capacity,blocked,land)
    or levelOuting(lead,facts,pos,ctx,capacity,blocked,land)
end

-- A shared pickup also consumes the other player's time. Price its
-- insertion before that seat's independently productive local work.
local function partnerPassStop(pickup, candidates, facts, origin, tuning, leg)
  if not origin or pickup.kind ~= "Accept" or pickup.duoBucket ~= "shared"
      or pickup.zoneId ~= origin.zoneId or not pickup.x or not pickup.y then return end
  local count, substantial, anchor, direct = 0, false
  for _, id in ipairs(candidates) do
    local f = facts[id]
    if f.ownerPartner and f.isField and f.logEntry and not f.trivial
        and not f.exhaustedAwaitingReady and f.zoneId == origin.zoneId
        and f.x and f.y and not f.quest.dungeon_id then
      local seconds, method = leg(id, origin)
      if method == "ground" and seconds then
        count = count + 1
        if f.completion >= (tuning.turnInBlockMinSeconds or 60) then substantial = true end
        if not direct or seconds < direct or (seconds == direct and id < anchor.questId) then
          anchor, direct = f, seconds
        end
      end
    end
  end
  if anchor and (substantial or count >= (tuning.turnInBlockMinQuests or 2)) then
    local approach, method = leg(pickup.questId, origin, false, true)
    local onward, tailMethod = leg(anchor.questId, pickup)
    if method == "ground" and tailMethod == "ground" and approach and onward
        and approach + onward - direct > (tuning.protectedPickupDetourSeconds or 10) then
      return anchor
    end
  end
end

-- Greedy selection (Pass E, extraction 2): candidate
-- construction, the tier and leg pricing closures, the
-- pre-passes (pins, retention lead, committed lead), the
-- selection loop, the retention membership append, and the
-- ordering polish invocation, extracted from Planner.Plan
-- with no behavioral change: the computation, its evaluation
-- order, its arithmetic, and its tie-breaking are
-- byte-identical to the in-Plan code. The stage's inputs
-- arrive as parameters; its published effects are the
-- mutations it performs on the shared tables it is handed
-- (facts, ctx, excluded) and its two return values: the
-- polished ordered list and the ding turn-in flag the
-- assembly stage reads. The polish itself remains the
-- separate runOrderingPolish function above; this stage
-- invokes it at exactly the point Plan invoked it, with the
-- stage's own tierOf, legFromPos, and partner-context
-- closures, which no longer need to escape into Plan.
local function runGreedySelection(Eligibility, catchUpActive,
    clusters, committedLeadQid, ctx, data, effLevel, excluded,
    facts, flightPaths, freeLogSlots, from, heldLead,
    heldQuestId, hub, jointModes, logSet, lowerName,
    maxLogSlots, overlapRadius, partner, partnerFlightPaths,
    partnerFreeLogSlots, partnerPos, partnerPricingSnap,
    pinnedSet, player, quests, snapshot, travel, tuning,
    logMap, partnerLogMap, bridgeValues)
-- Exclusive groups in this horizon (fix pass 27): at most one
-- branch of a mutually exclusive group can ever be completed,
-- so a horizon that commits several siblings spends its steps
-- on quests that can never all be done (the four engineering
-- specializations filled 98 percent of the level 40 horizon).
-- A group is committed when this plan takes a step of it that
-- is not already in a log. Holding a quest in the log does NOT
-- commit the branch (the or-exclusive scenario, event 2: the
-- held branch can still be abandoned, so the other branch
-- stays plannable), and a fact for a quest already in a log is
-- never blocked by this rule. Completion is what binds a
-- branch, and Eligibility already blocks the siblings of a
-- completed quest before facts are built.
local committedExclusive = {}
local function exclusiveBlocked(fact)
  local gid = fact.quest.exclusive_group_id
  return gid ~= nil and committedExclusive[gid] == true
    and fact.logEntry == nil
end

-- Sweep nearby givers across micro-hubs when visiting a known town.
-- A field giver near the player is insufficient to establish a town.
local townSweepRadius = tuning.townSweepRadiusYards or 280
local nearTown = false
if ctx.zoneDims ~= nil and ctx.zoneDims[player.zoneId] ~= nil
    and from.x ~= nil and from.y ~= nil then
  for _, inn in pairs(data.inns or {}) do
    if inn.zone_id == player.zoneId
        and (inn.faction == "Neutral" or inn.faction == player.faction)
        and inn.x ~= nil and inn.y ~= nil
        and yardsInZone(player.zoneId, from.x, from.y, inn.x, inn.y,
          ctx.zoneDims, tuning) <= townSweepRadius then
      nearTown = true
      break
    end
  end
end
local fieldCampCutoff = tuning.turnInBlockRadiusYards or 150
local inFieldCamp = false
if nearTown then
  for _, f in pairs(facts) do
    if f ~= nil and not f.ownerPartner and f.logEntry ~= nil
        and f.isField and not f.trivial and not f.isExitBreadcrumb
        and f.zoneId == player.zoneId
        and f.x ~= nil and f.y ~= nil then
      local ql = f.quest.quest_level or f.quest.level or 1
      local isOrange = hasCombatObjective(f.quest) and (ql >= effLevel + 2)
      if not isOrange
          and yardsInZone(player.zoneId, from.x, from.y, f.x, f.y,
            ctx.zoneDims, tuning) <= fieldCampCutoff then
        inFieldCamp = true
        break
      end
    end
  end
end
local canTownSweep = nearTown and not inFieldCamp
  and freeLogSlots > (tuning.questLogTightSlots or 3)
  and (partner == nil or partnerFreeLogSlots > (tuning.questLogTightSlots or 3))

-- (Corrective pass 9, family V4, DR2-02: a portfolio
-- pre-pass stood here during the family's measurement
-- phase. Both of its arms, an out-of-hub admission for
-- batching Accepts and a scan batching term, were
-- measured and reverted within the family; the evidence
-- and the reasoning are in the V4 DR2-02 section of
-- docs/fix-corrective-pass-9.md. Nothing of the
-- mechanism remains in the landed tree.)

local candidates = {}
local candidateSet = {}
for qid, fact in pairs(facts) do
  -- Resolution gate (corrective pass 9, V5-D1; Rowan's
  -- candidate-formation amendment): a fact that can be
  -- admitted to the horizon resolves its deferred partner
  -- chain BEFORE any candidacy, tier, scan, or take logic
  -- reads its values or its classification. The town-sweep
  -- test immediately below reads duoBucket, and admission
  -- must reflect the resolved classification, including a
  -- chain-failure downgrade: a fact that appears eligible
  -- for the shared-only town-sweep rule can lose that
  -- classification on resolution, so resolution precedes
  -- the admission predicates, never follows insertion into
  -- the candidate set. A deferred fact is shared by
  -- construction, so the town-sweep arm of this test reads
  -- the pre-resolution bucket, which is the optimistic one;
  -- the gate fires, and the predicates below then read the
  -- resolved fact.
  if fact._deferredPartnerChain ~= nil
      and (pinnedSet[qid] or logSet[qid]
        or fact.cluster == hub or fact.giverInHub
        or qid == heldQuestId or qid == committedLeadQid
        or (canTownSweep and fact.kind == "Accept"
          and not fact.ownerPartner
          and fact.duoBucket == "shared")) then
    resolveDeferredPartnerChain(fact, ctx)
    perfInc("d1_resolved_candidate")
  end
  local inLog = logSet[qid] or (fact.ownerPartner and fact.logEntry ~= nil)
  local townSweepAccept = false
  if canTownSweep and not inLog and fact.kind == "Accept"
      and not fact.ownerPartner
      and (partner == nil or fact.duoBucket == "shared")
      and not fact.isExitBreadcrumb
      and fact.quest.dungeon_id == nil
      and fact.quest.giver_kind ~= "item"
      and fact.zoneId == player.zoneId
      and fact.x ~= nil and fact.y ~= nil
      and not fact.trivial
      and (fact.xpValue ~= nil or (fact.isBridge and fact.bridgeValue > 0)) then
    local ql = fact.quest.quest_level or fact.quest.level or 1
    local isOrange = hasCombatObjective(fact.quest) and (ql >= effLevel + 2)
    local staysInZone = true
    if fact.remainingPoints ~= nil then
      for ri = 1, #fact.remainingPoints do
        local rp = fact.remainingPoints[ri]
        if rp.zoneId ~= nil and rp.zoneId ~= player.zoneId then
          staysInZone = false
          break
        end
      end
    end
    if not isOrange and staysInZone
        and yardsInZone(player.zoneId, from.x, from.y, fact.x, fact.y,
          ctx.zoneDims, tuning) <= townSweepRadius then
      townSweepAccept = true
    end
  end
  if townSweepAccept then fact.townSweep = true end
  -- A pinned stop bypasses the hub filter: the pin is an explicit
  -- user choice, and plan 1.5 lists pinning as a hard invalidation
  -- trigger, so a pin outside the hub must still be shown. The
  -- bypass covers only the pinned quest; the trivial-bridge
  -- retention rule still applies to non-pinned trivial quests.
  if pinnedSet[qid] or inLog or fact.cluster == hub
      or fact.giverInHub or townSweepAccept
      or qid == heldQuestId or qid == committedLeadQid then
    -- The committed step stays admissible even when it is
    -- trivial (Grok lead hold): dropping it here is what lets
    -- the next replan lead with a different nearby accept.
    -- A cleanup-valued fact (family V4, DR2-04) is admitted
    -- on the same footing: the trivial bridge-retention test
    -- below would refuse it whenever its cluster holds a
    -- stronger bridge, but its admission is the frontier's
    -- valuation decision, not a bridge claim; the scan's
    -- detour bound is what governs whether it is taken.
    if pinnedSet[qid] or townSweepAccept
        or qid == committedLeadQid or fact.cleanupValued then
      candidates[#candidates + 1] = qid
      candidateSet[qid] = true
    elseif fact.trivial then
      local best = clusters[fact.cluster].bestBridge
      if fact.bridgeValue
          >= tuning.bridgeRetentionFraction * best then
        candidates[#candidates + 1] = qid
        candidateSet[qid] = true
      end
    else
      candidates[#candidates + 1] = qid
      candidateSet[qid] = true
    end
  end
end
if not partner and hub and next(pinnedSet) == nil and #candidates > 1 then
  scopePassingPickups(candidates, candidateSet, facts, hub, heldQuestId,
    committedLeadQid, freeLogSlots, tuning)
end
table.sort(candidates)

-- Turn-in precedence (fix pass 58 stage 2; Rowan Pass-Aware
-- Sequencing Contract R4/R5). Live specimens 3 and 3b: with a
-- dense block of in-progress quests around him, the plan led
-- with a ready turn-in priced as a one-way step, and skipping
-- it surfaced the next ready turn-in instead. The protected
-- local block is identified here, independently of the step
-- the planner would otherwise propose first: the local
-- player's own in-log, non-trivial field facts in the player's
-- zone among the horizon candidates. It qualifies under the
-- contract's provisional thresholds (Tuning
-- turnInBlockMinQuests distinct worthwhile quests, or one
-- quest with at least turnInBlockMinSeconds of estimated
-- remaining work, read off the fact's completion time).
-- Trivial work does not qualify: protection must not encompass
-- exhausted or materially inefficient work (R4). While the
-- block is protected, an out-of-block ready turn-in loses the
-- tight-log lead promotion in tierOf and pays a round-trip
-- price in the greedy loop below. Ordering and pricing only:
-- eligibility, pins, the ding promotion, and duo ownership
-- rules are untouched (a partner-owned turn-in is never
-- demoted by the local player's block, R8).
local turnInBlockSet = {}
local turnInBlockProtected = false
do
  local blockCount = 0
  local minQuests = tuning.turnInBlockMinQuests or 2
  local minSeconds = tuning.turnInBlockMinSeconds or 60
  for _, qid in ipairs(candidates) do
    local fact = facts[qid]
    if fact ~= nil and not fact.ownerPartner and not fact.exhaustedAwaitingReady
        and fact.logEntry ~= nil and fact.isField
        and not fact.trivial
        and fact.zoneId == player.zoneId
        and fact.x ~= nil and fact.y ~= nil then
      turnInBlockSet[qid] = fact
      blockCount = blockCount + 1
      if (fact.completion or 0) >= minSeconds then
        turnInBlockProtected = true
      end
    end
  end
  if blockCount >= minQuests then
    turnInBlockProtected = true
  end
end
-- A partial count can end the protection even before a finished
-- bit changes. Drop its precedence as soon as the witness expires.
if turnInBlockProtected then
  for _, work in pairs(turnInBlockSet) do work.protectedWork = true end
elseif committedLeadQid and snapshot.committedHorizon
    and snapshot.committedHorizon.currentStep
    and snapshot.committedHorizon.currentStep.protectedWork then
  committedLeadQid = nil
end
-- A turn-in leaves the block only when reaching it pulls the
-- traveller out of the current area: its destination is farther
-- than turnInBlockRadiusYards from refPos (the active route
-- position in the greedy loop, or player start at step 1). A
-- turn-in inside that radius stands right beside the player and
-- batches in place, so neither demotion nor round-trip pricing
-- applies to it.
-- Cross-zone (corrective pass 9, V2; DR-R2-06): a turn-in in
-- another zone than the player's is outside the block's area
-- by definition, and the same-zone-only form of this predicate
-- priced it as if it were beside the block. It leaves the
-- block exactly when the traveller is still in the block's
-- zone and must exit it to reach the turn-in. A route
-- position already outside the block's zone makes the
-- departure some other step's, and a turn-in back in the
-- block's zone is a return, not a departure.
local function turnInLeavesBlock(fact, refPos)
  if fact == nil or fact.kind ~= "TurnIn"
      or fact.ownerPartner
      or fact.x == nil or fact.y == nil then
    return false
  end
  local origin = refPos or from
  if origin == nil or origin.x == nil or origin.y == nil then
    return false
  end
  if fact.zoneId ~= player.zoneId then
    return origin.zoneId == player.zoneId
  end
  if origin.zoneId ~= fact.zoneId then
    return false
  end
  return yardsInZone(fact.zoneId, origin.x, origin.y, fact.x,
    fact.y, ctx.zoneDims, tuning)
    > (tuning.turnInBlockRadiusYards or 150)
end

local function hasUntakenLocalBlockWork()
  if not turnInBlockProtected then return false end
  for bqid in pairs(turnInBlockSet) do
    if candidateSet[bqid] then return true end
  end
  return false
end

-- Ready turn-in age and staleness (corrective pass 9, V2;
-- DR2-03). State stamps each ready local log entry with
-- readySince, the snapshot clock at its first ready
-- observation, and fact.logEntry is that entry. The age is
-- proven only when the stamp and the current clock are both
-- numbers and the stamp is not ahead of the clock; anything
-- else (partner facts, whose wire entries carry no stamp,
-- hand-built snapshots, a clock reset) reads as unknown and
-- earns no staleness treatment.
-- Paired planning (corrective pass 9, V2-F1): the stamp is
-- a local-only input. It never crosses the PartySync wire,
-- so on the owner's client a fact's age can be proven
-- while on the peer's client the same fact, rebuilt from
-- the wire record, reads unknown; the canonicalization
-- that makes the two clients derive one joint plan cannot
-- reconcile an input only one of them possesses, and the
-- V2-F1 specimens reproduce the two clients publishing
-- different joint plans for the same underlying progress
-- (the aged turn-in ordered ahead of a fresh one on the
-- owner's client, behind it on the peer's). Age-based
-- scheduling is therefore disabled in paired planning:
-- while a partner is present, no fact's age is proven, for
-- either seat, so both clients schedule from the common
-- inputs alone. Solo planning is unaffected. The rule sits
-- at this single read point, so the tier release and the
-- staleness credit, the mechanism's two faces, close
-- together; no partner age is invented, no local clock is
-- transmitted, and protocol 6 is untouched.
local function turnInReadyAge(fact)
  if partner ~= nil then
    return nil
  end
  local entry = fact.logEntry
  if entry == nil or type(entry.readySince) ~= "number" then
    return nil
  end
  local now = snapshot.timeSeconds
  if type(now) ~= "number" or entry.readySince > now then
    return nil
  end
  return now - entry.readySince
end

-- The staleness credit: zero inside the window, then
-- turnInStalenessRate seconds of price credit per second of
-- age past it, capped at turnInStalenessCapSeconds.
-- Monotonic non-decreasing in age by construction, and the
-- cap is the batching bound: regional work whose price
-- advantage over the turn-in exceeds the cap still goes
-- first, so the credit can never act as an unconditional
-- priority override.
local function turnInStalenessCredit(fact)
  local age = turnInReadyAge(fact)
  if age == nil then return 0 end
  local window = tuning.turnInStalenessAgeSeconds or 600
  if age <= window then return 0 end
  local credit = (age - window)
    * (tuning.turnInStalenessRate or 0.5)
  local cap = tuning.turnInStalenessCapSeconds or 600
  if credit > cap then credit = cap end
  return credit
end

local maxSteps = 1 + (tuning.horizonMaxNextSteps or 4)
local ordered = {}
local pos = { zoneId = player.zoneId, x = player.x, y = player.y }
-- Per-seat projected visited sets (corrective pass 9,
-- family V3, increment 2; DR-R2-09): the backtrack
-- penalty prices a seat's return against that seat's own
-- projected occupancy, so each seat's set is seeded with
-- that seat's own starting zone and marked independently
-- as takes route the seats. The single shared set this
-- replaces, seeded with the local zone only, priced the
-- partner's occupancy into the local seat's returns and
-- vice versa, and never seeded the partner's own start.
-- Simulated takes update these projected sets only;
-- nothing here writes to the snapshot's observed
-- regional history (increment 3), in either mode.
local visitedLocal = { [player.zoneId] = true }
local visitedPartner = {}
if partnerPos ~= nil and partnerPos.zoneId ~= nil then
  visitedPartner[partnerPos.zoneId] = true
end
-- Regional identity for the penalty's region
-- precondition: resolved from the shipped data through
-- the Regions module when it is loaded. When it is
-- absent (a harness that loads the Planner alone) every
-- region reads nil, a nil region never compares as a
-- shared identity, and the penalty keeps its raw-zone
-- form exactly.
local regionsMod = nil
if type(FG) == "table" then regionsMod = FG.Regions end
local function regionOfZone(zoneId)
  if regionsMod == nil or zoneId == nil then return nil end
  return regionsMod.RegionOf(zoneId, data)
end
-- The observed-history arm (increment 3): the local
-- seat's departed regions from the snapshot's regional
-- history, as a set. Read only while no partner record
-- is present: the read-point gate, the second independent
-- guard beside State's session lifecycle (which governs
-- accumulation and voids the value while a session is
-- admitted). An absent field reads as empty history, so
-- hand-built snapshots plan exactly as before; simulated
-- takes never write here, in either mode.
local historyDeparted = nil
if partner == nil then
  local hist = snapshot.regionalHistory
  if type(hist) == "table" and type(hist["local"]) == "table"
      and type(hist["local"].departed) == "table" then
    historyDeparted = {}
    for _, r in ipairs(hist["local"].departed) do
      historyDeparted[r] = true
    end
  end
end
-- One seat's backtrack test: the candidate zone differs
-- from the seat's route zone, the two are not one region
-- (the region precondition; under rule R the suppression
-- reaches exactly the zone pairs a single region joins),
-- and the seat already holds the candidate: in its
-- projected visited set (the raw-zone arm), or, for the
-- local seat in solo planning, in its observed departed
-- regions (the history arm, increment 3: a return to a
-- region the player observably left earlier, priced from
-- the second recompute on). The shared-step rule lives
-- at the call site: both seats are evaluated and the flat
-- charge applies once when either qualifies, never twice.
local function seatBacktracks(routePos, visited, candZone,
    candRegion, departed)
  if routePos == nil or candZone == nil then return false end
  if candZone == routePos.zoneId then return false end
  local routeRegion = nil
  if candRegion ~= nil then
    routeRegion = regionOfZone(routePos.zoneId)
    if routeRegion ~= nil and routeRegion == candRegion then
      return false
    end
  end
  if visited[candZone] == true then return true end
  return departed ~= nil and candRegion ~= nil
    and routeRegion ~= nil and departed[candRegion] == true
end
local prevCluster = nil

-- Partner route position (Council pass 2, P2-11): a step is
-- priced from its OWNER's geometry. Fact building prices a
-- partner fact's base travel from partnerPos, and tierOf reads
-- partnerPos for partner facts, but the ordering priced every
-- leg from the one shared route position above, seeded at the
-- canonical player and advanced by every take regardless of
-- owner, so a partner owned step's published price moved when
-- the canonical player moved and was invariant to the owner's
-- own position. The ordering therefore keeps a second route
-- position for the partner seat, seeded at partnerPos and
-- advanced only by partner owned takes, mirroring pos.
local partnerRoutePos = partnerPos
local function routePosFor(fact)
  if fact ~= nil and fact.ownerPartner
      and partnerRoutePos ~= nil then
    return partnerRoutePos
  end
  return pos
end

-- Ding-aware turn-in detection (fix pass 57): when ready same-zone
-- turn-ins push the player (or partner in duo) over xpMax, elevate
-- same-zone TurnIns to the top tier so the player dings and unlocks
-- the next level's quests immediately.
local dingTurnInActive = false
if type(player.xp) == "number" and type(player.xpMax) == "number"
    and player.xpMax > 0 then
  local readyXp = 0
  for _, qid in ipairs(candidates) do
    local f = facts[qid]
    if f ~= nil and f.kind == "TurnIn" and not f.ownerPartner
        and f.zoneId == player.zoneId then
      readyXp = readyXp + (f.xpValue or 0)
    end
  end
  if readyXp > 0 and player.xp + readyXp >= player.xpMax then
    dingTurnInActive = true
  end
end
if not dingTurnInActive and partner ~= nil
    and type(partner.xp) == "number" and type(partner.xpMax) == "number"
    and partner.xpMax > 0 then
  -- Readiness gate (corrective pass 2, DR4-11): a shared
  -- fact's partner XP share is collectible only when the
  -- partner's own log entry for the quest is ready to turn
  -- in, read from the one lifecycle classification
  -- (corrective pass 2 closure). The base arm summed the
  -- share for any shared TurnIn fact, so a mid-work
  -- partner's uncredited share could claim a ding neither
  -- seat would get; the first version of this gate then
  -- accepted objective completeness over an explicit false
  -- verdict, crediting a counts-exhausted partner the same
  -- way. Partner XP is never credited on an explicit false
  -- verdict: an exhausted entry is not ready here.
  -- Partner-owned TurnIn facts are hers by construction
  -- and keep their credit.
  local function partnerEntryReady(qid)
    local e = partnerLogMap and partnerLogMap[qid]
    if e == nil then return false end
    return lifecycleClass(quests[qid], e) == "ready"
  end
  local pReadyXp = 0
  for _, qid in ipairs(candidates) do
    local f = facts[qid]
    if f ~= nil and f.kind == "TurnIn"
        and (f.ownerPartner or f.duoBucket == "shared")
        and partnerPos ~= nil and f.zoneId == partnerPos.zoneId then
      if f.ownerPartner then
        pReadyXp = pReadyXp + (f.xpValue or 0)
      elseif partnerEntryReady(qid) then
        pReadyXp = pReadyXp + (f.partnerXpValue or 0)
      end
    end
  end
  if pReadyXp > 0 and partner.xp + pReadyXp >= partner.xpMax then
    dingTurnInActive = true
  end
end

local logTightSlots = tuning.questLogTightSlots or 3
local logTight = (freeLogSlots <= logTightSlots)
  or (partner ~= nil and partnerFreeLogSlots <= logTightSlots)
local curFreeLocal = freeLogSlots
local curFreePartner = partnerFreeLogSlots

-- Duo same-camp solo piggybacking (fix pass 57): keep shared quests
-- ahead of solo quests EXCEPT when a safe-level, non-breadcrumb,
-- known-XP solo quest sits right inside a shared camp (<= 150 yd)
-- so it is grabbed in passing without backtracking.
local piggybackSet = {}
if partner ~= nil then
  local sharedPts = {}
  for _, qid in ipairs(candidates) do
    local f = facts[qid]
    if f ~= nil and f.duoBucket == "shared"
        and f.zoneId ~= nil and f.x ~= nil and f.y ~= nil
        and not f.isExitBreadcrumb then
      local ql = f.quest.quest_level or f.quest.level or 1
      local orange = hasCombatObjective(f.quest) and (ql >= effLevel + 2)
      if not orange then
        sharedPts[#sharedPts + 1] = f
      end
    end
  end
  if #sharedPts > 0 then
    local piggyRadius = math.min(150, overlapRadius)
    for _, qid in ipairs(candidates) do
      local f = facts[qid]
      if f ~= nil and f.duoBucket == "solo"
          and f.xpValue ~= nil and not f.isExitBreadcrumb
          and f.zoneId ~= nil and f.x ~= nil and f.y ~= nil then
        local ql = f.quest.quest_level or f.quest.level or 1
        local orange = hasCombatObjective(f.quest) and (ql >= effLevel + 2)
        if not orange then
          for si = 1, #sharedPts do
            local sp = sharedPts[si]
            if sp.zoneId == f.zoneId
                and yardsInZone(f.zoneId, f.x, f.y, sp.x, sp.y,
                  ctx.zoneDims, tuning) <= piggyRadius then
              piggybackSet[qid] = true
              break
            end
          end
        end
      end
    end
  end
end

-- Unified priority tier shared by the greedy loop and Ordering
-- Polish (fix pass 57 / fp58 reconcile):
--   0 = In-town TurnIns at the active route position, plus
--       ding/tight-log TurnIns when no closer unfinished safe
--       in-log field objective sits in the current area and no
--       protected local block is abandoned
--   1 = In-town safe non-breadcrumb Accepts (full town sweep)
--   2 = Green/yellow field work, safe remote pickups & turn-ins
--   3 = Orange (+2/+3) combat camps
--   4 = Deferred outbound exit breadcrumbs
--   5 = Unknown-XP non-high-bridge quests
local townRadius = tuning.townBatchRadiusYards or 120
local localFieldRadius = tuning.localFieldSweepRadiusYards or 600
local function nearestFieldDistances(localOrigin)
  local nearLocal, nearPartner = nil, nil
  for _, qid in ipairs(candidates) do
    local f = facts[qid]
    if f ~= nil and f.isField and f.logEntry ~= nil
        and not f.isExitBreadcrumb
        and f.zoneId ~= nil and f.x ~= nil and f.y ~= nil then
      local qLevel = f.quest.quest_level or f.quest.level or 1
      local isOrange = hasCombatObjective(f.quest) and (qLevel >= effLevel + 2)
      if not isOrange then
        local refPos = f.ownerPartner and partnerPos or localOrigin
        if refPos ~= nil and f.zoneId == refPos.zoneId
            and refPos.x ~= nil and refPos.y ~= nil then
          local d = yardsInZone(f.zoneId, refPos.x, refPos.y, f.x, f.y,
            ctx.zoneDims, tuning)
          if d <= localFieldRadius then
            if f.ownerPartner then
              if nearPartner == nil or d < nearPartner then
                nearPartner = d
              end
            else
              if nearLocal == nil or d < nearLocal then
                nearLocal = d
              end
            end
          end
        end
      end
    end
  end
  return nearLocal, nearPartner
end
local nearestLocalFieldYards, nearestPartnerFieldYards =
  nearestFieldDistances(from)
local function pickupDetour(fact, origin)
  local function price(fromPoint, toPoint)
    return splitLeg(fromPoint, toPoint, nil, ctx, true, false)
  end
  local target = { zoneId = fact.zoneId, x = fact.x, y = fact.y }
  local approach = price(origin, target)
  if approach == nil then return nil end
  local bestId, direct, anchor = nil, nil, nil
  for qid, work in pairs(turnInBlockSet) do
    if candidateSet[qid] then
      local point = { zoneId = work.zoneId, x = work.x, y = work.y }
      local seconds = price(origin, point)
      if seconds ~= nil and (direct == nil or seconds < direct
          or (seconds == direct and qid < bestId)) then
        bestId, direct, anchor = qid, seconds, point
      end
    end
  end
  if anchor == nil then return nil end
  local continuation = price(target, anchor)
  if continuation == nil then return nil end
  return approach + continuation - direct, approach
end

-- Per-seat log membership for capacity accounting
-- (corrective pass 2, F6, DR-R1-09 / DR4-10): a seat's
-- free-slot counter may move only when the quest actually
-- enters or leaves THAT seat's log. duoBucket is a
-- progress-sharing classification, not a membership fact:
-- the classification-keyed accounting this replaces credited
-- a phantom slot to a seat that never held the turned-in
-- quest, and the predicate below spent it on an Accept the
-- game refuses. acceptTakesLocal / acceptTakesPartner name
-- the seats an Accept will actually occupy; a TurnIn frees
-- exactly the seats that hold the quest.
local function acceptTakesLocal(fact)
  return not fact.ownerPartner
    and logMap[fact.questId] == nil
end
local function acceptTakesPartner(fact)
  return partner ~= nil
    and (fact.ownerPartner or fact.duoBucket == "shared")
    and (partnerLogMap == nil
      or partnerLogMap[fact.questId] == nil)
end

-- The one authoritative log-capacity predicate (Gemini code
-- review pass A: hoisted above its first use so every site
-- shares it). Non-Accept facts always
-- fit; an Accept fits when every seat it will actually
-- occupy has a free slot (per-seat membership, F6).
local function logCapacityAllows(fact)
  if fact.kind ~= "Accept" then
    return true
  end
  if acceptTakesLocal(fact) and curFreeLocal <= 0 then
    return false
  end
  if acceptTakesPartner(fact) and curFreePartner <= 0 then
    return false
  end
  return true
end

-- Same-zone non-TurnIn work presence (computed once from the full
-- candidate set before greedy takes shrink it): a same-zone
-- non-combat TurnIn marked isExitBreadcrumb (> 300 yd away) is only
-- deferred behind remaining non-TurnIn work in that same zone, never
-- behind a cross-zone departure that would force a round-trip back.
local sameZoneNonTurnInLocal = false
local sameZoneNonTurnInPartner = false
for _, cqid in ipairs(candidates) do
  local cf = facts[cqid]
  if cf ~= nil and cf.kind ~= "TurnIn" then
    local canTake = logCapacityAllows(cf)
    if canTake then
      if cf.ownerPartner then
        if partnerPos ~= nil and cf.zoneId == partnerPos.zoneId then
          sameZoneNonTurnInPartner = true
        end
      else
        if cf.zoneId == player.zoneId then
          sameZoneNonTurnInLocal = true
        end
      end
    end
  end
end

local staticTierCache = {}
local function tierOf(fact, localOrigin, nearLocalArg, nearPartnerArg, blockActive)
  -- Ownership (final review fix, P2-8 duo case): the protected
  -- block is the local player's own work (the block set above
  -- admits only non-partner facts), so its demotion can only
  -- ever apply to the local player's own pickups. A
  -- partner-owned Accept is excluded here, mirroring the block
  -- set's own condition: one player's deferral must not
  -- suppress the partner's independently useful action (R8),
  -- and the partner's pickup falls through to the ordinary
  -- at-feet Accept rule below, whose nearStart is already
  -- measured from the partner's position.
  local dynamicPickup = fact.kind == "Accept" and turnInBlockProtected
    and not fact.ownerPartner
    and ctx.zoneDims ~= nil and not pinnedSet[fact.questId]
    and (partner == nil or not nearTown)
  if fact.kind ~= "TurnIn" and not dynamicPickup then
    local cached = staticTierCache[fact]
    if cached ~= nil then return cached end
  end
  local unknownLow = false
  if fact.xpValue == nil then
    local best = clusters[fact.cluster].bestBridge
    local highBridge = fact.bridgeValue > 0
      and fact.bridgeValue >= tuning.bridgeRetentionFraction * best
    if not highBridge then unknownLow = true end
  end
  local qLevel = fact.quest.quest_level or fact.quest.level or 1
  local isOrangeCombat = fact.kind ~= "TurnIn" and hasCombatObjective(fact.quest)
    and (qLevel >= effLevel + 2)
  local origin = localOrigin or from
  local startRefPos = fact.ownerPartner and partnerPos or from
  local startYards = nil
  if startRefPos ~= nil and fact.zoneId == startRefPos.zoneId
      and fact.x ~= nil and fact.y ~= nil
      and startRefPos.x ~= nil and startRefPos.y ~= nil then
    startYards = yardsInZone(fact.zoneId, startRefPos.x, startRefPos.y,
      fact.x, fact.y, ctx.zoneDims, tuning)
  end
  local refPos = fact.ownerPartner and partnerPos or origin
  local refYards = startYards
  if fact.kind == "TurnIn" and refPos ~= startRefPos then
    refYards = nil
    if refPos ~= nil and fact.zoneId == refPos.zoneId
        and fact.x ~= nil and fact.y ~= nil
        and refPos.x ~= nil and refPos.y ~= nil then
      refYards = yardsInZone(fact.zoneId, refPos.x, refPos.y, fact.x, fact.y,
        ctx.zoneDims, tuning)
    end
  end
  local nearStart = startYards ~= nil and startYards <= townRadius
  local nearTurnIn = nearStart and (refYards ~= nil and refYards <= townRadius)
  -- Per-owner field distances, read with explicit branches
  -- (Gemini code review pass A): a nil distance is
  -- meaningful here (the seat has no qualifying nearby
  -- field work, which releases the elevation gates below),
  -- and the and/or forms replaced it twice over: a live
  -- nil (all nearby field work already taken) fell back to
  -- the plan-static distance, and a partner nil fell back
  -- to the LOCAL seat's distance. With a live origin the
  -- live value governs, nil included; without one (the
  -- ordering polish fallback) the plan-static value does.
  local nearLocalUse = nearLocalArg
  if localOrigin == nil then
    nearLocalUse = nearestLocalFieldYards
  end
  local nearPartnerUse = nearPartnerArg
  if localOrigin == nil then
    nearPartnerUse = nearestPartnerFieldYards
  end
  local nearFieldYards = nearLocalUse
  if fact.ownerPartner then
    nearFieldYards = nearPartnerUse
  end
  local startNearField = nearestLocalFieldYards
  if fact.ownerPartner then
    startNearField = nearestPartnerFieldYards
  end
  -- Block guard (fix pass 62): blockActive is the live
  -- per-iteration state the greedy loop passes (false once
  -- the block work has been taken); only a caller that passes
  -- no live state (the ordering polish fallback) falls back to
  -- the plan-static turnInBlockProtected. The old and/or form
  -- let a false blockActive fall through to the static flag,
  -- so the turn-in demotion outlived the block that justified
  -- it and a ding turn-in stayed demoted after its block was
  -- already in the plan.
  local blockGuard = blockActive
  if blockGuard == nil then blockGuard = turnInBlockProtected end
  local elevateRemoteTurnIn = (dingTurnInActive or logTight)
    and fact.zoneId == player.zoneId
    and (startNearField == nil
      or (startYards ~= nil and startYards <= startNearField))
    and (nearFieldYards == nil
      or (refYards ~= nil and refYards <= nearFieldYards))
  local deferExitBreadcrumb = fact.isExitBreadcrumb
  -- In a priced visit, a long trip out and back competes with other
  -- departures even when its reward is at the giver. Held field work
  -- and short excursions keep their ordinary priority.
  if ctx.forecastVisits and fact.kind == "Accept" and not fact.isClassMilestone
      and not fact.quest.dungeon_id and fact.zoneId == fact.quest.turnin_zone_id
      and fact.remainingTravel and tuning.carryMinLegSeconds
      and fact.remainingTravel >= tuning.carryMinLegSeconds then
    for _, point in ipairs(fact.remainingPoints or {}) do
      if point.zoneId ~= fact.zoneId then deferExitBreadcrumb = true break end
    end
  end
  if deferExitBreadcrumb and fact.kind == "TurnIn"
      and refPos ~= nil and fact.zoneId ~= nil
      and fact.zoneId == refPos.zoneId then
    -- Per-owner flag, read with an explicit branch
    -- (Gemini code review pass A): the and/or form fell
    -- through to the LOCAL flag whenever the partner flag
    -- was false, so purely local same-zone work deferred
    -- a partner-owned exit-breadcrumb turn-in.
    local hasSameZoneWork = sameZoneNonTurnInLocal
    if fact.ownerPartner then
      hasSameZoneWork = sameZoneNonTurnInPartner
    end
    if not hasSameZoneWork then
      deferExitBreadcrumb = false
    end
  end
  -- Staleness release (corrective pass 9, V2; DR2-03): a
  -- ready turn-in whose deferral age is proven and past the
  -- staleness window is no longer deferred as an exit
  -- breadcrumb; it tiers as ordinary work and competes on
  -- price, with the bounded staleness credit in scanBest.
  -- TurnIn facts only: whether a deferred Accept may age
  -- out the same way is DR2-05's question, registered
  -- deferred as DF-02, and is not decided here.
  if deferExitBreadcrumb and fact.kind == "TurnIn" then
    local age = turnInReadyAge(fact)
    if age ~= nil
        and age >= (tuning.turnInStalenessAgeSeconds or 600) then
      deferExitBreadcrumb = false
    end
  end
  local phaseTier
  if fact.directFinish and fact.cluster == hub and not blockGuard then
    phaseTier = 0
  elseif unknownLow then
    phaseTier = 5
  elseif deferExitBreadcrumb then
    phaseTier = 4
  elseif isOrangeCombat then
    phaseTier = 3
  elseif fact.kind == "TurnIn"
      and (nearTurnIn
        or (elevateRemoteTurnIn
          and not (blockGuard
            and turnInLeavesBlock(fact, origin)))) then
    -- Merged elevation rule (fix pass 58 reconcile, extended for
    -- dynamic route position). A remote TurnIn reaches tier 0
    -- through the ding/tight-log arms only when BOTH gates pass
    -- at the current route position: the sweep gate (no nearer
    -- unfinished safe in-log field objective for this owner) and
    -- the block gate (an active protected local block is not
    -- abandoned for a distant turn-in; turnInLeavesBlock is false
    -- for partner-owned turn-ins, R8). nearTurnIn (the turn-in is
    -- right here at the current position) always leads (R5/R7).
    phaseTier = 0
    if partner == nil and dingTurnInActive and nearTurnIn
        and player.xp + (fact.xpValue or 0) >= player.xpMax then
      phaseTier = -1
    end
  elseif dynamicPickup and blockGuard then
    -- The detour is priced in duo as well as solo (final
    -- review fix, P2-8 second question). dynamicPickup now
    -- excludes partner-owned facts, so every fact reaching
    -- this branch is the local player's own, and origin is
    -- the local route position with the local pricing context
    -- active at every tierOf call site: the detour carries
    -- the same owner-priced basis as the solo rule (Pass 1)
    -- and the P2-11 ownership pricing. The old solo-only
    -- computation left the detour nil in duo, so a local
    -- at-feet pickup demoted on an unproved detour that was
    -- never actually measured.
    local detour, approach = pickupDetour(fact, origin)
    local bound = tuning.protectedPickupDetourSeconds or 10
    if detour == nil or detour > bound then
      phaseTier = 3.5
    elseif fact.quest.giver_kind ~= "item" and approach <= bound then
      phaseTier = 1
    else
      phaseTier = 2
    end
  elseif fact.kind == "Accept" and fact.quest.giver_kind ~= "item"
      and (nearStart or fact.townSweep) then
    phaseTier = 1
  else
    phaseTier = 2
  end
  local res = phaseTier
  if partner ~= nil then
    local duoTier = 2
    -- Finish a nearby hand-in when the other seat just cashed it.
    -- The remote completion does not move this player's character.
    local active = snapshot.committedHorizon and snapshot.committedHorizon.currentStep
    local finishingHere = active and active.questId == fact.questId
      and active.stepKind == "TurnIn" and phaseTier == 0 and nearTurnIn
      and fact.kind == "TurnIn" and not fact.ownerPartner and partner.completedQuests
      and partner.completedQuests[fact.questId]
    if fact.duoBucket == "shared" or piggybackSet[fact.questId] or finishingHere then
      duoTier = 0
    elseif fact.duoBucket == "catchup" and catchUpActive
        and fact.assignee == lowerName then
      duoTier = 1
    end
    res = duoTier * 10 + phaseTier
  end
  if fact.kind ~= "TurnIn" and not dynamicPickup then
    staticTierCache[fact] = res
  end
  return res
end

-- Partner pricing context (fix pass 45, P1.4c).
local partnerCtxSaved = nil
local function enterPartnerCtx(fact, forcePartner)
  if fact == nil or (not fact.ownerPartner and not forcePartner)
      or partnerFlightPaths == nil then
    return nil
  end
  if partnerCtxSaved ~= nil then return nil end
  partnerCtxSaved = {
    flightPaths = ctx.flightPaths,
    snapshot = ctx.snapshot,
    hearthSpent = ctx.hearthSpent,
    hearthSpentAt = ctx.hearthSpentAt,
    shortcutSpentAt = ctx.shortcutSpentAt,
  }
  ctx.flightPaths = partnerFlightPaths
  ctx.snapshot = partnerPricingSnap or ctx.snapshot
  ctx.hearthSpent = ctx.partnerHearthSpent or false
  ctx.hearthSpentAt = ctx.partnerHearthSpentAt
  ctx.shortcutSpentAt = ctx.partnerShortcutSpentAt
  -- Seat-map invariant (Gemini pass B round 2): inside
  -- either orientation, ctx.shortcutSpentAt is the ACTIVE
  -- seat's spent map and ctx.partnerShortcutSpentAt is
  -- the OTHER seat's, because the pricing views overlay
  -- each snapshot seat from its own field. Round 1's enter
  -- left both fields holding the partner seat's map, so
  -- during partner pricing the local seat's spends were
  -- invisible and the partner seat's spends were read as
  -- both seats'. The incoming active map (the local
  -- seat's) becomes the other-seat field here.
  ctx.partnerShortcutSpentAt = partnerCtxSaved.shortcutSpentAt
  return partnerCtxSaved
end
local function exitPartnerCtx(saved)
  if saved == nil then return end
  ctx.partnerHearthSpent = ctx.hearthSpent
  ctx.partnerHearthSpentAt = ctx.hearthSpentAt
  -- Both root maps derive from the CURRENT fields, not
  -- the saved references: spend overlays replace tables,
  -- so the maps the context leaves behind are the ones
  -- the fields hold now (the active field holds the
  -- partner seat's map, the other field the local
  -- seat's).
  local partnerMap = ctx.shortcutSpentAt
  local localMap = ctx.partnerShortcutSpentAt
  ctx.partnerShortcutSpentAt = partnerMap
  ctx.flightPaths = saved.flightPaths
  ctx.snapshot = saved.snapshot
  ctx.hearthSpent = saved.hearthSpent
  ctx.hearthSpentAt = saved.hearthSpentAt
  ctx.shortcutSpentAt = localMap
  partnerCtxSaved = nil
end
local function legFromPos(qid, posArg, noHearth, forcePartner)
  local fact = facts[qid]
  -- Eval trace record (step D3.2): the approach evaluation
  -- is identified at entry, in root orientation (this
  -- function's own partner-context swap happens below), by
  -- its endpoints, the hearth variant flag, and the pricing
  -- state's exact and capability forms; the result lands
  -- before the return. openLeg tells the legSeconds seam
  -- this evaluation is already recorded.
  local et = Planner.evalTrace
  local trec = nil
  if et ~= nil then
    trec = {
      kind = "approach", phase = et.phase,
      -- A shared quest can price both approaches from one point.
      -- Its owner alone does not identify the traveller.
      partnerPrice = (partnerPricingSnap and (ctx.snapshot == partnerPricingSnap
        or fact.ownerPartner or forcePartner)) and 1 or 0,
      position = et.position, qid = qid,
      owner = fact.ownerPartner and 1 or 0,
      fromZ = posArg.zoneId, fromX = posArg.x,
      fromY = posArg.y,
      toZ = fact.zoneId, toX = fact.x, toY = fact.y,
      toDun = fact.dropDungeonId,
      noHearth = noHearth and 1 or 0,
      hs = ctx.hearthSpent and 1 or 0,
      phs = ctx.partnerHearthSpent and 1 or 0,
      exact = Planner.spellMapKey(ctx.shortcutSpentAt)
        .. "|" .. Planner.spellMapKey(
          ctx.partnerShortcutSpentAt)
        .. "@" .. tostring(ctx.shortcutElapsed or 0),
      cap = Planner.capabilityPairSig(snapshot,
        ctx.shortcutSpentAt, ctx.partnerShortcutSpentAt,
        ctx.shortcutElapsed or 0, tuning),
    }
    et.records[#et.records + 1] = trec
    et.openLeg = trec
  end
  if fact.hubPickup and not forcePartner
      and posArg.zoneId == fact.zoneId
      and posArg.x ~= nil and posArg.y ~= nil then
    local g = groundSeconds(posArg.zoneId, posArg.x, posArg.y,
      fact.x, fact.y, tuning.groundFactorOpen, tuning,
      ctx.zoneDims, effectiveGroundSpeed(ctx))
    if trec ~= nil then
      trec.leg, trec.method = g, "ground"
      et.openLeg = nil
    end
    return g, "ground", nil, 0
  end
  local savedPartner = enterPartnerCtx(fact, forcePartner)
  local savedSpent = nil
  local savedSpentAt = nil
  if noHearth then
    savedSpent = ctx.hearthSpent
    savedSpentAt = ctx.hearthSpentAt
    ctx.hearthSpent = true
    ctx.hearthSpentAt = ctx.shortcutElapsed or 0
  end
  -- Both owners retain the original destination, including the
  -- dungeon marker, as the starting point for the remaining legs.
  local leg, method, fx, pen = legSeconds(posArg,
    fact.remainingFrom, fact.quest, ctx, true)
  if noHearth then
    ctx.hearthSpent = savedSpent
    ctx.hearthSpentAt = savedSpentAt
  end
  exitPartnerCtx(savedPartner)
  if trec ~= nil then
    trec.leg, trec.method, trec.fx = leg, method,
      Planner.fxDigest(fx)
    et.openLeg = nil
  end
  if leg ~= nil and method == "dungeon" and fact.kind == "Accept"
      and fact.quest.dungeon_id ~= nil then
    local mode = jointModes[fact.quest.dungeon_id] or "Off"
    if mode == "Pickup" then
      if trec ~= nil then trec.modeBlocked = 1 end
      return nil, nil
    end
  end
  return leg, method, fx, pen
end
local function removeCandidate(qid)
  candidateSet[qid] = nil
  for i = 1, #candidates do
    if candidates[i] == qid then
      table.remove(candidates, i)
      break
    end
  end
end
local function take(qid)
  local fact = facts[qid]
  if exclusiveBlocked(fact) or not logCapacityAllows(fact) then return false end
  if Planner.evalTrace ~= nil then
    local et = Planner.evalTrace
    et.records[#et.records + 1] = { kind = "takeBegin",
      phase = et.phase, position = et.position, qid = qid }
  end
  local savedPartner = enterPartnerCtx(fact)
  local leg, method, legFx, legPen = legFromPos(qid,
    routePosFor(fact))
  if leg == nil then
    exitPartnerCtx(savedPartner)
    return false
  end
  local legB, methodB, fxB, penB = nil, nil, nil, nil
  if method == "hearth" and not hearthSpentNow(ctx) then
    legB, methodB, fxB, penB = legFromPos(qid,
      routePosFor(fact), true)
  end
  local chosenLeg, chosenMethod, remaining, chainUsedHearth,
      fxUsed, approachFx, itineraryPen =
    chooseApproachAndChain(leg, method, legB, methodB,
      fact.remainingPoints or {},
      fact.remainingFrom or
        { zoneId = fact.zoneId, x = fact.x, y = fact.y },
      fact.quest, ctx, legFx, fxB, legPen, penB)
  if chosenLeg == nil then
    exitPartnerCtx(savedPartner)
    return false
  end
  -- Joint arrival (corrective pass 9, V5; DR-R4-11): a
  -- shared step is taken only when the partner's
  -- independent approach from her route position, priced
  -- under her own travel facts, also reaches the
  -- destination. The published approach becomes the later
  -- of the two arrivals and carries the determining
  -- seat's method. Both seats travel their approaches in
  -- all cases, so her resource spends commit below
  -- whether or not her leg determines the price; the
  -- local seat's own hearth commit stays keyed on the
  -- local leg's method, captured here before the joint
  -- stamp replaces it.
  local herLeg, herMethod, herFx, herPen = nil, nil, nil, nil
  local localChosenMethod = chosenMethod
  if fact.duoBucket == "shared" and not fact.ownerPartner
      and partnerRoutePos ~= nil then
    herLeg, herMethod, herFx, herPen = legFromPos(qid,
      partnerRoutePos, nil, true)
    if herLeg == nil then
      exitPartnerCtx(savedPartner)
      return false
    end
    -- Her remaining chain (corrective pass 9, V5 Stage F;
    -- DR-R4-11's remaining half): the chain above priced
    -- under the canonical seat's facts alone, so the taken
    -- step republished the canonical chain even though the
    -- approach now folds her arrival. Her itinerary runs
    -- through frontierItinerary under her own context
    -- (the full partner swap legFromPos uses), her
    -- approach becomes the chain-aware one that machinery
    -- chooses, and the step's remaining chain becomes the
    -- later of the two seats' chains. A chain she cannot
    -- travel refuses the take, as her approach already
    -- did: the pair cannot execute the step together.
    if #(fact.remainingPoints or {}) > 0 then
      local savedP = enterPartnerCtx(fact, true)
      local cT, cM, cTotal, _, _, cFx, cPen =
        Planner.frontierItinerary(herLeg, herMethod,
          partnerRoutePos,
          fact.remainingFrom or
            { zoneId = fact.zoneId, x = fact.x, y = fact.y },
          fact.quest, ctx, fact.remainingPoints)
      exitPartnerCtx(savedP)
      if cT == nil then
        exitPartnerCtx(savedPartner)
        return false
      end
      if cTotal ~= nil then
        herLeg, herMethod, herFx = cT, cM, cFx
        herPen = cPen or herPen
        if cTotal > remaining then remaining = cTotal end
      end
    end
    if herLeg > chosenLeg then
      chosenLeg = herLeg
      chosenMethod = herMethod
      itineraryPen = herPen or 0
    end
  end
  -- Chronology convention (corrective pass 3, G1): the
  -- state a taken step commits is the state its IMMEDIATE
  -- action produces. The approach's hearth spend commits
  -- (the Pass B resource-effects contract for immediate
  -- actions); a hearth the step's projected future
  -- itinerary would spend (chainUsedHearth) does NOT: the
  -- itinerary is a projection, not an execution, and its
  -- spends must not leak into later candidates' resource
  -- pools. The same boundary governs the clock below.
  if localChosenMethod == "hearth" then
    markHearthSpent(ctx)
  end
  if herMethod == "hearth" then
    ctx.partnerHearthSpent = true
    ctx.partnerHearthSpentAt = ctx.shortcutElapsed or 0
  end
  -- Shortcut spend commit (Gemini pass B, round 2
  -- effects): every cast the chosen APPROACH spends is
  -- committed, each to its CASTER's seat, at the horizon
  -- elapsed instant of the cast. The two ctx fields are in
  -- the pricing snapshot's orientation here (the active
  -- seat's map and the other seat's), so the apply runs
  -- unswapped; exitPartnerCtx below writes both maps back
  -- to their root fields. Round 1 committed only the
  -- first spell, and committed it to the quest owner's
  -- seat regardless of who cast it. A later step prices a
  -- spell again only once the modeled elapsed time covers
  -- its cooldown from its most recent cast. Corrective
  -- pass 3 (G1) narrows the committed list from the full
  -- itinerary effects (fxUsed) to the approach's own
  -- (approachFx): casts the projected itinerary would make
  -- after the immediate action are projections, and
  -- committing them pre-spent later candidates' cooldowns
  -- (DR3-03).
  if approachFx ~= nil then
    ctx.shortcutSpentAt, ctx.partnerShortcutSpentAt =
      Planner.fxApply(ctx.shortcutSpentAt,
        ctx.partnerShortcutSpentAt, approachFx,
        ctx.shortcutElapsed or 0, false)
  end
  if herFx ~= nil then
    -- Her approach casts were priced under her pricing
    -- snapshot, whose seats are swapped relative to the
    -- root maps, so the apply runs swapped (V5; DR-R4-11).
    ctx.shortcutSpentAt, ctx.partnerShortcutSpentAt =
      Planner.fxApply(ctx.shortcutSpentAt,
        ctx.partnerShortcutSpentAt, herFx,
        ctx.shortcutElapsed or 0, true)
  end
  exitPartnerCtx(savedPartner)
  -- The modeled clock advances by the immediate action's
  -- duration only (corrective pass 3, G1): the remaining
  -- itinerary's duration is priced into this step's own
  -- published total, but the prefix state the NEXT
  -- candidate is priced against has only lived the
  -- approach, so cooldowns release on the approach clock,
  -- not the itinerary clock (DR3-02).
  ctx.shortcutElapsed = (ctx.shortcutElapsed or 0) + chosenLeg
  fact.orderedTravel = chosenLeg
  fact.travelMethod = chosenMethod or "ground"
  fact.remainingTravel = remaining
  fact.travelPenalty = itineraryPen or 0
  -- Per-seat approach methods (corrective pass 9, V5
  -- Stage F; DR-R4-11 publication): the joint method above
  -- is the determining seat's; each seat's own modeled
  -- approach method is stamped beside it, keyed by player
  -- name, so Init publishes each client the instruction
  -- its own approach was priced with. The ordering polish
  -- replaces the stamp with its re-simulation's methods
  -- when it applies a new order.
  if fact.duoBucket == "shared" and not fact.ownerPartner
      and herMethod ~= nil and partner ~= nil
      and partner.name ~= nil
      and player ~= nil and player.name ~= nil then
    fact.approachMethods = {
      [player.name] = localChosenMethod,
      [partner.name] = herMethod,
    }
  end
  if fact.quest.exclusive_group_id ~= nil
      and fact.logEntry == nil then
    committedExclusive[fact.quest.exclusive_group_id] = true
  end
  local beforeLocal, beforePartner = curFreeLocal, curFreePartner
  if fact.kind == "Accept" then
    -- Per-seat membership (F6): consume a slot only on a
    -- seat that does not already hold the quest and will
    -- actually take it.
    if acceptTakesLocal(fact) then
      curFreeLocal = math.max(0, curFreeLocal - 1)
    end
    if acceptTakesPartner(fact) then
      curFreePartner = math.max(0, curFreePartner - 1)
    end
  elseif fact.kind == "TurnIn" then
    -- Per-seat membership (F6): free a slot only on a seat
    -- that holds the quest. A shared TurnIn for a quest one
    -- seat never held frees only the holding seat.
    if not fact.ownerPartner and logMap[fact.questId] ~= nil then
      curFreeLocal = math.min(maxLogSlots, curFreeLocal + 1)
    end
    if partner ~= nil
        and (fact.ownerPartner or fact.duoBucket == "shared")
        and partnerLogMap ~= nil
        and partnerLogMap[fact.questId] ~= nil then
      curFreePartner = math.min(maxLogSlots, curFreePartner + 1)
    end
  end
  fact.localSlotChange = curFreeLocal - beforeLocal
  fact.partnerSlotChange = curFreePartner - beforePartner
  ordered[#ordered + 1] = fact
  if Planner.evalTrace ~= nil then
    local et = Planner.evalTrace
    et.records[#et.records + 1] = { kind = "take",
      phase = et.phase, position = et.position, qid = qid,
      leg = chosenLeg, method = chosenMethod,
      remaining = remaining, fx = Planner.fxDigest(fxUsed) }
  end
  removeCandidate(qid)
  if fact.x ~= nil and fact.y ~= nil then
    local dest = { zoneId = fact.zoneId,
      x = fact.x, y = fact.y }
    if fact.duoBucket == "shared"
        and partnerRoutePos ~= nil then
      -- Shared-action exit (DR4-13, exit half): a "Both"
      -- step is executed by the two seats together, so
      -- both route positions end at its destination. The
      -- pre-fix shape advanced only the canonical seat's
      -- position, and the partner's next own step was
      -- priced from where the partner stood before the
      -- shared action, as if the partner had not moved
      -- (the Round 4 reconciliation's executed specimen:
      -- a partner Accept priced at 247.92 s from the
      -- pre-shared position instead of from the shared
      -- objective both seats were standing on).
      partnerRoutePos = dest
      pos = dest
    elseif fact.ownerPartner then
      partnerRoutePos = dest
    else
      pos = dest
    end
  end
  -- Per-seat projected marking (V3, increment 2): the
  -- take routes the acting seat (a shared take routes
  -- both seats to the shared destination, mirroring the
  -- position update above), so the destination zone joins
  -- exactly the routed seats' projected sets.
  local takenZone = routePosFor(fact).zoneId
  if takenZone ~= nil then
    if fact.duoBucket == "shared" and not fact.ownerPartner
        and partnerRoutePos ~= nil then
      visitedLocal[takenZone] = true
      visitedPartner[takenZone] = true
    elseif fact.ownerPartner then
      visitedPartner[takenZone] = true
    else
      visitedLocal[takenZone] = true
    end
  end
  prevCluster = fact.cluster
  return true
end
local hearthSpent0 = ctx.hearthSpent
local partnerHearthSpent0 = ctx.partnerHearthSpent
-- The polish's shortcut simulations start from the
-- pre-greedy state (Gemini pass B), which the ctx literal
-- fixes as no spends and zero elapsed; the polish sites
-- below use those literals directly rather than captures,
-- because Plan has no registers to spare for three more
-- long-lived locals.
if Planner.evalTrace ~= nil then
  Planner.evalTrace.phase = "prepass"
end
if snapshot.pinnedStops then
  for i = 1, #snapshot.pinnedStops do
    local qid = snapshot.pinnedStops[i]
    if candidateSet[qid] and #ordered < maxSteps
        and legFromPos(qid, routePosFor(facts[qid])) ~= nil then
      take(qid)
    end
  end
end
-- Retention lead (Council Pass 4): a held quest whose price
-- beat the picked hub's cheapest step is taken before the
-- greedy loop, in the position the pin pre-pass gives explicit
-- user choices, so the ordering prices it as the lead with the
-- full chain machinery. Real pins still take first.
if heldLead and heldQuestId ~= nil and candidateSet[heldQuestId]
    and #ordered < maxSteps then
  take(heldQuestId)
end
-- Committed-lead take (Grok lead hold, combined tree): while
-- the material facts are unchanged, the committed step is
-- taken before the greedy scan, after pins and after a hold
-- that won its price test, so a position-only replan cannot
-- lead with a different quest. The take keys on the same
-- committedLeadQid and the same plannedFactsSig signature as
-- the in-scan continuity override in the greedy loop; the
-- override remains for orderings that reach the scan with an
-- empty order without the take firing. The ordering polish
-- treats the held quest as a barrier (below).
if committedLeadQid ~= nil and #ordered == 0
    and candidateSet[committedLeadQid]
    and facts[committedLeadQid] ~= nil
    and legFromPos(committedLeadQid,
      routePosFor(facts[committedLeadQid])) ~= nil then
  take(committedLeadQid)
end
local hearthSweepMaxSecs = tuning.hearthLocalFieldMaxSeconds or 120
local hearthMinRetreatSecs = tuning.hearthAbandonMinRetreatSeconds or 90
if Planner.evalTrace ~= nil then
  Planner.evalTrace.phase = "greedy"
end
while #ordered < maxSteps and #candidates > 0 do
  if Planner.evalTrace ~= nil then
    Planner.evalTrace.position = #ordered
  end
  local sweepSpeed = effectiveGroundSpeed(ctx)
  local nearLocalPos, nearPartnerPos = nearestFieldDistances(pos)
  local blockActive = hasUntakenLocalBlockWork()
  local abandonCache = nil
  local function hearthAbandonPenaltyFor(fact, factTier)
    local cacheKey = (fact.ownerPartner and 1000 or 0) + factTier
    if abandonCache ~= nil and abandonCache[cacheKey] ~= nil then
      return abandonCache[cacheKey]
    end
    local penalty = 0
    local ownerSnap = fact.ownerPartner and partner or snapshot
    local hLoc = ownerSnap and ownerSnap.hearthstoneLocation or nil
    -- The abandoned field work is measured from the step
    -- owner's own route position (P2-11), like its leg.
    local origin = routePosFor(fact)
    if hLoc ~= nil and hLoc.zoneId ~= nil and origin.zoneId ~= nil
        and origin.x ~= nil and origin.y ~= nil then
      for _, oqid in ipairs(candidates) do
        local of = facts[oqid]
        if of ~= nil and of.isField and of.logEntry ~= nil
            and (of.ownerPartner == fact.ownerPartner)
            and of.zoneId == origin.zoneId
            and of.x ~= nil and of.y ~= nil
            and not exclusiveBlocked(of)
            and tierOf(of, pos, nearLocalPos, nearPartnerPos, blockActive)
              <= factTier then
          local dNow = groundSeconds(origin.zoneId, origin.x,
            origin.y, of.x, of.y, tuning.groundFactorOpen, tuning,
            ctx.zoneDims, sweepSpeed)
          if dNow <= hearthSweepMaxSecs then
            local retreat
            if hLoc.zoneId == origin.zoneId
                and hLoc.x ~= nil and hLoc.y ~= nil then
              local dHearth = groundSeconds(origin.zoneId,
                hLoc.x, hLoc.y, of.x, of.y,
                tuning.groundFactorOpen, tuning,
                ctx.zoneDims, sweepSpeed)
              retreat = dHearth - dNow
            else
              retreat = 600
            end
            if retreat >= hearthMinRetreatSecs and retreat > penalty then
              penalty = retreat
            end
          end
        end
      end
    end
    if abandonCache == nil then abandonCache = {} end
    abandonCache[cacheKey] = penalty
    return penalty
  end
  -- One greedy scan over the remaining candidates, returning
  -- the winning quest and its tier. excludeQid skips one
  -- candidate for this scan only; the hold precedence rule
  -- below uses it to keep a membership-only held quest out of
  -- the lead pick without removing it from the horizon.
  local function scanBest(excludeQid)
    local bestId = nil
    local bestTier = nil
    local bestCost = nil
    local bestTravel = nil
    for _, qid in ipairs(candidates) do
      if qid ~= excludeQid then
    local fact = facts[qid]
    local orderZone = fact.zoneId
    local travel, travelMethod = nil, nil
    local localMethod = nil
    if not exclusiveBlocked(fact) and logCapacityAllows(fact) then
      travel, travelMethod = legFromPos(qid, routePosFor(fact))
      localMethod = travelMethod
      if travel ~= nil and fact.duoBucket == "shared"
          and not fact.ownerPartner
          and partnerRoutePos ~= nil then
        -- Joint arrival (corrective pass 9, V5; DR-R4-11):
        -- a shared candidate ranks on the later of the two
        -- seats' independent approaches, hers priced from
        -- her route position under her own travel facts.
        -- No route for her means the candidate cannot be
        -- taken as shared work at all. The hearth abandon
        -- penalty below stays keyed on the LOCAL leg's
        -- method: it prices this seat abandoning its own
        -- field work, not the joint stamp.
        local herTravel, herMethod = legFromPos(qid,
          partnerRoutePos, nil, true)
        if herTravel == nil then
          travel = nil
        elseif herTravel > travel then
          travel = herTravel
          travelMethod = herMethod
        end
      end
    end
    if travel ~= nil and fact.cleanupValued
        and travel > (tuning.cleanupDetourMaxSeconds or 300) then
      -- Cleanup valuation distance arm (corrective pass 9,
      -- family V4; DR2-04): a cleanup-valued candidate is
      -- opportunistic work, taken only when the route
      -- already passes near it. Past the detour bound it
      -- is not takeable in this scan; it stays published
      -- as a cleanup candidate carrying its priced detour
      -- (assemblePlan), so the disposition remains the
      -- player's explicit choice. The gate governs new
      -- takes through the scan only: pins, the committed
      -- lead and the retention take call take() directly
      -- and keep their existing protections, which outrank
      -- the valuation.
      travel = nil
    end
    if travel ~= nil then
      local tier = tierOf(fact, pos, nearLocalPos, nearPartnerPos, blockActive)
      local cost = travel
      if localMethod == "hearth" then
        cost = cost + hearthAbandonPenaltyFor(fact, tier)
      end
      if fact.kind == "Accept" and fact.remainingFrom and fact.remainingPoints then
        -- A local reward can hide a trip across several zones. In solo
        -- play inspect every intervening stop. The itinerary already
        -- prices the return, so charge it only once.
        local points = fact.remainingPoints
        local origin = fact.remainingFrom.zoneId
        local charge = #points > 0 and points[#points].zoneId ~= origin
        if not charge and not partner then
          for i = 1, #points - 1 do
            if points[i].zoneId ~= origin then charge = true break end
          end
        end
        if charge then cost = cost + (fact.remainingTravel or 0) end
      end
      if fact.kind == "TurnIn" and blockActive
          and turnInLeavesBlock(fact, pos) then
        -- Round-trip pricing (fix pass 58 stage 2; contract
        -- R5): while protected local work remains untaken, a
        -- turn-in away from the block costs the trip back to
        -- the block as well as the trip out; the player has to
        -- return to the work either way. The return leg is
        -- priced to the nearest untaken block destination with
        -- the same ground model the ordering polish closure
        -- term uses. Once the block is taken, the turn-in
        -- prices one-way again and competes normally.
        -- Cross-zone turn-ins (corrective pass 9, V2;
        -- DR-R2-06) price the return as a real route instead:
        -- the block sits in the player's zone and the turn-in
        -- in another, so the way back crosses the border and
        -- groundSeconds' same-zone form cannot price it. The
        -- stone-spent direct price splitLeg returns first is
        -- the read the pickup detour already uses for a point
        -- to point price. A block destination no route reaches
        -- prices nothing, and if no return prices at all, no
        -- charge is invented (R9).
        local returnLeg = nil
        if fact.zoneId == player.zoneId then
          for bqid, bfact in pairs(turnInBlockSet) do
            if candidateSet[bqid] then
              local d = groundSeconds(fact.zoneId, fact.x, fact.y,
                bfact.x, bfact.y, tuning.groundFactorOpen, tuning,
                ctx.zoneDims, effectiveGroundSpeed(ctx))
              if returnLeg == nil or d < returnLeg then
                returnLeg = d
              end
            end
          end
        else
          local fromPoint = { zoneId = fact.zoneId, x = fact.x,
            y = fact.y }
          for bqid, bfact in pairs(turnInBlockSet) do
            if candidateSet[bqid] then
              local d = splitLeg(fromPoint,
                { zoneId = bfact.zoneId, x = bfact.x,
                  y = bfact.y }, nil, ctx, true, false)
              if d ~= nil and (returnLeg == nil
                  or d < returnLeg) then
                returnLeg = d
              end
            end
          end
        end
        if returnLeg ~= nil then cost = cost + returnLeg end
      end
      if fact.kind == "TurnIn" then
        -- Staleness credit (corrective pass 9, V2; DR2-03):
        -- a held ready turn-in's price falls as its proven
        -- deferral age grows past the staleness window, at
        -- turnInStalenessRate per second of age, capped at
        -- turnInStalenessCapSeconds. The cap is the batching
        -- bound: regional work whose price advantage exceeds
        -- it still goes first. The shared floor at zero below
        -- applies as it does to every other term.
        local credit = turnInStalenessCredit(fact)
        if credit > 0 then cost = cost - credit end
      end
      if prevCluster ~= nil and fact.cluster == prevCluster then
        cost = cost - tuning.clusterStayBonusSeconds
      end
      if fact.isClassMilestone then
        cost = cost - 45
      end
      -- Backtrack penalty (corrective pass 9, family V3,
      -- increment 2): evaluated per seat against that
      -- seat's own route position and projected visited
      -- set, with the region precondition confining the
      -- charge to cross-region returns. A shared
      -- candidate evaluates both seats and pays the flat
      -- charge once when either qualifies, never twice.
      local candRegion = regionOfZone(orderZone)
      local backtrack = false
      if fact.duoBucket == "shared" and not fact.ownerPartner
          and partner ~= nil then
        backtrack = seatBacktracks(pos, visitedLocal,
            orderZone, candRegion, historyDeparted)
          or seatBacktracks(partnerRoutePos, visitedPartner,
            orderZone, candRegion)
      elseif fact.ownerPartner then
        backtrack = seatBacktracks(partnerRoutePos,
          visitedPartner, orderZone, candRegion)
      else
        backtrack = seatBacktracks(pos, visitedLocal,
          orderZone, candRegion, historyDeparted)
      end
      if #ordered == 0 and backtrack then fact.initialBacktrack = true end
      if backtrack then
        cost = cost + tuning.backtrackPenaltySeconds
      end
      if cost < 0 then cost = 0 end
      local better = false
      if bestTier == nil then
        better = true
      elseif tier < bestTier then
        better = true
      elseif tier == bestTier then
        if cost < bestCost - 1e-9 then
          better = true
        elseif math.abs(cost - bestCost) <= 1e-9 then
          if bestTravel == nil or travel < bestTravel - 1e-9 then
            better = true
          elseif math.abs(travel - bestTravel) <= 1e-9
              and qid < bestId then
            better = true
          end
        end
      end
      if better then
        bestTier = tier
        bestCost = cost
        bestTravel = travel
        bestId = qid
      end
    end
      end
    end
    if Planner.evalTrace ~= nil then
      local et = Planner.evalTrace
      et.records[#et.records + 1] = { kind = "scan",
        phase = et.phase, position = et.position,
        exclude = excludeQid, bestId = bestId,
        bestTier = bestTier, bestCost = bestCost,
        bestTravel = bestTravel }
    end
    return bestId, bestTier
  end
  -- Hold precedence (review fix): a held quest that lost the
  -- retention leadership price test is a member, not a lead.
  -- The greedy scan compares tiers and leg costs, not the
  -- step prices the leadership test used, so a membership
  -- hold standing at the player's feet (near-start tier, a
  -- near-zero leg) won the first pick over the cheaper local
  -- lead the price tests chose. While the horizon is still
  -- empty the first pick is scanned without the held quest,
  -- so the chosen lead takes the lead and the hold follows
  -- as a member from the second pick on. The held quest is
  -- scanned back in when nothing else can be taken, so a
  -- hold that is the sole takeable step still leads rather
  -- than dropping out of the plan. Pins are unaffected: a
  -- pin taken in the pre-pass already holds the lead, and
  -- the hold may follow it.
  local bestId, bestTier = nil, nil
  if heldQuestId ~= nil and not heldLead and #ordered == 0
      and candidateSet[heldQuestId] then
    bestId, bestTier = scanBest(heldQuestId)
    if bestId == nil then
      bestId, bestTier = scanBest(nil)
    end
  else
    bestId, bestTier = scanBest(nil)
  end
  -- Committed-lead continuity: while no material player/partner fact
  -- has changed and the previously committed lead is still eligible
  -- with the same step kind and objective, hold it in slot 1 unless
  -- an opportunistic phaseTier 0 TurnIn (at-feet nearTurnIn or ding
  -- turn-in) strictly outranks it.
  if #ordered == 0 and committedLeadQid ~= nil
      and candidateSet[committedLeadQid]
      and bestId ~= committedLeadQid then
    local commFact = facts[committedLeadQid]
    if commFact ~= nil and not exclusiveBlocked(commFact)
        and logCapacityAllows(commFact)
        and legFromPos(committedLeadQid, routePosFor(commFact)) ~= nil then
      local commTier = tierOf(commFact, pos, nearLocalPos, nearPartnerPos, blockActive)
      local bestPhase = bestTier ~= nil and (bestTier % 10) or nil
      local opportunisticOverride = bestTier ~= nil
        and bestTier < commTier and bestPhase == 0
      if not opportunisticOverride then
        bestId = committedLeadQid
        bestTier = commTier
      end
    end
  end
  if bestId == nil then break end
  if #ordered == 0 and dingTurnInActive and not logTight and not partner
      and not heldQuestId and not committedLeadQid and not next(pinnedSet) then
    local first = townReturn(facts[bestId], facts, pos, ctx, turnInBlockProtected, candidates, true)
    if first and not exclusiveBlocked(first) then
      bestId, first.passLead = first.questId, true
      bestTier = tierOf(first, pos, nearLocalPos, nearPartnerPos, blockActive)
    end
  elseif #ordered==0 and heldQuestId and not heldLead and candidateSet[heldQuestId]
      and not committedLeadQid and not partner and not next(pinnedSet) and not logTight
      and not dingTurnInActive and not turnInBlockProtected and (tuning.tripScheduleLevels or 0)>0 then
    local first=schedule.lastPickup(facts[bestId],facts[heldQuestId],facts,pos,ctx,
      logCapacityAllows,exclusiveBlocked,curFreeLocal)
    if first then
      bestId,first.passLead=first.questId,true
      bestTier=tierOf(first,pos,nearLocalPos,nearPartnerPos,blockActive)
    end
  elseif #ordered == 0 and not heldQuestId and not committedLeadQid
      and not logTight and not dingTurnInActive
      and not pinnedSet[bestId] then
    local first
    if not partner and not next(pinnedSet) then
      first = schedule.beforeDelivery(facts[bestId], facts, pos, ctx, exclusiveBlocked, turnInBlockProtected)
    end
    if not first and not next(pinnedSet) then
      first = fieldTrip(facts[bestId], facts, pos, ctx, partner, partnerRoutePos,
        partnerLogMap, enterPartnerCtx, exitPartnerCtx, logCapacityAllows, exclusiveBlocked)
    end
    if not first and not partner and not next(pinnedSet) then
      first = (tuning.tripScheduleLevels or 0)>0 and schedule.hunt(facts[bestId],facts,pos,ctx,
        logCapacityAllows,exclusiveBlocked,curFreeLocal)
        or schedule.fieldBundle(facts[bestId],facts,pos,ctx,logCapacityAllows,exclusiveBlocked,curFreeLocal)
        or (not turnInBlockProtected and schedule.milestone(facts[bestId],facts,pos,ctx,
        logCapacityAllows,exclusiveBlocked))
        or regionalOuting(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, curFreeLocal, turnInBlockProtected, turnInStalenessCredit)
        or trainerMessages(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked, curFreeLocal)
        or trainerReturn(facts[bestId], facts, pos, ctx)
        or sharedCrossing(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked, candidateSet, curFreeLocal)
        or finishLocal(facts[bestId], facts, pos, ctx, exclusiveBlocked)
        or townReturn(facts[bestId], facts, pos, ctx, turnInBlockProtected, candidates, false, turnInStalenessCredit)
        or townFieldTrip(facts[bestId], facts, candidates, pos, ctx, logCapacityAllows,
          exclusiveBlocked, curFreeLocal, turnInStalenessCredit, turnInBlockProtected)
        or sharedSailing(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, candidates, curFreeLocal)
        or (not turnInBlockProtected and fieldOnReturn(facts[bestId], facts, pos, ctx,
          logCapacityAllows, exclusiveBlocked, curFreeLocal))
        or returnChain(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked,
          curFreeLocal, turnInStalenessCredit, bridgeValues)
        or campRoundTrip(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, curFreeLocal, turnInStalenessCredit, bridgeValues)
        or campOffers(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked, curFreeLocal)
        or (not turnInBlockProtected and outgoingMessages(facts[bestId], facts, pos, ctx,
          logCapacityAllows, exclusiveBlocked, candidates, curFreeLocal))
        or (not turnInBlockProtected and passingMessage(facts[bestId], facts, pos, ctx,
          bridgeValues[bestId], logCapacityAllows, exclusiveBlocked, curFreeLocal))
        or flightDelivery(facts[bestId], facts, pos, ctx,
          logCapacityAllows, exclusiveBlocked, candidates, curFreeLocal)
        or (not turnInBlockProtected and crossingDelivery(facts[bestId], facts, pos, ctx,
          logCapacityAllows, exclusiveBlocked, curFreeLocal))
        or payBeforeFlight(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked,
          curFreeLocal, turnInReadyAge)
        or fieldPair(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked,
          curFreeLocal, turnInStalenessCredit, bridgeValues)
        or convergingDeliveries(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked,
          curFreeLocal, bridgeValues)
        or returnPickup(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked,
          curFreeLocal, bridgeValues)
        or deliveryLoop(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked, curFreeLocal)
        or fieldBeforeFlight(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked, curFreeLocal)
        or deliveryOnReturn(facts[bestId], facts, candidateSet, pos, ctx,
          logCapacityAllows, exclusiveBlocked, curFreeLocal, turnInReadyAge)
        or sharedField(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, curFreeLocal, turnInReadyAge)
        or soloCircuit(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked)
        or messageToCamp(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, curFreeLocal, bridgeValues)
        or fieldBeforeReturn(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, candidateSet, curFreeLocal, turnInReadyAge, turnInStalenessCredit)
        or beforeDeparture(facts[bestId], facts, pos, ctx, logCapacityAllows)
        or zoneLoop(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked)
    end
    if not first and #candidates > 1 and partner then
      first = partnerPassStop(facts[bestId], candidates, facts, partnerRoutePos,
        tuning, legFromPos)
    elseif not first and #candidates > 1 then
      first = firstPassStop(facts[bestId], candidates, facts, pos, ctx, pinnedSet)
      if not first and next(pinnedSet) == nil then
        first = departurePickup(facts[bestId], candidates, facts, pos, ctx,
          turnInBlockProtected, logCapacityAllows, exclusiveBlocked)
      end
    end
    if not partner and not next(pinnedSet) then
      first = professionFlight(first or facts[bestId], facts, candidates, pos, ctx,
        logCapacityAllows, exclusiveBlocked, curFreeLocal) or first
      first = flightFromCamp(first or facts[bestId], facts, pos, ctx,
        logCapacityAllows, exclusiveBlocked, curFreeLocal, turnInStalenessCredit) or first
      first = collectionTrip(first or facts[bestId], facts, candidateSet, pos, ctx,
        logCapacityAllows, exclusiveBlocked, curFreeLocal, turnInStalenessCredit) or first
      if ctx.carried then
        if ctx.carryTrip.delivery and not turnInBlockProtected then
          local delivery = schedule.onPass(first or facts[bestId],ctx)
          if delivery then
            first,facts[delivery.questId] = delivery,delivery
          end
        elseif ctx.resumeTrip and not turnInBlockProtected and logCapacityAllows(ctx.resumeTrip)
            and not exclusiveBlocked(ctx.resumeTrip) then
          first = ctx.resumeTrip
          first.finishCamp,first.resumedTrip = true,true
        elseif not turnInBlockProtected and collectOnPass(first or facts[bestId],pos,ctx) then
          first = ctx.carried
          facts[first.questId] = first
        end
      elseif not first and not ctx.carryTrip and not ctx.tripSchedule then
        first = startCarry(facts[bestId],facts,pos,ctx,curFreeLocal)
      end
    end
    if not partner and not next(pinnedSet) and not ctx.carryTrip then
      local lead = first or facts[bestId]
      local pick = schedule.localCircuit(lead,facts,pos,ctx,logCapacityAllows,exclusiveBlocked,
        turnInBlockProtected,turnInStalenessCredit)
      if not pick and not turnInBlockProtected and (tuning.tripScheduleLevels or 0)>0 then
        pick = schedule.choose(lead,facts,pos,ctx,logCapacityAllows,exclusiveBlocked,curFreeLocal)
      end
      first = pick or first
    end
    if ctx.batchVisits and not turnInBlockProtected then
      first = schedule.returnHunt(first or facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, curFreeLocal) or first
    end
    if not first and ctx.batchVisits then
      first = schedule.returnVisit(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked,
        curFreeLocal, turnInStalenessCredit, turnInBlockProtected, candidateSet)
        or schedule.passingBatch(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, curFreeLocal, turnInBlockProtected)
        or schedule.flightDelivery(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, curFreeLocal)
        or schedule.transfer(facts[bestId], facts, pos, ctx, logCapacityAllows,
          exclusiveBlocked, curFreeLocal, turnInBlockProtected)
    end
    if ctx.batchVisits and (not first or first.outingKind == "passingBatch") then
      first = schedule.fieldSweep(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, curFreeLocal, turnInStalenessCredit, first) or first
    end
    if not first and ctx.priceVisits then
      first = schedule.sharedReturn(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, turnInStalenessCredit)
    end
    if not first and ctx.batchVisits and not turnInBlockProtected then
      first = schedule.hearthHub(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, curFreeLocal)
        or schedule.beforeHearth(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked)
        or schedule.zoneVisit(facts[bestId], facts, pos, ctx, logCapacityAllows, exclusiveBlocked)
    end
    if not first and ctx.batchVisits then
      first = schedule.terrainTrip(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, candidateSet, turnInStalenessCredit, turnInBlockProtected)
    end
    if ctx.batchVisits and (not first or first.outingKind=="terrainTrip") then
      first = schedule.giverBeforeField(first or facts[bestId],facts,pos,ctx,logCapacityAllows,
        exclusiveBlocked,curFreeLocal) or first
    end
    if not first and ctx.priceVisits and ctx.combatBids then
      first = schedule.visitExit(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, candidateSet, curFreeLocal, turnInStalenessCredit, turnInBlockProtected)
    end
    if not first and ctx.priceVisits and ctx.combatBids then
      first = schedule.sharedApproach(facts[bestId], facts, pos, ctx, logCapacityAllows,
        exclusiveBlocked, candidateSet, curFreeLocal, turnInStalenessCredit, turnInBlockProtected)
    end
    if first and not exclusiveBlocked(first) then
      bestId = first.questId
      bestTier = tierOf(first, pos, nearLocalPos, nearPartnerPos, blockActive)
      first.passLead = true
    end
  end
  facts[bestId]._chosenTier = bestTier
  if not take(bestId) then
    removeCandidate(bestId)
  elseif facts[bestId].finishCamp then
    -- Another objective needs fresh progress. Do not show a return
    -- to town as the next stop while there is still work here.
    break
  elseif facts[bestId].fieldPairNext ~= nil then
    -- The ordinary shortlist can point back to the remote reward
    -- between these stops. End at the first missing future action
    -- rather than advertise an early departure. Price and validate
    -- the second step through the same path as any other take.
    local nextId = facts[bestId].fieldPairNext
    if nextId and #ordered < maxSteps then
      if Planner.evalTrace ~= nil then Planner.evalTrace.position = #ordered end
      take(nextId)
    end
    break
  elseif facts[bestId].boardingZone then
    -- Do not preview a return to this dock for an unrelated
    -- delivery after boarding. It could acquire a last-level
    -- hold on the next accept. Pins and existing holds precede
    -- this comparison. The frontier itself stays intact.
    local kept = 0
    for _, id in ipairs(candidates) do
      local f = facts[id]
      local dest = f.quest.turnin_zone_id or f.quest.zone_id
      if f.kind == "Accept" and f.zoneId == pos.zoneId and dest
          and dest ~= pos.zoneId and dest ~= facts[bestId].boardingZone
          and not f.isClassMilestone and not f.quest.dungeon_id then
        candidateSet[id] = nil
      else
        kept = kept + 1
        candidates[kept] = id
      end
    end
    for i = #candidates, kept + 1, -1 do candidates[i] = nil end
  end
end

if #ordered==0 and ctx.parked and ctx.parked[1] then
  local f=ctx.parked[1]
  facts[f.questId],ctx.tripSchedule=f,nil
  take(f.questId)
end
if #ordered==0 and ctx.carried then
  local f = ctx.carried
  facts[f.questId] = f
  ctx.carryTrip = nil
  take(f.questId)
end

-- Retention membership (Council Pass 4): a held quest that did
-- not win the lead keeps its place in the published horizon
-- when it was admitted only by the retention bypass and the
-- horizon still has room. take prices it from the final route
-- position, so its step carries the honest cost of reaching it
-- after the planned work. A held quest that was already a
-- natural candidate (in the log, in the picked hub, a hub
-- pickup, or a town sweep) is left to the greedy outcome: the
-- retention guarantees the hold, not a second chance at
-- ordering for work the hub already serves.
if heldQuestId ~= nil and not heldLead
    and candidateSet[heldQuestId] and #ordered < maxSteps then
  local hf = facts[heldQuestId]
  if hf ~= nil and not logSet[heldQuestId]
      and hf.cluster ~= hub and not hf.giverInHub
      and not hf.townSweep then
    take(heldQuestId)
  end
end
ordered = runOrderingPolish(ordered, ctx, tuning, snapshot,
  player, partnerPos, pinnedSet, heldLead, heldQuestId,
  committedLeadQid, turnInBlockProtected, hearthSpent0,
  partnerHearthSpent0, tierOf, legFromPos, enterPartnerCtx,
  exitPartnerCtx)
return ordered, dingTurnInActive
end

function Planner.Plan(snapshot, frontier, data, tuning)
  if FG and FG.Eligibility and FG.Eligibility.ForFaction then
    data = FG.Eligibility.ForFaction(data, snapshot and snapshot.player and snapshot.player.faction)
    if FG.Terrain then data = FG.Terrain.Forecast(data) end
  end
  local prepared, prepareErr =
    preparePlanInputs(snapshot, frontier, data, tuning)
  if prepared == nil then return nil, prepareErr end
  snapshot, frontier = prepared.snapshot, prepared.frontier
  local Eligibility, bridgeValues, completedSet, ctx,
    dataVersion, dungeons, duoPartial, effLevel,
    flightPaths, from, leaderModes, localEligibleSet,
    logMap, logSet, maxBand, myName, partner,
    partnerBridgeValues, partnerCompletedSet,
    partnerEligibleList, partnerEligibleSet,
    partnerFlightPaths, partnerLevel, partnerLogMap,
    partnerName, partnerPos, partnerPricingSnap,
    partnerSkipPinNotes, unresolvedShareSet, pinOrigin,
    pinnedSet, player, prereqs, quests, travel,
    tuningVersion = prepared.Eligibility,
    prepared.bridgeValues, prepared.completedSet,
    prepared.ctx, prepared.dataVersion, prepared.dungeons,
    prepared.duoPartial, prepared.effLevel,
    prepared.flightPaths, prepared.from,
    prepared.leaderModes, prepared.localEligibleSet,
    prepared.logMap, prepared.logSet, prepared.maxBand,
    prepared.myName, prepared.partner,
    prepared.partnerBridgeValues,
    prepared.partnerCompletedSet, prepared.partnerEligibleList,
    prepared.partnerEligibleSet, prepared.partnerFlightPaths,
    prepared.partnerLevel, prepared.partnerLogMap,
    prepared.partnerName, prepared.partnerPos,
    prepared.partnerPricingSnap, prepared.partnerSkipPinNotes,
    prepared.unresolvedShareSet, prepared.pinOrigin,
    prepared.pinnedSet, prepared.player, prepared.prereqs,
    prepared.quests, prepared.travel, prepared.tuningVersion

  if FG.Itinerary and snapshot.itinerary then
    local choice = FG.Itinerary.Select(prepared, tuning, lifecycleClass, objectiveComplete, stepKindFor)
    if choice then
      local step = choice.step
      for _, pending in ipairs(frontier.unresolved or {}) do
        if pending.questId == step.questId then
          step.unconfirmed = true
          step.why = "Confirm this pickup with the giver. Skip if it is unavailable."
          break
        end
      end
      local h = {
        version=1, dataVersion=dataVersion, tuningVersion=tuningVersion,
        stateVersion=snapshot.stateVersion or 0, generatedAt=snapshot.timeSeconds or 0,
        plannedLevel=player.level, plannedOrigin={player.zoneId, player.x, player.y},
        plannedFactsSig=snapshotMaterialFactsSig(snapshot),
        plannedTravelSig=snapshotTravelSig(snapshot, tuning),
        plannedHearthAnchorSig=snapshotHearthAnchorSig(snapshot),
        currentStep=step, nextSteps={}, why=step.why, excluded={}, cleanupCandidates={},
        fpDetour=FG.Itinerary.Flight(prepared, tuning, flightNodesInZone(travel.nodes, player.zoneId)),
        itinerary={key=choice.key, index=choice.index, selected=choice.selected, replaced=choice.replaced},
      }
      local camp = choice.camp
      if camp then
        h.currentStep, h.fpDetour, h.camp = nil, nil, camp
        h.why = string.format("%s (%.1f, %.1f). Earn %d XP here to skip %s. /fg camps off keeps the quest.",
          camp.targetName, camp.x, camp.y, camp.xpNeeded, quests[camp.replaces].name)
        h.grindAdvice = {kind="camp", xpNeeded=camp.xpNeeded, reason=h.why}
      end
      h.planHash = Planner.HashHorizon(h)
      return h
    end
  end

  ctx.outingFrontier = frontier
  local factBuild = buildFacts(Eligibility, bridgeValues,
    ctx, data, effLevel, flightPaths, from, frontier,
    localEligibleSet, logMap, maxBand, myName, partner,
    partnerBridgeValues, partnerEligibleList,
    partnerEligibleSet, partnerFlightPaths, partnerLevel,
    partnerLogMap, partnerName, partnerPos,
    partnerPricingSnap, unresolvedShareSet, pinnedSet,
    player, prereqs, quests, snapshot, tuning)
  ctx.outingExcluded = factBuild.excluded
  local facts, excluded, bandHeldOut, eligibleIds =
    factBuild.facts, factBuild.excluded,
    factBuild.bandHeldOut, factBuild.eligibleIds
  local pickupBoundLevel, pickupBoundCap =
    factBuild.pickupBoundLevel, factBuild.pickupBoundCap
  local maxLogSlots, freeLogSlots, partnerFreeLogSlots =
    factBuild.maxLogSlots, factBuild.freeLogSlots,
    factBuild.partnerFreeLogSlots
  local clusterIds, factIds, clusters =
    factBuild.clusterIds, factBuild.factIds,
    factBuild.clusters
  if not partner then
    for _, pending in ipairs(frontier.unresolved or {}) do
      local fact = facts[pending.questId]
      if fact then fact.unconfirmed = true end
    end
  end
  if not partner and not next(pinnedSet) and snapshot.committedHorizon then
    local h = snapshot.committedHorizon.carryTrip
    if h and not h.delivery then
      schedule.resumeCarry(ctx,factBuild,snapshot.committedHorizon)
    elseif snapshot.committedHorizon.tripSchedule and (tuning.tripScheduleLevels or 0)>0 then
      schedule.restore(ctx,factBuild,snapshot.committedHorizon)
    else
      schedule.deliveries(ctx,factBuild,snapshot.committedHorizon)
      if not ctx.carryTrip and (tuning.tripScheduleLevels or 0)>0 then
        schedule.reward(ctx,factBuild,snapshot.committedHorizon)
      end
    end
    if (tuning.tripScheduleLevels or 0)>0 then
      schedule.startRegion(ctx,factBuild,snapshot.committedHorizon)
    end
  end
  if not partner and not next(pinnedSet) and not ctx.carryTrip
      and (not ctx.tripSchedule or (snapshot.committedHorizon and snapshot.committedHorizon.pendingCamp))
      and (tuning.tripScheduleLevels or 0)>0 then
    schedule.camp(ctx,factBuild,snapshot.committedHorizon)
  end
  -- Reserved quests still use slots even when all active jobs are done.
  -- Restore departure estimates only after the hold has been checked.
  -- As for an empty log, these estimates affect bids, never earned XP.
  if ctx.combatBids and ctx.activeLog and #ctx.activeLog==0 and ctx.tripSchedule
      and (ctx.tripSchedule[1].region=="reply" or ctx.tripSchedule[1].region=="onward"
        or ctx.tripSchedule[1].region=="returnHunt") then
    ctx.departureZone=player.zoneId
    for id,f in pairs(facts) do
      if not f.fieldXp and not f.bagDelivery and f.kind=="Accept" and f.zoneId~=player.zoneId
          and not f.quest.is_group and not f.quest.dungeon_id then
        -- Use the same combat cost as the ordinary empty-log bid.
        -- Retain the acquisition and hand-in time already in completion.
        local mult = combatDifficultyMultiplier(f.quest, effLevel, false, tuning)
        local seconds, _, _, estimate = remainingObjectiveSeconds(f.quest, nil, tuning, mult, nil, id, player.level, true)
        local ordinary = remainingObjectiveSeconds(f.quest, nil, tuning, mult, nil, id, player.level)
        f.completion = f.completion + seconds - ordinary
        if estimate and estimate>0 then f.fieldEstimate=estimate end
      end
    end
  end
  -- Step 8 duo scoring constants (fix pass 7 Wave A2, plan line 399).
  local catchUpActive, committedLeadQid, factsSig, heldLead,
    heldQuestId, heldGeneration, hub, jointModes, lowerName,
    overlapRadius, prev = scoreClustersAndHub(Eligibility,
    bridgeValues,
    clusterIds, completedSet, clusters, ctx, data, excluded,
    factIds, facts, from, frontier, leaderModes, myName, partner,
    partnerBridgeValues, partnerCompletedSet, partnerLevel,
    partnerName, partnerPos, pinnedSet, player, snapshot,
    tuning)

  if ctx.activeLog then
    local active = {}
    for k,v in pairs(snapshot) do active[k]=v end
    active.questLog = ctx.activeLog
    ctx.snapshot = active
  end
  local ordered, dingTurnInActive = runGreedySelection(
    Eligibility, catchUpActive, clusters, committedLeadQid,
    ctx, data, effLevel, excluded, facts, flightPaths,
    freeLogSlots, from, heldLead, heldQuestId, hub, jointModes,
    logSet, lowerName, maxLogSlots, overlapRadius, partner,
    partnerFlightPaths, partnerFreeLogSlots, partnerPos,
    partnerPricingSnap, pinnedSet, player, quests, snapshot,
    travel, tuning, logMap, partnerLogMap, bridgeValues)

  if ctx.portTrip then
    local id=ordered[1] and ordered[1].questId
    local h=ctx.portTrip
    if id~=h.first and id~=h.field and id~=h.last then ctx.portTrip=nil end
  end
  if ctx.pendingCarry and ordered[1] and ordered[1].questId==ctx.pendingCarry.questId then
    ctx.carryTrip = ctx.pendingCarry
    for i=#ordered,2,-1 do ordered[i]=nil end
  end
  ctx.snapshot = snapshot
  return assemblePlan(facts, bandHeldOut, bridgeValues, clusters,
    completedSet, ctx, dataVersion, dingTurnInActive,
    dungeons, duoPartial, eligibleIds, excluded, factsSig,
    flightPaths, from, frontier, heldGeneration, heldQuestId,
    hub, leaderModes,
    logMap, logSet, ordered, overlapRadius, partner,
    partnerLogMap, partnerName, partnerSkipPinNotes,
    pickupBoundCap, pickupBoundLevel, pinOrigin, pinnedSet,
    player, prev, quests, snapshot, travel, tuning,
    tuningVersion)
end

if type(FG) == "table" then
  FG.Planner = Planner
end

return Planner
