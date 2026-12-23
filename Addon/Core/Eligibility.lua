-- Eligibility: the strict predicate for what a character can take or finish.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- Contract: plan Sections 1.5 and 2.6 Step 1.
--
-- BuildFrontier(snapshot, data, tuning) returns
--   { eligible, bridges, blocked, dungeonGated, unresolved, bridgeValues }
-- with eligible, bridges, and dungeonGated sorted by quest ID and blocked
-- sorted by quest ID as { questId, reason } entries. unresolved is
-- sorted by quest ID as { questId, gates, note } entries for
-- eligible quests whose availability gates could not be resolved
-- from the snapshot (fix pass 9, F02). bridgeValues is the
-- BridgeValues table itself (value, discounted time, targets per quest),
-- returned so the harness can assert bridge numbers directly instead of
-- only through hub flips (fix pass 4, Wave 4 round 1, F-4W4D-7); the
-- planner reads it from its own BridgeValues call, not from here.
-- tuning is required; the constants live in one table,
-- Data/Tuning.lua (fix pass 3 F5: the duplicated fallback table was
-- removed so Tuning is the only source, and a call without tuning
-- fails with a named error instead of silently running on stale
-- constants). BridgeValues(snapshot, data, tuning) returns the dynamic bridge value
-- and discounted downstream time per quest, for Planner scoring.

local _, FG = ...
local Eligibility = {}

-- Live data is immutable. Share the ordinary quest records, and copy
-- only the records with separate Alliance contacts or suppliers.
-- The cache follows the input tree and never mutates the raw records.
local sourceData, allianceData, hordeData
local originalByView = setmetatable({}, {__mode="k"})
local function shallowCopy(t)
  local out = {}
  for k,v in pairs(t) do out[k] = v end
  return out
end

local function applyStops(original, changes)
  local q = shallowCopy(original)
  local giver, reward = changes.giver, changes.turnin
  if giver then
    q.giver_npc_id, q.giver_npc_name, q.giver_entity_name = giver.npc_id, giver.name, giver.name
    q.giver_zone_id, q.giver_x, q.giver_y = giver.zone_id, giver.x, giver.y
    q.has_giver_coords = giver.x ~= nil and giver.y ~= nil
    if giver.unplaced then q.source_unavailable = true end
    if giver.zone_id and original.zone_id == original.giver_zone_id then q.zone_id = giver.zone_id end
    if q.cluster_id then q.cluster_id = "contact_" .. tostring(giver.npc_id) .. "_" .. q.cluster_id end
  end
  if reward then
    q.turnin_npc_id, q.turnin_npc_name = reward.npc_id, reward.name
    q.turnin_zone_id, q.turnin_x, q.turnin_y = reward.zone_id, reward.x, reward.y
    if reward.unplaced then q.source_unavailable = true end
    q.has_objective_coords = false
    for i, o in ipairs(original.objectives or {}) do
      if o.kind == "talk" and o.zone_id == original.turnin_zone_id
          and o.x == original.turnin_x and o.y == original.turnin_y then
        if q.objectives == original.objectives then q.objectives = shallowCopy(original.objectives) end
        o = shallowCopy(o)
        o.zone_id, o.x, o.y, o.notes = reward.zone_id, reward.x, reward.y, reward.name
        q.objectives[i] = o
      end
      if o.x and o.y then q.has_objective_coords = true end
    end
  end
  return q
end

function Eligibility.ForFaction(data, faction)
  if not data or (faction ~= "Alliance" and faction ~= "Horde") then return data end
  data = data.terrainWorld or data
  data = originalByView[data] or data
  if not data.quests or not data.manifest then return data end
  local ids = faction == "Alliance" and data.manifest.faction_contacts
  local vendors = faction == "Alliance" and data.manifest.faction_vendors
  local stops = data.manifest.faction_stops
  if not ids and not vendors and not stops then return data end
  if sourceData == data then
    if faction == "Alliance" and allianceData then return allianceData end
    if faction == "Horde" and hordeData then return hordeData end
  end
  local view = shallowCopy(data)
  view.quests = shallowCopy(data.quests)
  for _,id in ipairs(ids or {}) do
    local original = data.quests[id]
    local npc = original and original.alliance_contact
    if npc and original.faction == "Horde" then
      local q = shallowCopy(original)
      view.quests[id] = q
      q.faction, q.zone_id = "Alliance", npc.zone_id
      q.giver_npc_id, q.turnin_npc_id = npc.npc_id, npc.npc_id
      q.giver_entity_name, q.giver_npc_name, q.turnin_npc_name = npc.name, npc.name, npc.name
      q.giver_zone_id, q.giver_x, q.giver_y = npc.zone_id, npc.x, npc.y
      q.turnin_zone_id, q.turnin_x, q.turnin_y = npc.zone_id, npc.x, npc.y
      -- Keep the original level groups separate from the Horde capital.
      if q.cluster_id then q.cluster_id = "alliance_" .. q.cluster_id end
      for i,o in ipairs(original.objectives or {}) do
        if o.kind == "talk" and o.zone_id == original.turnin_zone_id
            and o.x == original.turnin_x and o.y == original.turnin_y then
          if q.objectives == original.objectives then q.objectives = shallowCopy(original.objectives) end
          local talk = shallowCopy(o)
          talk.zone_id, talk.x, talk.y, talk.notes = npc.zone_id, npc.x, npc.y, npc.name
          q.objectives[i] = talk
        end
      end
    end
  end
  for _,id in ipairs(stops or {}) do
    local original = view.quests[id]
    local changes = original and original.faction_stops and original.faction_stops[faction]
    if changes then view.quests[id] = applyStops(original, changes) end
  end
  for _,id in ipairs(vendors or {}) do
    local original = view.quests[id]
    if original then
      local q = shallowCopy(original)
      view.quests[id] = q
      q.objectives = shallowCopy(original.objectives)
      q.has_objective_coords = false
      for i,o in ipairs(q.objectives) do
        local npc = o.alliance_vendor
        if npc then
          o = shallowCopy(o)
          o.x, o.y, o.zone_id = npc.x, npc.y, npc.zone_id or q.zone_id
          o.target_npc_id, o.target_npc_name = npc.target_npc_id, npc.target_npc_name
          q.objectives[i] = o
        end
        if o.x and o.y then q.has_objective_coords = true end
      end
    end
  end
  originalByView[view] = data
  if data.manifest.immutable_data then
    if sourceData ~= data then sourceData, allianceData, hordeData = data, nil, nil end
    if faction == "Alliance" then allianceData = view else hordeData = view end
  end
  return view
end

-- Standard class and race IDs, used to compare the snapshot's class and
-- race names against numeric quest gates.
local CLASS_IDS = {
  Warrior = 1, Paladin = 2, Hunter = 3, Rogue = 4, Priest = 5,
  DeathKnight = 6, Shaman = 7, Mage = 8, Warlock = 9, Monk = 10,
  Druid = 11, DemonHunter = 12, Evoker = 13,
}
local RACE_IDS = {
  Human = 1, Orc = 2, Dwarf = 3, NightElf = 4, Undead = 5, Tauren = 6,
  Gnome = 7, Troll = 8, Goblin = 9, BloodElf = 10, Draenei = 11,
  Worgen = 12, SkyborneAlliance = 95, SkyborneHorde = 96,
}

local function resolveRaceId(race, faction)
  if type(race) == "number" then return race end
  if race == "Skyborne" then
    return faction == "Horde" and 96 or 95
  end
  return RACE_IDS[race]
end

local sortedIdsCache = setmetatable({}, { __mode = "k" })
local edgeIndexCache = setmetatable({}, { __mode = "k" })

-- Precomputed gate indexes (fix pass 7 Wave B, performance F8),
-- built once per data table and keyed by the identity of the
-- table they were built from (weak keys, so a replaced data table
-- rebuilds and a dropped one is collected):
-- - exclusiveByGroup: group id to its member quest ids, and
--   exclusiveByQuest: quest id to its group's member list. The
--   per-quest gate used to scan every quest id looking for a
--   completed exclusive-group sibling whenever the compiled
--   prereq table lacked an explicit group list.
-- - dungeonOnlyByQuest: quest id to the list of dungeon ids whose
--   dungeon-only prerequisite list names it. hardGate used to
--   rebuild a sorted dungeon list and scan every dungeon's list
--   for every quest.
-- The indexes are derived from the same fields the scans read
-- (quest exclusive_group_id over the quest table, the prereq
-- table's exclusive_groups when present, and each dungeon's
-- dungeon_only_prerequisite_ids), so gate answers are unchanged.
local exclusiveIndexCache = setmetatable({}, { __mode = "k" })
local dungeonOnlyIndexCache = setmetatable({}, { __mode = "k" })

local function exclusiveIndexFor(quests, prereqs)
  local cached = exclusiveIndexCache[quests]
  if cached ~= nil and cached.prereqs == prereqs then return cached end
  local byGroup = {}
  local byQuest = {}
  if prereqs ~= nil and prereqs.exclusive_groups ~= nil then
    for gid, members in pairs(prereqs.exclusive_groups) do
      byGroup[gid] = members
    end
  end
  for qid, quest in pairs(quests) do
    if type(quest) == "table" and quest.exclusive_group_id ~= nil then
      local gid = quest.exclusive_group_id
      if byGroup[gid] == nil then
        byGroup[gid] = {}
        local list = byGroup[gid]
        for otherId, other in pairs(quests) do
          if type(other) == "table"
              and other.exclusive_group_id == gid then
            list[#list + 1] = otherId
          end
        end
        table.sort(list)
      end
      byQuest[qid] = byGroup[gid]
    end
  end
  local index = { byGroup = byGroup, byQuest = byQuest, prereqs = prereqs }
  exclusiveIndexCache[quests] = index
  return index
end

local function dungeonOnlyIndexFor(dungeons)
  local cached = dungeonOnlyIndexCache[dungeons]
  if cached ~= nil then return cached end
  local byQuest = {}
  for dungeonId, dungeon in pairs(dungeons) do
    local onlyIds = type(dungeon) == "table"
      and dungeon.dungeon_only_prerequisite_ids
    if onlyIds ~= nil then
      for i = 1, #onlyIds do
        local qid = onlyIds[i]
        local list = byQuest[qid]
        if list == nil then
          byQuest[qid] = { dungeonId }
        else
          list[#list + 1] = dungeonId
        end
      end
    end
  end
  dungeonOnlyIndexCache[dungeons] = byQuest
  return byQuest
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

local function copyList(t)
  if t == nil then return nil end
  local out = {}
  for i = 1, #t do out[i] = t[i] end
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

-- Normalized completed sets, cached per source table. buildCtx runs
-- numberKeys on every BuildFrontier and BridgeValues call, and Plan
-- calls BridgeValues on every call, so the copy is on the per-Plan
-- path (W4-2 F1: about 1.5 ms of the roughly 2.5 ms bloated-probe
-- average at 5,000 entries). The cache is weak-keyed on the
-- snapshot's completedQuests table, so an entry evaporates when its
-- snapshot does, and it returns the same normalized table for the
-- same source table while the source content is unchanged.
-- No caller mutates the normalized set (Bridge Values reads it
-- through a metatable view). String keys ("900001") and number keys
-- still match exactly as numberKeys does.
--
-- Fix pass 8 (adversarial F2): identity alone is not a safe key. A
-- caller that mutates its completedQuests table in place (PartySync
-- applies deltas that way) would otherwise be served the stale
-- normalized set forever, leaving a completed quest eligible. Each
-- entry therefore also stores a shallow copy of the source content
-- as it was when the entry was built, and a hit requires the live
-- source to still equal that copy, the same content treatment the
-- bridge cache applies via cacheSetsEqual. A mismatch rebuilds the
-- entry from the current content. The comparison is allocation
-- free, so the warm path stays a scan, never a copy.
local completedSetCache = setmetatable({}, { __mode = "k" })
local function cachedNumberKeys(t)
  if t == nil then return {} end
  local cached = completedSetCache[t]
  if cached ~= nil then
    local stored = cached.source
    local equal = true
    for k in pairs(t) do
      if not stored[k] then equal = false break end
    end
    if equal then
      for k in pairs(stored) do
        if not t[k] then equal = false break end
      end
    end
    if equal then return cached.normalized end
  end
  local out = numberKeys(t)
  local source = {}
  for k, v in pairs(t) do source[k] = v end
  completedSetCache[t] = { normalized = out, source = source }
  return out
end

-- The joint (leader) dungeon mode map for a snapshot, resolved
-- exactly as Planner.Plan resolves it (fix pass 49, D-C1): the
-- leader is named by the snapshot or the partner record when
-- either carries it; a leader who is the partner seat governs
-- with the partner record's mode map, a leader who is the local
-- seat governs with the snapshot's own map, and when neither
-- name matches (or no leader is named) the leaderDungeonModes
-- fields carried on the snapshot or the partner record are the
-- map. With no leader map anywhere the result is the snapshot's
-- own dungeonModes, so solo behavior is unchanged. Planner
-- stores this resolution on its ctx as jointModes for entry
-- authorization; bridge pricing below reads the same map
-- through this helper, and the cache fingerprints store it so a
-- leader map change never serves a result priced under another
-- map.
local function resolveJointModes(snapshot)
  if snapshot == nil then return {} end
  local modes = snapshot.dungeonModes or {}
  local partner = snapshot.partner or {}
  local myName = (snapshot.player and snapshot.player.name) or "PlayerOne"
  local partnerName = partner.name or "Partner"
  local leaderName = snapshot.leaderName or partner.leaderName
    or snapshot.partyLeaderName or partner.partyLeaderName
  local leaderModes = nil
  if leaderName ~= nil then
    if leaderName == partnerName then
      leaderModes = partner.dungeonModes
    elseif leaderName == myName then
      leaderModes = snapshot.dungeonModes
    end
  end
  if leaderModes == nil then
    leaderModes = snapshot.leaderDungeonModes
      or partner.leaderDungeonModes
  end
  return leaderModes or modes
end

local VALID_DUNGEON_MODES = { Off = true, Pickup = true, Running = true }

-- BridgeValues cache (fix pass 5, timing). The plan trigger fired:
-- a gated Planner.Plan pass breached 5 ms on a repeated scenario,
-- and every event computes BridgeValues twice, once in
-- BuildFrontier and once in Planner.Plan, plus once per event on an
-- unchanged snapshot. The cache keeps one entry, the latest result.
--
-- A stateVersion-only key is NOT sufficient, and this cache does not
-- use one. Two facts force the wider key, both read from the code:
-- (1) stateVersion restarts at 1 in every harness pass
-- (tools/replay.lua keeps prevState per pass, and reloads the
-- modules per scenario per pass), so the same number denotes
-- different facts in different scenarios, and a direct caller can
-- hand-build two snapshots that share a stateVersion number with
-- different facts; (2) stateVersion only covers data and tuning
-- through their version strings, and tuningVersion ("1.0.0") is not
-- a content hash, so two different tuning tables can share it.
-- A hit therefore requires the data and tuning
-- table identities AND the version strings AND a field-by-field
-- equality check over every snapshot input BridgeValues reads
-- (the facts fingerprint, fix pass 7 Wave B: exactly the inputs
-- read, no more, so a position move or an objective tick that
-- changes no read input still hits), AND a content comparison over
-- every data and tuning field BridgeValues reads for mutable data.
-- Identity plus version strings alone are not
-- enough: a caller can mutate a tuning or data table in place
-- between calls, keeping the same table object and version string
-- while changing the values, and an identity-only key would serve
-- the stale result (fix pass 5, W3-M2). No versioned immutable-data
-- contract is assumed anywhere: the content check is the guarantee.
-- Fields Eligibility never reads (timeSeconds, committedHorizon)
-- are deliberately excluded: the
-- clock ticks every event and would defeat every cross-event hit,
-- while the State contract already excludes it from the bump.
-- runIntent joined the fingerprint in fix pass 42 (A2), when
-- legSeconds began reading it for approach entry authorization.
-- The stored snapshot fields are copies, so a caller mutating its
-- snapshot after the call cannot corrupt the entry. The stored data
-- and tuning contents are copies too, taken field by field from the
-- tables BridgeValues reads, so an in-place mutation after the call
-- cannot corrupt them either. A per-lookup scan of those fields is
-- the same order as BridgeValues itself, and it runs last in the
-- match, after the cheaper snapshot checks have had their say.
-- Every return hands out a deep copy, so no caller can mutate the
-- cached master: Planner reads bridge values read-only (Planner.lua
-- reads .value/.time and iterates .targets without writing), the
-- replay never touches the table, but the copy makes that audit
-- unnecessary for future callers too.
local bridgeCache = nil
local liveBridgeRing = {}
local liveFrontierRing = {}
local bridgeCacheStats = { hits = 0, misses = 0 }

-- Chain-guided bridge fast path counters (live recompute
-- optimization pass, Wave 2 lever 2): fast counts sources whose
-- shipped bridge chain guided the computation to a result the
-- plain walk would have produced; fallback counts sources where a
-- trigger fired and the plain walk ran instead. Sources with no
-- chain, or on mutable data, run the plain walk without touching
-- either counter.
local bridgeChainStats = { fast = 0, fallback = 0 }

-- Ring sizes (fix pass 7 Wave B, performance F5): 16 entries hold
-- the duo working set (local and partner frontier plus bridge
-- entries, with room for a moved or ticked variant of each)
-- without the two computes evicting each other, which the old
-- 4 entry rings did on every interleaved sync update.
local RING_SIZE = 16

-- Facts fingerprint (fix pass 7 Wave B, performance F4). The old
-- match required exact equality on every stored input, including
-- float player.x and player.y and every objective have count, so
-- any movement or objective tick was a cold pass. The fingerprint
-- below keys on exactly the inputs BuildFrontier and BridgeValues
-- read, audited from the code:
-- - player level, class, faction, race, and zoneId. Within-zone
--   position is never read: every leg in this file is priced
--   between quest waypoints, travel nodes, and the hearthstone
--   location, never from the player's coordinates. (Planner reads
--   position for its own step pricing, but it does not read it
--   through these caches.)
-- - completedQuests as a set.
-- - quest log membership and failed status, plus whether a verified
--   reward source's item is still needed. Unrelated progress ticks
--   do not invalidate the cache.
-- - hearthAvailable, hearthCooldownSeconds, and the hearthstone
--   location: its zoneId, plus its x and y bucketed coarsely
--   (below), because legSeconds prices the ground walk from the
--   stone to a target waypoint from those coordinates.
-- - flightPaths as a set, dungeonModes, runIntent (fix pass 42,
--   A2: approach entry authorization reads it), and skippedStops.
-- - partner presence and pinnedStops as a set (fix pass 10
--   Wave 2): the group gate reads exactly these two facts
--   (whether a partner record exists, and whether this quest
--   is pinned), never the partner's own fields or the pin
--   order, so presence and the set are the whole fingerprint
--   contribution. Leg pricing reads more of the partner (review
--   fix P2-10): the partner's level, class, known spells, and
--   bind zone reach the router's traveller level, ground speed,
--   and class shortcuts, so partnerFacts captures those beside
--   presence in both cache stores.
-- - stateVersion is NOT part of the fingerprint: the computation
--   never reads it, and State.Build bumps it for changes these
--   functions do not read (an objective tick, a position move),
--   which is exactly the false invalidation being fixed. Data and
--   tuning are still pinned by table identity plus their version
--   strings, and for mutable data by the full content comparison.
-- Position bucketing: coordinates that ARE read (the hearthstone
-- location only) are bucketed to a few map units by rounding to
-- the nearest integer map unit, so a sub-unit drift of the stone
-- record does not cold the caches while a real rebind does.
local function bucketCoord(v)
  if v == nil then return nil end
  return math.floor(v + 0.5)
end

-- Reward-sourced collect items (Pass 1 Stage A, generalized in
-- Council Pass 5 step 2 from the two hard-coded pairs to a rule over
-- the compiled chain fields). A collect objective with no placed
-- waypoint can still be priced when another quest's completion
-- grants the item. The compiled fields carry two proof shapes:
-- (a) child: the blocked quest has exactly one child quest (a
--     downstream quest whose parent_quest is the blocked quest) and
--     that child is a repeatable supply errand; it supplies the
--     blocked quest's final objective. Verified at authoring time
--     against the Forever QuestieDB 1.1.4 item records X-Item-6851-6
--     (1712 via 1714) and X-Item-272448-6 (95036 via 95042). A
--     parent with several children, or a child that runs only once,
--     does not attribute an item to a source on chain fields alone.
-- (b) predecessor: the blocked quest's direct predecessor
--     (prev_quest_id, with the blocked quest in the predecessor's
--     downstream) is named for the item the blocked quest's final
--     objective collects, and the blocked quest carries earlier
--     objectives of its own. Verified against X-Item-268484-6
--     (95140 via 95126, The Moonsilver Blade). A lone collect
--     objective is the delivery shape, whose item comes from the
--     previous quest's work rather than its reward, so this shape
--     requires the blocked quest to carry other objectives.
-- In both shapes the objective must be a single-unit collect with
-- no placed waypoint, and the sourcing quest must be fully placed
-- (giver, every objective, turn-in) so its route can be priced.
local function rewardSourcePlaced(source)
  if source == nil
      or source.giver_zone_id == nil or source.giver_x == nil
      or source.giver_y == nil
      or source.turnin_zone_id == nil or source.turnin_x == nil
      or source.turnin_y == nil
      or source.giver_kind == "item"
      or #(source.objectives or {}) == 0 then
    return false
  end
  for _, work in ipairs(source.objectives) do
    if (work.zone_id or source.zone_id) == nil
        or work.x == nil or work.y == nil then
      return false
    end
  end
  return true
end

local function rewardItemDescriptor(quests, parentId, objective,
    itemSources)
  if quests == nil then return nil end
  local parent = quests[parentId]
  if parent == nil then return nil end
  local objectives = parent.objectives or {}
  local first, last = 1, #objectives
  if objective ~= nil then
    local found = nil
    for index, candidate in ipairs(objectives) do
      if candidate == objective then found = index break end
    end
    if found == nil then return nil end
    first, last = found, found
  end
  for index = first, last do
    local required = objectives[index]
    if required.kind == "collect" and required.count == 1
        and required.target_item_id ~= nil
        and index == #objectives
        and (required.x == nil or required.y == nil
          or (required.zone_id or parent.zone_id) == nil) then
      -- Stage B evidence (Council Pass 5 step 4): when the data
      -- carries the emitted item sources, the emission is the
      -- authority for the reward relation. The emission covers
      -- every collect objective item in the shipped data, so an
      -- item with no entry, or an entry naming other quests,
      -- proves the candidate does not reward the item, and the
      -- structural proxy's claim fails. The shape conditions
      -- (final objective, single child, repeatable, placed,
      -- chain links) stay: they are routing policy, not source
      -- evidence. Without the emission (pre-Stage-B data,
      -- synthetic doubles) evidence stays nil and the proxy
      -- decides exactly as step 2 left it, including the
      -- predecessor name match, which is the proxy's substitute
      -- for the reward record the emission now carries.
      local evidence = nil
      if itemSources ~= nil then
        evidence = {}
        local entry = itemSources[required.target_item_id]
        for _, rewardId in ipairs(entry and entry.reward_quests
            or {}) do
          evidence[rewardId] = true
        end
      end
      local child, childId, childCount = nil, nil, 0
      for _, downstreamId in ipairs(parent.downstream_ids or {}) do
        local candidate = quests[downstreamId]
        if candidate ~= nil and candidate.parent_quest == parentId then
          child, childId = candidate, downstreamId
          childCount = childCount + 1
          if childCount > 1 then break end
        end
      end
      if childCount == 1 and child.is_repeatable == true
          and rewardSourcePlaced(child)
          and (evidence == nil or evidence[childId] == true) then
        return { index = index, itemId = required.target_item_id,
          sourceId = childId, relation = "child" }
      end
      local predId = parent.prev_quest_id
      local pred = predId ~= nil and quests[predId] or nil
      local predRewardOk
      if evidence ~= nil then
        predRewardOk = predId ~= nil and evidence[predId] == true
      else
        predRewardOk = pred ~= nil and pred.name ~= nil
          and required.notes ~= nil
          and pred.name:find(required.notes, 1, true) ~= nil
      end
      if pred ~= nil and #objectives > 1 and predRewardOk
          and rewardSourcePlaced(pred) then
        for _, downstreamId in ipairs(pred.downstream_ids or {}) do
          if downstreamId == parentId then
            return { index = index, itemId = required.target_item_id,
              sourceId = predId, relation = "predecessor" }
          end
        end
      end
    end
  end
  return nil
end

local function rewardItemSatisfied(entry, descriptor)
  local progress = (entry.objectives or {})[descriptor.index]
  return entry.readyToTurnIn == true or (progress ~= nil
    and (progress.finished == true or (progress.have or 0) >= 1))
end

-- The childNeeded exemption set (corrective pass 2, DR1-02):
-- the repeatable supply children that an in-log quest's final
-- objective still needs, exempt from the repeatable pollution
-- gate. Computed here, inside buildCtx, so every consumer of
-- a ctx (BuildFrontier's own pass, BridgeValues, the bridge
-- credit path) reads the SAME set. BuildFrontier used to
-- compute it after calling BridgeValues, on its own ctx, so
-- the bridge evaluation never saw it and the child earned no
-- bridge entry. The set's inputs are the log entries'
-- failed flags and reward-item satisfaction, both already
-- cache fingerprint facts through logStatusById, and the
-- per-source bridge reuse re-runs hardGate under the current
-- ctx, so a satisfaction change refuses a stale reuse.
local function childNeededFor(quests, log, itemSources)
  local out = {}
  if quests == nil or log == nil then return out end
  for _, entry in ipairs(log) do
    local descriptor = rewardItemDescriptor(quests,
      entry.questId, nil, itemSources)
    if descriptor ~= nil and descriptor.relation == "child"
        and not entry.isFailed
        and not rewardItemSatisfied(entry, descriptor) then
      out[descriptor.sourceId] = true
    end
  end
  return out
end

function Eligibility.RewardItemSource(quests, parentId, objective,
    itemSources)
  local descriptor = rewardItemDescriptor(quests, parentId,
    objective, itemSources)
  if descriptor == nil then return nil end
  return quests[descriptor.sourceId], descriptor.sourceId,
    descriptor.relation
end

-- Zone-drop source (Council Pass 5 step 3, classification
-- category (e)): a collect objective that names its dropper NPC
-- and the zone the dropper lives in, but carries no spawn point,
-- because the source data records the dropper as present in the
-- zone only. In the shipped data every such zone is a dungeon
-- instance area, and the dungeon record for the area carries a
-- name and priced entrances, so the drop can be routed and priced
-- at zone level: travel to the instance, farm inside. Returns the
-- dungeon id and record when the objective has that shape, or nil.
-- The quest itself must not be a dungeon quest: a dungeon quest's
-- unplaced objectives belong to the armed manual mode, and this
-- path must never become a way to plan an unarmed run. A dungeon
-- with no recorded entrance cannot be priced and proves nothing.
local zoneDropDungeonByArea = setmetatable({}, { __mode = "k" })

local function dungeonIdByArea(dungeons)
  local cached = zoneDropDungeonByArea[dungeons]
  if cached ~= nil then return cached end
  local ids = {}
  for id in pairs(dungeons) do ids[#ids + 1] = id end
  table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
  local byArea = {}
  for _, id in ipairs(ids) do
    local dungeon = dungeons[id]
    if type(dungeon) == "table" then
      if dungeon.area_id ~= nil and byArea[dungeon.area_id] == nil then
        byArea[dungeon.area_id] = id
      end
      for areaId in pairs(dungeon.instance_areas or {}) do
        if byArea[areaId] == nil then byArea[areaId] = id end
      end
    end
  end
  zoneDropDungeonByArea[dungeons] = byArea
  return byArea
end

function Eligibility.ZoneDropDungeon(dungeons, quest, objective)
  if dungeons == nil or quest == nil or objective == nil then
    return nil
  end
  if quest.dungeon_id ~= nil then return nil end
  if objective.kind ~= "collect" then return nil end
  if objective.target_npc_id == nil then return nil end
  if objective.x ~= nil and objective.y ~= nil then return nil end
  local zone = objective.zone_id or quest.zone_id
  if zone == nil then return nil end
  local dungeonId = dungeonIdByArea(dungeons)[zone]
  if dungeonId == nil then return nil end
  local dungeon = dungeons[dungeonId]
  if dungeon == nil or #(dungeon.entrances or {}) == 0 then
    return nil
  end
  return dungeonId, dungeon
end

local function logStatusById(log, data)
  local quests = data ~= nil and (data.quests or data) or nil
  local itemSources = data ~= nil and data.itemSources or nil
  local out = {}
  if log then
    for i = 1, #log do
      local entry = log[i]
      local descriptor = rewardItemDescriptor(quests, entry.questId,
        nil, itemSources)
      local status = entry.isFailed == true
      if descriptor ~= nil and not status
          and rewardItemSatisfied(entry, descriptor) then
        status = "item acquired"
      end
      -- A ready leaf bypasses the trivial and cleanup gates. Preserve
      -- readiness independently of reward-item and failure transitions.
      if entry.readyToTurnIn == true then
        status = status == "item acquired" and "ready with item"
          or (status and "ready failed" or "ready")
      end
      out[entry.questId] = status
    end
  end
  return out
end

-- The pinned stop ids of a snapshot as a set (fix pass 10
-- Wave 2): snapshot.pinnedStops is a list of quest ids in pin
-- order; the group gate reads membership only, so the cache
-- fingerprint stores and compares the set form.
local function pinIdSet(pinnedStops)
  local out = {}
  if pinnedStops then
    for i = 1, #pinnedStops do out[pinnedStops[i]] = true end
  end
  return out
end

-- Per-source bridge cache (fix pass 7 Wave B, performance F4):
-- on immutable data, each source quest's bridge result is stored
-- with the facts it depended on: the shared gate facts fingerprint
-- (player gate fields, hearth, flight paths, dungeon modes, and
-- tuning content, all captured in the store key below) plus the
-- completed status of the source and of every downstream target
-- within the hop limit, and the log and skip status of the source
-- and those targets. A later call reuses a source's stored result
-- when those facts are unchanged, even when an unrelated quest
-- completed, so one completion recomputes only the sources whose
-- downstream neighbourhood it touches instead of the whole table.
-- Mutable data keeps the whole-snapshot single entry path: an
-- in-place data mutation cannot be detected per source, and the
-- content comparison there is the guarantee (fix pass 5, W3-M2).
-- The store is a short list keyed by gate facts, not a single
-- entry: a duo recompute alternates local and partner facts, and
-- a single store would be rebuilt on every alternation, evicting
-- the other player's sources each time. Four stores hold the duo
-- pair plus a moved or ticked variant of each.
local perSourceStores = {}

local function copySet(t)
  local out = {}
  if t then
    for k, v in pairs(t) do out[k] = v end
  end
  return out
end

-- Deep copy of a nested array of scalars (a list, or a list of
-- lists), or nil when absent. Used for prereq groups and other
-- nested list data.
local function copyDeepList(t)
  if t == nil then return nil end
  if type(t) ~= "table" then return t end
  local out = {}
  for i = 1, #t do out[i] = copyDeepList(t[i]) end
  return out
end

-- Content comparison for the cache, defined after resolveData below
-- (copyDataContent needs it) and forward-declared here so the match
-- and store functions above can call them.
local copyDataContent
local copyTuningContent
local tuningContentMatches
local dataContentMatches

local function cacheSetsEqual(a, b)
  if a == nil then a = {} end
  if b == nil then b = {} end
  for k in pairs(a) do
    if not b[k] then return false end
  end
  for k in pairs(b) do
    if not a[k] then return false end
  end
  return true
end

local function cacheTablesEqual(a, b)
  if a == nil then a = {} end
  if b == nil then b = {} end
  for k, v in pairs(a) do
    if b[k] ~= v then return false end
  end
  for k, v in pairs(b) do
    if a[k] ~= v then return false end
  end
  return true
end

-- True when the incoming call reads exactly the inputs the cached
-- entry was computed from, under the facts fingerprint above: the
-- player compare covers the player fields the computation touches
-- (level, class, faction, race, zoneId; position is not read),
-- the log compare includes failed status, and the hearthstone
-- location compare buckets its coordinates.
-- Restriction key for a frontier restricted BridgeValues call
-- (live recompute optimization pass, Wave 3 lever 3, Part A). A
-- sourceSet is a set table { [questId] = true }; its key is the
-- sorted quest ids joined, content derived so repeated Planner
-- calls with the same frontier produce the same key and hit warm.
-- A nil sourceSet (unrestricted call) has a nil key.
local function restrictionKeyFor(sourceSet)
  if sourceSet == nil then return nil end
  -- Numeric ids sort numerically with the built in sort (a Lua
  -- comparator callback here cost milliseconds per call on the
  -- warm path, measured with the perf probe in Wave 3); non
  -- numeric keys sort after them by string form so mixed sets
  -- stay deterministic.
  local nums, others = {}, nil
  for k, included in pairs(sourceSet) do
    -- Use exactly the membership test used by the source walk.
    -- A string spelling of a quest ID cannot admit a numeric ID.
    if included then
      if type(k) == "number" then
        nums[#nums + 1] = k
      else
        others = others or {}
        local text = tostring(k)
        others[#others + 1] = type(k) .. #text .. ":" .. text
      end
    end
  end
  table.sort(nums)
  local key = table.concat(nums, ",")
  if not others then return key end
  table.sort(others)
  return key .. "|" .. table.concat(others)
end

-- The partner facts leg pricing reads (review fix P2-10): the
-- partner's level and class feed the router's traveller level and
-- effective ground speed, the partner's known spells feed both
-- speed and the duo class-shortcut rule, and the partner's bind
-- zone gates the Astral Recall shortcut. Captured beside partner
-- presence in both cache stores below and compared by value, so a
-- partner levelling, changing class facts, learning a spell, or
-- rebinding never hits a bridge entry priced for another traveller.
local function partnerFacts(snapshot)
  local partner = snapshot ~= nil and snapshot.partner or nil
  if type(partner) ~= "table" then return nil end
  local bind = partner.hearthstoneLocation
  return {
    level = partner.level,
    class = partner.class,
    knownSpells = copySet(partner.knownSpells),
    bindZoneId = type(bind) == "table" and bind.zoneId or nil,
  }
end

local function partnerFactsMatch(saved, snapshot)
  local current = partnerFacts(snapshot)
  if (saved == nil) ~= (current == nil) then return false end
  if saved == nil then return true end
  if saved.level ~= current.level or saved.class ~= current.class
      or saved.bindZoneId ~= current.bindZoneId then
    return false
  end
  return cacheSetsEqual(saved.knownSpells, current.knownSpells)
end

local function bridgeCacheEntryMatches(entry, snapshot, data, tuning,
    restrictionKey)
  if entry == nil then return false end
  -- Restriction match: an unrestricted call is served only by an
  -- unrestricted entry. A restricted call is served by an entry
  -- with the same restriction key, or by an unrestricted entry,
  -- which is a superset of the restricted result. A restricted
  -- entry never serves a different restriction or an unrestricted
  -- call, so a partial result can never stand in for a full one.
  if restrictionKey == nil then
    if entry.restrictionKey ~= nil then return false end
  else
    if entry.restrictionKey ~= nil
        and entry.restrictionKey ~= restrictionKey then
      return false
    end
  end
  if entry.data ~= data or entry.tuning ~= tuning then return false end
  if snapshot.dataVersion ~= entry.dataVersion then return false end
  if snapshot.tuningVersion ~= entry.tuningVersion then return false end
  local player = snapshot.player or {}
  local savedPlayer = entry.player
  if player.level ~= savedPlayer.level
      or player.class ~= savedPlayer.class
      or player.faction ~= savedPlayer.faction
      or player.race ~= savedPlayer.race
      or player.xpMax ~= savedPlayer.xpMax
      or player.zoneId ~= savedPlayer.zoneId then
    return false
  end
  if not cacheSetsEqual(snapshot.completedQuests,
      entry.completedQuests) then
    return false
  end
  if not cacheTablesEqual(logStatusById(snapshot.questLog, data),
      entry.logStatus) then
    return false
  end
  if snapshot.hearthAvailable ~= entry.hearthAvailable then
    return false
  end
  if snapshot.hearthCooldownSeconds ~= entry.hearthCooldownSeconds then
    return false
  end
  local hearth = snapshot.hearthstoneLocation
  local savedHearth = entry.hearthstoneLocation
  if (hearth == nil) ~= (savedHearth == nil) then return false end
  if hearth ~= nil then
    if hearth.zoneId ~= savedHearth.zoneId
        or bucketCoord(hearth.x) ~= savedHearth.x
        or bucketCoord(hearth.y) ~= savedHearth.y then
      return false
    end
  end
  if not cacheSetsEqual(snapshot.flightPaths, entry.flightPaths) then
    return false
  end
  if not cacheTablesEqual(snapshot.dungeonModes, entry.dungeonModes) then
    return false
  end
  -- Bridge entry pricing reads the joint (leader) mode map
  -- (fix pass 49, D-C1), so the resolved map is a fingerprint
  -- fact beside the canonical one.
  if not cacheTablesEqual(resolveJointModes(snapshot),
      entry.jointModes) then
    return false
  end
  if not cacheTablesEqual(snapshot.runIntent, entry.runIntent) then
    return false
  end
  if not cacheSetsEqual(snapshot.skippedStops, entry.skippedStops) then
    return false
  end
  -- Group gate facts (fix pass 10 Wave 2): partner presence and
  -- the pinned set, the two snapshot facts the group gate reads.
  if (snapshot.partner ~= nil) ~= entry.partnerPresent then
    return false
  end
  -- Partner traveller facts (review fix P2-10): leg pricing reads
  -- them through the router, so they are fingerprint facts too.
  if not partnerFactsMatch(entry.partner, snapshot) then
    return false
  end
  if not cacheSetsEqual(pinIdSet(snapshot.pinnedStops),
      entry.pinnedStops) then
    return false
  end
  -- Availability gate facts (fix pass 9, F02): the profession and
  -- reputation maps hardGate reads, compared by value so a changed
  -- level or standing never hits a stale frontier or bridge entry.
  if not cacheTablesEqual(snapshot.professions, entry.professions) then
    return false
  end
  if (snapshot.professionsComplete == true)
      ~= (entry.professionsComplete == true) then
    return false
  end
  -- History confidence (step D2.6a): BuildFrontier's
  -- prerequisite-blocked reason reads the completed-history
  -- confidence (fix pass 8, api-compat F1): partial history
  -- names the prerequisite unknown, complete history names
  -- it not met. The reason is part of the cached frontier,
  -- so the confidence is a fingerprint fact; without it two
  -- snapshots differing only in confidence served each
  -- other's reason.
  if (snapshot.completedHistoryPartial == true)
      ~= (entry.completedHistoryPartial == true) then
    return false
  end
  if not cacheTablesEqual(snapshot.reputations, entry.reputations) then
    return false
  end
  if not cacheSetsEqual(snapshot.knownSpells, entry.knownSpells) then
    return false
  end
  if (snapshot.knownSpellsComplete == true)
      ~= (entry.knownSpellsComplete == true) then
    return false
  end
  if not tuningContentMatches(entry.tuningContent, tuning) then
    return false
  end
  if not entry.immutable then
    if not dataContentMatches(entry.dataContent, data) then
      return false
    end
  end
  return true
end

local function bridgeCacheMatches(snapshot, data, tuning, restrictionKey)
  if isImmutableData(data) then
    for i = 1, #liveBridgeRing do
      if bridgeCacheEntryMatches(liveBridgeRing[i], snapshot, data,
          tuning, restrictionKey) then
        return liveBridgeRing[i]
      end
    end
    return nil
  end
  if bridgeCacheEntryMatches(bridgeCache, snapshot, data, tuning,
      restrictionKey) then
    return bridgeCache
  end
  return nil
end

local function buildCacheEntry(snapshot, data, tuning, result,
    restrictionKey)
  local player = snapshot.player or {}
  local hearthLocation = nil
  if snapshot.hearthstoneLocation ~= nil then
    hearthLocation = {
      zoneId = snapshot.hearthstoneLocation.zoneId,
      x = bucketCoord(snapshot.hearthstoneLocation.x),
      y = bucketCoord(snapshot.hearthstoneLocation.y),
    }
  end
  local immutable = isImmutableData(data)
  -- Fix pass 8 (performance Finding 1): do not write the copy as
  -- `immutable and nil or copyDataContent(data)`. In Lua that idiom
  -- calls the copy on both branches, because `immutable and nil`
  -- is nil, and `nil or copyDataContent(data)` then runs the copy.
  -- Immutable data never needs the stored copy: the match path
  -- skips it, so build the entry without the field and only copy
  -- for mutable data.
  local entry = {
    data = data,
    tuning = tuning,
    restrictionKey = restrictionKey,
    immutable = immutable,
    tuningContent = copyTuningContent(tuning),
    dataContent = nil,
    dataVersion = snapshot.dataVersion,
    tuningVersion = snapshot.tuningVersion,
    player = {
      level = player.level,
      class = player.class,
      faction = player.faction,
      race = player.race,
      xpMax = player.xpMax,
      zoneId = player.zoneId,
    },
    completedQuests = copySet(snapshot.completedQuests),
    logStatus = logStatusById(snapshot.questLog, data),
    hearthAvailable = snapshot.hearthAvailable,
    hearthCooldownSeconds = snapshot.hearthCooldownSeconds,
    hearthstoneLocation = hearthLocation,
    flightPaths = copySet(snapshot.flightPaths),
    dungeonModes = copySet(snapshot.dungeonModes),
    jointModes = copySet(resolveJointModes(snapshot)),
    runIntent = copySet(snapshot.runIntent),
    skippedStops = copySet(snapshot.skippedStops),
    partnerPresent = snapshot.partner ~= nil,
    partner = partnerFacts(snapshot),
    pinnedStops = pinIdSet(snapshot.pinnedStops),
    professions = copySet(snapshot.professions),
    professionsComplete = snapshot.professionsComplete == true,
    completedHistoryPartial =
      snapshot.completedHistoryPartial == true,
    reputations = copySet(snapshot.reputations),
    knownSpells = copySet(snapshot.knownSpells),
    knownSpellsComplete = snapshot.knownSpellsComplete == true,
    result = result,
  }
  if not immutable then
    entry.dataContent = copyDataContent(data)
  end
  return entry
end

local function storeBridgeCache(snapshot, data, tuning, result,
    restrictionKey)
  local entry = buildCacheEntry(snapshot, data, tuning, result,
    restrictionKey)
  if entry.immutable then
    table.insert(liveBridgeRing, 1, entry)
    if #liveBridgeRing > RING_SIZE then
      table.remove(liveBridgeRing)
    end
  else
    bridgeCache = entry
  end
end

-- A restricted plan can reuse an unrestricted master without
-- cloning entries the caller cannot read. Other callers keep the
-- public superset behavior. Never lend out a cached target table.
local function copyBridgeValues(result, selected)
  local out = {}
  for qid, included in pairs(selected or result) do
    local entry = included
    if selected then entry = result[qid] end
    if included and entry then
      local targets = {}
      if entry.targets then
        for i = 1, #entry.targets do
          local t = entry.targets[i]
          targets[i] = {
            questId = t.questId,
            xp = t.xp,
            time = t.time,
            hop = t.hop,
          }
        end
      end
      out[qid] = { value = entry.value, time = entry.time, targets = targets }
    end
  end
  return out
end

-- Cache counters for the regression test and profiling. Returns a
-- fresh table so callers cannot mutate the counters.
function Eligibility.BridgeCacheStats()
  return { hits = bridgeCacheStats.hits,
    misses = bridgeCacheStats.misses }
end

-- Chain-guided fast path counters, mirroring BridgeCacheStats.
-- Returns a fresh table so callers cannot mutate the counters.
function Eligibility.BridgeChainStats()
  return { fast = bridgeChainStats.fast,
    fallback = bridgeChainStats.fallback }
end

-- Test isolation only: drops the entry and resets the counters.
function Eligibility.ClearBridgeCache()
  bridgeCache = nil
  liveBridgeRing = {}
  liveFrontierRing = {}
  perSourceStores = {}
  bridgeCacheStats = { hits = 0, misses = 0 }
  bridgeChainStats = { fast = 0, fallback = 0 }
end

-- Deep copy of a blocked list ({ questId, reason } entries), so a
-- caller mutating a returned frontier can never corrupt the
-- cached master (routing-core F6).
-- Deep copy of an unresolved list ({ questId, gates, note }
-- entries), with the same defensive-copy discipline as the blocked
-- list: a caller mutating a returned frontier never corrupts the
-- cached master.
local function copyUnresolvedList(t)
  local out = {}
  if t then
    for i = 1, #t do
      out[i] = {
        questId = t[i].questId,
        gates = copyList(t[i].gates),
        note = t[i].note,
      }
    end
  end
  return out
end

local function copyBlockedList(t)
  local out = {}
  if t then
    for i = 1, #t do
      out[i] = { questId = t[i].questId, reason = t[i].reason }
    end
  end
  return out
end


-- Unknown dungeon mode strings are rejected with a named error instead
-- of passing eligibility and failing later at planning time. Keys are
-- visited in sorted order so the reported mode is deterministic.
-- True when State defaulted the snapshot position (fix pass
-- 18, capture F2): the fabricated zone 0 / 50 / 50 point is not
-- a measured position, and no route may be priced from it.
-- TownStop already refuses such snapshots; the routing layers
-- now refuse them the same way.
local function positionDefaulted(snapshot)
  if snapshot == nil
      or type(snapshot.defaultsApplied) ~= "table" then
    return false
  end
  for _, key in ipairs(snapshot.defaultsApplied) do
    if key == "position" then return true end
  end
  return false
end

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
  return quests, prereqs, dungeons
end

-- Scalar quest fields BridgeValues reads, shared by the copy and
-- the match below so the two can never drift apart. List fields
-- (class_ids, race_ids, objectives, prereq_groups, downstream_ids)
-- are handled separately in both places.
local QUEST_CONTENT_SCALARS = {
  "faction",
  "class_id",
  "race_id",
  "min_level",
  "level",
  "quest_level",
  "max_useful_level",
  "xp",
  "xp_known",
  "exclusive_group_id",
  "parent_quest",
  "dungeon_id",
  "excluded_from_planning",
  "eligibility_unknown",
  "excluded_by_hint",
  -- Frontier pollution gate inputs (fix pass 10 Wave 2): the
  -- gates read these three flags, so the content copy carries
  -- them like every other gate input.
  "is_repeatable",
  "is_event",
  "is_group",
  "source_unavailable",
  "sort_id",
  -- Availability and minimum-level gate inputs (fix pass 18,
  -- planner D-2 and A-1): the bridge credit path reads these
  -- through availabilityCheck and the unresolved minimum test,
  -- so the content fingerprint carries them like every other
  -- gate input. required_ranks is a list of pairs and is copied
  -- separately below, like prereq_groups.
  "min_level_known",
  "disabled_by_quest",
  "available_until_completed",
  "available_starting_with",
  "required_spell",
  "required_specialization",
  "giver_kind",
  "giver_x",
  "giver_y",
  "giver_zone_id",
  "turnin_x",
  "turnin_y",
  "turnin_zone_id",
  "zone_id",
  "objective_seconds",
  "turnin_seconds",
}

-- Every tuning field BridgeValues reads (fix pass 5, W3-M2). The
-- list is the audit of ctx.tuning uses in this file: the bridge
-- schedule, the trivial rule, and every constant legSeconds,
-- groundSeconds, flightSeconds, and priceRoute price with.
local TUNING_CONTENT_FIELDS = {
  "bridgeMaxHops",
  "liveBridgeMaxHops",
  "outlevelGap",
  "trivialXpCap",
  "trivialXpCapLevelFraction",
  "mapUnitYards",
  "groundSpeedYardsPerSecond",
  "groundFactorOpen",
  "groundFactorIndoor",
  "flightBaseSeconds",
  "flightSecondsPer1000Yards",
  "dungeonEntrySeconds",
  "boatDefaultSeconds",
  "hearthCastSeconds",
  "hearthSaveThresholdSeconds",
  "turninSeconds",
  "combatWindowLowCutoff",
  "combatWindowLowMax",
  "combatWindowMax",
  "dynamicGroundSpeed",
  "mountSpeed60YardsPerSecond",
  "mountSpeed100YardsPerSecond",
  "aspectCheetahSpeedYardsPerSecond",
  "ghostWolfSpeedYardsPerSecond",
  "travelFormSpeedYardsPerSecond",
  "classTeleportCastSeconds",
  "clusterRadiusYards",
  "cleanupRotLevelBand",
  "lethalZoneLevelMargin",
  "lethalZonePenaltySeconds",
  "lethalZoneExtraSecondsPerLevel",
}

local function listsEqual(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function listsOfListsEqual(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  if #a ~= #b then return false end
  for i = 1, #a do
    if not listsEqual(a[i], b[i]) then return false end
  end
  return true
end

-- Shallow copy of a flat pair table (the availability pair fields
-- required_skill, required_min_rep, required_max_rep), or nil.
local function copyPair(t)
  if type(t) ~= "table" then return nil end
  local out = {}
  for k, v in pairs(t) do out[k] = v end
  return out
end

local function pairsEqual(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  for k, v in pairs(a) do
    if b[k] ~= v then return false end
  end
  for k, v in pairs(b) do
    if a[k] ~= v then return false end
  end
  return true
end

-- Copy and comparison for required_ranks, a list of flat pair
-- tables ({ skill_id, value } entries), or nil (fix pass 18,
-- planner D-2).
local function copyPairList(t)
  if type(t) ~= "table" then return nil end
  local out = {}
  for i = 1, #t do out[i] = copyPair(t[i]) end
  return out
end

local function pairListsEqual(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  if #a ~= #b then return false end
  for i = 1, #a do
    if not pairsEqual(a[i], b[i]) then return false end
  end
  return true
end

local function countKeys(t)
  local n = 0
  if t then
    for _ in pairs(t) do n = n + 1 end
  end
  return n
end

copyTuningContent = function(tuning)
  local out = {}
  for i = 1, #TUNING_CONTENT_FIELDS do
    local field = TUNING_CONTENT_FIELDS[i]
    out[field] = tuning[field]
  end
  if tuning.bridgeDiscounts == nil then
    out.bridgeDiscounts = nil
  else
    out.bridgeDiscounts = copyList(tuning.bridgeDiscounts)
  end
  if tuning.liveBridgeDiscounts == nil then
    out.liveBridgeDiscounts = nil
  else
    out.liveBridgeDiscounts = copyList(tuning.liveBridgeDiscounts)
  end
  out.trivialXpCapLowLevels = copyPair(tuning.trivialXpCapLowLevels)
  out.shortcutCooldownSeconds = copyPair(tuning.shortcutCooldownSeconds)
  return out
end

-- True when a stored tuning copy still matches the live tuning
-- table on every field BridgeValues reads.
tuningContentMatches = function(stored, tuning)
  for i = 1, #TUNING_CONTENT_FIELDS do
    local field = TUNING_CONTENT_FIELDS[i]
    if stored[field] ~= tuning[field] then return false end
  end
  if not listsEqual(stored.bridgeDiscounts, tuning.bridgeDiscounts) then
    return false
  end
  if not listsEqual(stored.liveBridgeDiscounts, tuning.liveBridgeDiscounts) then
    return false
  end
  if not pairsEqual(stored.trivialXpCapLowLevels, tuning.trivialXpCapLowLevels) then
    return false
  end
  return pairsEqual(stored.shortcutCooldownSeconds, tuning.shortcutCooldownSeconds)
end

-- A copy of every data field BridgeValues reads (fix pass 5,
-- W3-M2): per quest the gates, the decay inputs, the coordinates,
-- the objectives, and the quest-level prereq and downstream lists;
-- per prereq field the id-keyed lists; per dungeon the
-- dungeon-only prerequisite list; per travel edge and node the
-- fields the leg and reachability checks read. Fields no reader
-- touches (compiled reference estimates, names, source markers)
-- are left out, so changing one cannot false-miss the cache.
-- Key counts ride with the copy so the match never counts keys
-- itself on the stored side.
copyDataContent = function(data)
  local quests, prereqs, dungeons = resolveData(data)
  local travel = data.travel or data.travelGraph or {}
  if travel.edges == nil and data.travelEdges ~= nil then
    travel = { edges = data.travelEdges, nodes = data.travelNodes or {} }
  end
  local outQuests = {}
  for id, quest in pairs(quests) do
    local objectives = nil
    if quest.objectives ~= nil then
      objectives = {}
      for i = 1, #quest.objectives do
        local obj = quest.objectives[i]
        objectives[i] = { x = obj.x, y = obj.y, zone_id = obj.zone_id,
          kind = obj.kind, target_item_id = obj.target_item_id, count = obj.count }
      end
    end
    local copy = {
      class_ids = copyList(quest.class_ids),
      race_ids = copyList(quest.race_ids),
      objectives = objectives,
      prereq_groups = copyDeepList(quest.prereq_groups),
      downstream_ids = copyList(quest.downstream_ids),
      required_skill = copyPair(quest.required_skill),
      required_min_rep = copyPair(quest.required_min_rep),
      required_max_rep = copyPair(quest.required_max_rep),
      required_ranks = copyPairList(quest.required_ranks),
    }
    for i = 1, #QUEST_CONTENT_SCALARS do
      local field = QUEST_CONTENT_SCALARS[i]
      copy[field] = quest[field]
    end
    outQuests[id] = copy
  end
  local outPrereqs = {}
  local prereqCounts = {}
  for field, byId in pairs(prereqs) do
    local copy = {}
    for id, value in pairs(byId) do
      copy[id] = copyDeepList(value)
    end
    outPrereqs[field] = copy
    prereqCounts[field] = countKeys(byId)
  end
  local outDungeons = {}
  for id, dungeon in pairs(dungeons) do
    if type(dungeon) == "table" then
      outDungeons[id] = {
        dungeon_only_prerequisite_ids =
          copyList(dungeon.dungeon_only_prerequisite_ids),
      }
    else
      outDungeons[id] = dungeon
    end
  end
  local outEdges = {}
  for i = 1, #(travel.edges or {}) do
    local edge = travel.edges[i]
    outEdges[i] = {
      cost_seconds = edge.cost_seconds,
      from_node_id = edge.from_node_id,
      kind = edge.kind,
      requires = copyList(edge.requires),
      to_node_id = edge.to_node_id,
      -- Faction gates bridge pricing through edgeRequiresMet
      -- (fix pass 18, planner D-2).
      faction = edge.faction,
    }
  end
  local outNodes = {}
  for id, node in pairs(travel.nodes or {}) do
    outNodes[id] = {
      x = node.x,
      y = node.y,
      zone_id = node.zone_id,
      requires = copyList(node.requires),
      faction = node.faction,
    }
  end
  -- Item source evidence (Council Pass 5 step 4): the reward
  -- resolver reads reward_quests through the descriptor, so the
  -- mutable-data fingerprint carries them like every other gate
  -- input. Drop points are planner-only and are not read here.
  local outItemSources = nil
  if data.itemSources ~= nil then
    outItemSources = {}
    for iid, entry in pairs(data.itemSources) do
      if type(entry) == "table" then
        outItemSources[iid] = {
          reward_quests = copyList(entry.reward_quests),
        }
      else
        outItemSources[iid] = entry
      end
    end
  end
  return {
    quests = outQuests,
    questCount = countKeys(quests),
    prereqs = outPrereqs,
    prereqFieldCount = countKeys(prereqs),
    prereqCounts = prereqCounts,
    dungeons = outDungeons,
    dungeonCount = countKeys(dungeons),
    travel = { edges = outEdges, nodes = outNodes },
    nodeCount = countKeys(travel.nodes or {}),
    itemSources = outItemSources,
    itemSourceCount = countKeys(data.itemSources or {}),
  }
end

-- True when a stored data copy still matches the live data tables
-- on every field BridgeValues reads. Walks the stored copies
-- against the live tables directly: no fresh copy, no recursion,
-- and no per-value function calls on the hot path. A per-lookup
-- scan of the read fields is the same order as BridgeValues
-- itself; measured at about 0.5 ms a hit against a 0.04 ms
-- identity-only hit and a 1.5 ms recompute, it keeps the cache
-- worth having while closing the in-place mutation hole.
dataContentMatches = function(stored, data)
  local quests, prereqs, dungeons = resolveData(data)
  local travel = data.travel or data.travelGraph or {}
  if travel.edges == nil and data.travelEdges ~= nil then
    travel = { edges = data.travelEdges, nodes = data.travelNodes or {} }
  end
  if countKeys(quests) ~= stored.questCount then return false end
  for id, sq in pairs(stored.quests) do
    local q = quests[id]
    if q == nil then return false end
    for i = 1, #QUEST_CONTENT_SCALARS do
      local field = QUEST_CONTENT_SCALARS[i]
      if sq[field] ~= q[field] then return false end
    end
    if not listsEqual(sq.class_ids, q.class_ids) then return false end
    if not listsEqual(sq.race_ids, q.race_ids) then return false end
    if not listsEqual(sq.downstream_ids, q.downstream_ids) then
      return false
    end
    if not listsOfListsEqual(sq.prereq_groups, q.prereq_groups) then
      return false
    end
    if not pairsEqual(sq.required_skill, q.required_skill) then
      return false
    end
    if not pairsEqual(sq.required_min_rep, q.required_min_rep) then
      return false
    end
    if not pairsEqual(sq.required_max_rep, q.required_max_rep) then
      return false
    end
    if not pairListsEqual(sq.required_ranks, q.required_ranks) then
      return false
    end
    local so = sq.objectives
    local qo = q.objectives
    if so == nil and qo ~= nil then return false end
    if so ~= nil and qo == nil then return false end
    if so ~= nil then
      if #so ~= #qo then return false end
      for i = 1, #so do
        if so[i].x ~= qo[i].x or so[i].y ~= qo[i].y
            or so[i].zone_id ~= qo[i].zone_id
            or so[i].kind ~= qo[i].kind or so[i].target_item_id ~= qo[i].target_item_id
            or so[i].count ~= qo[i].count then
          return false
        end
      end
    end
  end
  if countKeys(prereqs) ~= stored.prereqFieldCount then return false end
  for field, byId in pairs(stored.prereqs) do
    local live = prereqs[field]
    if live == nil then return false end
    if countKeys(live) ~= stored.prereqCounts[field] then return false end
    for id, value in pairs(byId) do
      local lv = live[id]
      if value == nil and lv ~= nil then return false end
      if value ~= nil and lv == nil then return false end
      if value ~= nil then
        if type(value) ~= "table" or type(lv) ~= "table" then
          if value ~= lv then return false end
        elseif #value ~= #lv then
          return false
        else
          for i = 1, #value do
            if type(value[i]) == "table" or type(lv[i]) == "table" then
              if not listsEqual(value[i], lv[i]) then return false end
            elseif value[i] ~= lv[i] then
              return false
            end
          end
        end
      end
    end
  end
  if countKeys(dungeons) ~= stored.dungeonCount then return false end
  for id, sd in pairs(stored.dungeons) do
    local d = dungeons[id]
    if d == nil then return false end
    if type(d) ~= "table" then
      if sd ~= d then return false end
    elseif not listsEqual(sd.dungeon_only_prerequisite_ids,
        d.dungeon_only_prerequisite_ids) then
      return false
    end
  end
  local edges = travel.edges or {}
  local sedges = stored.travel.edges or {}
  if #edges ~= #sedges then return false end
  for i = 1, #edges do
    local e = edges[i]
    local se = sedges[i]
    if se.cost_seconds ~= e.cost_seconds
        or se.from_node_id ~= e.from_node_id
        or se.kind ~= e.kind
        or se.to_node_id ~= e.to_node_id
        or se.faction ~= e.faction
        or not listsEqual(se.requires, e.requires) then
      return false
    end
  end
  local nodes = travel.nodes or {}
  if countKeys(nodes) ~= stored.nodeCount then return false end
  for id, sn in pairs(stored.travel.nodes) do
    local n = nodes[id]
    if n == nil then return false end
    if sn.x ~= n.x or sn.y ~= n.y or sn.zone_id ~= n.zone_id
        or sn.faction ~= n.faction
        or not listsEqual(sn.requires, n.requires) then
      return false
    end
  end
  local liveSources = data.itemSources
  if (liveSources == nil) ~= (stored.itemSources == nil) then
    return false
  end
  if liveSources ~= nil then
    if countKeys(liveSources) ~= stored.itemSourceCount then
      return false
    end
    for iid, sentry in pairs(stored.itemSources) do
      local lentry = liveSources[iid]
      if lentry == nil then return false end
      if type(sentry) ~= "table" or type(lentry) ~= "table" then
        if sentry ~= lentry then return false end
      elseif not listsEqual(sentry.reward_quests,
          lentry.reward_quests) then
        return false
      end
    end
  end
  return true
end

local function questField(quest, prereqs, qid, field)
  if quest[field] ~= nil then return quest[field] end
  if prereqs[field] and prereqs[field][qid] ~= nil then
    return prereqs[field][qid]
  end
  return nil
end

local function groupsSatisfiedBy(groups, isMember)
  for i = 1, #groups do
    local group = groups[i]
    if #group > 0 then
      local ok = false
      for j = 1, #group do
        if isMember(group[j]) then ok = true break end
      end
      if not ok then return false end
    end
  end
  return true
end

local function groupsSatisfied(groups, set)
  return groupsSatisfiedBy(groups, function(id) return set[id] end)
end

-- Forever XP decay, verified from Questie QuestieXP.lua getAdjustedXP
-- (the cmangos formula), see docs/phase0/questiedb-audit.md section 4.
-- mult = clamp(2 * (questLevel - charLevel) + 20, 1, 10); xp is baseXP
-- times mult over 10, then the cmangos rounding buckets. Full XP at 5
-- or fewer levels over the quest, 0.8x at 6 over, down to a 0.1x floor
-- at 10 or more over. Anchors: base 1000, quest 20, char 20 gives 1000;
-- char 27 gives 600. Unknown XP stays nil at the callers.
local function decayXp(baseXp, questLevel, charLevel)
  if baseXp == nil then return nil end
  local mult = 2 * (questLevel - charLevel) + 20
  if mult < 1 then mult = 1 end
  if mult > 10 then mult = 10 end
  local xp = baseXp * mult / 10
  if xp <= 100 then
    xp = 5 * math.floor((xp + 2) / 5)
  elseif xp <= 500 then
    xp = 10 * math.floor((xp + 5) / 10)
  elseif xp <= 1000 then
    xp = 25 * math.floor((xp + 12) / 25)
  else
    xp = 50 * math.floor((xp + 25) / 50)
  end
  return xp
end

Eligibility.DecayXp = decayXp

-- Unrested normal-mob Classic estimate. Never use to grant credit,
-- satisfy prerequisites or infer a partner's level.
local function roundKillXp(x)
  local n = math.floor(x)
  if x-n == 0.5 then return n+n%2 end
  return math.floor(x+0.5)
end

function Eligibility.SoloKillXp(level, mob)
  if level >= 60 then return 0 end
  local base = 45+5*level
  if mob >= level then return roundKillXp(base*(20+math.min(4,mob-level))/20) end
  local gray = level <= 5 and 0 or level <= 39 and level-5-math.floor(level/10)
    or level-1-math.floor(level/5)
  if mob <= gray then return 0 end
  local zd = level<8 and 5 or level<10 and 6 or level<12 and 7 or level<16 and 8
    or level<20 and 9 or level<30 and 11 or level<40 and 12 or level<45 and 13
    or level<50 and 14 or level<55 and 15 or 16
  return roundKillXp(base*(zd+mob-level)/zd)
end

-- Only the compiler can mark an objective as a priced combat source.
-- Missing mob data, alternative sources and non-combat work earn no
-- projected reward. The optional modes are journey sensitivity checks.
function Eligibility.SoloFights(o, left, mode)
  if not o.mob_min_level or not o.mob_max_level or not o.target_npc_id or left <= 0 then return end
  if o.kind == "kill" then return left end
  if mode == "kills" or o.kind ~= "collect" or o.verb == "buy" or o.source_quest_id
      or not o.target_item_id or not o.drop_pct or o.drop_pct <= 0 then return end
  return mode == "single" and left or math.floor(left*100/o.drop_pct+0.5)
end

-- Combat-bearing objectives for the level window (fix pass 9
-- Wave H): at least one objective of kind kill or collect. The
-- shipped objective record carries kind, count, notes,
-- objective_id, coordinates, and target ids or names, and no
-- hostility field, so an interact objective cannot be told
-- hostile from friendly in the shipped data and never counts;
-- kill and collect are the whole test. A quest with no
-- objectives at all is not combat-bearing.
local function hasCombatObjective(quest)
  local objectives = quest.objectives
  if objectives == nil then return false end
  for i = 1, #objectives do
    local kind = objectives[i].kind
    if kind == "kill" or kind == "collect" then return true end
  end
  return false
end

Eligibility.HasCombatObjective = hasCombatObjective

-- Frontier pollution gates (fix pass 10 Wave 2, V2 P0-2): three
-- quest classes the shipped data can now name, kept out of the
-- frontier unless the player already holds the quest.
-- - Repeatable quests (is_repeatable, QuestieDB specialFlags
--   bit 1, shipped since the first ingest): a repeatable is
--   farm content, never a route step; left in, 14 of them sat
--   in a level 22 frontier. Automation already refused to
--   auto-accept them; the frontier never checked.
-- - Event quests (is_event, stamped by the ingest from the
--   QuestieDB zoneOrSort category plus proven supplements):
--   holiday and world-event quests (Winter Veil, the Ahn'Qiraj
--   war effort, Darkmoon Faire, and kin) are only live while
--   their event runs, and their level 60 talk intros otherwise
--   hijack low level plans on raw XP (8796 pays 9950 XP).
-- - Group quests (is_group, stamped by the ingest from the
--   source raid flag and elite ranked objective targets):
--   policy, owner-delegated Nov 23 and reversible: a SOLO
--   snapshot (no partner record) excludes them from committed
--   plans; a duo snapshot keeps them eligible. A pinned group
--   quest stays eligible solo: the pin is the player's own
--   override of the default. Pins are visible at this layer
--   (snapshot.pinnedStops), so the exception lives here, not
--   in the Planner.
-- A quest already in the log is exempt from all three: log
-- membership is evidence it was taken deliberately, the same
-- exemption the level window and availability gates use. The
-- gates sit in both hardGate and permanentGateReason (through
-- this one function), so a blocked quest also earns no bridge
-- credit as a target and none as a source, exactly like the
-- level window. The level window itself is untouched: no
-- non-combat cap is added, per the owner's standing rule.
local function pollutionGateReason(qid, quest, ctx)
  if ctx.logSet[qid] then return nil end
  if quest.is_repeatable and not (ctx.childNeeded and ctx.childNeeded[qid]) then
    return "repeatable quest"
  end
  if quest.is_event then return "event quest" end
  if not ctx.pinned[qid] then
    if quest.source_unavailable then return "unavailable in quest data" end
    -- QuestieDB sortKeys.WARRIOR is a category, not a class mask.
    -- The three unmasked Dragonslayer offers are unconfirmed for
    -- other classes. Explicit masks (including Hunter 92479), pins
    -- and real log entries are stronger evidence than the category.
    if quest.sort_id == -81 and not quest.class_id and not quest.class_ids
        and ctx.player.class ~= "Warrior" and ctx.player.class ~= CLASS_IDS.Warrior then
      return "unconfirmed class offer"
    end
  end
  if quest.is_group and not ctx.partnerPresent
      and not ctx.pinned[qid] then
    return "group quest"
  end
  -- Untagged Zephras starters lack a confirmed race restriction.
  -- Keep them out of unsolicited off-island plans while honoring picks
  -- already in the log, pins and characters actually on the island.
  if quest.zone_id == 16593 and (quest.quest_level or quest.level or 1) <= 20
      and quest.race_id == nil and quest.race_ids == nil
      and ctx.player.zoneId ~= 16593 and not ctx.pinned[qid] then
    local race = resolveRaceId(ctx.player.race, ctx.player.faction)
    if race ~= 95 and race ~= 96 then return "off-island starter quest" end
  end
  return nil
end

-- Forward declaration: availabilityCheck is defined below with
-- the availability gate documentation, and permanentGateReason
-- (fix pass 18, planner D-1) calls it.
local availabilityCheck

-- Permanent gates only: faction, class, race, exclusive, the
-- level window, the frontier pollution gates, dungeon,
-- skipped, exclusion flags, and hint.
-- Min level and prerequisite groups are deliberately not here: a
-- downstream quest may be a future reward (below min level)
-- whose groups the hop walk settles, but a permanent gate is
-- never lifted by doing the source quest. The level window IS
-- here, unlike min level: a window blocked downstream quest is
-- not a future reward within reach, and counting it would let
-- an exempt low quest (a talk quest, say) score through a chain
-- of far above window combat quests, which is the F01 failure
-- itself (quest 95260 scoring through quest 95261's chain at
-- level 1). So a window blocked quest counts as no bridge
-- target and earns no bridge entry as a source, while a below
-- min level quest still counts as a target, as before. This is a
-- separate check from hardGate on purpose: hardGate returns the first
-- failure in Jimmi's order, so a below-min-level return hides a later
-- dungeon or exclusive failure, and the hypothetical gate used to
-- ignore that return and credit the target anyway.
-- Scaled combat/pickup level window (fix pass 57): never exceeds +3
-- unpinned. Each member uses +2 at levels 1-4 and +3 from level 5.
function Eligibility.CombatWindowFor(level, _hasPartner, tuning)
  local lowCutoff = (tuning and tuning.combatWindowLowCutoff) or 4
  local lowMax = (tuning and tuning.combatWindowLowMax) or 2
  local highMax = (tuning and tuning.combatWindowMax) or 3
  local lvl = level or 1
  return (lvl <= lowCutoff) and lowMax or highMax
end

local function permanentGateReason(qid, quest, ctx)
  local player = ctx.player
  if quest.faction ~= nil and quest.faction ~= "Both"
      and quest.faction ~= player.faction then
    return "wrong faction"
  end
  if quest.class_ids ~= nil then
    local classId = player.class
    if type(classId) == "string" then classId = CLASS_IDS[classId] end
    if classId == nil then return "unknown class" end
    local ok = false
    for i = 1, #quest.class_ids do
      if quest.class_ids[i] == classId then ok = true break end
    end
    if not ok then return "wrong class" end
  elseif quest.class_id ~= nil then
    local classId = player.class
    if type(classId) == "string" then classId = CLASS_IDS[classId] end
    if classId == nil then return "unknown class" end
    if classId ~= quest.class_id then return "wrong class" end
  end
  if quest.race_ids ~= nil then
    local raceId = resolveRaceId(player.race, player.faction)
    if raceId == nil then return "unknown race" end
    local ok = false
    for i = 1, #quest.race_ids do
      if quest.race_ids[i] == raceId then ok = true break end
    end
    if not ok then return "wrong race" end
  elseif quest.race_id ~= nil then
    local raceId = resolveRaceId(player.race, player.faction)
    if raceId == nil then return "unknown race" end
    if raceId ~= quest.race_id then return "wrong race" end
  end
  if quest.exclusive_group_id ~= nil then
    local members = ctx.exclusiveByQuest[qid]
      or ctx.exclusiveByGroup[quest.exclusive_group_id]
    if members then
      for i = 1, #members do
        if members[i] ~= qid and ctx.completed[members[i]] then
          return "exclusive branch taken"
        end
      end
    end
  end
  -- Maximum level (corrective pass 2, DR1-01): a permanent
  -- gate by this function's own definition, unlike min level:
  -- a player above the maximum can never come back under it,
  -- so an above-max target is no future reward and earns no
  -- bridge credit, and an above-max source earns no entry.
  if quest.required_max_level ~= nil and not ctx.logSet[qid]
      and (player.level or 1) > quest.required_max_level then
    return "above maximum level"
  end
  -- Scaled level window (fix pass 57, superseding fix pass 9 +5):
  -- the same test as hardGate below, so a window-blocked target never
  -- counts toward a source's bridge value.
  local winCap = Eligibility.CombatWindowFor(
    player.level, ctx.partnerPresent, ctx.tuning)
  if not ctx.logSet[qid]
      and (quest.quest_level or quest.level or 1)
        > (player.level or 1) + winCap
      and hasCombatObjective(quest) then
    return "quest level too high"
  end
  if quest.dungeon_id ~= nil then
    local mode = ctx.modes[quest.dungeon_id] or "Off"
    if mode == "Off" then return "dungeon is Off" end
  else
    local list = ctx.dungeonOnlyMap[qid]
    if list ~= nil then
      local anyEnabled = false
      for i = 1, #list do
        if (ctx.modes[list[i]] or "Off") ~= "Off" then
          anyEnabled = true
          break
        end
      end
      if not anyEnabled then
        return "dungeon-only prerequisite, dungeon Off"
      end
    end
  end
  if ctx.skipped[qid] then return "skipped by player" end
  if quest.excluded_from_planning then
    return "no usable coordinates, excluded from planning"
  end
  if quest.eligibility_unknown then
    return "eligibility unknown, needs review"
  end
  if quest.excluded_by_hint then
    return "excluded by RouteHint"
  end
  -- Frontier pollution gates (fix pass 10 Wave 2): the same
  -- test as the hard gate below, so a repeatable, event, or
  -- solo group target never counts toward a source's bridge
  -- value and a blocked source earns no bridge entry.
  local pollution = pollutionGateReason(qid, quest, ctx)
  if pollution ~= nil then return pollution end
  -- Availability gates (fix pass 18, planner D-1): the bridge
  -- credit path used to skip availabilityCheck entirely, so a
  -- target blocked by disabled_by_quest, parent_quest, an unmet
  -- profession, or any other resolved availability gate still
  -- paid its feeder the full discounted XP. A resolved failure
  -- now counts zero, exactly like the candidate path. An
  -- unresolved gate follows the existing unresolved convention:
  -- it never blocks, so the credit stands and the frontier
  -- marks the quest needs confirmation instead.
  local availReason = availabilityCheck(qid, quest, ctx)
  if availReason ~= nil then return availReason end
  return nil
end

-- True when the target shares its exclusive group with the source quest
-- or with any quest already counted in the hypothetical chain: doing
-- those first takes the branch, so the target can never be taken after
-- them. Checked against the counted set plus the current hop's counted
-- targets, so two same-group targets in one layer do not both count.
local function exclusiveConflict(targetId, quest, ctx, countedSet,
    countedThisHop, sourceId)
  local gid = quest.exclusive_group_id
  if gid == nil then return false end
  local source = ctx.quests[sourceId]
  if source ~= nil and source.exclusive_group_id == gid then
    return true
  end
  local function counted(id)
    if id ~= targetId and countedSet[id] ~= nil then return true end
    if id ~= targetId then
      for i = 1, #countedThisHop do
        if countedThisHop[i] == id then return true end
      end
    end
    return false
  end
  local members = ctx.exclusiveByQuest[targetId]
    or ctx.exclusiveByGroup[gid]
  if members then
    for i = 1, #members do
      if counted(members[i]) then return true end
    end
  end
  return false
end

-- Availability gates (fix pass 9, F02): the conditions QuestieDB
-- carries in fields 18, 19, 20, and 25 and the compiler now ships
-- as required_skill, required_min_rep, required_max_rep, and
-- parent_quest. Each gate resolves against the snapshot when the
-- snapshot carries the fact it needs:
-- - required_skill { skill_id, value }: snapshot.professions holds
--   the skill id. Level at or above value passes; below fails.
-- - required_min_rep { faction_id, value }: snapshot.reputations
--   holds the faction id. Standing at or above value passes.
-- - required_max_rep { faction_id, value }: standing at or below
--   value passes; above fails.
-- - parent_quest: the parent must be ACTIVE: present in the quest
--   log and not completed. Completed is a distinct failure from
--   absent, because the requirement is active, not done.
-- A skill or faction absent from the snapshot maps makes its gate
-- UNRESOLVED, never passed and never failed: the quest stays
-- routable, the frontier marks it needs confirmation, and
-- Automation refuses to auto-accept it. The parent gate always
-- resolves, because the log and completed sets are always known.
-- A quest already in the log passed its pickup conditions when it
-- was taken (the same evidence rule as prerequisite groups), so
-- the availability gates do not re-block it.
--
-- Fix pass 10 (V3 P1-1) extends the same layer:
-- - required_skill with snapshot.professionsComplete: a complete
--   skill line read is full knowledge of what the character has
--   learned, so an absent profession resolves as rank 0 and fails
--   like any learned-but-low rank. Absent plus an incomplete read
--   stays unresolved, the fix pass 9 behaviour.
-- - disabled_by_quest (source field 36): the quest stops being
--   available once the named quest is taken or done. Blocked when
--   the named quest is completed OR in the log: the disabling
--   quest being accepted is what takes the alternative path, the
--   QuestieDB convention for this field.
-- - available_until_completed (field 33): available until the
--   named quest is completed. Blocked when the named quest is
--   completed; in the log alone does not end availability, the
--   name's own terms.
-- - available_starting_with (field 34): availability starts with
--   the named quest. Blocked until the named quest is completed
--   or in the log (accepted is started).
--   The three log/completed gates resolve from positive
--   evidence under any history confidence, and each carries
--   its own block reason. Under a PARTIAL completed history a
--   verdict resting on a referent's absence from the recorded
--   set is unknown (corrective pass 2, F3, DR-R1-06): the
--   fail-open gates mark unresolved, the fail-closed gates
--   name the uncertainty in their reason, and the exclusive
--   group gate marks unresolved the same way. See the
--   confidence paragraph inside availabilityCheck.
-- - required_spell (field 30): the spell id the character must
--   know, per the QuestieDB field comment. A positive value must
--   be in snapshot.knownSpells; a negative value (all 80 shipped
--   records) names by absolute value a spell the character must
--   NOT know. The gate resolves only when the spell capture is
--   complete (snapshot.knownSpellsComplete); otherwise it is
--   unresolved, never failed on a partial book.
-- - required_specialization (field 31, 22 records) and
--   required_ranks (field 35, 1 record) stay UNRESOLVED always:
--   the shipped specialization values mix namespaces (202 is the
--   Engineering skill id on 15 records; 20219, 20222, and 9787
--   are spell ids on the rest), no talent tab or specialization
--   read exists in ApiCompat, and the single ranks record
--   carries negative values (-4) that do not compare honestly
--   against profession levels. No snapshot fact resolves either
--   field, so neither ever blocks.
-- Returns a blocked reason or nil, plus the list of unresolved
-- gate names in contract order.
availabilityCheck = function(qid, quest, ctx)
  -- Fast path: a quest carrying none of the availability fields
  -- costs one field scan and no allocation.
  if quest.required_skill == nil and quest.required_min_rep == nil
      and quest.required_max_rep == nil
      and quest.parent_quest == nil
      and quest.disabled_by_quest == nil
      and quest.available_until_completed == nil
      and quest.available_starting_with == nil
      and quest.required_spell == nil
      and quest.required_specialization == nil
      and quest.required_ranks == nil
      and not (quest.exclusive_group_id ~= nil
        and ctx.completedHistoryPartial) then
    return nil, nil
  end
  local unresolved = {}
  if ctx.logSet[qid] then return nil, unresolved end
  local skill = quest.required_skill
  if type(skill) == "table" and skill.skill_id ~= nil then
    local level = ctx.professions[skill.skill_id]
    if level == nil and ctx.professionsComplete then
      level = 0
    end
    if level == nil then
      unresolved[#unresolved + 1] = "required_skill"
    elseif level < (skill.value or 0) then
      return "profession requirement not met", unresolved
    end
  end
  local minRep = quest.required_min_rep
  if type(minRep) == "table" and minRep.faction_id ~= nil then
    local standing = ctx.reputations[minRep.faction_id]
    if standing == nil then
      unresolved[#unresolved + 1] = "required_min_rep"
    elseif standing < (minRep.value or 0) then
      return "minimum reputation not met", unresolved
    end
  end
  local maxRep = quest.required_max_rep
  if type(maxRep) == "table" and maxRep.faction_id ~= nil then
    local standing = ctx.reputations[maxRep.faction_id]
    if standing == nil then
      unresolved[#unresolved + 1] = "required_max_rep"
    elseif standing > (maxRep.value or 0) then
      return "maximum reputation exceeded", unresolved
    end
  end
  -- Completed-history confidence (corrective pass 2, F3,
  -- DR-R1-06): one semantics across the gates below, the same
  -- one the prerequisite gate already spoke. Positive evidence
  -- (the referent IS in the recorded completed set or the
  -- log) resolves under any confidence, exactly as before. A
  -- verdict that rests on the referent's ABSENCE from the
  -- recorded set is unknown when the history is partial:
  -- absence is not proof. The fail-open gates (disabled_by,
  -- available_until_completed, exclusive_group) mark the
  -- quest unresolved under their gate name instead of passing
  -- silently; the fail-closed gates (parent_quest,
  -- available_starting_with) keep their verdict with a reason
  -- that names the uncertainty, mirroring "prerequisite
  -- unknown, completed history partial".
  local partial = ctx.completedHistoryPartial == true
  local parent = quest.parent_quest
  if parent ~= nil then
    if ctx.completed[parent] then
      return "parent quest already completed", unresolved
    end
    if not ctx.logSet[parent] then
      if partial then
        return "parent quest status unknown, "
          .. "completed history partial", unresolved
      end
      return "parent quest not active", unresolved
    end
  end
  local disabledBy = quest.disabled_by_quest
  if disabledBy ~= nil then
    if ctx.completed[disabledBy] or ctx.logSet[disabledBy] then
      return "disabled by another quest", unresolved
    end
    if partial then
      unresolved[#unresolved + 1] = "disabled_by_quest"
    end
  end
  local untilCompleted = quest.available_until_completed
  if untilCompleted ~= nil then
    if ctx.completed[untilCompleted] then
      return "availability ended by completed quest", unresolved
    end
    if partial then
      unresolved[#unresolved + 1] = "available_until_completed"
    end
  end
  local startingWith = quest.available_starting_with
  if startingWith ~= nil then
    if not ctx.completed[startingWith]
        and not ctx.logSet[startingWith] then
      if partial then
        return "availability unknown, "
          .. "completed history partial", unresolved
      end
      return "not yet available, starts with another quest",
        unresolved
    end
  end
  if partial and quest.exclusive_group_id ~= nil then
    -- The exclusive gate itself lives in hardGate and
    -- permanentGateReason (a recorded completed sibling
    -- blocks there, positive evidence, unchanged). What is
    -- unknown under partial history is the negative: no
    -- sibling in the recorded set does not prove no sibling
    -- was completed. Mark it unresolved like the other
    -- fail-open gates.
    local members = ctx.exclusiveByQuest ~= nil
        and ctx.exclusiveByQuest[qid]
      or ctx.exclusiveByGroup ~= nil
        and ctx.exclusiveByGroup[quest.exclusive_group_id]
    local siblingDone = false
    if members ~= nil then
      for i = 1, #members do
        if members[i] ~= qid and ctx.completed[members[i]] then
          siblingDone = true
          break
        end
      end
    end
    if not siblingDone then
      unresolved[#unresolved + 1] = "exclusive_group"
    end
  end
  local spell = quest.required_spell
  if type(spell) == "number" and spell ~= 0 then
    if not ctx.knownSpellsComplete then
      unresolved[#unresolved + 1] = "required_spell"
    elseif spell > 0 then
      if not ctx.knownSpells[spell] then
        return "required spell not known", unresolved
      end
    else
      if ctx.knownSpells[-spell] then
        return "required spell must not be known", unresolved
      end
    end
  end
  if quest.required_specialization ~= nil then
    unresolved[#unresolved + 1] = "required_specialization"
  end
  if quest.required_ranks ~= nil then
    unresolved[#unresolved + 1] = "required_ranks"
  end
  return nil, unresolved
end

--- The unresolved availability gates on one quest record under a
--- snapshot, as a list of gate names ("required_skill",
--- "required_min_rep", "required_max_rep", "required_spell",
--- "required_specialization", "required_ranks", and, under a
--- partial completed history, "disabled_by_quest",
--- "available_until_completed" and "exclusive_group") in
--- contract order; empty when every gate resolves or the quest
--- carries none. parent_quest and available_starting_with
--- never appear: they answer with block reasons under partial
--- history rather than unresolved entries (corrective pass 2,
--- F3). Automation reuses this to refuse auto-accept on quests whose
--- pickup needs confirmation.
function Eligibility.UnresolvedAvailabilityGates(quest, snapshot)
  local unresolved = {}
  if type(quest) ~= "table" or snapshot == nil then
    return unresolved
  end
  local professions = numberKeys(snapshot.professions)
  local reputations = numberKeys(snapshot.reputations)
  local skill = quest.required_skill
  if type(skill) == "table" and skill.skill_id ~= nil
      and professions[skill.skill_id] == nil
      and snapshot.professionsComplete ~= true then
    unresolved[#unresolved + 1] = "required_skill"
  end
  local minRep = quest.required_min_rep
  if type(minRep) == "table" and minRep.faction_id ~= nil
      and reputations[minRep.faction_id] == nil then
    unresolved[#unresolved + 1] = "required_min_rep"
  end
  local maxRep = quest.required_max_rep
  if type(maxRep) == "table" and maxRep.faction_id ~= nil
      and reputations[maxRep.faction_id] == nil then
    unresolved[#unresolved + 1] = "required_max_rep"
  end
  if quest.required_spell ~= nil
      and snapshot.knownSpellsComplete ~= true then
    unresolved[#unresolved + 1] = "required_spell"
  end
  if quest.required_specialization ~= nil then
    unresolved[#unresolved + 1] = "required_specialization"
  end
  if quest.required_ranks ~= nil then
    unresolved[#unresolved + 1] = "required_ranks"
  end
  -- Unknown minimum level (fix pass 18, planner A-1), mirroring
  -- the hardGate marking: a derived floor of 1 is unresolved,
  -- never a confirmed floor.
  if quest.min_level_known == false then
    unresolved[#unresolved + 1] = "min_level"
  end
  -- Completed-history confidence (corrective pass 2, F3,
  -- DR-R1-06), mirroring availabilityCheck: under a partial
  -- history, the fail-open log/completed gates whose verdict
  -- rests on a referent's absence from the recorded set are
  -- unresolved. Positive evidence resolves, so a referent in
  -- the recorded set or the log adds nothing here. (The
  -- fail-closed parent_quest and available_starting_with
  -- gates answer with block reasons, not unresolved entries,
  -- in availabilityCheck too, so they do not appear.)
  if snapshot.completedHistoryPartial == true then
    local completed = cachedNumberKeys(snapshot.completedQuests)
    local logSet = {}
    for _, entry in ipairs(snapshot.questLog or {}) do
      logSet[entry.questId] = true
    end
    local function absent(id)
      return id ~= nil and not completed[id] and not logSet[id]
    end
    if absent(quest.disabled_by_quest) then
      unresolved[#unresolved + 1] = "disabled_by_quest"
    end
    if absent(quest.available_until_completed) then
      unresolved[#unresolved + 1] = "available_until_completed"
    end
    if quest.exclusive_group_id ~= nil then
      unresolved[#unresolved + 1] = "exclusive_group"
    end
  end
  return unresolved
end

-- Hard gates in Jimmi's evaluation order: faction, class, race, minLevel,
-- completed is handled by the caller, exclusive, prereq, dungeon, then the
-- compiler flags. Returns nil when the quest passes, else a reason string.
-- excludeHint true also fails hint excluded quests; BuildFrontier keeps
-- them eligible (a hint changes recommendation, not eligibility), while
-- bridge claims must not count quests the player will not do.
-- pickupOnly true asks only whether the player can pick the quest up,
-- ignoring plan policy (the PickupReadiness contract): it skips exactly
-- the dungeon block (the dungeon_id mode check and the dungeon-only
-- prerequisite check), the skipped-by-player check, and the pollution
-- gates (repeatable, event, solo group). Every other gate still runs,
-- including the availability check, whose unresolved marking
-- PickupReadiness depends on to answer "unconfirmed".
local function hardGate(qid, quest, ctx, excludeHint, pickupOnly)
  local player = ctx.player
  -- Failed quests (fix pass 18, capture F1): a quest the game
  -- marked failed is still in the log but can no longer be
  -- progressed, so it leaves the frontier and surfaces in the
  -- blocked list, where the Planner names blocked log quests
  -- in the horizon why.
  if ctx.failedSet ~= nil and ctx.failedSet[qid] then
    return "quest failed"
  end
  if quest.faction ~= nil and quest.faction ~= "Both"
      and quest.faction ~= player.faction then
    return "wrong faction"
  end
  -- When a list field is present, test membership in the list; when
  -- only the singular field is present, test equality as before (R3).
  -- The compiler collapses single-element lists to the singular field,
  -- so both-present only arises for multi-element lists, where the
  -- singular is absent.
  if quest.class_ids ~= nil then
    local classId = player.class
    if type(classId) == "string" then classId = CLASS_IDS[classId] end
    if classId == nil then return "unknown class" end
    local ok = false
    for i = 1, #quest.class_ids do
      if quest.class_ids[i] == classId then ok = true break end
    end
    if not ok then return "wrong class" end
  elseif quest.class_id ~= nil then
    local classId = player.class
    if type(classId) == "string" then classId = CLASS_IDS[classId] end
    if classId == nil then return "unknown class" end
    if classId ~= quest.class_id then return "wrong class" end
  end
  if quest.race_ids ~= nil then
    local raceId = resolveRaceId(player.race, player.faction)
    if raceId == nil then return "unknown race" end
    local ok = false
    for i = 1, #quest.race_ids do
      if quest.race_ids[i] == raceId then ok = true break end
    end
    if not ok then return "wrong race" end
  elseif quest.race_id ~= nil then
    local raceId = resolveRaceId(player.race, player.faction)
    if raceId == nil then return "unknown race" end
    if raceId ~= quest.race_id then return "wrong race" end
  end
  if player.level < (quest.min_level or 1) then
    return "below min level"
  end
  -- Maximum level (corrective pass 2, DR1-01): the compiler
  -- ships required_max_level on 62 quests (the battleground
  -- bracket ceilings) and no gate read it; PickupReadiness
  -- presented bracket quests as ready pickups to players far
  -- above the bracket, and the frontier was protected only
  -- incidentally by the trivial rule and the dungeon modes.
  -- Acceptance is what the field gates, so a quest already
  -- in the log is exempt, mirroring the window's log
  -- exemption.
  if quest.required_max_level ~= nil and not ctx.logSet[qid]
      and player.level > quest.required_max_level then
    return "above maximum level"
  end
  -- Scaled level window (fix pass 57, superseding fix pass 9 +5):
  -- Solo and duo use +2 through level 4 and +3 from level 5.
  -- Pure non-combat quests (delivery, talk, explore) remain exempt
  -- here (Planner's pickup sanity bound handles unpinned pickup
  -- safety for high-level non-combat errands). Quests already in
  -- the log are not re-blocked.
  local winCap = Eligibility.CombatWindowFor(
    player.level, ctx.partnerPresent, ctx.tuning)
  if not ctx.logSet[qid]
      and (quest.quest_level or quest.level or 1)
        > (player.level or 1) + winCap
      and hasCombatObjective(quest) then
    return "quest level too high"
  end
  -- Exclusive branch (log-exemption fix, Dec 10, 2026): a
  -- completed sibling closes the branch to new pickups, but a
  -- quest already in the log was accepted before the branch
  -- closed, and the guide itself may have accepted both
  -- branches. Log membership exempts it, mirroring the
  -- maximum level and window exemptions above; the diagnosis
  -- (docs/diagnosis-level-43-stall.md) proved the missing
  -- exemption strands work the player already holds. The
  -- dungeon rules below still apply to log members.
  if quest.exclusive_group_id ~= nil and not ctx.logSet[qid] then
    local members = ctx.exclusiveByQuest[qid]
      or ctx.exclusiveByGroup[quest.exclusive_group_id]
    if members then
      for i = 1, #members do
        if members[i] ~= qid and ctx.completed[members[i]] then
          return "exclusive branch taken"
        end
      end
    end
  end
  local groups = questField(quest, ctx.prereqs, qid, "prereq_groups") or {}
  -- A quest in the log already passed its pickup prerequisite: log
  -- membership is evidence it was met, even when the completed set is
  -- partial (plan 1.4). Dungeon rules still apply; the exclusive
  -- gate above exempts log members the same way.
  if not ctx.logSet[qid] and not groupsSatisfied(groups, ctx.completed) then
    -- Fix pass 8 (api-compat F1, adapter contract partial history
    -- rule): when the completed-quest source is partial, a quest
    -- outside the recorded set is unknown, never proven not
    -- completed. The quest is still not proven eligible, so it
    -- stays blocked, but the reason names the uncertainty instead
    -- of asserting the prerequisite is not met (the findings-note
    -- fallback: mark prerequisite confidence partial).
    if ctx.completedHistoryPartial then
      return "prerequisite unknown, completed history partial"
    end
    return "prerequisite not met"
  end
  -- Availability gates (fix pass 9, F02): a resolved failure
  -- blocks here, in the hard gate order after prerequisites and
  -- before dungeon mode. An unresolved gate does not block; it is
  -- recorded on ctx so BuildFrontier can mark the quest needs
  -- confirmation on its frontier entry.
  local availReason, availUnresolved = availabilityCheck(qid, quest, ctx)
  if availUnresolved ~= nil and #availUnresolved > 0 then
    ctx.unresolvedGates[qid] = availUnresolved
  end
  if availReason ~= nil then return availReason end
  -- Unknown minimum level (fix pass 18, planner A-1): the
  -- ingest derives min_level 1 when the source record carries
  -- no minimum and stamps min_level_known false. That derived
  -- floor is not a known floor: the quest is never blocked by
  -- it (the minimum gate above keeps the derived value, which
  -- no player level can fall below), but it is marked
  -- unresolved here, mirroring required_specialization, so the
  -- frontier entry reads needs confirmation instead of
  -- presenting the pickup as confirmed at floor 1. A quest
  -- already in the log was taken, so it is not re-marked, the
  -- same evidence rule the availability gates use.
  if quest.min_level_known == false and not ctx.logSet[qid] then
    local gates = ctx.unresolvedGates[qid]
    if gates == nil then
      gates = {}
      ctx.unresolvedGates[qid] = gates
    end
    gates[#gates + 1] = "min_level"
  end
  if not pickupOnly then
    if quest.dungeon_id ~= nil then
      local mode = ctx.modes[quest.dungeon_id] or "Off"
      if mode == "Off" then return "dungeon is Off" end
    else
      -- Dungeon-only prerequisites come from the compiler's transitive
      -- list, never from immediate downstream children: a chain link
      -- whose only outcomes are the dungeon is dungeon-only even when
      -- its own children are not dungeon quests. A prerequisite listed
      -- by two dungeons is blocked only when every dungeon listing it
      -- is Off; the player can still do it for any enabled dungeon.
      -- The lookup reads the precomputed dungeon-only index on ctx.
      local list = ctx.dungeonOnlyMap[qid]
      if list ~= nil then
        local anyEnabled = false
        for i = 1, #list do
          if (ctx.modes[list[i]] or "Off") ~= "Off" then
            anyEnabled = true
            break
          end
        end
        if not anyEnabled then
          return "dungeon-only prerequisite, dungeon Off"
        end
      end
    end
  end
  if not pickupOnly and ctx.skipped[qid] then
    return "skipped by player"
  end
  -- Frontier pollution gates (fix pass 10 Wave 2): repeatable,
  -- event, and solo group quests stay out of the frontier
  -- unless already in the log (a pinned group quest is the one
  -- solo exception). Placed with the compiler flag gates at
  -- the end of Jimmi's order, after dungeon mode, so every
  -- earlier reason keeps its precedence. The same test sits in
  -- permanentGateReason, so a blocked quest earns no bridge
  -- credit either way.
  if not pickupOnly then
    local pollution = pollutionGateReason(qid, quest, ctx)
    if pollution ~= nil then return pollution end
  end
  if quest.excluded_from_planning then
    return "no usable coordinates, excluded from planning"
  end
  if quest.eligibility_unknown then
    return "eligibility unknown, needs review"
  end
  -- The level 1-10 band rule is enforced by the Planner on the horizon
  -- (plan line 343), not here: eligibility asks whether the character
  -- can take or finish the quest, and a level 11 character can take a
  -- level 11 quest. An out of band quest stays eligible in the frontier
  -- and keeps its bridge value; the Planner holds it out of the horizon.
  if excludeHint and quest.excluded_by_hint then
    return "excluded by RouteHint"
  end
  return nil
end

local function isDungeonReason(reason)
  return reason == "dungeon is Off"
    or reason == "dungeon-only prerequisite, dungeon Off"
end

-- Early live levels use a share of the XP needed for the next level.
-- Snapshots without an XP requirement use the per-level fallback.
local function effectiveTrivialXpCap(player, manifest, tuning)
  local base = tuning.trivialXpCap or 100
  local low = manifest ~= nil and manifest.band == "1-60"
    and tuning.trivialXpCapLowLevels or nil
  local fallback = low and low[player.level]
  if fallback == nil then return base end
  if type(player.xpMax) == "number" and player.xpMax > 0
      and tuning.trivialXpCapLevelFraction ~= nil then
    return math.min(base, player.xpMax * tuning.trivialXpCapLevelFraction)
  end
  return math.min(base, fallback)
end

function Eligibility.EffectiveTrivialXpCap(player, data, tuning)
  return effectiveTrivialXpCap(player, data.manifest, tuning)
end

-- Effective bridge lookahead parameters: activate the 6-hop schedule on
-- live 1-60 builds (manifest.band == "1-60" or bridgeChains.max_hops > 3)
-- so the chain-guided fast path and the unguided fallback walk always use
-- the exact same hop depth, while keeping 3-hop defaults for 1-10 fixtures
-- and custom tuning overrides.
local function effectiveBridgeParams(bridgeChains, manifest, tuning)
  local baseHops = tuning ~= nil and tuning.bridgeMaxHops or 3
  local baseDiscounts = tuning ~= nil and tuning.bridgeDiscounts or nil
  local shippedHops = bridgeChains ~= nil and bridgeChains.max_hops or nil
  local isLiveBand = (manifest ~= nil and manifest.band == "1-60")
    or (shippedHops ~= nil and shippedHops > baseHops)
  local liveDiscounts = tuning ~= nil and tuning.liveBridgeDiscounts or nil
  if isLiveBand
      and tuning ~= nil and tuning.liveBridgeMaxHops ~= nil
      and liveDiscounts ~= nil
      and baseHops == 3 then
    local matchesPrefix = baseDiscounts == nil
      or (#baseDiscounts == 3
        and baseDiscounts[1] == liveDiscounts[1]
        and baseDiscounts[2] == liveDiscounts[2]
        and baseDiscounts[3] == liveDiscounts[3])
    if matchesPrefix then
      return tuning.liveBridgeMaxHops, liveDiscounts
    end
  end
  return baseHops, baseDiscounts
end

function Eligibility.EffectiveBridgeParams(data, tuning)
  local chains = data ~= nil and data.bridgeChains or nil
  local manifest = data ~= nil and data.manifest or nil
  return effectiveBridgeParams(chains, manifest, tuning)
end

-- A quest is trivial for XP when the player outlevels it or its own XP
-- is at or below the cap. The gap mirrors the fixture max useful levels
-- (quest level plus 6); it is UNVERIFIED pending the Phase 0 decay table.
local function isTrivial(quest, ctx)
  local level = quest.level or quest.quest_level or 1
  if quest.max_useful_level ~= nil then
    if ctx.player.level > quest.max_useful_level then return true end
  elseif ctx.player.level - level >= ctx.tuning.outlevelGap then
    return true
  end
  local cap = effectiveTrivialXpCap(ctx.player, ctx.manifest, ctx.tuning)
  if quest.xp ~= nil and quest.xp_known ~= false
      and quest.xp <= cap then
    return true
  end
  return false
end

local function buildCtx(snapshot, data, tuning)
  data = Eligibility.ForFaction(data, snapshot and snapshot.player and snapshot.player.faction)
  if FG and FG.Terrain then data = FG.Terrain.Forecast(data) end
  local quests, prereqs, dungeons = resolveData(data)
  local logSet = {}
  -- Failed log quests (fix pass 18, capture F1): State carries
  -- the adapter's isFailed flag on each log entry (absent means
  -- false, for adapters that predate the field). A failed quest
  -- stays in the log but can no longer be progressed, so the
  -- gates below treat it as blocked and it earns no bridge
  -- credit as a source or a target.
  local failedSet = {}
  if snapshot.questLog then
    for i = 1, #snapshot.questLog do
      logSet[snapshot.questLog[i].questId] = true
      if snapshot.questLog[i].isFailed then
        failedSet[snapshot.questLog[i].questId] = true
      end
    end
  end
  -- Travel graph for the bridge reachability check, in both shapes:
  -- compiled data carries travel.edges and travel.nodes, doubles carry
  -- travelEdges and travelNodes (replay.lua unwraps the same way).
  local travel = data.travel or data.travelGraph or {}
  if travel.edges == nil and data.travelEdges ~= nil then
    travel = { edges = data.travelEdges, nodes = data.travelNodes or {} }
  end
  -- Flight paths as a normalized set for the requires check, mirroring
  -- Planner: keys compare by number when they look numeric, so JSON
  -- string keys and Lua number keys match.
  local flightPaths = {}
  if snapshot.flightPaths ~= nil then
    for k in pairs(snapshot.flightPaths) do
      flightPaths[tonumber(k) or k] = true
    end
  end
  local immutable = isImmutableData(data)
  local sortedIds = nil
  if immutable then
    sortedIds = sortedIdsCache[quests]
    if sortedIds == nil then
      sortedIds = sortedKeys(quests)
      sortedIdsCache[quests] = sortedIds
    end
  else
    sortedIds = sortedKeys(quests)
  end
  local dungeonOnlyMap = dungeonOnlyIndexFor(dungeons)
  local exclusiveIndex = exclusiveIndexFor(quests, prereqs)
  local edgeIndex = nil
  local rawEdges = travel.edges or {}
  local rawNodes = travel.nodes or {}
  if immutable and edgeIndexCache[rawEdges] ~= nil then
    edgeIndex = edgeIndexCache[rawEdges]
  else
    edgeIndex = {}
    for i = 1, #rawEdges do
      local edge = rawEdges[i]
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
    if immutable then edgeIndexCache[rawEdges] = edgeIndex end
  end
  return {
    quests = quests,
    prereqs = prereqs,
    dungeons = dungeons,
    manifest = data.manifest,
    dungeonOnlyMap = dungeonOnlyMap,
    exclusiveByGroup = exclusiveIndex.byGroup,
    exclusiveByQuest = exclusiveIndex.byQuest,
    -- Shipped bridge chains (Wave 2 lever 2), when the data
    -- carries them; nil on doubles and older data, in which case
    -- every chain-guided path in this file stays off.
    bridgeChains = data.bridgeChains,
    -- Shipped item source evidence (Council Pass 5 step 4,
    -- Stage B), when the data carries it; nil on doubles and
    -- pre-Stage-B data, in which case the reward resolver keeps
    -- its structural proxy (see rewardItemDescriptor).
    itemSources = data.itemSources,
    immutable = immutable,
    travel = travel,
    edgeIndex = edgeIndex,
    -- Router view of the data for cross-zone leg pricing (fix
    -- pass 9 Wave B, F04): the travel graph plus the offline
    -- pairs table and the zone table (names and per-axis
    -- dimensions, F07), in the shape TravelRouter.SolveRoute
    -- reads.
    -- The router view comes from the router's own constructor
    -- (Gemini pass B, G04), the same one Planner uses: it
    -- carries the manifest and the data version beside the
    -- graph tables, so frontier pricing fails closed on
    -- entrance-less dungeons and shares the router cache
    -- generation the planner's solves use.
    routerData = (type(FG) == "table" and FG.TravelRouter ~= nil
        and type(FG.TravelRouter.RouterData) == "function")
        and FG.TravelRouter.RouterData(data) or {
      travel = travel,
      travelPairs = data.travelPairs,
      zones = data.zones,
      dungeons = data.dungeons,
    },
    zoneDims = data.zones ~= nil
      and data.zones.zone_dimensions or nil,
    -- Memo of router-priced cross-zone legs for this ctx, keyed
    -- in routerLegSeconds. Fresh per buildCtx.
    legMemo = {},
    -- Memo of splitLeg results for this ctx, keyed in splitLeg
    -- on the leg endpoints, the target's dungeon identity and
    -- the ambient hearth spend. Fresh per buildCtx, like
    -- legMemo: every input legSeconds reads beside the key
    -- (snapshot, modes, travel graph, tuning) is fixed for the
    -- life of one ctx, so a repeated leg prices identically.
    splitLegMemo = {},
    flightPaths = flightPaths,
    snapshot = snapshot,
    player = snapshot.player or {},
    completed = cachedNumberKeys(snapshot.completedQuests),
    completedHistoryPartial = snapshot.completedHistoryPartial == true,
    logSet = logSet,
    failedSet = failedSet,
    -- Frontier pollution gate facts (fix pass 10 Wave 2):
    -- whether the snapshot carries a partner record, and the
    -- pinned stop ids as a set. Both are cache fingerprint
    -- inputs (see the fingerprint comment at the caches), so a
    -- partner joining or a pin change never serves a stale
    -- frontier or bridge table.
    partnerPresent = snapshot.partner ~= nil,
    childNeeded = childNeededFor(quests, snapshot.questLog,
      data.itemSources),
    pinned = pinIdSet(snapshot.pinnedStops),
    professions = numberKeys(snapshot.professions),
    professionsComplete = snapshot.professionsComplete == true,
    reputations = numberKeys(snapshot.reputations),
    knownSpells = numberKeys(snapshot.knownSpells),
    knownSpellsComplete = snapshot.knownSpellsComplete == true,
    unresolvedGates = {},
    skipped = numberKeys(snapshot.skippedStops),
    modes = snapshot.dungeonModes or {},
    -- The joint (leader) mode map, resolved the same way
    -- Planner.Plan resolves ctx.jointModes (fix pass 49,
    -- D-C1). Dungeon entry pricing in legSeconds and
    -- zoneReachableWithoutHearth reads this map, so bridge
    -- pricing authorizes the same entries the Planner does.
    -- The frontier hard gates keep reading modes above: each
    -- player's own mode governs their own frontier, by the
    -- recorded design.
    jointModes = resolveJointModes(snapshot),
    tuning = tuning,
    sortedIds = sortedIds,
    -- Hearth use in this route only: set while one target's route
    -- is priced, read by legSeconds. Fresh on every buildCtx, never
    -- stored, and priceRoute restores it, so one hypothetical route
    -- never spends another target's hearth.
    hearthSpent = false,
  }
end

--- A requires entry names a discovered flight path, matched against
--- snapshot.flightPaths. Entries and keys compare by number when they
--- look numeric, so JSON string keys and Lua number keys match. An
--- entry naming nothing discovered fails closed: the edge is
--- unavailable, never assumed. Checked on the edge and on both
--- endpoint nodes, for every edge kind. Mirrors Planner.edgeRequiresMet.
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
-- both endpoint nodes are Horde. Mirrors Planner.travellerFaction
-- and the helpers beside it.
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

-- Ground pricing, per-axis zone dimensions (fix pass 9 Wave B,
-- F07). Mirrors TravelRouter.groundSeconds exactly, the canonical
-- definition: a leg inside zone Z converts each axis separately,
-- dx_yards = dx / 100 * Z.x_span and dy_yards = dy / 100 *
-- Z.y_span, from data.zones.zone_dimensions[Z]; the distance is
-- the Euclidean length of the converted vector, priced at
-- groundFactor / groundSpeedYardsPerSecond. A zone with no
-- dimensions entry falls back to mapUnitYards per map point on
-- both axes, equivalent to x_span = y_span = mapUnitYards * 100.
local function getTravelRouter()
  if type(FG) == "table" and FG.TravelRouter ~= nil then
    return FG.TravelRouter
  end
  return _G.TravelRouter
end

local function effectiveGroundSpeed(ctx)
  local tuning = ctx.tuning
  local router = getTravelRouter()
  if router ~= nil and type(router.EffectiveGroundSpeed) == "function" then
    return router.EffectiveGroundSpeed(ctx.snapshot, tuning)
  end
  return tuning.groundSpeedYardsPerSecond
end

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

-- Flight cost under the shared model wago_geometry_v1, aligned
-- with the single definition in TravelRouter.lua flightCost (and
-- tools/compile_data.py _flight_seconds): a recorded edge
-- cost_seconds wins (the live ingest bakes it from wago TaxiPath
-- geometry at 32 yards per second); any other flight edge costs
-- the flat flightBaseSeconds per leg, the fallback for costless
-- edges. Zone-local percentage coordinates are never subtracted
-- across zones: they are not comparable, and the old formula priced
-- every flight in a narrow 60 to 102 second band regardless of the
-- real route. Mirrors Planner.flightSeconds.
local function flightSeconds(fromNode, toNode, tuning, edge)
  if edge ~= nil and edge.cost_seconds ~= nil then
    return edge.cost_seconds
  end
  return tuning.flightBaseSeconds
end

-- Cross-zone leg pricing through the router (fix pass 9 Wave B,
-- F04): one reachability and faction model for the whole addon.
-- The leg is priced by TravelRouter.PriceLeg, which runs the
-- router's own gated multi-hop solve (cached single-source
-- Dijkstra over the node graph, fix pass 10) with the hearth
-- stripped; legSeconds below
-- keeps owning the hearth branch and its threshold. Results are
-- memoized on the ctx, keyed by the flight-path set identity and
-- the traveller faction plus the endpoint coordinates:
-- BridgeValues reprices the same legs across hundreds of sources,
-- and the memo keeps each distinct leg at one solve per ctx.
-- Mirrors Planner.routerLegSeconds, including the traveller the
-- router sees: the partner record, the known spells, and the
-- hearthstone location all reach PriceLeg's own consumers
-- (traveller level, effective ground speed, class shortcuts), so
-- bridge pricing and planner pricing agree on a leg for a duo
-- (review fix P2-10; the partner fields were omitted before, and
-- the router priced the local player alone).

-- Shortcut-free pricing view (Gemini pass B round 2, the
-- resource-accounting audit): Eligibility's prices are
-- per-candidate forecasts and bridge-value inputs. There is
-- no commit consumer for them, and the bridge DP threads
-- only a two-state hearth bit, so a shortcut cast spent
-- inside a forecast cannot be accounted through it. Under
-- the round 2 governing principle (a pricing path either
-- returns the full account of what it spends or disables
-- shortcuts), Eligibility prices with shortcuts DISABLED:
-- the view drops the shortcut spells from both seats'
-- spellbooks (riding skills stay, so ground speeds are
-- unchanged) and drops both seats' cooldown and usability
-- maps. Forecasts are therefore portal-free and
-- conservative, never unexecutable; the Planner re-prices
-- every leg with full accounting before anything is
-- committed or displayed. The view is cached on the ctx,
-- keyed by snapshot identity.
local function shortcutFreeSnap(ctx)
  if ctx._shortcutFreeSnap ~= nil
      and ctx._shortcutFreeSnapFor == ctx.snapshot then
    return ctx._shortcutFreeSnap
  end
  local snap = ctx.snapshot or {}
  local router = getTravelRouter()
  local ids = nil
  if router ~= nil
      and type(router.ShortcutSpellIds) == "function" then
    ids = router.ShortcutSpellIds()
  end
  local function stripSpells(spells)
    if type(spells) ~= "table" then return nil end
    if ids == nil then return nil end
    local out = {}
    for k, v in pairs(spells) do out[k] = v end
    for i = 1, #ids do out[ids[i]] = nil end
    return out
  end
  local view = {}
  for k, v in pairs(snap) do view[k] = v end
  view.knownSpells = stripSpells(snap.knownSpells)
  view.spellCooldownSeconds = nil
  view.spellUsable = nil
  if type(snap.partner) == "table" then
    local p = {}
    for k, v in pairs(snap.partner) do p[k] = v end
    p.knownSpells = stripSpells(snap.partner.knownSpells)
    p.spellCooldownSeconds = nil
    p.spellUsable = nil
    view.partner = p
  end
  ctx._shortcutFreeSnap = view
  ctx._shortcutFreeSnapFor = ctx.snapshot
  return view
end
local function routerLegSeconds(ctx, from, to)
  local router = getTravelRouter()
  if router == nil or ctx.routerData == nil then return nil, nil end
  local snap = ctx.snapshot or {}
  local faction = travellerFaction(ctx) or ""
  local key = tostring(ctx.flightPaths) .. "|" .. faction .. "|"
    .. tostring(from.zoneId) .. "," .. tostring(from.x) .. ","
    .. tostring(from.y) .. "|" .. tostring(to.zoneId) .. ","
    .. tostring(to.x) .. "," .. tostring(to.y)
  local memo = ctx.legMemo
  if memo ~= nil then
    local hit = memo[key]
    if hit ~= nil then
      if hit == false then return nil, nil end
      return hit[1], hit[2]
    end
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
  local free = shortcutFreeSnap(ctx)
  local secs, method = router.PriceLeg(
    { zoneId = from.zoneId, x = from.x, y = from.y },
    { zoneId = to.zoneId, x = to.x, y = to.y },
    { player = snap.player, partner = free.partner,
      faction = snap.faction, knownSpells = free.knownSpells,
      spellCooldownSeconds = free.spellCooldownSeconds,
      spellUsable = free.spellUsable,
      hearthstoneLocation = snap.hearthstoneLocation,
      flightPaths = ctx.flightPaths,
      _flightSet = ctx.flightPaths, _fpSig = fpSig },
    ctx.routerData, ctx.tuning)
  if memo ~= nil then
    if secs == nil then
      memo[key] = false
    else
      memo[key] = { secs, method }
    end
  end
  return secs, method
end

-- Travel time in seconds from one point to another, or nil when no
-- path exists. Mirrors Planner.legSeconds exactly, so bridge pricing
-- and step ETAs never disagree about a leg: same zone rides on the
-- ground unless an intra-zone flight priced through the router
-- beats it (fix pass 39, R02); a dungeon quest uses the fixed
-- dungeon entry cost only for a leg that ENTERS the dungeon zone,
-- authorized by role exactly as the planner authorizes it (fix
-- pass 42, A2): Running or run intent on an approach leg, Running
-- or Pickup on a forecast leg
-- (to.zoneId is the quest's zone); any other cross-zone leg of a
-- dungeon quest needs a real transit edge like a non-dungeon leg,
-- priced as the cheapest usable direct edge from the traveller's
-- actual position, walk to the departure node plus the edge plus
-- the walk from the arrival node, on open ground; a boat or
-- zeppelin edge with no recorded cost uses the v1 default. A hearth whose stone sits in the
-- destination zone is used when no direct leg exists, or when it
-- saves at least the threshold over the direct leg, per plan
-- line 411. A leg with a missing destination returns no path.
-- Returns the seconds and the method that priced them: "ground",
-- "flight", "boat", "zeppelin", "dungeon" (the fixed entry cost), or
-- "hearth", the same (seconds, method) signature as Planner
-- legSeconds, so priceRoute can carry the one-use hearth state
-- across the legs of one route instead of spending it twice (fix
-- pass 4 New 2). When the hearth has already been spent in this
-- route (ctx.hearthSpent), the hearth branch is closed: one hearth
-- per route.
local function isDungeonArea(target, zoneId, ctx)
  local dungeon = target and ctx.dungeons[target.dungeon_id]
  return dungeon ~= nil and ((dungeon.area_id or target.zone_id) == zoneId
    or (dungeon.instance_areas or {})[zoneId] == true)
end

local function legSeconds(from, to, target, ctx, isApproach)
  if to.x == nil or to.y == nil or to.zoneId == nil then
    return nil, nil
  end
  local tuning = ctx.tuning
  local effSpeed = effectiveGroundSpeed(ctx)
  local factor = tuning.groundFactorOpen
  if isDungeonArea(target, to.zoneId, ctx) then factor = tuning.groundFactorIndoor end
  local direct = nil
  local directMethod = nil
  -- Mirror of the Planner failure signal (fix pass 27): nil
  -- seconds with method "dungeon" is an entrance failure, with
  -- method "dungeon-exit" an exit failure, so bridge pricing and
  -- the planner agree on why a dungeon leg has no price.
  local entranceFailed = false
  local exitFailed = false
  if from.zoneId == to.zoneId then
    direct = groundSeconds(from.zoneId, from.x, from.y, to.x, to.y,
      factor, tuning, ctx.zoneDims, effSpeed)
    directMethod = "ground"
    -- Same-zone legs price through the router too (fix pass 39,
    -- R02), mirroring Planner.legSeconds: an intra-zone flight
    -- can beat the ground leg, and PriceLeg returns the cheaper
    -- of the two. A dungeon area leg keeps the indoor ground
    -- price above: the flight graph has no nodes inside an
    -- instance.
    if not isDungeonArea(target, to.zoneId, ctx) then
      local router = getTravelRouter()
      if router ~= nil and ctx.routerData ~= nil
          and from.x ~= nil and from.y ~= nil then
        local rSecs, rMethod = routerLegSeconds(ctx, from, to)
        if rSecs ~= nil and rSecs < direct then
          direct, directMethod = rSecs, rMethod
        end
      end
    end
  elseif isDungeonArea(target, to.zoneId, ctx) then
    -- Entry authorization reads the joint (leader) mode map,
    -- mirroring Planner.legSeconds (fix pass 49, D-C1): Plan
    -- resolves the leader map into ctx.jointModes there, and
    -- buildCtx resolves the same map here, so a leader Running
    -- authorizes this entry even when the canonical seat holds
    -- Pickup. A hand-built ctx without jointModes falls back
    -- to ctx.modes, the same map whenever no leader map is
    -- known.
    local mode = (ctx.jointModes or ctx.modes)[target.dungeon_id]
      or "Off"
    -- Approach versus forecast entry authorization, mirroring
    -- Planner.legSeconds (fix pass 42, A2): on an approach leg
    -- (isApproach true, the movement a step would perform now)
    -- entry requires Running mode or run intent, and Pickup
    -- alone does not authorize it; on a forecast leg (a target's
    -- own remaining itinerary) Running or Pickup prices the
    -- entry. Before this split, bridge pricing accepted Pickup
    -- on approach legs the planner refuses, and credited the
    -- full bridge value for targets that cannot be started.
    local intent = (ctx.snapshot and ctx.snapshot.runIntent or {})[target.dungeon_id]
    local entryOk = false
    if isApproach then
      entryOk = mode == "Running" or intent == true
    else
      entryOk = mode == "Running" or mode == "Pickup"
    end
    if entryOk then
      local dungeon = ctx.dungeons[target.dungeon_id]
      local router = getTravelRouter()
      if dungeon.entrances and router then
        local priced = router.DungeonEntranceRoute(from, dungeon,
          shortcutFreeSnap(ctx), ctx.routerData, tuning, true)
        if priced then
          direct = priced.totalSeconds + tuning.dungeonEntrySeconds
        else
          entranceFailed = true
        end
      elseif not dungeon.area_id then
        direct = tuning.dungeonEntrySeconds
      elseif not dungeon.entrances then
        -- Live dungeon records all carry an area_id; one with
        -- no entrance record has no priceable way in (fix
        -- pass 27).
        entranceFailed = true
      end
      if direct ~= nil then directMethod = "dungeon" end
    end
  elseif isDungeonArea(target, from.zoneId, ctx)
      and ctx.dungeons[target.dungeon_id].entrances and getTravelRouter() then
    local route = getTravelRouter().DungeonExitRoute(from, to,
      ctx.dungeons[target.dungeon_id], shortcutFreeSnap(ctx),
      ctx.routerData, tuning, true)
    if route then
      direct, directMethod = route.totalSeconds, "dungeon"
    else
      exitFailed = true
    end
  else
    -- Cross-zone reachability is the router's (fix pass 9 Wave B,
    -- F04): the gated multi-hop solve over the whole graph (the
    -- router's cached single-source Dijkstra, fix pass 10). The
    -- old direct-edge-only pricing
    -- could not chain flights and a border crossing, and it priced
    -- the Horde zeppelin for Alliance travellers because it never
    -- tested endpoint node faction. When the router module is not
    -- loaded (standalone module tests), the direct-edge loop below
    -- is the fallback, under the same faction-gated requires
    -- check. Mirrors Planner.legSeconds.
    local router = getTravelRouter()
    if router ~= nil and ctx.routerData ~= nil
        and from.x ~= nil and from.y ~= nil then
      direct, directMethod = routerLegSeconds(ctx, from, to)
    else
      local nodes = (ctx.travel or {}).nodes or {}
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
              edgeCost = edge.cost_seconds or tuning.boatDefaultSeconds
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
              end
            end
          end
        end
      end
    end
  end
  local viaHearth = nil
  local snap = ctx.snapshot
  -- A spent hearth is not available again in this route.
  if not ctx.hearthSpent
      and snap.hearthAvailable == true
      and snap.hearthCooldownSeconds == 0
      and snap.hearthstoneLocation ~= nil
      and snap.hearthstoneLocation.zoneId ~= nil
      and snap.hearthstoneLocation.x ~= nil
      and snap.hearthstoneLocation.y ~= nil then
    local hearth = snap.hearthstoneLocation
    if hearth.zoneId == to.zoneId then
      viaHearth = tuning.hearthCastSeconds
        + groundSeconds(to.zoneId, hearth.x, hearth.y, to.x, to.y,
          factor, tuning, ctx.zoneDims, effSpeed)
    else
      local minNeeded = (tuning.hearthSaveThresholdSeconds or 120)
        + (tuning.hearthCastSeconds or 10)
      local nearHearth = false
      if direct ~= nil and from.zoneId == hearth.zoneId
          and from.x ~= nil and from.y ~= nil then
        local walkToHearth = groundSeconds(from.zoneId, from.x, from.y,
          hearth.x, hearth.y, tuning.groundFactorOpen, tuning,
          ctx.zoneDims, effSpeed)
        if walkToHearth < minNeeded then nearHearth = true end
      end
      if not nearHearth and (direct == nil or direct >= minNeeded) then
        local tail = routerLegSeconds(ctx,
          { zoneId = hearth.zoneId, x = hearth.x, y = hearth.y }, to)
        if tail ~= nil then
          viaHearth = (tuning.hearthCastSeconds or 10) + tail
        end
      end
    end
  end
  if direct ~= nil then
    if viaHearth ~= nil
        and direct - viaHearth >= tuning.hearthSaveThresholdSeconds then
      return viaHearth, "hearth"
    end
    return direct, directMethod
  end
  if viaHearth ~= nil then return viaHearth, "hearth" end
  if entranceFailed then return nil, "dungeon" end
  if exitFailed then return nil, "dungeon-exit" end
  return nil, nil
end

--- Whether a direct transit edge can be priced, the same rule
--- legSeconds uses (here and in Planner): a flight edge is always
--- priceable (a recorded cost wins, otherwise the flat
--- flightBaseSeconds fallback of the shared wago_geometry_v1
--- flight model applies; node coordinates are never consulted), a boat or zeppelin edge
--- falls back to the unknown-schedule default, and any other kind
--- needs a recorded cost. An edge that exists but cannot be priced
--- is not usable: the bridge approach check used to accept its
--- existence while the planner required a priceable leg, crediting
--- bridge XP for a quest the planner could never offer (fix pass
--- 4 F5; a scratch probe credited 600 XP through an unpriced portal
--- edge while the planner excluded the target with no transit).
--- The flight branch was aligned in fix pass 7 Wave F: it still
--- required node coordinates or a recorded cost after legSeconds
--- moved to the flat model in Wave E, so a coord-less, uncosted
--- flight edge stayed unusable here while the planner priced it.
local function edgePriceable(edge, fromNode, toNode)
  if edge.kind == "flight" then
    return true
  elseif edge.kind == "boat" or edge.kind == "zeppelin" then
    return true
  else
    return edge.cost_seconds ~= nil
  end
end

--- Whether the player can travel from one zone to another for a
--- given target quest without the hearthstone: same zone rides on
--- the ground; a dungeon quest uses the fixed entry cost only for
--- a leg that ENTERS the dungeon zone (toZone is the quest's
--- zone), authorized as an approach leg (fix pass 42, A2): Running
--- mode or run intent, never Pickup alone, because this function
--- only ever prices the approach to a target's first waypoint;
--- any other cross-zone leg needs a
--- route under the router's gated multi-hop reachability (fix
--- pass 9 Wave B, F04), priced by legSeconds above. The hearth is
--- deliberately not consulted here: priceRoute uses this to tell
--- whether the approach leg already spent the one hearth use (fix
--- pass 4 New 2). A dungeon-entry leg under any other mode has no
--- non-hearth path, and the edge loop is not consulted for it, the
--- same as zoneReachable below.
local function zoneReachableWithoutHearth(fromZone, toZone, target, ctx)
  if fromZone == nil or toZone == nil then return false end
  if fromZone == toZone then return true end
  if isDungeonArea(target, toZone, ctx) then
    -- The joint (leader) mode map, as in legSeconds above
    -- (fix pass 49, D-C1).
    local mode = (ctx.jointModes or ctx.modes)[target.dungeon_id]
      or "Off"
    local intent = (ctx.snapshot and ctx.snapshot.runIntent or {})[target.dungeon_id]
    if mode == "Running" or intent == true then
      -- Reachable only when the entrance itself prices, the
      -- same test the planner applies (fix pass 27): an
      -- entrance route that fails, or a dungeon with no
      -- entrance record, has no non-hearth path in, however
      -- the mode reads. Priced between zone centres, the
      -- convention of the router branch below.
      local secs = legSeconds(
        { zoneId = fromZone, x = 50, y = 50 },
        { zoneId = toZone, x = 50, y = 50 }, target, ctx, true)
      return secs ~= nil
    end
  else
    -- Reachability is the router's (fix pass 9 Wave B, F04): a
    -- zone pair is reachable when the gated multi-hop solve finds
    -- a route between the zone centres, which connects to every
    -- transit node in each zone exactly as a solve from any real
    -- position in the zone does. The direct-edge loop below is
    -- the fallback for when the router module is not loaded.
    local router = getTravelRouter()
    if router ~= nil and ctx.routerData ~= nil then
      local secs = routerLegSeconds(ctx,
        { zoneId = fromZone, x = 50, y = 50 },
        { zoneId = toZone, x = 50, y = 50 })
      return secs ~= nil
    end
    local edges = (ctx.travel or {}).edges or {}
    local nodes = (ctx.travel or {}).nodes or {}
    for i = 1, #edges do
      local edge = edges[i]
      local fromNode = nodes[edge.from_node_id]
      local toNode = nodes[edge.to_node_id]
      if fromNode ~= nil and toNode ~= nil
          and fromNode.zone_id == fromZone
          and toNode.zone_id == toZone
          and edgeRequiresMet(edge, fromNode, toNode, ctx)
          and edgePriceable(edge, fromNode, toNode) then
        return true
      end
    end
  end
  return false
end

--- Whether the player can travel from one zone to another for a given
--- target quest, mirroring Planner.legSeconds reachability without
--- pricing: the non-hearth paths above, or a hearth whose stone sits
--- in the destination zone, with the same availability gate as the
--- planner and no savings threshold, which is meaningless when no
--- direct leg exists.
local function zoneReachable(fromZone, toZone, target, ctx)
  if zoneReachableWithoutHearth(fromZone, toZone, target, ctx) then
    return true
  end
  local snap = ctx.snapshot or {}
  if snap.hearthAvailable == true
      and snap.hearthCooldownSeconds == 0
      and snap.hearthstoneLocation ~= nil
      and snap.hearthstoneLocation.zoneId == toZone
      and snap.hearthstoneLocation.x ~= nil
      and snap.hearthstoneLocation.y ~= nil then
    return true
  end
  return false
end

--- The zone the player stands in after completing a quest: its
--- turn-in zone when it has turn-in coordinates, else its giver
--- zone, else its zone. A bridge successor is travelled to from
--- there, not from the player's current zone (fix pass 3 New High).
local function completionZone(quest)
  if quest == nil then return nil end
  if quest.turnin_x ~= nil and quest.turnin_y ~= nil then
    return quest.turnin_zone_id or quest.zone_id
  end
  if quest.giver_x ~= nil and quest.giver_y ~= nil then
    return quest.giver_zone_id or quest.zone_id
  end
  return quest.zone_id
end

--- Whether the player can run a target quest from a given starting
--- zone, and what running it costs with the transport they can
--- actually use. Returns reachable, seconds. Waypoints follow the
--- compiler's travel_seconds_for_quest construction (coordinated
--- points only, turn-in falling back to the giver). The approach leg
--- runs from the starting zone to the first waypoint and is judged
--- by zone, like the old routeReachable. Each loop leg is priced
--- with legSeconds, the same leg model as the planner, so a locked
--- cheapest edge never prices the route: the cheapest usable edge
--- wins, dock walks included, and a hearth the player can use
--- prices its leg. Every loop leg must have a path, including the
--- final leg into the turn-in: the planner excludes a quest with an
--- unpriceable leg (fix pass 3 F9), so crediting XP for a turn-in
--- the player can never reach would disagree with the planner.
--- An unpriceable leg makes the route unreachable.
--- Seconds are objective plus turn-in time plus the priced legs, the
--- same shape as the compiled completion_seconds, so the O-19
--- denominator keeps its meaning with usable-edge prices.
--- Split one leg into its non-hearth price and its hearth price, so a
--- route can keep the legal non-hearth alternative alive until the
--- remaining itinerary is priced (fix pass 5, New 2). The direct
--- price is legSeconds with the hearth closed; the hearth price is
--- legSeconds with it open, kept only when legSeconds itself
--- chooses the hearth, so the per-leg threshold (plan line 411)
--- still decides each leg. A spent incoming hearth has no hearth
--- price at all. Neither probe leaves ctx.hearthSpent changed.
local function splitLeg(from, to, target, ctx)
  local savedSpent = ctx.hearthSpent
  -- One frontier build prices the same leg many times: a
  -- source's turn-in into a shared giver is re-priced for every
  -- target and layer that reaches it (hundreds of insertions
  -- over a handful of distinct legs at the large states). The
  -- result is a pure function of the endpoints, the target's
  -- dungeon identity (dungeon_id, plus the two isDungeonArea
  -- verdicts legSeconds derives from the target, are the only
  -- target inputs it reads) and the ambient spend, over a ctx
  -- whose remaining inputs are fixed at buildCtx, so it
  -- memoizes on exactly those, per ctx.
  local memo = ctx.splitLegMemo
  local key = nil
  if memo ~= nil then
    key = tostring(from.zoneId) .. "," .. tostring(from.x) .. ","
      .. tostring(from.y) .. "|" .. tostring(to.zoneId) .. ","
      .. tostring(to.x) .. "," .. tostring(to.y) .. "|"
      .. tostring(target.dungeon_id) .. "|"
      .. (isDungeonArea(target, from.zoneId, ctx) and "1" or "0")
      .. (isDungeonArea(target, to.zoneId, ctx) and "1" or "0")
      .. "|" .. (savedSpent and "1" or "0")
    local hit = memo[key]
    if hit ~= nil then return hit[1], hit[2] end
  end
  ctx.hearthSpent = true
  local direct = legSeconds(from, to, target, ctx)
  local hearth = nil
  -- The hearth probe runs only when the stone could price this
  -- leg at all: unspent, available, off cooldown, and sitting in
  -- the destination zone. Every other leg costs one legSeconds
  -- call, the same as the old greedy route pricing.
  local snap = ctx.snapshot
  if not savedSpent
      and snap.hearthAvailable == true
      and snap.hearthCooldownSeconds == 0
      and snap.hearthstoneLocation ~= nil
      and snap.hearthstoneLocation.zoneId == to.zoneId then
    ctx.hearthSpent = false
    local leg, method = legSeconds(from, to, target, ctx)
    if method == "hearth" then hearth = leg end
  end
  ctx.hearthSpent = savedSpent
  if memo ~= nil then memo[key] = { direct, hearth } end
  return direct, hearth
end

--- The hearth is one use per route (fix pass 4 New 2, same pattern
--- as Planner priceLegChain): the loop legs are priced as a
--- two-state search over that one use (fix pass 5, New 2), so a
--- cheap hearth on an early leg does not displace a legal route
--- that takes the boat there and saves the hearth for a later leg
--- with no other path. The spend is restored on return so one
--- target's hypothetical route never spends another target's
--- hearth. The approach leg is reachability only and is not priced,
--- so it spends the hearth only when the hearth is the only way to
--- reach the giver: with a usable edge or same-zone ground the
--- player is assumed to take that path and the hearth stays ready.
--- A route that prices the same hearth twice on the old code (the
--- approach plus a later loop leg, or two loop legs) prices the
--- second leg on its direct path instead, or has no path at all.
--- The hop walk threads the one use along each path (fix pass 4
--- round 2, F-4W4D-1): priceRoute takes the path's spend so far as
--- its hearthSpent argument and returns the resulting spend, so a
--- hearth spent on a hop-1 target's route stays spent when its
--- hop-2 successor is priced. Each layer entry carries its own
--- spend, so alternatives keep separate states: a hearth spent on
--- one branch never closes another branch. When the hearth is
--- already spent, the approach may not be rescued by it either, so
--- the approach reachability check uses the non-hearth paths only.
local function priceRoute(target, ctx, fromZone, hearthSpent, source)
  local waypoints = {}
  local giver = nil
  if target.giver_x ~= nil and target.giver_y ~= nil then
    giver = { x = target.giver_x, y = target.giver_y,
      zoneId = target.giver_zone_id or target.zone_id }
    waypoints[#waypoints + 1] = giver
  end
  local objectives = target.objectives or {}
  for i = 1, #objectives do
    local obj = objectives[i]
    if obj.x ~= nil and obj.y ~= nil then
      waypoints[#waypoints + 1] = { x = obj.x, y = obj.y,
        zoneId = obj.zone_id or target.zone_id }
    end
  end
  if target.turnin_x ~= nil and target.turnin_y ~= nil then
    waypoints[#waypoints + 1] = { x = target.turnin_x,
      y = target.turnin_y,
      zoneId = target.turnin_zone_id or target.zone_id }
  elseif giver ~= nil then
    waypoints[#waypoints + 1] = giver
  end
  local tuning = ctx.tuning
  local seconds = (target.objective_seconds or 0)
    + (target.turnin_seconds or tuning.turninSeconds)
  if #waypoints == 0 then return true, seconds, false end
  local savedSpent = ctx.hearthSpent
  local spent = hearthSpent or savedSpent or false
  -- For consecutive quests in one zone the exact previous hand-in
  -- is known. Charge the link to the next giver in the same path
  -- calculation so it cannot reuse a spent hearth.
  if source and source.turnin_x and source.turnin_y
      and (source.turnin_zone_id or source.zone_id) == fromZone
      and waypoints[1].zoneId == fromZone then
    table.insert(waypoints, 1, { zoneId = fromZone,
      x = source.turnin_x, y = source.turnin_y })
  elseif fromZone ~= nil then
    -- A spent hearth cannot rescue the approach either: with the
    -- hearth already spent on this path, only the non-hearth paths
    -- count for reaching the giver.
    local approachOk
    if spent then
      approachOk = zoneReachableWithoutHearth(fromZone,
        waypoints[1].zoneId, target, ctx)
    else
      approachOk = zoneReachable(fromZone, waypoints[1].zoneId,
        target, ctx)
    end
    if not approachOk then
      return false, 0, spent
    end
    if not zoneReachableWithoutHearth(fromZone, waypoints[1].zoneId,
        target, ctx) then
      spent = true
    end
    -- A route whose first waypoint sits inside the target's
    -- dungeon area crosses the entrance on the approach, and
    -- the approach above is reachability only, so when every
    -- waypoint is inside, no loop leg ever charges the entry
    -- the planner prices on its own approach leg: the bridge
    -- credited those quests at zero entry (fix pass 27, 288
    -- shipped quests have their giver inside their dungeon's
    -- area). Charge the entry once, priced into the first
    -- waypoint from the starting zone's centre. An entry that
    -- cannot be priced makes the route unreachable, again
    -- like the planner. The charge is an approach leg (fix
    -- pass 42, A2), so Pickup alone does not authorize it;
    -- the target's own loop legs below stay forecast legs and
    -- keep Pickup pricing.
    local firstZone = waypoints[1].zoneId
    if firstZone ~= fromZone
        and isDungeonArea(target, firstZone, ctx)
        and not isDungeonArea(target, fromZone, ctx) then
      local entrySecs = legSeconds(
        { zoneId = fromZone, x = 50, y = 50 },
        waypoints[1], target, ctx, true)
      if entrySecs == nil then
        ctx.hearthSpent = savedSpent
        return false, 0, spent
      end
      seconds = seconds + entrySecs
    end
  end
  -- The loop legs are priced as a two-state search over the one
  -- hearth use (fix pass 5, New 2), not greedily leg by leg: a
  -- cheap hearth on an early leg must not displace a legal route
  -- that takes the boat there and saves the hearth for a later leg
  -- that has no other path. Each leg contributes its direct price
  -- and, when legSeconds chooses it, its hearth price; the cheapest
  -- total across both hearth states wins, and a tie keeps the
  -- hearth unspent. The returned spend is the incoming spend plus
  -- any spend inside the loop.
  -- Explicit branches, not the and/or idiom: spent and nil or 0
  -- evaluates to 0 in Lua, which would wrongly keep the unspent
  -- state alive after the hearth is already spent.
  local bestUnused = 0
  local bestUsed = nil
  if spent then
    bestUnused = nil
    bestUsed = 0
  end
  for i = 1, #waypoints - 1 do
    local direct, hearth = splitLeg(waypoints[i], waypoints[i + 1],
      target, ctx)
    local nextUnused = nil
    local nextUsed = nil
    if bestUnused ~= nil and direct ~= nil then
      nextUnused = bestUnused + direct
    end
    if bestUsed ~= nil and direct ~= nil then
      nextUsed = bestUsed + direct
    end
    if bestUnused ~= nil and hearth ~= nil then
      local cand = bestUnused + hearth
      if nextUsed == nil or cand < nextUsed then nextUsed = cand end
    end
    if nextUnused == nil and nextUsed == nil then
      ctx.hearthSpent = savedSpent
      return false, 0, spent
    end
    bestUnused = nextUnused
    bestUsed = nextUsed
  end
  ctx.hearthSpent = savedSpent
  if bestUnused ~= nil
      and (bestUsed == nil or bestUnused <= bestUsed) then
    return true, seconds + bestUnused, spent
  end
  return true, seconds + bestUsed, true
end

-- Dynamic bridge value, plan Section 2.6 Step 4. A downstream quest counts
-- only when completing this quest is what newly makes it eligible: every
-- prereq group satisfied on one feasible completion order, an unlocker
-- chain back to the source or an explicit travel order over counted
-- quests (fix pass 5, W3-M1), plus already completed quests, with
-- at least one group not satisfied by completed quests alone. The shared
-- counted set cannot answer that: two required quests on separate
-- one-way branches both sit in it, but no single itinerary completes
-- both, so their successor counts zero (fix pass 5, AND branches).
-- Sibling branches with return travel between them do complete on one
-- order, so their successor counts (fix pass 5, W3-M1).
-- Already completed, already eligible, in log, skipped, hint excluded,
-- or Off dungeon targets count zero. A target whose groups are not yet
-- satisfied is retried at later hops, not dropped on first sighting,
-- and counts at the hop where its groups become satisfied on some
-- path; availability is fixed within a hop and only grows between
-- hops. A target that could never be taken even after the source is
-- done (wrong faction, class, race, exclusive branch, or an
-- exclusion flag) counts zero. A shared unlock keeps its full value on
-- every claiming quest here; the cluster score dedups it when summing
-- (Planner cluster loop), so no quest is stripped to a leaf.
-- Per-source bridge cache helpers (fix pass 7 Wave B). The store
-- key is the shared gate facts fingerprint: everything a source's
-- computation reads besides the completed, log, and skip status of
-- the source and its downstream neighbourhood.
local function gateFactsMatch(store, snapshot, data, tuning)
  if store.data ~= data or store.tuning ~= tuning then return false end
  if snapshot.dataVersion ~= store.dataVersion then return false end
  if snapshot.tuningVersion ~= store.tuningVersion then return false end
  local player = snapshot.player or {}
  local saved = store.player
  if player.level ~= saved.level or player.class ~= saved.class
      or player.faction ~= saved.faction or player.race ~= saved.race
      or player.zoneId ~= saved.zoneId then
    return false
  end
  if snapshot.hearthAvailable ~= store.hearthAvailable then return false end
  if snapshot.hearthCooldownSeconds ~= store.hearthCooldownSeconds then
    return false
  end
  local hearth = snapshot.hearthstoneLocation
  local savedHearth = store.hearthstoneLocation
  if (hearth == nil) ~= (savedHearth == nil) then return false end
  if hearth ~= nil then
    if hearth.zoneId ~= savedHearth.zoneId
        or bucketCoord(hearth.x) ~= savedHearth.x
        or bucketCoord(hearth.y) ~= savedHearth.y then
      return false
    end
  end
  if not cacheSetsEqual(snapshot.flightPaths, store.flightPaths) then
    return false
  end
  if not cacheTablesEqual(snapshot.dungeonModes, store.dungeonModes) then
    return false
  end
  if not cacheTablesEqual(resolveJointModes(snapshot),
      store.jointModes) then
    return false
  end
  if not cacheTablesEqual(snapshot.runIntent, store.runIntent) then
    return false
  end
  if not cacheTablesEqual(snapshot.professions, store.professions) then
    return false
  end
  if (snapshot.professionsComplete == true)
      ~= (store.professionsComplete == true) then
    return false
  end
  if not cacheTablesEqual(snapshot.reputations, store.reputations) then
    return false
  end
  if (snapshot.partner ~= nil) ~= store.partnerPresent then
    return false
  end
  -- Partner traveller facts (review fix P2-10), as in the bridge
  -- cache matcher above.
  if not partnerFactsMatch(store.partner, snapshot) then
    return false
  end
  if not cacheSetsEqual(pinIdSet(snapshot.pinnedStops),
      store.pinnedStops) then
    return false
  end
  if not cacheSetsEqual(snapshot.knownSpells, store.knownSpells) then
    return false
  end
  if (snapshot.knownSpellsComplete == true)
      ~= (store.knownSpellsComplete == true) then
    return false
  end
  if not tuningContentMatches(store.tuningContent, tuning) then
    return false
  end
  return true
end

local function newGateStore(snapshot, data, tuning)
  local player = snapshot.player or {}
  local hearthLocation = nil
  if snapshot.hearthstoneLocation ~= nil then
    hearthLocation = {
      zoneId = snapshot.hearthstoneLocation.zoneId,
      x = bucketCoord(snapshot.hearthstoneLocation.x),
      y = bucketCoord(snapshot.hearthstoneLocation.y),
    }
  end
  return {
    data = data,
    tuning = tuning,
    dataVersion = snapshot.dataVersion,
    tuningVersion = snapshot.tuningVersion,
    player = {
      level = player.level,
      class = player.class,
      faction = player.faction,
      race = player.race,
      zoneId = player.zoneId,
    },
    hearthAvailable = snapshot.hearthAvailable,
    hearthCooldownSeconds = snapshot.hearthCooldownSeconds,
    hearthstoneLocation = hearthLocation,
    flightPaths = copySet(snapshot.flightPaths),
    dungeonModes = copySet(snapshot.dungeonModes),
    jointModes = copySet(resolveJointModes(snapshot)),
    runIntent = copySet(snapshot.runIntent),
    professions = copySet(snapshot.professions),
    professionsComplete = snapshot.professionsComplete == true,
    reputations = copySet(snapshot.reputations),
    partnerPresent = snapshot.partner ~= nil,
    partner = partnerFacts(snapshot),
    pinnedStops = pinIdSet(snapshot.pinnedStops),
    knownSpells = copySet(snapshot.knownSpells),
    knownSpellsComplete = snapshot.knownSpellsComplete == true,
    tuningContent = copyTuningContent(tuning),
    sources = {},
  }
end

-- The facts one source's stored result depended on, besides the
-- shared gate facts: watchCompleted holds every quest whose
-- completed status the computation could read (the source, its
-- downstream closure within the hop limit, the prerequisite group
-- members of the source and of every closure quest, and the
-- exclusive group members of the source and of every closure
-- quest), each with the status it had; watchLogSkip holds the
-- source and its closure with their log-or-skip status.
local function sourceWatchSets(ctx, sourceId, maxHops)
  local closure = {}
  -- Shipped closure (Wave 2 lever 2): the compiler emits each
  -- source's full downstream closure within the compiler's hop
  -- limit (3, the bridgeMaxHops the chains are built for) in
  -- FG.Data.bridgeChains.closures, computed by the same breadth
  -- first downstream walk as below. When the data is immutable,
  -- the chains are present, and the tuning hop limit matches the
  -- compiler's, the shipped list is exactly the closure the walk
  -- below would build (the Python chain test recomputes it
  -- independently from the input, and the Lua equivalence battery
  -- exercises cache invalidation across sequential completions),
  -- so it is used directly. Any other shape keeps the walk: a
  -- shrunken watch set would miss a completion and serve a stale
  -- per-source result, which is a correctness bug, not a perf win.
  local shippedClosure = nil
  local shippedHops = ctx.bridgeChains ~= nil
    and (ctx.bridgeChains.max_hops or 3) or 3
  if ctx.immutable and ctx.bridgeChains ~= nil and maxHops == shippedHops
      and ctx.bridgeChains.closures ~= nil then
    shippedClosure = ctx.bridgeChains.closures[sourceId]
  end
  if shippedClosure ~= nil then
    for i = 1, #shippedClosure do closure[i] = shippedClosure[i] end
  else
  local frontier = { sourceId }
  local inClosure = { [sourceId] = true }
  for _ = 1, maxHops do
    local nextFrontier = {}
    for i = 1, #frontier do
      local quest = ctx.quests[frontier[i]]
      local downstream = quest ~= nil and questField(quest,
        ctx.prereqs, frontier[i], "downstream_ids") or nil
      if downstream then
        for j = 1, #downstream do
          local id = downstream[j]
          if not inClosure[id] then
            inClosure[id] = true
            closure[#closure + 1] = id
            nextFrontier[#nextFrontier + 1] = id
          end
        end
      end
    end
    frontier = nextFrontier
    if #frontier == 0 then break end
  end
  end
  local watchCompleted = {}
  local watchLogSkip = {}
  local function watch(id)
    watchCompleted[id] = ctx.completed[id] == true
    watchLogSkip[id] = (ctx.logSet[id] == true)
      or (ctx.skipped[id] == true)
  end
  watch(sourceId)
  for i = 1, #closure do watch(closure[i]) end
  local function watchGroupsAndExclusive(id)
    local quest = ctx.quests[id]
    if quest == nil then return end
    local groups = questField(quest, ctx.prereqs, id, "prereq_groups")
    if groups then
      for g = 1, #groups do
        for m = 1, #groups[g] do
          local member = groups[g][m]
          if watchCompleted[member] == nil then
            watchCompleted[member] = ctx.completed[member] == true
          end
        end
      end
    end
    local gid = quest.exclusive_group_id
    if gid ~= nil then
      local members = ctx.exclusiveByGroup[gid]
      if members then
        for m = 1, #members do
          local member = members[m]
          if watchCompleted[member] == nil then
            watchCompleted[member] = ctx.completed[member] == true
          end
        end
      end
    end
    -- The parent_quest gate (fix pass 9, F02) reads the parent's
    -- completed and log status, so both are watched for the source
    -- and every closure quest that carries the field.
    local parent = quest.parent_quest
    if parent ~= nil then
      if watchCompleted[parent] == nil then
        watchCompleted[parent] = ctx.completed[parent] == true
      end
      if watchLogSkip[parent] == nil then
        watchLogSkip[parent] = (ctx.logSet[parent] == true)
          or (ctx.skipped[parent] == true)
      end
    end
    -- The remaining log and completed availability gates (fix
    -- pass 18, planner D-2): disabled_by_quest,
    -- available_until_completed, and available_starting_with
    -- each read the named quest's completed and log status, and
    -- the bridge credit path now evaluates them (planner D-1),
    -- so both statuses are watched for the source and every
    -- closure quest that carries one of the fields. Before this,
    -- the disabling quest completing left sourceFactsMatch
    -- passing and served the stale credit.
    for _, field in ipairs({ "disabled_by_quest",
        "available_until_completed", "available_starting_with" }) do
      local other = quest[field]
      if other ~= nil then
        if watchCompleted[other] == nil then
          watchCompleted[other] = ctx.completed[other] == true
        end
        if watchLogSkip[other] == nil then
          watchLogSkip[other] = (ctx.logSet[other] == true)
            or (ctx.skipped[other] == true)
        end
      end
    end
  end
  watchGroupsAndExclusive(sourceId)
  for i = 1, #closure do watchGroupsAndExclusive(closure[i]) end
  return watchCompleted, watchLogSkip
end

local function sourceFactsMatch(entry, ctx)
  for id, was in pairs(entry.watchCompleted) do
    if (ctx.completed[id] == true) ~= was then return false end
  end
  for id, was in pairs(entry.watchLogSkip) do
    local now = (ctx.logSet[id] == true) or (ctx.skipped[id] == true)
    if now ~= was then return false end
  end
  return true
end

-- Per-source index over a shipped bridgeChains table, built lazily
-- one source at a time and cached weakly on the table itself, so a
-- rebuilt or replaced data table drops its indexes with it.
-- Returns { set = { [targetId] = true }, byTarget = { [targetId] =
-- entry } } for a source with a shipped chain, or nil when the
-- source has none (the ordinary walk then runs, uncounted in the
-- chain stats).
local chainIndexCache = setmetatable({}, { __mode = "k" })
local function chainIndexFor(bridgeChains, sourceId)
  local perTable = chainIndexCache[bridgeChains]
  if perTable == nil then
    perTable = {}
    chainIndexCache[bridgeChains] = perTable
  end
  local cached = perTable[sourceId]
  if cached ~= nil then
    if cached == false then return nil end
    return cached
  end
  local entries = bridgeChains.chains ~= nil
    and bridgeChains.chains[sourceId] or nil
  if entries == nil then
    perTable[sourceId] = false
    return nil
  end
  local index = { set = {}, byTarget = {} }
  for i = 1, #entries do
    index.set[entries[i].t] = true
    index.byTarget[entries[i].t] = entries[i]
  end
  perTable[sourceId] = index
  return index
end

-- Per-source bridge computation (extracted in the live recompute
-- optimization pass, Wave 2 lever 2, so the chain-guided fast
-- path and the plain walk share one implementation). With chain
-- nil this is the unmodified hop walk and returns the
-- contributions table. With a chain (the shipped bridge chain
-- for this source: { set, byTarget }) it replays the walk
-- guided by the chain and returns nil plus a fallback reason
-- the moment any fallback trigger fires; the caller then runs
-- the plain walk, so a guided result that survives is one the
-- walk itself would have produced (see the trigger checks
-- inline). ctxPlus, discounts, and maxHops are rebuilt here
-- from ctx so both call shapes share the body.
local function computeSourceContributions(ctx, qid, quest, chain)
  local maxHops, discounts = effectiveBridgeParams(
    ctx.bridgeChains, ctx.manifest, ctx.tuning)
  local contributions = {}
  -- No per-quest copy of the completed set: completedPlus is a view
  -- over the shared set with the source id added, so the
  -- hypothetical gate test reads membership without copying 5,000
  -- completion ids for every source quest.
  local completedPlus = setmetatable({ [qid] = true },
    { __index = ctx.completed })
  local ctxPlus = {}
  for k, v in pairs(ctx) do ctxPlus[k] = v end
  ctxPlus.completed = completedPlus
  local countedSet = {}
  -- The unlocker that counted each target, in evaluation order:
  -- the counted quest (or the source) whose downstream the
  -- target was reached from. A target reached from two branches
  -- keeps both unlockers, so the completion-order check below
  -- can try every path that reaches it instead of only the
  -- first (fix pass 5, F-4W4D-1b and the AND-branches finding).
  local parents = {}
  -- Forward declaration: pathSatisfies below falls back to the
  -- order search, which is defined after it so the chain walk
  -- reads first.
  local orderSatisfies
  -- Whether the target's prereq groups are satisfiable on one
  -- feasible completion order: some path from the source to the
  -- entry's unlocker, plus already completed quests, holds one
  -- member of every group. The walk is the order model: a
  -- counted quest is reachable only from its unlocker, so a
  -- path is an unlocker chain back to the source. The search
  -- tries every unlocker a target was counted from, in
  -- evaluation order, and stops at the first satisfying path;
  -- the budget caps the search so adversarial fan-in cannot
  -- blow up the hop walk, and an exhausted search denies the
  -- credit rather than crediting an unproven order. When no
  -- single chain holds every group, the order search below is
  -- tried: two sibling prerequisites on separate branches can
  -- still be completed in sequence when travel links the
  -- branches, and a chain alone can never show that (fix
  -- pass 5, W3-M1).
  local function pathSatisfies(groups, unlocker, countedThisHop,
      targetId, startZone, startSpent)
    local budget = 512
    local function walk(node, acc)
      if budget <= 0 then return false end
      budget = budget - 1
      acc[node] = true
      if node == qid then
        return groupsSatisfiedBy(groups, function(id)
          return acc[id] ~= nil or ctx.completed[id] ~= nil
        end)
      end
      local ups = parents[node]
      if ups == nil then return false end
      for i = 1, #ups do
        local next = {}
        for k in pairs(acc) do next[k] = true end
        if walk(ups[i], next) then return true end
      end
      return false
    end
    if walk(unlocker, {}) then return true end
    return orderSatisfies(groups, unlocker, countedThisHop,
      targetId, startZone, startSpent)
  end
  -- Whether the target's prereq groups are satisfiable on one
  -- explicit completion order with travel, instead of only on
  -- one unlocker chain (fix pass 5, W3-M1). The chain walk
  -- above is tried first; this search runs only when it fails.
  -- It builds the order the player would actually run after
  -- the source: starting at the source turn-in with the
  -- source's hearth spend, each step is a counted quest whose
  -- own prereq groups are already satisfied by completed
  -- quests, the source, and earlier steps, priced from the
  -- previous step's turn-in with the hearth spend threaded
  -- through, and the target is priced from where the last
  -- step leaves the player. Only quests already counted (this
  -- hop or earlier) may serve: an order may not lean on a
  -- quest whose route was never priced. The entry unlocker
  -- must itself be counted, so a target behind a still
  -- pending unlocker keeps its old retry timing instead of
  -- crediting a hop early. The search is budget-capped and
  -- denies on exhaustion, so an unproven order never credits.
  -- Disconnected branches fail because the single hearth
  -- cannot pay for two hearth-only returns, or because no
  -- edge links the branches at all.
  orderSatisfies = function(groups, unlocker, countedThisHop,
      targetId, startZone, startSpent)
    local budget = 512
    local inHop = {}
    for i = 1, #countedThisHop do inHop[countedThisHop[i]] = true end
    if unlocker ~= qid and countedSet[unlocker] == nil
        and inHop[unlocker] == nil then
      return false
    end
    local function available(id)
      return id == qid or ctx.completed[id] ~= nil
        or countedSet[id] ~= nil or inHop[id] ~= nil
    end
    local candidates = {}
    local queue = {}
    for i = 1, #groups do
      for j = 1, #groups[i] do queue[#queue + 1] = groups[i][j] end
    end
    local seen = {}
    while #queue > 0 do
      local id = queue[#queue]
      queue[#queue] = nil
      if not seen[id] then
        seen[id] = true
        if available(id) and id ~= qid
            and ctx.completed[id] == nil then
          candidates[id] = true
          local quest = ctx.quests[id]
          if quest ~= nil then
            local pg = questField(quest, ctx.prereqs, id,
              "prereq_groups") or {}
            for i = 1, #pg do
              for j = 1, #pg[i] do
                queue[#queue + 1] = pg[i][j]
              end
            end
          end
        end
      end
    end
    local function groupsDone(check, done)
      return groupsSatisfiedBy(check, function(id)
        return done[id] ~= nil
      end)
    end
    local target = ctx.quests[targetId]
    local function search(done, zone, spent)
      if budget <= 0 then return false end
      budget = budget - 1
      if groupsDone(groups, done) then
        if target == nil then return true end
        return priceRoute(target, ctx, zone, spent)
      end
      for _, id in ipairs(sortedKeys(candidates)) do
        if done[id] == nil then
          local quest = ctx.quests[id]
          if quest ~= nil then
            local pg = questField(quest, ctx.prereqs, id,
              "prereq_groups") or {}
            if groupsDone(pg, done) then
              local ok, _, newSpent = priceRoute(quest, ctx,
                zone, spent)
              if ok then
                local next = {}
                for k in pairs(done) do next[k] = true end
                next[id] = true
                local nextZone = completionZone(quest) or zone
                if search(next, nextZone,
                    spent or newSpent) then
                  return true
                end
              end
            end
          end
        end
      end
      return false
    end
    local done = {}
    for k in pairs(ctx.completed) do done[k] = true end
    done[qid] = true
    return search(done, startZone, startSpent)
  end
  -- Hypothetical position: completing the source leaves the
  -- player at the source turn-in, so every hop 1 successor is
  -- travelled to from there, not from the player's current zone
  -- (fix pass 3 New High). Later hops start from the counted
  -- quest that unlocked them.
  local sourceZone = completionZone(quest)
    or (ctx.player or {}).zoneId
  -- The source quest's own route may spend the one hearth:
  -- price it from the player's current zone and seed hop 1
  -- with the spend it leaves behind, so a hearth-only
  -- successor is not credited when the source already used
  -- the stone (fix pass 5, F-4W4D-1a). When the source route
  -- has no path from the player zone, seed fresh, preserving
  -- the old behavior for a source the player cannot reach yet.
  -- A source already in the log was picked up already, so its
  -- giver approach is done and must not seed a spend: price
  -- the remaining trip from the giver zone instead, so only a
  -- hearth the loop legs themselves need is seeded (fix pass
  -- 5, W3-M5). A logged source whose giver is hearth-only
  -- reachable from the player zone, with a successor hearth-
  -- only reachable from the source turn-in, credited 0 before
  -- this branch and credits its successor after it.
  local sourceSpent = false
  do
    local fromZone = (ctx.player or {}).zoneId
    if ctx.logSet[qid] then
      fromZone = quest.giver_zone_id or quest.zone_id
    end
    local ok, _, spent = priceRoute(quest, ctx, fromZone, false)
    if ok then sourceSpent = spent end
  end
  local layer = {}
  local downstream = questField(quest, ctx.prereqs, qid, "downstream_ids")
  if downstream then
    for i = 1, #downstream do
      layer[#layer + 1] = { id = downstream[i],
        fromZone = sourceZone, hearthSpent = sourceSpent,
        unlocker = qid }
    end
  end
  table.sort(layer, function(a, b) return a.id < b.id end)
  -- Chain trigger (c), source expansion: every quest in the
  -- source's downstream must be a chain entry. A downstream quest
  -- the chain does not contain is one the plain walk could count
  -- (a hearth-rescued target the compiler priced unreachable, or
  -- one unlocked through a quest completed outside the chain), so
  -- the guided result could miss value the walk would find.
  if chain ~= nil then
    for i = 1, #layer do
      if chain.set[layer[i].id] == nil then
        return nil, "structure"
      end
    end
  end
  -- The hearth states each counted target's route leaves
  -- behind, one per distinct evaluation, so its downstream
  -- starts from every viable state instead of only the last
  -- evaluated one (fix pass 5, F-4W4D-1b). The reward is
  -- deduped: a target evaluated twice in one hop keeps the
  -- contribution of its first evaluation, while every
  -- evaluation's spend is recorded here.
  local spentByCounted = {}
  local function recordSpend(targetId, routeSpent)
    local states = spentByCounted[targetId]
    if states == nil then
      states = {}
      spentByCounted[targetId] = states
    end
    for i = 1, #states do
      if states[i] == routeSpent then return end
    end
    states[#states + 1] = routeSpent
  end
  for hop = 1, maxHops do
    if #layer == 0 then break end
    local countedThisHop = {}
    local pending = {}
    for _, entry in ipairs(layer) do
      local targetId = entry.id
      if countedSet[targetId] == nil then
        local target = ctx.quests[targetId]
        local skip = target == nil or ctx.completed[targetId]
          or ctx.logSet[targetId] or ctx.skipped[targetId]
          or target.excluded_by_hint
        -- Chain trigger (a): a chain entry whose target is
        -- completed, in the log, skipped, or hint excluded in the
        -- current state can never count here, while the shipped
        -- chain expects it counted, so the guided result would
        -- diverge from the chain (and possibly from the walk,
        -- whose downstream exploration also stops here).
        if chain ~= nil and skip then
          return nil, "state"
        end
        local routeSeconds = 0
        local routeSpent = false
        if not skip then
          -- Test the target against the permanent gates as if the
          -- source were done. Min level and prereq groups do not
          -- fail the test: a higher-level downstream quest is a
          -- future reward (plan O-19), and groups are settled by
          -- the hop walk below. Any permanent failure means the
          -- source can never unlock this target, so it counts zero.
          -- Checked independently of min level and prereq state,
          -- so an Off dungeon or a taken exclusive branch is never
          -- hidden behind a below-min-level return.
          if permanentGateReason(targetId, target, ctxPlus) ~= nil then
            skip = true
          end
        end
        -- A target counts only when the player can actually run
        -- it from where the preceding quest leaves them, priced
        -- with the transport they can use (fix pass 3 F1, F5,
        -- New High). The compiled completion_seconds is a
        -- fresh-state reference that prices the cheapest edge
        -- with no requires check, and the static
        -- travel_unavailable flag cannot see the player's
        -- hearth, so neither may zero the bridge on its own: a
        -- hearth to the objective zone rescues a target the
        -- compiler calls unreachable, and a locked cheapest edge
        -- prices at the usable edge, dock walks included. An
        -- unreachable target contributes nothing and its
        -- downstream is not explored from it either.
        if not skip then
          local reachable = false
          reachable, routeSeconds, routeSpent =
            priceRoute(target, ctx, entry.fromZone,
              entry.hearthSpent or false, ctx.quests[entry.unlocker])
          if not reachable then
            skip = true
          end
        end
        -- Exclusivity against the hypothetical chain: a target that
        -- shares its exclusive group with the source or with a
        -- target already counted cannot be taken after them.
        if not skip and target.exclusive_group_id ~= nil
            and exclusiveConflict(targetId, target, ctxPlus,
              countedSet, countedThisHop, qid) then
          skip = true
        end
        if not skip then
          local groups = {}
          local pg = questField(target, ctx.prereqs, targetId,
            "prereq_groups") or {}
          for i = 1, #pg do groups[#groups + 1] = pg[i] end
          -- No group is inferred from prev_quest_id: a chain link
          -- is not a prerequisite (plan 2.3).
          local allOk = pathSatisfies(groups, entry.unlocker,
            countedThisHop, targetId, sourceZone, sourceSpent)
          local newly = false
          if allOk then
            for i = 1, #groups do
              if not groupsSatisfied({ groups[i] }, ctx.completed) then
                newly = true
                break
              end
            end
          end
          if allOk and newly then
            local xp = 0
            if target.xp ~= nil and target.xp_known ~= false then
              xp = decayXp(target.xp,
                target.level or target.quest_level or 1,
                ctx.player.level)
            end
            local discount = discounts[hop] or 0
            local already = false
            for i = 1, #countedThisHop do
              if countedThisHop[i] == targetId then
                already = true
                break
              end
            end
            -- Chain trigger (b, hop): a target counted at a hop
            -- other than its shipped hop takes a different
            -- discount and reports a different hop than the chain
            -- describes; the walk stays authoritative.
            if chain ~= nil and not already then
              local shipped = chain.byTarget[targetId]
              if shipped == nil then
                return nil, "structure"
              end
              if shipped.h ~= hop then
                return nil, "hop"
              end
            end
            if not already then
              contributions[targetId] = {
                xp * discount,
                routeSeconds * discount,
                hop,
              }
              countedThisHop[#countedThisHop + 1] = targetId
            end
            recordSpend(targetId, routeSpent)
            local ups = parents[targetId]
            if ups == nil then
              ups = {}
              parents[targetId] = ups
            end
            local seen = false
            for i = 1, #ups do
              if ups[i] == entry.unlocker then
                seen = true
                break
              end
            end
            if not seen then ups[#ups + 1] = entry.unlocker end
          else
            pending[#pending + 1] = entry
          end
        end
      end
    end
    for i = 1, #countedThisHop do
      countedSet[countedThisHop[i]] = true
    end
    -- Chain trigger (b, missed shipped hop): a chain entry that
    -- reaches its shipped hop without counting failed one of the
    -- walk's own checks at that hop under the current state (the
    -- permanent gate, exclusivity, route pricing, or the
    -- feasibility and newly test), because the guided replay
    -- applies exactly those checks in exactly the walk's order.
    -- The shipped chain counted it, so the guided result would
    -- diverge; the plain walk decides what really counts.
    if chain ~= nil then
      for targetId, entry in pairs(chain.byTarget) do
        if entry.h <= hop and countedSet[targetId] == nil then
          return nil, "missed-shipped-hop"
        end
      end
    end
    -- Next hop starts from where its unlocker leaves the player:
    -- a counted target's downstream starts at that target's
    -- turn-in, carrying the hearth spend that target's route
    -- left behind, so the successor is priced with the hearth
    -- already spent (fix pass 4 round 2, F-4W4D-1). A pending
    -- target keeps the zone and the spend it arrived with.
    -- Every viable predecessor zone is retained, not just the
    -- first: the successor is evaluated from each in turn, so a
    -- route through the second of two prerequisite branches is
    -- not lost when the first branch ends where the successor
    -- cannot be reached from (fix pass 4, wrong starting zone).
    -- Paths are kept sorted and the layer is sorted by id then
    -- zone then spend then unlocker, so the choice stays
    -- deterministic; a successor counted from one zone keeps
    -- the contribution of its first evaluation, while every
    -- evaluation's spend state is retained for its own
    -- downstream (fix pass 5, F-4W4D-1b). The same zone
    -- reached with a different spend, or from a different
    -- unlocker, is a different path and is kept: alternatives
    -- keep separate hearth states and separate completion
    -- orders, and only a successor's own unlocker spends its
    -- hearth.
    local nextMap = {}
    local function addZone(id, zone, hearthSpent, unlocker)
      if zone == nil then return end
      local paths = nextMap[id]
      if paths == nil then
        paths = {}
        nextMap[id] = paths
      end
      for i = 1, #paths do
        if paths[i].zone == zone
            and paths[i].hearthSpent == hearthSpent
            and paths[i].unlocker == unlocker then
          return
        end
      end
      paths[#paths + 1] = { zone = zone,
        hearthSpent = hearthSpent or false, unlocker = unlocker }
    end
    for i = 1, #countedThisHop do
      local countedQuest = ctx.quests[countedThisHop[i]]
      local countedZone = completionZone(countedQuest)
      local tDown = questField(countedQuest,
        ctx.prereqs, countedThisHop[i], "downstream_ids")
      if tDown then
        for j = 1, #tDown do
          -- Chain trigger (c), counted expansion: a counted
          -- target's downstream quest that is neither a chain
          -- entry nor already counted could be counted by the
          -- plain walk at the next hop, where the guided replay
          -- never looks. Only expansions that feed a later hop
          -- matter; at the last hop the built layer is discarded.
          if chain ~= nil and hop < maxHops
              and chain.set[tDown[j]] == nil
              and countedSet[tDown[j]] == nil then
            return nil, "structure"
          end
          local states = spentByCounted[countedThisHop[i]]
            or { false }
          for k = 1, #states do
            addZone(tDown[j], countedZone, states[k],
              countedThisHop[i])
          end
        end
      end
    end
    for i = 1, #pending do
      addZone(pending[i].id, pending[i].fromZone,
        pending[i].hearthSpent, pending[i].unlocker)
    end
    layer = {}
    for _, id in ipairs(sortedKeys(nextMap)) do
      local paths = nextMap[id]
      table.sort(paths, function(a, b)
        if a.zone ~= b.zone then return a.zone < b.zone end
        if a.hearthSpent ~= b.hearthSpent then
          return (a.hearthSpent and 1 or 0)
            < (b.hearthSpent and 1 or 0)
        end
        return (a.unlocker or 0) < (b.unlocker or 0)
      end)
      for i = 1, #paths do
        layer[#layer + 1] = { id = id, fromZone = paths[i].zone,
          hearthSpent = paths[i].hearthSpent,
          unlocker = paths[i].unlocker }
      end
    end
  end
  if chain ~= nil then
    for targetId in pairs(chain.set) do
      if countedSet[targetId] == nil then
        return nil, "incomplete"
      end
    end
  end
  return contributions
end

-- The optional fourth argument, sourceSet, restricts the per
-- source walks to the sources in the set (Wave 3, Part A). Callers
-- that read only frontier entries (Planner.Plan reads bridge
-- entries only for fact quest ids, and facts are built only from
-- frontier eligible ids) pass their frontier set so cold calls do
-- not walk every source. When sourceSet is absent the behavior is
-- exactly the unrestricted computation. A restricted result is
-- cached only under its restriction key, never under the
-- unrestricted fingerprint; an unrestricted cached result may
-- serve a restricted call because it is a superset.
-- Cache entries and their target lists stay private. Once published to
-- a store they are read only. Invalidation replaces an entry outright,
-- so a frontier for an older snapshot keeps its original values.
local function bridgeMaster(snapshot, data, tuning, sourceSet)
  data = Eligibility.ForFaction(data, snapshot and snapshot.player and snapshot.player.faction)
  if FG and FG.Terrain then data = FG.Terrain.Forecast(data) end
  if tuning == nil then return nil, "tuning is required" end
  if positionDefaulted(snapshot) then
    return nil, "snapshot player has no position"
  end
  local restrictionKey = restrictionKeyFor(sourceSet)
  local hit = snapshot ~= nil and bridgeCacheMatches(snapshot, data,
    tuning, restrictionKey) or nil
  if hit ~= nil then
    bridgeCacheStats.hits = bridgeCacheStats.hits + 1
    -- Only a hit can serve a superset. A miss already walked just
    -- the requested sources, with no additional projection.
    return hit.result, nil, sourceSet
  end
  bridgeCacheStats.misses = bridgeCacheStats.misses + 1
  local ctx = buildCtx(snapshot, data, tuning)
  local maxHops, discounts = effectiveBridgeParams(
    ctx.bridgeChains, ctx.manifest, ctx.tuning)
  -- Per-source reuse on immutable data: a stored source result is
  -- reused when the shared gate facts match and every fact in its
  -- watch sets is unchanged. Reused sources skip the gate and the
  -- hop walk entirely.
  local store = nil
  if isImmutableData(data) and snapshot ~= nil then
    for i = 1, #perSourceStores do
      if gateFactsMatch(perSourceStores[i], snapshot, data, tuning) then
        store = perSourceStores[i]
        break
      end
    end
    if store == nil then
      store = newGateStore(snapshot, data, tuning)
      table.insert(perSourceStores, 1, store)
      if #perSourceStores > 4 then table.remove(perSourceStores) end
    end
  end
  local reused = {}
  local raw = {}
  for _, qid in ipairs(ctx.sortedIds) do
    if sourceSet ~= nil and not sourceSet[qid] then
      -- Restricted call: sources outside the set are not walked,
      -- not reused, and not emitted. Their per source store
      -- entries are left untouched below.
    else
    local quest = ctx.quests[qid]
    local storedEntry = nil
    if store ~= nil and not ctx.completed[qid] then
      local candidate = store.sources[qid]
      -- The reuse branch re-runs the hard gate (fix pass 18,
      -- planner D-2): a stored entry was computed when the
      -- source passed, and serving it without the gate let a
      -- source that has since become ineligible (including by
      -- an availability gate) keep its old bridge entry until
      -- some watched fact changed.
      if candidate ~= nil and sourceFactsMatch(candidate, ctx)
          and hardGate(qid, quest, ctx, true) == nil then
        storedEntry = candidate
      end
    end
    if storedEntry ~= nil then
      reused[qid] = storedEntry.result
    elseif not ctx.completed[qid]
        and hardGate(qid, quest, ctx, true) == nil then
      local chain = nil
      if store ~= nil and data ~= nil and data.bridgeChains ~= nil then
        chain = chainIndexFor(data.bridgeChains, qid)
      end
      local contributions = nil
      if chain ~= nil then
        local reason
        contributions, reason = computeSourceContributions(
          ctx, qid, quest, chain)
        if contributions ~= nil then
          bridgeChainStats.fast = bridgeChainStats.fast + 1
        else
          bridgeChainStats.fallback = bridgeChainStats.fallback + 1
        end
      end
      if contributions == nil then
        contributions = computeSourceContributions(
          ctx, qid, quest, nil)
      end
      raw[qid] = contributions
    end
    end
  end
  -- Drop per-source entries for sources this pass did not produce:
  -- their gate or completion facts changed, so the stored result
  -- no longer describes them. A restricted pass did not produce
  -- the sources outside its set because it never looked at them,
  -- not because their facts changed, so it must not drop them:
  -- dropping them would evict the warm per source entries the
  -- next unrestricted or differently restricted call reuses.
  if store ~= nil and sourceSet == nil then
    for qid in pairs(store.sources) do
      if reused[qid] == nil and raw[qid] == nil then
        store.sources[qid] = nil
      end
    end
  end
  local out = {}
  for _, qid in ipairs(sortedKeys(raw)) do
    local contributions = raw[qid]
    local value = 0
    local time = 0
    local targets = {}
    for _, targetId in ipairs(sortedKeys(contributions)) do
      local entry = contributions[targetId]
      value = value + entry[1]
      time = time + entry[2]
      targets[#targets + 1] = {
        questId = targetId,
        xp = entry[1],
        time = entry[2],
        hop = entry[3],
      }
    end
    table.sort(targets, function(a, b) return a.questId < b.questId end)
    -- Shape parity (routing-core F7): every computed source emits
    -- an entry, including a zero-value entry with no targets, on
    -- immutable and mutable data alike. A missing entry and a zero
    -- entry are different statements to the replay harness.
    out[qid] = { value = value, time = time, targets = targets }
    if store ~= nil then
      local watchCompleted, watchLogSkip =
        sourceWatchSets(ctx, qid, maxHops)
      store.sources[qid] = {
        result = out[qid],
        watchCompleted = watchCompleted,
        watchLogSkip = watchLogSkip,
      }
    end
  end
  for qid, entry in pairs(reused) do
    out[qid] = entry
  end
  storeBridgeCache(snapshot, data, tuning, out, restrictionKey)
  return out
end

function Eligibility.BridgeValues(snapshot, data, tuning, sourceSet, projectSources)
  local master, err, selection = bridgeMaster(snapshot, data, tuning, sourceSet)
  if not master then return nil, err end
  return copyBridgeValues(master, projectSources and selection or nil)
end

-- Admissible bridge bound for one source (Wave 3 lever 3, Part B).
-- bound(source) is the sum over the source's shipped closure
-- (bridgeChains.closures, the full downstream closure within the
-- compiler hop limit) of xpBound(quest), where xpBound(quest) is
-- (quest xp when xp is known, else 0) plus 25.
-- Proof that xpBound bounds one target's counted contribution:
-- a counted target contributes decayXp(xp, questLevel, charLevel)
-- times a hop discount. decayXp clamps its multiplier at 10, so
-- the pre rounding value is base xp times mult over 10 with mult
-- at most 10, hence at most base xp: decay never exceeds base xp.
-- The rounding buckets in decayXp (mirroring the compiler's
-- XP_DECAY_TABLE) round up by at most the bucket offset: 2 for
-- the step 5 bucket, 5 for step 10, 12 for step 25, and 25 for
-- step 50, so the maximum rounding uplift over every bucket is
-- 25 and decayXp(xp) is at most xp plus 25 for a known xp, and a
-- target with unknown xp contributes 0, at most 0 plus 25. The
-- hop discounts in the shipped tuning are at most 0.6, at most 1
-- in any case the caller accepts, so one target contributes at
-- most xpBound(target). A source's counted targets are always a
-- subset of its closure, so the source's bridge value (the sum of
-- its counted target contributions) is at most bound(source).
-- Returns nil when bridgeChains or closures are absent (bounds
-- unavailable), and 0 for a source with no shipped closure entry
-- (an empty closure: no downstream, no countable targets).
-- Bounds are memoized per bridgeChains table in a weak keyed
-- cache, validated against the quests table they were built
-- from, mirroring the Wave 2 chain index.
local bridgeBoundCache = setmetatable({}, { __mode = "k" })
function Eligibility.BridgeSourceBound(data, sourceId)
  if data == nil or data.bridgeChains == nil
      or data.bridgeChains.closures == nil then
    return nil
  end
  local chains = data.bridgeChains
  local quests = data.quests or data
  local perTable = bridgeBoundCache[chains]
  if perTable == nil or perTable.quests ~= quests then
    perTable = { quests = quests, bounds = {} }
    bridgeBoundCache[chains] = perTable
  end
  local cached = perTable.bounds[sourceId]
  if cached ~= nil then return cached end
  local closure = chains.closures[sourceId]
  local bound = 0
  if closure ~= nil then
    for i = 1, #closure do
      local quest = quests[closure[i]]
      local xp = 0
      if quest ~= nil and quest.xp ~= nil
          and quest.xp_known ~= false then
        xp = quest.xp
      end
      bound = bound + xp + 25
    end
  end
  perTable.bounds[sourceId] = bound
  return bound
end

-- Forecast a reward source under the same gates it will face after
-- pickup. Returns availability plus whether the item is already in
-- hand: a completed predecessor has already granted its reward, so
-- the objective resolves with no route to price. A completed child
-- proves nothing for a parent that never ran it.
function Eligibility.RewardAcquisitionAvailable(snapshot, data, tuning,
    parentId, sourceId, relation)
  local ctx = buildCtx(snapshot, data, tuning)
  if ctx.failedSet[parentId] then return false, false end
  if ctx.completed[sourceId] then
    if relation == "predecessor" then return true, true end
    return false, false
  end
  if relation == "child" then
    ctx.logSet[parentId] = true
    ctx.childNeeded = { [sourceId] = true }
  end
  local available = hardGate(sourceId, ctx.quests[sourceId], ctx, false) == nil
    and ctx.unresolvedGates[sourceId] == nil
  return available, false
end

-- A possible next pickup must pass the actual gates at this level.
-- Bridge targets alone may be for a later level. The caller checks
-- the source and XP boundary. Remove it from the projected log before
-- deriving item requirements. Overlay just one completed ID, as in
-- computeSourceContributions, without copying the entire history.
function Eligibility.CanPickUpAfter(snapshot, data, tuning, sourceId, nextId)
  local projected = {}
  for k, v in pairs(snapshot) do projected[k] = v end
  local log = {}
  for _, entry in ipairs(snapshot.questLog or {}) do
    if entry.questId ~= sourceId then log[#log + 1] = entry end
  end
  projected.questLog = log
  local ctx = buildCtx(projected, data, tuning)
  local q = ctx.quests[nextId]
  if not q or not ctx.quests[sourceId] or ctx.completed[sourceId] or ctx.logSet[nextId]
      or ctx.completed[nextId] or sourceId == nextId then return false end
  ctx.completed = setmetatable({[sourceId] = true}, {__index = ctx.completed})
  return not hardGate(nextId, q, ctx, true) and not ctx.unresolvedGates[nextId]
    and not isTrivial(q, ctx)
end

-- Test only candidates for the near-level advice. The first level
-- failure in the live frontier can conceal unmet prerequisites, a
-- disabled dungeon or another gate. Avoid scoring a second frontier.
function Eligibility.NextLevelPickupCheck(snapshot, data, tuning)
  return Eligibility.ForecastPickupCheck(snapshot,data,tuning,snapshot.player.level+1)
end

-- A trip forecast may depend on the reward at the end of today's
-- first job. Project just that completion and the requested level.
-- Never publish projected work or mutate the real completion set.
function Eligibility.ForecastPickupCheck(snapshot,data,tuning,level,source)
  local projected, player = {}, {}
  for k, v in pairs(snapshot) do projected[k] = v end
  for k, v in pairs(snapshot.player) do player[k] = v end
  -- The next XP bar is unknown. The low-level fallback can be
  -- smaller than the real cap. Count only rewards above its ceiling.
  player.level, player.xp, player.xpMax = level, 0, nil
  projected.player = player
  local ctx = buildCtx(projected, data, tuning)
  if source then ctx.completed=setmetatable({[source]=true},{__index=ctx.completed}) end
  return function(id)
    local q = ctx.quests[id]
    return q and q.xp_known ~= false and (q.xp or 0) > (tuning.trivialXpCap or 100)
      and not ctx.completed[id] and not ctx.logSet[id]
      and not hardGate(id, q, ctx, true) and not ctx.unresolvedGates[id]
      and not isTrivial(q, ctx)
  end
end

-- One set of pickup gates for the panel, without scoring or dungeon policy.
function Eligibility.PickupReadiness(snapshot, data, tuning, checkPolicy)
  if not snapshot or not snapshot.player or not snapshot.player.level then return end
  local ctx = buildCtx(snapshot, data, tuning)
  return function(qid)
    local quest = ctx.quests[qid]
    if not quest then return "blocked", "Quest data unavailable" end
    if ctx.failedSet[qid] then return "blocked", "Quest failed" end
    if ctx.logSet[qid] then return "progress" end
    -- Completed (corrective pass 2, DR1-04): a pickup
    -- readiness verdict describes a quest the player could
    -- still pick up, and a completed quest is not one. The
    -- sole production caller (DungeonPanel) filters completed
    -- quests before calling, so this branch is unreachable
    -- there today; the function's own contract now states it
    -- for the next caller.
    if ctx.completed[qid] then
      return "blocked", "Quest already completed"
    end
    -- A suggested pickup must also survive planner policy after opt-in.
    local reason = hardGate(qid, quest, ctx, checkPolicy, not checkPolicy)
    if reason then return "blocked", reason end
    if ctx.unresolvedGates[qid] then return "unconfirmed", "Check availability at the quest giver" end
    if quest.giver_kind == "item" then return "unconfirmed", "Starts from an item" end
    return "ready"
  end
end

-- Frontier reuse (Pass D phase 2, step D2.6): Planner.Plan
-- canonicalizes a duo snapshot and used to rebuild the
-- frontier from the canonical snapshot unconditionally,
-- even when the canonical snapshot is equivalent to the
-- original on every input BuildFrontier reads and the
-- rebuild recomputes the frontier the caller already built.
-- The predicate below is that equivalence: an explicit
-- field-by-field comparison over exactly the governing
-- inputs, audited from the code (the enumeration is
-- recorded in docs/fix-gemini-pass-d26.md). It reuses the
-- cache fingerprint's own comparison helpers where the
-- computation's read semantics match them (sets compared as
-- sets, maps by value, the quest log through its digested
-- status, the leader modes through their resolved map) and
-- is stricter than the fingerprint where strictness is
-- cheap: the hearthstone location compares exactly, not
-- bucketed, and the version strings compare even though
-- they key caches only. Two deliberate exclusions, both
-- proven non-governing in the audit: the player's within-
-- zone position (no leg in this file prices from it; the
-- position-default refusal is compared through its outcome)
-- and the pin ORDER (the closure reads pins as a set; order
-- governs Planner's step sequencing, not the frontier).
-- The predicate fails closed: any doubt returns false and
-- the caller rebuilds exactly as before.
local frontierReuseEnabled = true
local frontierReuseStats = { considered = 0, reused = 0,
  rebuilt = 0 }

function Eligibility.SetFrontierReuseEnabled(enabled)
  frontierReuseEnabled = enabled == true
end

function Eligibility.FrontierReuseEnabled()
  return frontierReuseEnabled
end

-- Decision counters for the regression suite and profiling,
-- mirroring BridgeCacheStats: a fresh table per call.
function Eligibility.FrontierReuseStats()
  return { considered = frontierReuseStats.considered,
    reused = frontierReuseStats.reused,
    rebuilt = frontierReuseStats.rebuilt }
end

-- Test isolation only: resets the decision counters.
function Eligibility.ClearFrontierReuseStats()
  frontierReuseStats = { considered = 0, reused = 0,
    rebuilt = 0 }
end

local function frontierInputsEquivalent(a, b, data)
  if a == b then return true end
  if a == nil or b == nil then return false end
  if a.dataVersion ~= b.dataVersion
      or a.tuningVersion ~= b.tuningVersion then
    return false
  end
  local pa = a.player or {}
  local pb = b.player or {}
  if pa.level ~= pb.level or pa.class ~= pb.class
      or pa.faction ~= pb.faction or pa.race ~= pb.race
      or pa.xpMax ~= pb.xpMax or pa.zoneId ~= pb.zoneId then
    return false
  end
  if a.faction ~= b.faction then return false end
  if positionDefaulted(a) ~= positionDefaulted(b) then
    return false
  end
  if a.completedQuests ~= b.completedQuests
      and not cacheSetsEqual(a.completedQuests,
        b.completedQuests) then
    return false
  end
  if a.questLog ~= b.questLog
      and not cacheTablesEqual(logStatusById(a.questLog, data),
        logStatusById(b.questLog, data)) then
    return false
  end
  if a.hearthAvailable ~= b.hearthAvailable then
    return false
  end
  if a.hearthCooldownSeconds ~= b.hearthCooldownSeconds then
    return false
  end
  local ha = a.hearthstoneLocation
  local hb = b.hearthstoneLocation
  if (ha == nil) ~= (hb == nil) then return false end
  if ha ~= nil and (ha.zoneId ~= hb.zoneId or ha.x ~= hb.x
      or ha.y ~= hb.y) then
    return false
  end
  if a.flightPaths ~= b.flightPaths
      and not cacheSetsEqual(a.flightPaths,
        b.flightPaths) then
    return false
  end
  if a.dungeonModes ~= b.dungeonModes
      and not cacheTablesEqual(a.dungeonModes,
        b.dungeonModes) then
    return false
  end
  local jointA = resolveJointModes(a)
  local jointB = resolveJointModes(b)
  if jointA ~= jointB
      and not cacheTablesEqual(jointA, jointB) then
    return false
  end
  if a.runIntent ~= b.runIntent
      and not cacheTablesEqual(a.runIntent, b.runIntent) then
    return false
  end
  if a.skippedStops ~= b.skippedStops
      and not cacheSetsEqual(a.skippedStops,
        b.skippedStops) then
    return false
  end
  if not cacheSetsEqual(pinIdSet(a.pinnedStops),
      pinIdSet(b.pinnedStops)) then
    return false
  end
  if a.professions ~= b.professions
      and not cacheTablesEqual(a.professions,
        b.professions) then
    return false
  end
  if (a.professionsComplete == true)
      ~= (b.professionsComplete == true) then
    return false
  end
  if a.reputations ~= b.reputations
      and not cacheTablesEqual(a.reputations,
        b.reputations) then
    return false
  end
  if a.knownSpells ~= b.knownSpells
      and not cacheSetsEqual(a.knownSpells,
        b.knownSpells) then
    return false
  end
  if (a.knownSpellsComplete == true)
      ~= (b.knownSpellsComplete == true) then
    return false
  end
  if (a.completedHistoryPartial == true)
      ~= (b.completedHistoryPartial == true) then
    return false
  end
  if (a.partner ~= nil) ~= (b.partner ~= nil) then
    return false
  end
  if not partnerFactsMatch(partnerFacts(a), b) then
    return false
  end
  return true
end

-- The counted entry point Planner consults: every call is
-- one considered canonical rebuild, recorded as reused or
-- rebuilt by the outcome.
function Eligibility.FrontierInputsEquivalent(a, b, data)
  frontierReuseStats.considered =
    frontierReuseStats.considered + 1
  local ok = frontierInputsEquivalent(a, b, data)
  if ok then
    frontierReuseStats.reused = frontierReuseStats.reused + 1
  else
    frontierReuseStats.rebuilt =
      frontierReuseStats.rebuilt + 1
  end
  return ok
end

local function copyFrontier(frontier)
  return {
    eligible = copyList(frontier.eligible),
    bridges = copyList(frontier.bridges),
    blocked = copyBlockedList(frontier.blocked),
    dungeonGated = copyList(frontier.dungeonGated),
    unresolved = copyUnresolvedList(frontier.unresolved),
    cleanupValued = copyList(frontier.cleanupValued),
    bridgeValues = copyBridgeValues(frontier.bridgeValues),
  }
end

function Eligibility.BuildFrontier(snapshot, data, tuning)
  data = Eligibility.ForFaction(data, snapshot and snapshot.player and snapshot.player.faction)
  if FG and FG.Terrain then data = FG.Terrain.Forecast(data) end
  if snapshot == nil or data == nil then
    return nil, "snapshot and data are required"
  end
  if tuning == nil then return nil, "tuning is required" end
  if snapshot.player == nil then
    return nil, "snapshot has no player"
  end
  if snapshot.player.level == nil then
    return nil, "snapshot player has no level"
  end
  if positionDefaulted(snapshot) then
    return nil, "snapshot player has no position"
  end
  local modeErr = validateModes(snapshot.dungeonModes)
  if modeErr ~= nil then return nil, modeErr end
  local immutable = isImmutableData(data)
  if immutable then
    for i = 1, #liveFrontierRing do
      if bridgeCacheEntryMatches(liveFrontierRing[i], snapshot, data, tuning) then
        return copyFrontier(liveFrontierRing[i].result)
      end
    end
  end
  local ctx = buildCtx(snapshot, data, tuning)
  local bridgeValues = bridgeMaster(snapshot, data, tuning)
  -- ctx.childNeeded comes from buildCtx (corrective pass 2,
  -- DR1-02): the same set BridgeValues just read, computed
  -- once from the snapshot's log.
  local frontier = {
    eligible = {},
    bridges = {},
    blocked = {},
    dungeonGated = {},
    unresolved = {},
    cleanupValued = {},
  }
  for _, qid in ipairs(ctx.sortedIds) do
    local quest = ctx.quests[qid]
    if not ctx.completed[qid] then
      local reason = hardGate(qid, quest, ctx, false)
      if reason ~= nil then
        if isDungeonReason(reason) then
          frontier.dungeonGated[#frontier.dungeonGated + 1] = qid
        else
          frontier.blocked[#frontier.blocked + 1] = {
            questId = qid,
            reason = reason,
          }
        end
      else
        local value = bridgeValues[qid]
        local bridgeValue = 0
        if value ~= nil then bridgeValue = value.value end
        local downstream = questField(quest, ctx.prereqs, qid,
          "downstream_ids")
        local isLeaf = downstream == nil or #downstream == 0
        local trivial = isTrivial(quest, ctx)
        -- Ready turn-in exemption (corrective pass 2, F4,
        -- DR-R1-07, the owner's ruling of Nov 29, 2026): a
        -- ready in-log turn-in is never excluded on
        -- triviality grounds. Travel and opportunity cost may
        -- decide WHEN the turn-in happens, never WHETHER it
        -- is offered. The exemption is the game's own verdict
        -- (the log entry's readyToTurnIn), the same evidence
        -- the level window's log exemption rests on; an
        -- unfinished trivial quest in the log, and a trivial
        -- quest not in the log, stay blocked below.
        local readyTurnIn = false
        if ctx.logSet[qid] then
          for _, entry in ipairs(snapshot.questLog or {}) do
            if entry.questId == qid
                and entry.readyToTurnIn == true then
              readyTurnIn = true
              break
            end
          end
        end
        -- Cleanup valuation (corrective pass 9, family V4;
        -- DR2-04): a trivial leaf HELD in the log across a
        -- full level band has rotted, and blocking it
        -- outright leaves it no completion path at all: the
        -- only disposition was the cleanup list, however
        -- cheap finishing it on a passing route would be.
        -- Past the band the block becomes a valuation: the
        -- quest stays eligible and is named in
        -- frontier.cleanupValued, and Planner prices the
        -- completion option against the routes actually
        -- being run (the scan's detour bound and the priced
        -- cleanup candidate are Planner's half of this
        -- correction). The arm is deliberately narrow: the
        -- quest must be in the log (a trivial leaf nobody
        -- holds stays blocked; pickup is not authorized),
        -- must be a real leaf (joint prerequisites keep
        -- their own block and reason, fix pass 8 F3), and
        -- the level gap alone must reach the band, the
        -- same span that makes a quest trivial by level.
        -- A quest trivial only through the XP cap below
        -- the band keeps the existing block and cleanup
        -- surfacing unchanged.
        local rotBand = ctx.tuning.cleanupRotLevelBand or 7
        local levelGap = ctx.player.level
          - (quest.level or quest.quest_level or 1)
        local cleanupValued = trivial and not readyTurnIn
          and not ctx.childNeeded[qid] and isLeaf
          and ctx.logSet[qid] and levelGap >= rotBand
        if cleanupValued then
          frontier.eligible[#frontier.eligible + 1] = qid
          frontier.cleanupValued[#frontier.cleanupValued + 1] =
            qid
          local unresolvedGates = ctx.unresolvedGates[qid]
          if unresolvedGates ~= nil then
            frontier.unresolved[#frontier.unresolved + 1] = {
              questId = qid,
              gates = copyList(unresolvedGates),
              note = "Pickup needs confirmation ("
                .. table.concat(unresolvedGates, ", ") .. ")",
            }
          end
        elseif trivial and not readyTurnIn
            and not ctx.childNeeded[qid]
            and (isLeaf or bridgeValue <= 0) then
          -- Fix pass 8 (routing-core F3): the leaf reason is only
          -- true for a real leaf. A non-leaf quest blocked here has
          -- downstream and earns no bridge credit for it (for
          -- example a joint prerequisite whose sibling group is
          -- unsatisfied); name that instead. Planner keys cleanup
          -- candidacy on the leaf reason, so the distinct reason
          -- also keeps joint prerequisites out of the abandon list.
          -- Frontier membership is unchanged either way.
          local reason = "low XP leaf, no downstream unlock"
          if not isLeaf then
            reason = "low XP joint prerequisite, no bridge credit"
          end
          frontier.blocked[#frontier.blocked + 1] = {
            questId = qid,
            reason = reason,
          }
        else
          frontier.eligible[#frontier.eligible + 1] = qid
          -- Unresolved availability (fix pass 9, F02): the quest
          -- stays eligible and routable, but its frontier entry is
          -- marked so the pickup is never presented as confirmed:
          -- the note names the gates that could not be resolved.
          local unresolvedGates = ctx.unresolvedGates[qid]
          if unresolvedGates ~= nil then
            frontier.unresolved[#frontier.unresolved + 1] = {
              questId = qid,
              gates = copyList(unresolvedGates),
              note = "Pickup needs confirmation ("
                .. table.concat(unresolvedGates, ", ") .. ")",
            }
          end
          if trivial and bridgeValue > 0 then
            frontier.bridges[#frontier.bridges + 1] = qid
          end
        end
      end
    end
  end
  if immutable then
    frontier.bridgeValues = bridgeValues
    local fEntry = buildCacheEntry(snapshot, data, tuning, frontier)
    table.insert(liveFrontierRing, 1, fEntry)
    if #liveFrontierRing > RING_SIZE then
      table.remove(liveFrontierRing)
    end
    return copyFrontier(frontier)
  end
  -- Mutable data has no frontier cache. These lists already belong
  -- to this call. Only the bridge cache survives it.
  frontier.bridgeValues = copyBridgeValues(bridgeValues)
  return frontier
end

if type(FG) == "table" then
  FG.Eligibility = Eligibility
end

return Eligibility
