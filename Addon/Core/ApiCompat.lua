-- ApiCompat: the single WoW Forever (Interface 16001) API adapter boundary.
-- Contract: docs/adapter-contract.md.
-- All WoW API globals, frame events, secure button helpers, and secret-value
-- guards live exclusively here. Pure Core modules never call WoW APIs.

local ADDON_NAME, FG = ...
local ApiCompat = {}

local ADDON_PREFIX = "FGUIDE"

local partyState = nil
local prefixRegistered = false
local areaToUiMap = nil
local uiMapToArea = nil
local subzoneToParent = nil
local pendingSecureCallbacks = {}
local ensurePrefix

local function safeSecret(val)
  if type(issecretvalue) == "function" and issecretvalue(val) then
    return nil
  end
  return val
end

-- Public handle on the one safeSecret implementation (fix pass
-- 44, deep review 6 item 5): UI modules that read unit values
-- directly (WorldTooltips, Arrow, Compass) route the raw return
-- through here, so a secret value becomes nil before any string
-- operation, comparison, or arithmetic touches it, under the
-- same discipline every ApiCompat reader already uses.
function ApiCompat.SafeSecretValue(val)
  return safeSecret(val)
end

-- Rank text to a numeric rank (fix pass 19, item 6): "Rank 8"
-- parses through the Rank pattern; a bare digit string parses
-- the same way the GetPetState rank read always has. Anything
-- else yields nil.
local function rankFromText(text)
  if type(text) ~= "string" then return nil end
  return tonumber(string.match(text, "Rank (%d+)"))
    or tonumber(string.match(text, "%d+"))
end

-- Spell subtext rank fallback (fix pass 19, item 6): the
-- documented subtext readers are C_Spell.GetSpellSubtext(id)
-- where that surface exists, else the legacy global
-- GetSpellSubtext(id); both return the subtext string (for
-- example "Rank 8") or nil. Every call is pcall-guarded, and a
-- subtext carrying no rank yields nil, never a guess.
local function rankFromSubtext(id)
  if type(C_Spell) == "table"
      and type(C_Spell.GetSpellSubtext) == "function" then
    local ok, sub = pcall(C_Spell.GetSpellSubtext, id)
    if ok then
      local rank = rankFromText(safeSecret(sub))
      if rank ~= nil then return rank end
    end
  end
  if type(GetSpellSubtext) == "function" then
    local ok, sub = pcall(GetSpellSubtext, id)
    if ok then
      local rank = rankFromText(safeSecret(sub))
      if rank ~= nil then return rank end
    end
  end
  return nil
end

local function ensureZoneIndices()
  if areaToUiMap ~= nil then return end
  areaToUiMap = {}
  uiMapToArea = {}
  subzoneToParent = {}
  local zones = type(FG) == "table" and FG.Data and FG.Data.zones
  if zones == nil then return end
  if zones.subzone_to_parent ~= nil then
    for subId, parentId in pairs(zones.subzone_to_parent) do
      subzoneToParent[tonumber(subId) or subId] = tonumber(parentId) or parentId
    end
  end
  if zones.uimap_to_area ~= nil then
    for mapId, areaId in pairs(zones.uimap_to_area) do
      uiMapToArea[tonumber(mapId) or mapId] = tonumber(areaId) or areaId
    end
  end
  if zones.zone_to_uimap ~= nil then
    local sortedAreas = {}
    for areaId in pairs(zones.zone_to_uimap) do
      local a = tonumber(areaId) or areaId
      sortedAreas[#sortedAreas + 1] = a
    end
    table.sort(sortedAreas, function(a, b) return tonumber(a) < tonumber(b) end)
    for _, a in ipairs(sortedAreas) do
      local m = tonumber(zones.zone_to_uimap[a]) or zones.zone_to_uimap[a]
      areaToUiMap[a] = m
      if uiMapToArea[m] == nil then
        uiMapToArea[m] = subzoneToParent[a] or a
      end
    end
  end
end

-- Zone identity (fix pass 30, deep review 4 lens 5 L5-05): an
-- unmapped id resolves to nil, never to the input id. The old
-- identity fallback passed a uiMap id off as an area zone id (and
-- the reverse), unflagged, so on any map the shipped tables do not
-- cover the snapshot player zone became a map id wearing a zone
-- id's clothes and routing ran from a wrong zone with no
-- defaultsApplied trace. Nil is the honest unknown: State.Build
-- records the position default for it, and the display consumers
-- (waypoints, world distance, map pins) already fail closed on a
-- nil map id.
function ApiCompat.AreaToUiMap(zoneId)
  ensureZoneIndices()
  return areaToUiMap[zoneId]
end

function ApiCompat.UiMapToArea(uiMapID)
  ensureZoneIndices()
  local area = uiMapToArea[uiMapID]
  if area ~= nil then
    return subzoneToParent[area] or area
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- 8 Contract Methods (docs/adapter-contract.md)
-- ---------------------------------------------------------------------------

-- Partial-history bookkeeping (plan 1.4, adapter contract): the
-- bulk C_QuestLog source is treated as complete. The legacy
-- GetQuestsCompleted fallback is marked partial, because on this
-- client its coverage of quests completed before installation is
-- unverified (Phase 0 probe still open): a quest outside a partial
-- set is unknown, never fabricated as not completed.
-- Trust contract (yoyo trust boundary, deep review 2026-11-28
-- R8): the read also carries a status and a generation.
-- Status is "trusted" for a successful source read, "degraded"
-- when the source contradicted itself and the last-known-good
-- set is served instead, and "unavailable" when no source
-- answered. Generation names the latest TRUSTED observation:
-- it increments only when a read finishes trusted (Rowan's
-- hard rule: a failed or degraded read never advances the
-- source-observation generation), so two recomputes consuming
-- the same observation can be told apart from two distinct
-- observations, and a bad read can never mint an identity.
local completedMeta = { source = nil, partial = false,
  status = "unavailable" }
local completedGeneration = 0
local function setCompletedMeta(m)
  if m.status == "trusted" then
    completedGeneration = completedGeneration + 1
  end
  completedMeta = m
end
local lastCompletedSet = nil
-- Completed history lives in two separate stores (round 4,
-- X3 and D2, replacing the single baseline of rounds 1 to
-- 3). The complete baseline is the last accepted COMPLETE
-- (bulk) read's set: it alone governs bulk-source shrink
-- detection (the round 2 rule), and an accepted complete
-- read replaces it. The partial-positive overlay
-- accumulates the positive facts of trusted PARTIAL
-- (legacy) reads: round 3 unioned a partial read with a
-- complete baseline for that read only and retained
-- nothing, so a later smaller partial read silently
-- dropped the additions. The served history is the union
-- of the two stores; a partial read can never replace
-- the complete baseline, an accepted complete read
-- absorbs the overlay entries it represents and leaves
-- the rest preserved, and the effective observation is
-- marked partial while unresolved overlay entries
-- remain. A degraded read serves the union as
-- last-known-good and erases neither store.
local completeBaseline = nil
local partialOverlay = {}
local function unionCompletedStores()
  local out = {}
  if completeBaseline ~= nil then
    for qid in pairs(completeBaseline) do out[qid] = true end
  end
  for qid in pairs(partialOverlay) do out[qid] = true end
  return out
end
local function completedHistoryContains(qid)
  if completeBaseline ~= nil and completeBaseline[qid] then
    return true
  end
  return partialOverlay[qid] == true
end
-- History lineage (round 3, C5): monotonic completion
-- history is scoped to one character. Both stores above
-- belong to the lineage named here (the player name, read
-- through UnitName where the client supplies it). A read
-- under a different lineage starts a fresh baseline: the
-- other character's history is neither a shrink of this
-- one nor a union candidate for it. A baseline accumulated
-- while no lineage could be read is unattributed, and the
-- first attributed read likewise starts fresh rather than
-- adopting history it cannot assign to this character.
local completedLineage = nil
local function currentCompletedLineage()
  if type(UnitName) ~= "function" then return nil end
  local ok, raw = pcall(UnitName, "player")
  if not ok then return nil end
  local name = safeSecret(raw)
  if type(name) == "string" and name ~= "" then return name end
  return nil
end

-- Session-local turn-in overlay (fix pass 47, follow-up
-- review section 3 caveat to fix pass 45 item 3): the bulk
-- completed read can lag the turn-in event itself, so a
-- dialog flush in the same tick as QUEST_TURNED_IN rebuilt
-- a snapshot whose completed set did not yet carry the
-- turned-in quest, and the unchanged stateVersion let
-- Init.Recompute take its no-change early return with the
-- stale horizon. Init notes each turn-in here as it fires,
-- and the read below unions the overlay into its result, so
-- the turn-in counts as completed from the event, not from
-- the client's next refresh.
-- Bound (corrective pass 2, F2, DR-R1-04): an entry's
-- lifetime keys to the evidence and its consumption, not to
-- zone or session-segment boundaries. An entry is dropped
-- as soon as a raw read carries the quest itself (the
-- client has caught up; the overlay has done its work, see
-- applyTurnInOverlay), when the completed lineage changes
-- (the reset in GetCompletedQuestIds), or at session end
-- (this store is module state). The login and zone clears
-- Init used to run at PLAYER_ENTERING_WORLD and
-- ZONE_CHANGED_NEW_AREA are gone: they discarded verified
-- turn-in evidence whenever the bulk read still lagged
-- across the boundary, and turn-ins cluster at hubs the
-- player then leaves, which is exactly that sequence.
-- ClearRecentlyTurnedIn remains exported for the fp47
-- suite's direct exercise of the store.
local recentlyTurnedIn = {}

function ApiCompat.NoteQuestTurnedIn(questId)
  local qid = safeSecret(questId)
  if type(qid) == "number" then
    recentlyTurnedIn[qid] = true
  end
end

function ApiCompat.ClearRecentlyTurnedIn()
  recentlyTurnedIn = {}
end

-- Verified quest removals this session (corrective pass 2,
-- F8, DR-R1-05's open limitation): Init notes each
-- QUEST_REMOVED event's quest id here. The event is
-- declared in the pinned catalog for the Forever build
-- (C_QuestLog, synchronous, payload questID) and is
-- positive client evidence of the same trust class as
-- QUEST_TURNED_IN: the quest-log read surface cannot
-- fabricate it, so a removal note accounts for a baseline
-- quest in the empty-read rule below exactly as a turn-in
-- note does, and a log emptied by abandoning its final
-- quest heals instead of staying degraded. A note is
-- consumed when a trusted read carries the quest again
-- (re-acceptance supersedes the removal; see the finish
-- path in GetQuestLogSnapshot) and never accounts for a
-- quest outside the baseline it is checked against.
-- Whether the live client fires the event on abandonment
-- is a playtest-register item; if it does not fire, this
-- store stays empty and the accepted cost stands as
-- before, no read is trusted on weaker evidence.
local recentlyRemoved = {}

function ApiCompat.NoteQuestRemoved(questId)
  local qid = safeSecret(questId)
  if type(qid) == "number" then
    recentlyRemoved[qid] = true
  end
end

local function applyTurnInOverlay(out)
  for qid in pairs(recentlyTurnedIn) do
    if out[qid] then recentlyTurnedIn[qid] = nil end
  end
  for qid in pairs(recentlyTurnedIn) do
    out[qid] = true
  end
  return out
end

function ApiCompat.GetCompletedQuestIds()
  -- Lineage scope (round 3, C5): a different character's
  -- history is a new lineage. Reset the baseline before
  -- any shrink or union judgement runs, so the judgements
  -- below only ever compare one character's reads against
  -- her own history.
  local lineage = currentCompletedLineage()
  if lineage ~= nil then
    if completedLineage ~= lineage
        and (completedLineage ~= nil
          or completeBaseline ~= nil
          or next(partialOverlay) ~= nil) then
      -- A lineage change resets both stores (round 4,
      -- D2): the other character's baseline is not this
      -- one's shrink reference, and her overlay entries
      -- are not this one's preserved facts.
      completeBaseline = nil
      partialOverlay = {}
      lastCompletedSet = nil
      recentlyTurnedIn = {}
    end
    completedLineage = lineage
  end
  local out = {}
  if type(C_QuestLog) == "table"
      and type(C_QuestLog.GetAllCompletedQuestIDs) == "function" then
    local ok, list = pcall(C_QuestLog.GetAllCompletedQuestIDs)
    if ok and type(list) == "table" then
      -- Degraded shapes (yoyo trust boundary, R8): an entry
      -- whose ID cannot be read, or an empty result against a
      -- non-empty trusted history in the same session, means
      -- the bulk read contradicted itself. The honest answer
      -- is the last-known-good set, marked degraded and
      -- partial: a torn read must never be stamped
      -- partial = false over a lifetime of completions, and
      -- with no trusted baseline the read is unavailable
      -- rather than an invented empty history.
      local unreadable = false
      for i = 1, #list do
        local raw = list[i]
        local qid = safeSecret(raw)
        if raw ~= nil and type(qid) ~= "number" then
          unreadable = true
        end
        if type(qid) == "number" then out[qid] = true end
      end
      local emptyResult = next(out) == nil
      local historyExists = next(partialOverlay) ~= nil
        or (completeBaseline ~= nil
          and next(completeBaseline) ~= nil)
      -- Any shrink against the complete baseline is the
      -- same contradiction in a quieter shape (round 2,
      -- V3): a non-empty subset ({11,22,33} read back as
      -- {11,33}) would otherwise be stamped trusted and
      -- completion 22 would be lost permanently. The
      -- shrink check runs against the complete baseline
      -- only (round 4, D2): overlay entries are partial
      -- facts the bulk source has not spoken to, so their
      -- absence from a bulk read is not a shrink, and an
      -- empty bulk result contradicts the established
      -- history of either store.
      local shrunk = false
      if completeBaseline ~= nil then
        for qid in pairs(completeBaseline) do
          if not out[qid] then shrunk = true break end
        end
      end
      if unreadable or shrunk or (emptyResult and historyExists) then
        if completeBaseline ~= nil
            or next(partialOverlay) ~= nil then
          setCompletedMeta({ source = "c_questlog_bulk",
            partial = true, status = "degraded" })
          lastCompletedSet =
            applyTurnInOverlay(unionCompletedStores())
          return lastCompletedSet, nil
        end
        setCompletedMeta({ source = nil, partial = false,
          status = "degraded" })
        return nil, "completed_quests_degraded"
      end
      -- Accepted complete read (round 4, D2): it replaces
      -- the complete baseline; overlay entries the result
      -- represents are absorbed into it, and the rest stay
      -- preserved in the overlay. The served history is
      -- the union, and the observation stays marked
      -- partial while unresolved overlay entries remain.
      local baseline = {}
      for qid in pairs(out) do baseline[qid] = true end
      completeBaseline = baseline
      for qid in pairs(partialOverlay) do
        if baseline[qid] then partialOverlay[qid] = nil end
      end
      setCompletedMeta({ source = "c_questlog_bulk",
        partial = next(partialOverlay) ~= nil,
        status = "trusted" })
      lastCompletedSet =
        applyTurnInOverlay(unionCompletedStores())
      return lastCompletedSet, nil
    end
  end
  if type(GetQuestsCompleted) == "function" then
    local ok, map = pcall(GetQuestsCompleted)
    if ok and type(map) == "table" then
      for qid, done in pairs(map) do
        if done then out[tonumber(qid) or qid] = true end
      end
      setCompletedMeta({ source = "legacy_getquestscompleted",
        partial = true, status = "trusted" })
      -- Partial reads accumulate into the overlay (round
      -- 4, D2, subsuming the round 2 union serve and the
      -- round 3 partial-over-partial rule): the read's
      -- positive facts join the overlay and are retained
      -- across later partial reads, the complete baseline
      -- is never touched by a partial source, and the
      -- served history is the union of the two stores.
      -- Positive completion facts are monotonic within
      -- the lineage (round 3, W5 and C5): no partial read
      -- can erase what another established.
      for qid in pairs(out) do partialOverlay[qid] = true end
      lastCompletedSet =
        applyTurnInOverlay(unionCompletedStores())
      return lastCompletedSet, nil
    end
  end
  setCompletedMeta({ source = nil, partial = false,
    status = "unavailable" })
  return nil, "completed_quests_unavailable"
end

--- Metadata for the most recent completed-quest read: which
--- source produced it, whether that source is partial, its
--- trust status, and its generation. The generation is the
--- observation identity and names the latest TRUSTED
--- observation of this source: two reads at the same
--- generation are one observation, not two, and a degraded
--- or unavailable read leaves it unchanged.
function ApiCompat.GetCompletedHistoryMeta()
  return {
    source = completedMeta.source,
    partial = completedMeta.partial == true,
    status = completedMeta.status,
    generation = completedGeneration,
  }
end

--- Tri-state completion read under the partial-history rule:
--- true when the quest is in the recorded set, false when it is
--- outside a complete set, nil (unknown) when it is outside a
--- partial set or no read has succeeded yet.
function ApiCompat.IsQuestCompleted(questId)
  if questId == nil or lastCompletedSet == nil then return nil end
  if lastCompletedSet[questId] then return true end
  if completedMeta.partial then return nil end
  return false
end

local function getQuestLogSnapshotLegacy()
  -- Legacy quest log fallback (pre-C_QuestLog globals), behind the
  -- same snapshot shape as the modern path: questId, title,
  -- objectives with have and need counts, readyToTurnIn.
  if type(GetNumQuestLogEntries) ~= "function"
      or type(GetQuestLogTitle) ~= "function" then
    return nil, "quest_log_unavailable"
  end
  local okCount, rawCount = pcall(GetNumQuestLogEntries)
  if not okCount then return nil, "quest_log_degraded" end
  local numEntries = rawCount or 0
  if type(numEntries) ~= "number" then
    return nil, "quest_log_degraded"
  end
  local entries = {}
  local seen = {}
  local degraded = false
  for i = 1, numEntries do
    -- The title read carries isHidden as its sixteenth return
    -- (yoyo trust boundary, R8: the legacy path used to discard
    -- it, so hidden quests were included here and excluded on
    -- the modern path; the two paths now agree).
    local okTitle, title, _, _, isHeader, _, isComplete, _,
      questID, _, _, _, _, _, _, _, isHidden =
      pcall(GetQuestLogTitle, i)
    if not okTitle then
      degraded = true
      break
    end
    -- Trust boundary (T1): header and hidden are judged through
    -- the same guarded access as every other flag. A flag that
    -- cannot be read (a secret value) makes the read degraded;
    -- inclusion never tests a raw flag the degraded check did
    -- not judge.
    if issecretvalue ~= nil and type(issecretvalue) == "function"
        and (issecretvalue(isHeader) or issecretvalue(isHidden)) then
      degraded = true
      break
    end
    local headerGuarded = safeSecret(isHeader)
    local hiddenGuarded = safeSecret(isHidden)
    local qid = safeSecret(questID)
    -- Degraded read (yoyo fix): a row that is readably not a
    -- header but yields no readable quest ID means the
    -- surface listed a quest it will not identify (a secret
    -- tainted or torn read). The read as a whole is not
    -- trustworthy; it fails below instead of silently
    -- dropping the quest from the snapshot.
    if headerGuarded ~= true
        and not (type(qid) == "number" and qid > 0) then
      degraded = true
    end
    if not degraded and headerGuarded ~= true
        and hiddenGuarded ~= true
        and type(qid) == "number" and qid > 0 then
      -- Duplicate rows are contradictory input (R8): the same
      -- quest listed twice means the surface disagrees with
      -- itself about the log's contents.
      if seen[qid] then
        degraded = true
        break
      end
      seen[qid] = true
      -- The completion verdict is guarded individually (R8):
      -- an unreadable isComplete cannot judge ready or failed.
      local completeGuarded = safeSecret(isComplete)
      if isComplete ~= nil and completeGuarded == nil then
        degraded = true
        break
      end
      local objectives = {}
      if type(GetNumQuestLeaderBoards) == "function"
          and type(GetQuestLogLeaderBoard) == "function" then
        local okNum, numObjectives =
          pcall(GetNumQuestLeaderBoards, i)
        if not okNum or type(numObjectives) ~= "number" then
          degraded = true
          break
        end
        for j = 1, numObjectives do
          local okBoard, text, _, finished =
            pcall(GetQuestLogLeaderBoard, j, i)
          if not okBoard then
            degraded = true
            break
          end
          -- A secret finished flag is an objective read that
          -- cannot be judged: degraded, never zeroed (R8).
          if finished ~= nil and safeSecret(finished) == nil then
            degraded = true
            break
          end
          -- Raw need (fix pass 18, capture F11): a leaderboard
          -- text with no count pair carries no need; the adapter
          -- returns it as nil and State owns the default, instead
          -- of pre-defaulting 1 here against State's 0.
          local have, need = 0, nil
          local cleanText = safeSecret(text)
          if type(cleanText) == "string" then
            local h, n = string.match(cleanText, ":%s*(%d+)%s*/%s*(%d+)")
            if h ~= nil and n ~= nil then
              have = tonumber(h) or 0
              need = tonumber(n)
            end
          end
          if finished and need ~= nil then have = need end
          objectives[#objectives + 1] = {
            text = cleanText or "",
            have = have,
            need = need,
            finished = finished == true,
          }
        end
        if degraded then break end
      end
      entries[#entries + 1] = {
        questId = qid,
        title = safeSecret(title) or ("Quest " .. tostring(qid)),
        objectives = objectives,
        readyToTurnIn = completeGuarded == true
          or completeGuarded == 1,
        -- Failed flag (fix pass 18, capture F1): the legacy
        -- title read encodes failure as isComplete == -1
        -- (1 is complete), so the boolean is derived from it.
        isFailed = completeGuarded == -1,
      }
    end
  end
  -- Entry count cross-check (R8): the count is re-read after
  -- the rows; a count that moved during the read means the
  -- surface contradicted itself about how many rows exist.
  if not degraded then
    local okAgain, rawAgain = pcall(GetNumQuestLogEntries)
    if not okAgain or (rawAgain or 0) ~= numEntries then
      degraded = true
    end
  end
  if degraded then return nil, "quest_log_degraded" end
  return entries, nil
end

local function getQuestLogSnapshotModern()
  -- Every call in this reader is guarded (yoyo trust
  -- boundary, R4): a call that raises marks the read degraded
  -- and the wrapper reports it as one. The legacy surface is
  -- a fallback for a genuinely absent modern surface only,
  -- never for a modern surface that exists but errors: an
  -- erroring modern read replaced by a plausible legacy
  -- answer (an empty log, on a client whose legacy globals
  -- answer trivially) would bypass the degraded contract
  -- entirely.
  local okCount, rawCount = pcall(C_QuestLog.GetNumQuestLogEntries)
  if not okCount then return nil, "quest_log_degraded" end
  local numEntries = safeSecret(rawCount)
  if type(numEntries) ~= "number" then
    return nil, "quest_log_degraded"
  end
  local entries = {}
  local seen = {}
  local degraded = false
  for i = 1, numEntries do
    local okInfo, info = pcall(C_QuestLog.GetInfo, i)
    if not okInfo then
      degraded = true
      break
    end
    -- Degraded read (yoyo fix): the surface reports
    -- numEntries rows; a row that comes back nil, or readably
    -- neither a header nor hidden yet with no readable quest
    -- ID, is the surface contradicting itself (the flipping
    -- session's probe capture recorded a whole session of
    -- quest log reads returning nothing readable, with no
    -- call failing). Such a read fails as a whole, so
    -- State.Build keeps the previous snapshot under its
    -- failure contract, instead of the snapshot silently
    -- losing quests the player still has.
    if info == nil then
      degraded = true
      break
    end
    -- Trust boundary (T1): inclusion judges the header and
    -- hidden flags through the same guarded accessors the
    -- degraded check uses. A flag that cannot be read (a
    -- secret value, or an absent field on a listed row) makes
    -- the read degraded: the row is never silently dropped
    -- by a raw flag the check did not judge.
    local isHeader = safeSecret(info.isHeader)
    local isHidden = safeSecret(info.isHidden)
    if isHeader == nil or isHidden == nil then
      degraded = true
      break
    end
    if isHeader ~= true and isHidden ~= true then
      local qid = safeSecret(info.questID)
      if not (type(qid) == "number" and qid > 0) then
        degraded = true
        break
      end
      -- Duplicate rows are contradictory input (R8).
      if seen[qid] then
        degraded = true
        break
      end
      seen[qid] = true
      local objectives = {}
      if type(C_QuestLog.GetQuestObjectives) == "function" then
        local ok, rawObjs = pcall(C_QuestLog.GetQuestObjectives, qid)
        -- Objective reads (R8): a failed or non-table result,
        -- or a count or finished flag that cannot be read,
        -- marks the read degraded. The quest's objectives are
        -- never silently zeroed into a plausible bare quest.
        if not ok or type(rawObjs) ~= "table" then
          degraded = true
          break
        end
        for j = 1, #rawObjs do
          local o = rawObjs[j]
          if type(o) ~= "table" then
            degraded = true
            break
          end
          local numFulfilled = safeSecret(o.numFulfilled)
          local numRequired = safeSecret(o.numRequired)
          local objFinished = safeSecret(o.finished)
          if (o.numFulfilled ~= nil and numFulfilled == nil)
              or (o.numRequired ~= nil and numRequired == nil)
              or (o.finished ~= nil and objFinished == nil) then
            degraded = true
            break
          end
          objectives[#objectives + 1] = {
            text = safeSecret(o.text) or "",
            have = tonumber(numFulfilled)
              or (objFinished and 1 or 0),
            -- Raw need (fix pass 18, capture F11): nil when
            -- numRequired does not read; State owns the
            -- default, the adapter does not pre-default 1.
            need = tonumber(numRequired),
            finished = objFinished == true,
          }
        end
        if degraded then break end
      end
      -- Completion verdicts are guarded individually (R8): a
      -- call that raises, or a verdict that cannot be read,
      -- is a degraded read, never a silent false.
      local ready = false
      if type(C_QuestLog.IsComplete) == "function" then
        local okComplete, rawComplete =
          pcall(C_QuestLog.IsComplete, qid)
        if not okComplete then
          degraded = true
          break
        end
        local completeGuarded = safeSecret(rawComplete)
        if rawComplete ~= nil and completeGuarded == nil then
          degraded = true
          break
        end
        ready = completeGuarded == true
      end
      -- Failed flag (fix pass 44, deep review 6 item 2): the
      -- declared QuestInfo structure carries no isComplete and
      -- no isFailed field (QuestLogDocumentation.lua:1546),
      -- so the fix pass 18 read of info.isFailed here could
      -- never be true on the modern path, and the info.
      -- isComplete fallback beside the IsComplete read was
      -- equally dead. The declared source is the
      -- C_QuestLog.IsFailed function, mirroring the IsComplete
      -- read above; where that function is absent the flag
      -- stays false, never a guess from an undeclared field.
      local failed = false
      if type(C_QuestLog.IsFailed) == "function" then
        local okFailed, rawFailed = pcall(C_QuestLog.IsFailed, qid)
        if not okFailed then
          degraded = true
          break
        end
        local failedGuarded = safeSecret(rawFailed)
        if rawFailed ~= nil and failedGuarded == nil then
          degraded = true
          break
        end
        failed = failedGuarded == true
      end
      entries[#entries + 1] = {
        questId = qid,
        title = safeSecret(info.title) or ("Quest " .. tostring(qid)),
        objectives = objectives,
        readyToTurnIn = ready,
        isFailed = failed,
      }
    end
  end
  -- Entry count cross-check (R8): the count is re-read after
  -- the rows, and one row past the reported count is probed.
  -- A count that moved, or a readable row beyond it, means
  -- the surface contradicted itself about how many rows
  -- exist, and rows the count hid are exactly the torn
  -- shrink shape.
  if not degraded then
    local okAgain, rawAgain =
      pcall(C_QuestLog.GetNumQuestLogEntries)
    if not okAgain or safeSecret(rawAgain) ~= numEntries then
      degraded = true
    end
  end
  if not degraded then
    local okProbe, probe = pcall(C_QuestLog.GetInfo, numEntries + 1)
    if okProbe and probe ~= nil then
      degraded = true
    end
  end
  if degraded then return nil, "quest_log_degraded" end
  return entries, nil
end

-- Trust metadata for the most recent quest log read: its
-- status ("trusted", "degraded", or "unavailable") and its
-- generation, the observation identity for this source.
local logReadMeta = { status = "unavailable", generation = 0 }
local logGeneration = 0

-- The quest set of the latest TRUSTED log observation
-- (round 2, V1): the baseline an empty read is judged
-- against. An empty log is a valid trusted observation for
-- a fresh character (no baseline, or an empty one); against
-- a populated baseline it is the flipping session's shape,
-- a surface reporting zero quests for an established
-- character, and it is degraded unless independent evidence
-- accounts for every baseline quest (see the finish path
-- in GetQuestLogSnapshot for the recovery rule).
local lastTrustedLogBaseline = nil

-- Independent accounting for a vanished baseline (round 2,
-- V1, Rowan Q1): every baseline quest is explained by a
-- trusted completed-history observation containing it, by
-- a verified turn-in transition recorded this session
-- (the overlay Init feeds from QUEST_TURNED_IN events,
-- which the completed read unions in once the client
-- catches up), or by a verified removal recorded this
-- session (the store Init feeds from QUEST_REMOVED
-- events, corrective pass 2, F8). Nothing else accounts:
-- in particular, repetition of the empty read itself is
-- not evidence.
local function emptyLogAccountedFor()
  if lastTrustedLogBaseline == nil then return true end
  for qid in pairs(lastTrustedLogBaseline) do
    -- The accounting source is the effective completed
    -- history (round 4, D2): the complete baseline or
    -- the partial-positive overlay, both trusted
    -- observations of the completed source.
    if not completedHistoryContains(qid)
        and not recentlyTurnedIn[qid]
        and not recentlyRemoved[qid] then
      return false
    end
  end
  return true
end

function ApiCompat.GetQuestLogReadMeta()
  return {
    status = logReadMeta.status,
    generation = logReadMeta.generation,
  }
end

function ApiCompat.GetQuestLogSnapshot()
  -- Partial C_QuestLog surface (fix pass 8, api-compat F3): the
  -- modern path needs GetInfo as well as GetNumQuestLogEntries.
  -- Probe both, so a surface missing either function falls back
  -- to the legacy quest log path. One exception: when GetInfo is
  -- absent but the log is empty, there is no per entry read to
  -- fail, so the modern path still answers with an empty
  -- snapshot. Trust boundary (R4): the legacy fallback is for a
  -- genuinely absent modern surface only. A modern read that
  -- raises or contradicts itself reports degraded; it is never
  -- rerouted to a legacy answer that would look plausible.
  local function finish(entries, err, status)
    -- Empty-read rule (round 2, V1, Rowan Q1): a successful
    -- empty read against a populated trusted baseline is
    -- degraded, not trusted, unless the recovery rule
    -- accounts for the whole baseline from independent
    -- evidence (emptyLogAccountedFor: the trusted
    -- completed-history baseline, or verified turn-in
    -- transitions recorded this session). There is no
    -- count-based recovery and no new observation counter:
    -- a surface that consistently reports empty is the
    -- defect itself, so repetition can never corroborate.
    -- A genuinely emptied log is accepted the moment the
    -- accounting exists (a log emptied by turn-ins is
    -- accounted by the completed history that same build),
    -- and any later non-empty trusted read resets the
    -- baseline. The named cost, narrowed by corrective
    -- pass 2 (F8): a log emptied with no accounting stays
    -- degraded, and State keeps serving the last-known-good
    -- log, until independent evidence or a new quest
    -- arrives. Abandonment the client reports through
    -- QUEST_REMOVED is accounting now (see the removal
    -- store); what remains is a log emptied with no
    -- turn-in, no completion, and no removal event.
    -- Uncertainty is not evidence that the world changed.
    if status == "trusted" and entries ~= nil then
      if #entries > 0 then
        local baseline = {}
        for i = 1, #entries do
          baseline[entries[i].questId] = true
          -- Removal consumption (F8): a trusted read that
          -- carries the quest again supersedes its removal
          -- note; the note cannot account twice.
          recentlyRemoved[entries[i].questId] = nil
        end
        lastTrustedLogBaseline = baseline
      elseif lastTrustedLogBaseline ~= nil
          and next(lastTrustedLogBaseline) ~= nil
          and not emptyLogAccountedFor() then
        logReadMeta = { status = "degraded",
          generation = logGeneration }
        return nil, "quest_log_degraded"
      else
        lastTrustedLogBaseline = {}
        -- The empty read is believed; every removal note
        -- has either done its accounting work or predates
        -- a baseline that no longer exists (F8).
        recentlyRemoved = {}
      end
    end
    -- Generation discipline (Rowan's hard rule): only a
    -- genuinely successful, trustworthy observation earns a
    -- new identity. A degraded or unavailable read reports
    -- the generation of the latest trusted observation, so
    -- the identity can never advance on a bad read.
    if status == "trusted" then
      logGeneration = logGeneration + 1
    end
    logReadMeta = { status = status, generation = logGeneration }
    return entries, err
  end
  local function legacyAnswer()
    local entries, err = getQuestLogSnapshotLegacy()
    if entries ~= nil then return finish(entries, nil, "trusted") end
    if err == "quest_log_unavailable" then
      return finish(nil, err, "unavailable")
    end
    return finish(nil, err, "degraded")
  end
  if type(C_QuestLog) ~= "table"
      or type(C_QuestLog.GetNumQuestLogEntries) ~= "function" then
    return legacyAnswer()
  end
  if type(C_QuestLog.GetInfo) ~= "function" then
    local okCount, count = pcall(C_QuestLog.GetNumQuestLogEntries)
    if not okCount then
      -- Round 2 (V2): the modern surface is present and its
      -- count read raised. A modern read error is a
      -- degraded modern read; it never becomes a successful
      -- legacy observation. The legacy fallback below is
      -- for a surface that cannot perform the modern read
      -- at all (GetInfo absent), not for one that errors.
      return finish(nil, "quest_log_degraded", "degraded")
    end
    local countGuarded = safeSecret(count)
    if count ~= nil and countGuarded == nil then
      return finish(nil, "quest_log_degraded", "degraded")
    end
    if (countGuarded or 0) == 0 then
      return finish({}, nil, "trusted")
    end
    return legacyAnswer()
  end
  local ok, entries, err = pcall(getQuestLogSnapshotModern)
  if not ok then
    return finish(nil, "quest_log_degraded", "degraded")
  end
  if entries == nil then
    return finish(nil, err, "degraded")
  end
  return finish(entries, nil, "trusted")
end

-- XP state (fix pass 20, item 5): the session pace tracker
-- reads its facts here, in the same guarded style as the
-- readers above. The documented globals are UnitXP("player")
-- returning the current XP in the level, UnitXPMax("player")
-- returning the XP needed for the level (0 at the level cap),
-- and UnitLevel("player") returning the level. Any absent
-- function, failed call, or non-number value yields nil plus
-- an error string; xpMax == 0 is a valid read (the level cap),
-- never an error.
function ApiCompat.GetXpState()
  if type(UnitXP) ~= "function"
      or type(UnitXPMax) ~= "function"
      or type(UnitLevel) ~= "function" then
    return nil, "xp_api_unavailable"
  end
  local okXp, xp = pcall(UnitXP, "player")
  local okMax, xpMax = pcall(UnitXPMax, "player")
  local okLevel, level = pcall(UnitLevel, "player")
  if not okXp or not okMax or not okLevel then
    return nil, "xp_read_failed"
  end
  xp = safeSecret(xp)
  xpMax = safeSecret(xpMax)
  level = safeSecret(level)
  if type(xp) ~= "number" or type(xpMax) ~= "number"
      or type(level) ~= "number" then
    return nil, "xp_read_failed"
  end
  local restedXp = nil
  if type(GetXPExhaustion) == "function" then
    local okRest, rawRest = pcall(GetXPExhaustion)
    if okRest then
      rawRest = safeSecret(rawRest)
      if type(rawRest) == "number" then
        restedXp = rawRest > 0 and rawRest or 0
      elseif rawRest == nil then
        restedXp = 0
      end
    end
  end
  return { xp = xp, xpMax = xpMax, level = level, restedXp = restedXp }
end

-- Hearthstone availability & cooldown (supports both
-- C_Item/C_Container and legacy APIs), factored out of
-- GetPlayerState (Gemini pass D step D2.8, item V1) so the
-- narrowed cooldown capture below reads the stone through
-- exactly the code the full capture uses. Returns availability
-- and the cooldown contract value: seconds remaining, 0 when
-- known ready or when no stone is held, nil when unknown.
local function readHearthCooldown()
  -- Fix pass 48 (Opus intake D3 extension and DF-2): both reads
  -- are pcall-wrapped, the discipline every sibling read in
  -- this function already carries. A raising count read fails
  -- closed (no stone, the safe direction for a gate), and a
  -- raising cooldown read lands in the unknown branch below
  -- (nil), never escaping to freeze the whole snapshot build.
  local hearthCount = 0
  if type(C_Item) == "table" and type(C_Item.GetItemCount) == "function" then
    local okCount, count = pcall(C_Item.GetItemCount, 6948)
    if okCount then hearthCount = safeSecret(count) or 0 end
  elseif type(GetItemCount) == "function" then
    local okCount, count = pcall(GetItemCount, 6948)
    if okCount then hearthCount = safeSecret(count) or 0 end
  end
  local hearthAvail = hearthCount > 0
  -- Contract: cooldown seconds remaining, or nil when unknown. No
  -- hearthstone means no cooldown (0, known). A hearthstone whose
  -- cooldown read yields no usable pair stays nil, never a
  -- fabricated ready 0.
  local hearthCd = 0
  if hearthAvail then
    local start, duration
    if type(C_Container) == "table" and type(C_Container.GetItemCooldown) == "function" then
      local okCd, s, d = pcall(C_Container.GetItemCooldown, 6948)
      if okCd then start, duration = safeSecret(s), safeSecret(d) end
    elseif type(GetItemCooldown) == "function" then
      local okCd, s, d = pcall(GetItemCooldown, 6948)
      if okCd then start, duration = safeSecret(s), safeSecret(d) end
    end
    if start ~= nil and duration ~= nil then
      hearthCd = 0
      if start > 0 and duration > 1.5 then
        local rem = (start + duration) - (GetTime and GetTime() or 0)
        if rem > 0 then
          hearthCd = math.ceil(rem)
        end
      end
    else
      hearthCd = nil
    end
  end
  return hearthAvail, hearthCd
end

-- Class shortcut spell cooldowns and usability (Gemini pass
-- B), factored out of GetPlayerState alongside the hearth
-- read above (step D2.8, item V1). Returns the cooldown map
-- (an empty table when nothing could be captured) and the
-- usability map (nil when the dimension was never captured).
local function readShortcutCooldowns()
  -- The remaining cooldown of every shortcut spell in the
  -- router's canonical set, read through C_Spell.GetSpellCooldown
  -- (the pinned catalog's Forever declaration returns a
  -- SpellCooldownInfo with startTime, duration, and isEnabled;
  -- the values can be secret while cooldowns are restricted,
  -- so they pass through safeSecret and a pcall like every
  -- sibling read in this function). The map is the readiness
  -- evidence the router's cooldown-aware shortcut
  -- eligibility contract consumes. An entry is written only
  -- when the read yields a usable pair AND the record is
  -- enabled (round 2): the catalog declares isEnabled a
  -- non-nilable boolean on the record, and a disabled
  -- cooldown record (a spell whose cooldown mechanic is not
  -- active) is not evidence of readiness, so a false or
  -- unreadable isEnabled writes NO entry, which the
  -- contract reads as unknown and fails closed, never as
  -- ready. The remaining-seconds computation mirrors the
  -- Hearthstone's above, including the 1.5 s GCD threshold.
  local spellCds = {}
  local shortcutIds = nil
  if type(FG) == "table" and type(FG.TravelRouter) == "table"
      and type(FG.TravelRouter.ShortcutSpellIds) == "function" then
    shortcutIds = FG.TravelRouter.ShortcutSpellIds()
  end
  if shortcutIds ~= nil and type(C_Spell) == "table"
      and type(C_Spell.GetSpellCooldown) == "function" then
    for i = 1, #shortcutIds do
      local spellId = shortcutIds[i]
      local ok, info = pcall(C_Spell.GetSpellCooldown, spellId)
      if ok and type(info) == "table" then
        local start = safeSecret(info.startTime)
        local duration = safeSecret(info.duration)
        local enabled = safeSecret(info.isEnabled)
        if type(start) == "number"
            and type(duration) == "number"
            and enabled == true then
          local remaining = 0
          if start > 0 and duration > 1.5 then
            local rem = (start + duration)
              - (GetTime and GetTime() or 0)
            if rem > 0 then remaining = math.ceil(rem) end
          end
          spellCds[spellId] = remaining
        end
      end
    end
  end

  -- Class shortcut usability (Gemini pass B round 2): the
  -- second evidence dimension of the eligibility contract,
  -- read through C_Spell.IsSpellUsable (the pinned catalog's
  -- Forever declaration returns isUsable and
  -- insufficientPower, both non-nilable booleans; only
  -- isUsable is consumed, insufficientPower is a reason
  -- flag, not separate evidence). An entry is written only
  -- when the read yields a boolean; a spell whose usability
  -- cannot be read has NO entry in a captured map, which
  -- the contract reads as unknown in that dimension and
  -- fails closed. When the function itself is absent the
  -- whole map stays nil: the dimension was never captured,
  -- which the contract keeps distinct from a captured map
  -- with missing entries.
  local spellUsable = nil
  if shortcutIds ~= nil and type(C_Spell) == "table"
      and type(C_Spell.IsSpellUsable) == "function" then
    spellUsable = {}
    for i = 1, #shortcutIds do
      local spellId = shortcutIds[i]
      local ok, usable = pcall(C_Spell.IsSpellUsable, spellId)
      if ok then
        local u = safeSecret(usable)
        if type(u) == "boolean" then
          spellUsable[spellId] = u
        end
      end
    end
  end
  return spellCds, spellUsable
end

function ApiCompat.GetPlayerState()
  if type(UnitLevel) ~= "function" then
    return nil, "wow_unit_api_unavailable"
  end
  -- Identity reads (fix pass 30, deep review 4 lens 5 L5-01):
  -- every read is type-guarded and pcall'd, and a failed read
  -- yields a nil field, never an invented value. This reader used
  -- to default a failed level to 1, a failed faction to
  -- "Alliance", and a failed name to "Player", none of it recorded
  -- anywhere, so a Horde player whose faction read failed
  -- transiently at login was silently planned as a level 1
  -- Alliance stranger; UnitClass, UnitFactionGroup, and UnitRace
  -- were also called unguarded, so an absent surface raised
  -- instead of failing soft. State.Build is the layer that
  -- handles nil fields honestly: a nil level fails the build (the
  -- previous snapshot is kept), and nil name, class, race, and
  -- faction are defaulted there and recorded in defaultsApplied,
  -- the same mechanism the position default below already uses.
  local level = nil
  local okLevel, rawLevel = pcall(UnitLevel, "player")
  if okLevel and type(rawLevel) == "number" then level = rawLevel end
  local classFile = nil
  if type(UnitClass) == "function" then
    local okClass, _, cf = pcall(UnitClass, "player")
    if okClass then classFile = cf end
  end
  local faction = nil
  if type(UnitFactionGroup) == "function" then
    local okFaction, f = pcall(UnitFactionGroup, "player")
    if okFaction and type(f) == "string" then
      faction = safeSecret(f)
    end
  end
  local raceFile = nil
  if type(UnitRace) == "function" then
    local okRace, _, rf = pcall(UnitRace, "player")
    if okRace then raceFile = rf end
  end
  local name = nil
  if type(UnitName) == "function" then
    local okName, n = pcall(UnitName, "player")
    if okName and type(n) == "string" then name = safeSecret(n) end
  end

  -- Canonicalize WoW API tokens to match Eligibility tables.
  local classMap = {
    WARRIOR = "Warrior", PALADIN = "Paladin", HUNTER = "Hunter",
    ROGUE = "Rogue", PRIEST = "Priest", DEATHKNIGHT = "DeathKnight",
    SHAMAN = "Shaman", MAGE = "Mage", WARLOCK = "Warlock",
    MONK = "Monk", DRUID = "Druid", DEMONHUNTER = "DemonHunter",
    EVOKER = "Evoker",
  }
  local raceMap = {
    Human = "Human", Orc = "Orc", Dwarf = "Dwarf", NightElf = "NightElf",
    Scourge = "Undead", Tauren = "Tauren", Gnome = "Gnome", Troll = "Troll",
    Goblin = "Goblin", BloodElf = "BloodElf", Draenei = "Draenei",
    Worgen = "Worgen", Skyborne = "Skyborne",
  }

  local uiMapId = nil
  if type(C_Map) == "table" and type(C_Map.GetBestMapForUnit) == "function" then
    uiMapId = C_Map.GetBestMapForUnit("player")
  end
  local x, y = nil, nil
  if uiMapId ~= nil and type(C_Map.GetPlayerMapPosition) == "function" then
    local pos = C_Map.GetPlayerMapPosition(uiMapId, "player")
    if pos ~= nil then
      local px, py = pos:GetXY()
      if px ~= nil and py ~= nil then
        x = math.floor(px * 10000 + 0.5) / 100
        y = math.floor(py * 10000 + 0.5) / 100
      end
    end
  end
  -- Position default (fix pass 8, api-compat F4): when no map API
  -- yields a position, zone and coordinates stay nil here instead
  -- of a fabricated zone 0 centre point. State.Build is the layer
  -- that defaults nil player fields and records them in
  -- defaultsApplied (the same mechanism as race, class, and
  -- faction), so an unread position is flagged on the snapshot as
  -- "position" rather than silently invented at this boundary.
  local zoneId = nil
  if uiMapId ~= nil then
    zoneId = ApiCompat.UiMapToArea(uiMapId)
  end

  -- Hearthstone availability & cooldown: read through the
  -- shared helper above, so the narrowed cooldown capture
  -- reads the same values through the same code.
  local hearthAvail, hearthCd = readHearthCooldown()

  -- Class shortcut spell cooldowns and usability: the same
  -- shared helper, for the same reason.
  local spellCds, spellUsable = readShortcutCooldowns()

  local hearthLoc = nil
  -- Fix pass 45 (intake 2.4(v)): parity with GetBindLocationName
  -- below, which pcalls and safeSecrets this same API. An
  -- erroring or secret read yields nil here too, never a raw
  -- value keying the inns table.
  local bindText = nil
  if type(GetBindLocation) == "function" then
    local okBind, rawBind = pcall(GetBindLocation)
    if okBind then bindText = safeSecret(rawBind) end
  end
  if type(ForeverGuideCharDB) == "table" and ForeverGuideCharDB.hearthLocation ~= nil then
    hearthLoc = ForeverGuideCharDB.hearthLocation
  elseif bindText ~= nil then
    -- Cold-start resolution (fix pass 10 Wave 4): the recorded
    -- location above is written only when CONFIRM_BINDER or
    -- PLAYER_BIND_POINT_UPDATE fires, so a fresh install has none
    -- until the player rebinds. The shipped inn table
    -- (FG.Data.inns, compiled from innkeeper spawns) maps a bind
    -- location name to its innkeeper's zone and coordinates, and
    -- the compiler drops any name claimed by two different inns,
    -- so an exact name match here is unambiguous by construction.
    -- A name with no entry stays unresolved, exactly as before.
    local inns = type(FG) == "table" and FG.Data and FG.Data.inns
    local entry = inns ~= nil and inns[bindText] or nil
    if entry ~= nil and entry.zone_id ~= nil
        and entry.x ~= nil and entry.y ~= nil then
      hearthLoc = {
        zoneId = entry.zone_id, x = entry.x, y = entry.y,
        name = bindText,
      }
    end
  end

  local flightPaths = {}
  if type(ForeverGuideCharDB) == "table" and type(ForeverGuideCharDB.flightPaths) == "table" then
    for k, v in pairs(ForeverGuideCharDB.flightPaths) do
      if v then flightPaths[k] = true end
    end
  end

  local xpVal, xpMaxVal, restedVal = nil, nil, nil
  local xpState = ApiCompat.GetXpState()
  if type(xpState) == "table" then
    xpVal = xpState.xp
    xpMaxVal = xpState.xpMax
    restedVal = xpState.restedXp
  end

  return {
    name = name,
    level = level,
    class = classMap[classFile or ""] or classFile,
    faction = faction,
    race = raceMap[raceFile or ""] or raceFile,
    zoneId = zoneId,
    uiMapId = uiMapId,
    x = x,
    y = y,
    xp = xpVal,
    xpMax = xpMaxVal,
    restedXp = restedVal,
    bindLocationName = bindText,
    hearthAvailable = hearthAvail,
    hearthCooldownSeconds = hearthCd,
    spellCooldownSeconds = spellCds,
    spellUsable = spellUsable,
    hearthstoneLocation = hearthLoc,
    flightPaths = flightPaths,
  }, nil
end

-- Narrowed cooldown capture (Gemini pass D step D2.8, item
-- V1): exactly the three cooldown fields Init's 1 s tick
-- watchers consume (the hearth watcher and the Pass B
-- shortcut readiness watcher), read through the same factored
-- sections GetPlayerState itself uses, so the values are the
-- full capture's values by construction. The tick prefers this
-- reader and shares one capture between both watchers; the
-- full capture remains the fallback when this reader is
-- absent. The client reads are the ones GetPlayerState
-- already performs (C_Item.GetItemCount,
-- C_Container.GetItemCooldown, C_Spell.GetSpellCooldown, and
-- C_Spell.IsSpellUsable, each declared for this build in the
-- pinned catalog, plus the legacy fallbacks those sections
-- already carry); no new client-facing read is introduced.
function ApiCompat.GetCooldownState()
  local _hearthAvail, hearthCd = readHearthCooldown()
  local spellCds, spellUsable = readShortcutCooldowns()
  return {
    hearthCooldownSeconds = hearthCd,
    spellCooldownSeconds = spellCds,
    spellUsable = spellUsable,
  }
end

--- The partner record (PartySync's single partner snapshot) lives
--- under its own accessor. State.Build reads the partner through
--- this accessor via the Init adapter proxy.
function ApiCompat.SetPartnerState(state)
  partyState = state
end

function ApiCompat.GetPartnerState()
  return partyState
end

--- Contract shape (docs/adapter-contract.md): nil when solo,
--- otherwise a list with one entry per party member carrying name,
--- level, class, zone ID, and map position x and y. Built live from
--- the group APIs. (The former SetPartyState back-compat setter was
--- removed in fix pass 8, api-compat F5: it had no call sites and
--- was a second, unused writer next to SetPartnerState, which is
--- the setter Init actually uses.)
function ApiCompat.GetPartyState()
  local members = ApiCompat.GetPartyMemberInfo()
  if #members > 0 then
    return members
  end
  return nil
end

-- Profession levels (fix pass 9, F02): a map from skill id to the
-- player's current skill level, read from the classic skill line
-- APIs (GetNumSkillLines / GetSkillLineInfo). The classic line info
-- carries a display name and a rank but no numeric skill id, so ids
-- come from the standard skill line name table below; a line whose
-- name is not in the table is skipped, never guessed.
-- Fix pass 10 (V3 P1-1): the getter also returns whether the read
-- is COMPLETE, defined as the count call succeeding and reporting
-- a non-empty list of skill lines. Fix pass 45 (external review
-- intake 2.2c(ii)) corrects the fix pass 18 strengthening: a
-- non-header line whose name does not map through the table
-- below does NOT make the read incomplete, because every real
-- character carries unmapped non-header rows (weapon skills,
-- armor proficiencies, languages) that are not professions at
-- all, and poisoning completeness on them kept every
-- required_skill quest unresolved. What still makes the read
-- incomplete is a line the reader cannot classify: a pcall
-- failure, or a non-header row whose name or rank does not read
-- as the documented types, since such a row might be a
-- profession whose rank was meant to be captured. A
-- complete read is full
-- knowledge of what the character has learned, so the eligibility
-- layer may treat an absent profession as rank 0; an incomplete
-- read (missing or failing API, or an empty line list) keeps the
-- fix pass 9 behaviour, absence as unresolved, never rank 0.
-- Every call is guarded: a missing or failing API yields whatever
-- was read so far, and a missing surface yields an empty map.
-- Residual (V3 claim 4): if this client hides the children of a
-- collapsed skill header from GetNumSkillLines, a learned
-- profession under a collapsed header would be absent from a
-- nominally complete read. No expansion or collapse detection
-- exists here; settling that needs the live client check the V3
-- report describes.
local SKILL_IDS_BY_NAME = {
  Alchemy = 171, Blacksmithing = 164, Cooking = 185,
  Enchanting = 333, Engineering = 202, ["First Aid"] = 129,
  Fishing = 356, Herbalism = 182, Leatherworking = 165,
  Mining = 186, Skinning = 393, Tailoring = 197,
  Lockpicking = 633, Poisons = 40, Riding = 762,
  ["Beast Training"] = 514, Inscription = 773, Jewelcrafting = 755,
}

function ApiCompat.GetProfessionLevels()
  local out = {}
  if type(GetNumSkillLines) ~= "function"
      or type(GetSkillLineInfo) ~= "function" then
    return out, false
  end
  local okCount, count = pcall(GetNumSkillLines)
  if not okCount or type(count) ~= "number" then return out, false end
  -- Fix pass 30 (deep review 4 lens 5 L5-02): a GetSkillLineInfo
  -- call that errors also makes the read incomplete. The loop
  -- used to simply skip a failed line, so one throwing line
  -- silently promoted a partial profession map to complete and
  -- Eligibility could treat a learned profession as rank 0. The
  -- spell reader below has handled the identical case correctly
  -- all along (tabReadFailed); this is the same shape.
  -- Fix pass 45 (intake 2.2c(ii)): a readable non-header line
  -- whose name is simply not in the profession table is skipped
  -- without poisoning completeness; weapon skills, armor, and
  -- languages read exactly that way on every character. A
  -- non-header line whose name or rank does not read as the
  -- documented types is different: it cannot be classified as a
  -- profession row or as something else, so it counts as a
  -- failed read and the result stays honestly incomplete,
  -- because it may be a profession line this reader intended
  -- to capture.
  local lineReadFailed = false
  for i = 1, count do
    local ok, name, isHeader, _, rank = pcall(GetSkillLineInfo, i)
    if not ok then
      lineReadFailed = true
    elseif not isHeader and type(name) == "string"
        and type(rank) == "number" then
      local skillId = SKILL_IDS_BY_NAME[safeSecret(name) or ""]
      if skillId ~= nil then
        out[skillId] = rank
      end
    elseif not isHeader then
      lineReadFailed = true
    end
  end
  return out, count > 0 and not lineReadFailed
end

-- Known spells (fix pass 10, V3 P1-1): a set of the spell ids the
-- character knows, built by enumerating the spellbook through
-- GetNumSpellTabs / GetSpellTabInfo / GetSpellBookItemInfo, with
-- IsSpellKnown / IsPlayerSpell spot checks never used to invent
-- ids the enumeration did not produce. The second return value is
-- whether the capture is COMPLETE: the tab API surface was present,
-- the tab count read succeeded with at least one tab, every tab's
-- own read succeeded (fix pass 18, planner C-1), and the
-- enumeration produced at least one spell id. Any other outcome
-- (missing surface, failed calls, an empty book) is incomplete,
-- and the eligibility layer then treats required_spell gates as
-- unresolved, never as failed. Every call is pcall and type
-- guarded, matching the profession and reputation readers above.
function ApiCompat.GetKnownSpells()
  local out = {}
  -- Item enumeration prefers C_SpellBook.GetSpellBookItemInfo
  -- when that surface is present; it returns a single table
  -- carrying a numeric spellID field. Otherwise the legacy global
  -- is used with its documented Classic signature:
  -- GetSpellBookItemInfo(slot, bookType) returns exactly two
  -- values, (spellType, actionID), with the spell id SECOND.
  -- bookType is BOOKTYPE_SPELL ("spell"), never a unit token:
  -- "player" is not a bookType and yields nothing.
  local hasCSpellBook = type(C_SpellBook) == "table"
    and type(C_SpellBook.GetSpellBookItemInfo) == "function"
  if type(GetNumSpellTabs) ~= "function"
      or type(GetSpellTabInfo) ~= "function"
      or (not hasCSpellBook
        and type(GetSpellBookItemInfo) ~= "function") then
    return out, false
  end
  local okTabs, tabCount = pcall(GetNumSpellTabs)
  if not okTabs or type(tabCount) ~= "number" or tabCount < 1 then
    return out, false
  end
  local bookType = "spell"
  if type(BOOKTYPE_SPELL) == "string" then
    bookType = BOOKTYPE_SPELL
  end
  local collected = 0
  -- Fix pass 18 (planner C-1, spell side): a tab whose read
  -- fails or returns unusable offsets is skipped below, but it
  -- makes the enumeration incomplete: the old definition
  -- (collected > 0 alone) claimed completeness while a whole
  -- tab of spells went unread.
  local tabReadFailed = false
  for tab = 1, tabCount do
    local okTab, _, _, offset, numSpells =
      pcall(GetSpellTabInfo, tab)
    if not okTab or type(offset) ~= "number"
        or type(numSpells) ~= "number" then
      tabReadFailed = true
    end
    if okTab and type(offset) == "number"
        and type(numSpells) == "number" then
      for slot = offset + 1, offset + numSpells do
        local id = nil
        if hasCSpellBook then
          -- C_ shape (fix pass 18, api F2): record the id only
          -- when itemType marks a real spell - Enum.
          -- SpellBookItemType Spell is 1 (the string form is
          -- "SPELL"). FutureSpell (2), PetAction (3), and
          -- Flyout (4) entries are not known spells, exactly as
          -- the legacy branch below skips non-SPELL entries.
          -- (Values corrected in fix pass 48, Opus intake V3:
          -- this comment still carried the fix pass 18
          -- renumbering that fix pass 44 refuted in the sibling
          -- reader below; the code here only ever tested == 1.)
          -- C_SpellBook takes the numeric Enum.SpellBookSpellBank
          -- (Player = 0), never the string bookType the legacy
          -- global below takes (fix pass 19, item 7).
          local okInfo, info = pcall(
            C_SpellBook.GetSpellBookItemInfo, slot, 0)
          if okInfo and type(info) == "table"
              and type(info.spellID) == "number"
              and (info.itemType == 1
                or info.itemType == "SPELL") then
            id = info.spellID
          end
        end
        if id == nil and type(GetSpellBookItemInfo) == "function" then
          -- Legacy shape: record the second return only when the
          -- entry is a spell; non-SPELL entries (future spells,
          -- pet actions, flyouts) are skipped.
          local okInfo, spellType, actionId =
            pcall(GetSpellBookItemInfo, slot, bookType)
          if okInfo and spellType == "SPELL"
              and type(actionId) == "number" then
            id = actionId
          end
        end
        if id ~= nil then
          id = safeSecret(id)
          if type(id) == "number" then
            out[id] = true
            collected = collected + 1
          end
        end
      end
    end
  end
  return out, collected > 0 and not tabReadFailed
end

-- Town-stop reads (fix pass 17): the display-only services card
-- reads its facts here, one guarded reader per fact, in the same
-- documented-signature discipline as the readers above. Every
-- reader returns nil when its surface is absent, its calls fail,
-- or its values do not read as the documented types: nil means
-- the card line stays silent, never a guessed value.

-- Lowest equipped durability as a percentage. The documented
-- signature is GetInventoryItemDurability(slotID) returning
-- (current, maximum), or nothing when the slot holds no item
-- with durability. Inventory slot ids 1 to 19 span head through
-- tabard, including both hands and the ranged slot. Returns nil
-- when the API is absent or no equipped item reports durability.
function ApiCompat.GetDurabilityState()
  if type(GetInventoryItemDurability) ~= "function" then
    return nil
  end
  local lowest = nil
  for slot = 1, 19 do
    local ok, cur, max = pcall(GetInventoryItemDurability, slot)
    if ok then
      cur = safeSecret(cur)
      max = safeSecret(max)
      if type(cur) == "number" and type(max) == "number"
          and max > 0 then
        local pct = cur / max * 100
        if lowest == nil or pct < lowest then lowest = pct end
      end
    end
  end
  if lowest == nil then return nil end
  return { lowestPct = lowest }
end

-- Equipped ammo state. Slot ids come from the documented
-- GetInventorySlotInfo(slotName), whose first return is the
-- slot id ("AmmoSlot", "RangedSlot"). The ranged weapon's item
-- subtype is the seventh return of GetItemInfo (C_Item preferred
-- when present, the same value list per the Interface 16001
-- cheat sheet); only Bows, Guns, and Crossbows consume the ammo
-- slot. The count is GetInventoryItemCount("player", ammoSlot).
-- Returns { applicable = false } when no ammo-consuming ranged
-- weapon is equipped, { applicable = true, count = n } when one
-- is, and nil when any read fails, including an item record the
-- client has not cached yet.
local AMMO_RANGED_SUBTYPES = {
  Bows = true, Guns = true, Crossbows = true,
}

function ApiCompat.GetAmmoState()
  if type(GetInventorySlotInfo) ~= "function"
      or type(GetInventoryItemID) ~= "function"
      or type(GetInventoryItemCount) ~= "function" then
    return nil
  end
  local okAmmo, ammoSlot = pcall(GetInventorySlotInfo, "AmmoSlot")
  local okRanged, rangedSlot =
    pcall(GetInventorySlotInfo, "RangedSlot")
  if not okAmmo or not okRanged
      or type(ammoSlot) ~= "number"
      or type(rangedSlot) ~= "number" then
    return nil
  end
  local okId, rangedId = pcall(GetInventoryItemID, "player", rangedSlot)
  if not okId then return nil end
  rangedId = safeSecret(rangedId)
  if rangedId == nil then
    return { applicable = false, count = nil }
  end
  if type(rangedId) ~= "number" then return nil end
  local subtype = nil
  if type(C_Item) == "table"
      and type(C_Item.GetItemInfo) == "function" then
    local okInfo, _, _, _, _, _, _, sub =
      pcall(C_Item.GetItemInfo, rangedId)
    if okInfo then subtype = safeSecret(sub) end
  end
  if subtype == nil and type(GetItemInfo) == "function" then
    local okInfo, _, _, _, _, _, _, sub =
      pcall(GetItemInfo, rangedId)
    if okInfo then subtype = safeSecret(sub) end
  end
  if type(subtype) ~= "string" then return nil end
  if not AMMO_RANGED_SUBTYPES[subtype] then
    return { applicable = false, count = nil }
  end
  local okCount, count =
    pcall(GetInventoryItemCount, "player", ammoSlot)
  if not okCount then return nil end
  count = safeSecret(count)
  if type(count) ~= "number" then return nil end
  return { applicable = true, count = count }
end

-- Pet happiness: the documented Classic signature is
-- GetPetHappiness() returning (happiness, damagePercentage,
-- loyaltyRate), happiness 1 unhappy, 2 content, 3 happy, and
-- nothing when there is no pet. Returns the happiness number or
-- nil when unreadable.
function ApiCompat.GetPetHappiness()
  if type(GetPetHappiness) ~= "function" then return nil end
  local ok, happiness = pcall(GetPetHappiness)
  if not ok then return nil end
  happiness = safeSecret(happiness)
  if type(happiness) ~= "number" then return nil end
  return happiness
end

-- Current bind location name: GetBindLocation() returns the
-- name of the location the player is bound to. This is the
-- standalone form of the inline read inside GetPlayerState.
-- Returns the name or nil when unreadable.
function ApiCompat.GetBindLocationName()
  if type(GetBindLocation) ~= "function" then return nil end
  local ok, name = pcall(GetBindLocation)
  if not ok then return nil end
  name = safeSecret(name)
  if type(name) ~= "string" or name == "" then return nil end
  return name
end

-- Learnable class spells (fix pass 17): how many spellbook
-- entries are FUTURESPELL entries whose learn level is at or
-- below the player's level, read through the same spellbook
-- enumeration as GetKnownSpells, extended to the entries that
-- reader skips. A future entry's id comes from the C_SpellBook
-- table shape (numeric spellID, with itemType 2 or "FUTURESPELL"
-- marking a future spell - Enum.SpellBookItemType on Forever is
-- Spell 1, FutureSpell 2, PetAction 3, Flyout 4; the fix pass
-- 18 text here had the values renumbered wrong, corrected in
-- fix pass 44) or from the legacy global's first
-- return ("FUTURESPELL", id second). The learn level comes from
-- GetSpellLevelLearned(spellID), C_Spell namespace preferred,
-- legacy global otherwise, each returning the level at which
-- the spell can be learned. When NO level accessor exists on
-- the client, or any future entry's level does not resolve, the
-- read is unknown: nil, false. The card then stays silent
-- rather than guessing from the player's level alone.
local function spellLevelLearned(id)
  if type(C_Spell) == "table"
      and type(C_Spell.GetSpellLevelLearned) == "function" then
    local ok, lvl = pcall(C_Spell.GetSpellLevelLearned, id)
    if ok then
      lvl = safeSecret(lvl)
      if type(lvl) == "number" then return lvl end
    end
  end
  if type(GetSpellLevelLearned) == "function" then
    local ok, lvl = pcall(GetSpellLevelLearned, id)
    if ok then
      lvl = safeSecret(lvl)
      if type(lvl) == "number" then return lvl end
    end
  end
  return nil
end

function ApiCompat.GetLearnableSpellCount(playerLevel)
  if type(playerLevel) ~= "number" then return nil, false end
  local hasAccessor =
    (type(C_Spell) == "table"
      and type(C_Spell.GetSpellLevelLearned) == "function")
    or type(GetSpellLevelLearned) == "function"
  if not hasAccessor then return nil, false end
  local hasCSpellBook = type(C_SpellBook) == "table"
    and type(C_SpellBook.GetSpellBookItemInfo) == "function"
  if type(GetNumSpellTabs) ~= "function"
      or type(GetSpellTabInfo) ~= "function"
      or (not hasCSpellBook
        and type(GetSpellBookItemInfo) ~= "function") then
    return nil, false
  end
  local okTabs, tabCount = pcall(GetNumSpellTabs)
  if not okTabs or type(tabCount) ~= "number" or tabCount < 1 then
    return nil, false
  end
  local bookType = "spell"
  if type(BOOKTYPE_SPELL) == "string" then
    bookType = BOOKTYPE_SPELL
  end
  local entries = 0
  local futureIds = {}
  for tab = 1, tabCount do
    local okTab, _, _, offset, numSpells =
      pcall(GetSpellTabInfo, tab)
    if okTab and type(offset) == "number"
        and type(numSpells) == "number" then
      for slot = offset + 1, offset + numSpells do
        local id, isFuture = nil, false
        if hasCSpellBook then
          -- Enum.SpellBookItemType (fix pass 44, deep review 6
          -- item 1): the Forever declaration is Spell 1,
          -- FutureSpell 2, PetAction 3, Flyout 4
          -- (SpellBookConstantsDocumentation.lua:19). The fix
          -- pass 18 comment here had Flyout 2 and FutureSpell 3,
          -- which missed every real future spell and sent pet
          -- actions to the level accessor as if they were
          -- future spells. Only Spell and FutureSpell entries
          -- carry a spell id this reader counts; a flyout or
          -- pet action id is not a spell and must never reach
          -- the level accessor (it resolves to nil there and
          -- would abort the whole read).
          -- Numeric Enum.SpellBookSpellBank (Player = 0) on the
          -- C_ path only; the legacy global below keeps the
          -- string bookType (fix pass 19, item 7).
          local okInfo, info = pcall(
            C_SpellBook.GetSpellBookItemInfo, slot, 0)
          if okInfo and type(info) == "table"
              and type(info.spellID) == "number" then
            if info.itemType == 2
                or info.itemType == "FUTURESPELL" then
              id = info.spellID
              isFuture = true
            elseif info.itemType == 1
                or info.itemType == "SPELL" then
              id = info.spellID
            end
          end
        end
        if id == nil and type(GetSpellBookItemInfo) == "function" then
          local okInfo, spellType, actionId =
            pcall(GetSpellBookItemInfo, slot, bookType)
          if okInfo and type(actionId) == "number"
              and (spellType == "SPELL"
                or spellType == "FUTURESPELL") then
            id = actionId
            isFuture = spellType == "FUTURESPELL"
          end
        end
        if id ~= nil then
          id = safeSecret(id)
          if type(id) == "number" then
            entries = entries + 1
            if isFuture then futureIds[#futureIds + 1] = id end
          end
        end
      end
    end
  end
  if entries == 0 then return nil, false end
  local ready = 0
  for _, id in ipairs(futureIds) do
    local lvl = spellLevelLearned(id)
    if lvl == nil then return nil, false end
    if lvl <= playerLevel then ready = ready + 1 end
  end
  return ready, true
end

-- Pet state (fix pass 14): the hunter pet read behind the pet
-- suggestion layer. Returns nil when the pet read surface is
-- absent (UnitExists not a function): no read was possible, and
-- the layer stays silent. With no pet the read is complete and
-- says so; with a pet it is complete only when the family read
-- as a string, the level read as a number, and the spellbook
-- scan found at least one spell. The layer never guesses a
-- family or a skill from an incomplete read. The spellbook scan
-- follows the same documented-signature discipline as
-- GetKnownSpells above: C_SpellBook.GetSpellBookItemInfo is
-- preferred when present (single table return, numeric spellID
-- field); otherwise the legacy global returns exactly two
-- values, (spellType, actionID), with the id SECOND, and only
-- SPELL entries are recorded. bookType is BOOKTYPE_PET ("pet")
-- when that global is a string. The tab APIs describe the
-- player book, so the pet book is scanned directly: slots 1 to
-- 100, stopping after 40 consecutive empty slots once at least
-- one spell has been found. That bound is an implementation
-- choice, not an API fact. Skill names and ranks come from
-- GetSpellInfo(id): name first return, rank string second
-- (for example "Rank 8"). When the legacy global is absent,
-- C_Spell.GetSpellInfo(id) is the fallback (fix pass 18, api
-- F4): it returns ONE table carrying a name field and NO rank
-- field. In BOTH branches, when the rank text yields no digits
-- (the second return is deprecated and may read empty on the
-- live client), the rank falls back to the spell subtext
-- (fix pass 19, item 6): C_Spell.GetSpellSubtext(id) when
-- present, else the legacy global GetSpellSubtext(id), parsed
-- for "Rank N" (a bare digit string parses too). A skill whose
-- rank still resolves nowhere is recorded as "unknown": the
-- pet knows the skill at an unreadable rank, and the engine
-- stays silent about it.
function ApiCompat.GetPetState()
  if type(UnitExists) ~= "function" then return nil end
  local okExists, exists = pcall(UnitExists, "pet")
  if not okExists then return nil end
  if not exists then
    return {
      hasPet = false, family = nil, level = nil,
      attackSpeed = nil, skills = {}, complete = true,
    }
  end
  local family = nil
  if type(UnitCreatureFamily) == "function" then
    local ok, fam = pcall(UnitCreatureFamily, "pet")
    if ok then family = safeSecret(fam) end
  end
  if type(family) ~= "string" then family = nil end
  local level = nil
  if type(UnitLevel) == "function" then
    local ok, lvl = pcall(UnitLevel, "pet")
    if ok then level = safeSecret(lvl) end
  end
  if type(level) ~= "number" then level = nil end
  local attackSpeed = nil
  if type(UnitAttackSpeed) == "function" then
    local ok, speed = pcall(UnitAttackSpeed, "pet")
    if ok then attackSpeed = safeSecret(speed) end
  end
  if type(attackSpeed) ~= "number" then attackSpeed = nil end

  local skills = {}
  local found = 0
  local hasCSpellBook = type(C_SpellBook) == "table"
    and type(C_SpellBook.GetSpellBookItemInfo) == "function"
  local hasCSpell = type(C_Spell) == "table"
    and type(C_Spell.GetSpellInfo) == "function"
  if (hasCSpellBook or type(GetSpellBookItemInfo) == "function")
      and (type(GetSpellInfo) == "function" or hasCSpell) then
    local bookType = "pet"
    if type(BOOKTYPE_PET) == "string" then
      bookType = BOOKTYPE_PET
    end
    local emptyStreak = 0
    for slot = 1, 100 do
      local id = nil
      if hasCSpellBook then
        -- Same itemType filter as GetKnownSpells (fix pass 18,
        -- api F2): only Spell entries (1 or "SPELL") are pet
        -- skills; FutureSpell, Flyout, and PetAction entries
        -- are skipped.
        -- Numeric Enum.SpellBookSpellBank (Pet = 1) on the C_
        -- path only; the legacy global below keeps the string
        -- bookType (fix pass 19, item 7).
        local okInfo, info = pcall(
          C_SpellBook.GetSpellBookItemInfo, slot, 1)
        if okInfo and type(info) == "table"
            and type(info.spellID) == "number"
            and (info.itemType == 1
              or info.itemType == "SPELL") then
          id = info.spellID
        end
      end
      if id == nil and type(GetSpellBookItemInfo) == "function" then
        local okInfo, spellType, actionId =
          pcall(GetSpellBookItemInfo, slot, bookType)
        if okInfo and spellType == "SPELL"
            and type(actionId) == "number" then
          id = actionId
        end
      end
      if id == nil then
        emptyStreak = emptyStreak + 1
        if found > 0 and emptyStreak >= 40 then break end
      else
        emptyStreak = 0
        found = found + 1
        id = safeSecret(id)
        if type(id) == "number" then
          local name, rankText = nil, nil
          if type(GetSpellInfo) == "function" then
            local okSpell, n, r = pcall(GetSpellInfo, id)
            if okSpell then
              name = safeSecret(n)
              rankText = safeSecret(r)
            end
          elseif hasCSpell then
            -- C_Spell fallback (fix pass 18, api F4): one table
            -- return, name from the table; the C_ struct has no
            -- rank field, so rankText stays nil and the subtext
            -- chain below is the rank source (fix pass 19,
            -- item 6).
            local okSpell, info = pcall(C_Spell.GetSpellInfo, id)
            if okSpell and type(info) == "table" then
              name = safeSecret(info.name)
            end
          end
          if type(name) == "string" then
            local rank = rankFromText(rankText)
            if rank == nil then
              rank = rankFromSubtext(id)
            end
            local current = skills[name]
            if rank ~= nil then
              if current == nil or current == "unknown"
                  or rank > current then
                skills[name] = rank
              end
            elseif current == nil then
              skills[name] = "unknown"
            end
          end
        end
      end
    end
  end
  local complete = family ~= nil and level ~= nil and found > 0
  return {
    hasPet = true, family = family, level = level,
    attackSpeed = attackSpeed, skills = skills,
    complete = complete,
  }
end

-- Reputation standings (fix pass 9, F02): a map from faction id to
-- a single cumulative reputation value on the standard threshold
-- scale, read from GetNumFactions / GetFactionInfo. The faction
-- API reports a standing id plus a bar value inside that standing's
-- band; the cumulative value is the band base plus the offset of
-- the bar value above the band minimum:
--   standing 1 Hated:     base -42000 (band -42000 to -6000)
--   standing 2 Hostile:   base  -6000 (band  -6000 to -3000)
--   standing 3 Unfriendly: base -3000 (band  -3000 to 0)
--   standing 4 Neutral:   base      0 (band      0 to 3000)
--   standing 5 Friendly:  base   3000 (band   3000 to 9000)
--   standing 6 Honored:   base   9000 (band   9000 to 21000)
--   standing 7 Revered:   base  21000 (band  21000 to 42000)
--   standing 8 Exalted:   base  42000 (band  42000 and above)
-- So Neutral ends at 3000, Friendly at 9000, Honored at 21000,
-- Revered at 42000, and the contract values compare directly
-- (a minimum of 3000 means Friendly, a maximum of -6000 means
-- Hostile or worse). Header rows and rows with no faction id are
-- skipped; a missing or failing API yields an empty map, and an
-- absent faction is unresolved downstream, never zero.
local REP_BAND_BASE = {
  [1] = -42000, [2] = -6000, [3] = -3000, [4] = 0,
  [5] = 3000, [6] = 9000, [7] = 21000, [8] = 42000,
}

function ApiCompat.GetReputationStandings()
  local out = {}
  if type(GetNumFactions) ~= "function"
      or type(GetFactionInfo) ~= "function" then
    return out
  end
  local okCount, count = pcall(GetNumFactions)
  if not okCount or type(count) ~= "number" then return out end
  for i = 1, count do
    local ok, _, _, standingId, barMin, _, barValue, _, _, isHeader,
      _, _, _, _, factionId = pcall(GetFactionInfo, i)
    if ok and not isHeader and type(factionId) == "number"
        and type(standingId) == "number"
        and REP_BAND_BASE[standingId] ~= nil
        and type(barMin) == "number" and type(barValue) == "number" then
      out[factionId] = REP_BAND_BASE[standingId] + (barValue - barMin)
    end
  end
  return out
end

-- SavedVariables preference getters (fix pass 18, sync F14):
-- a stored value of the wrong type (legacy or corrupt DB) reads
-- as the empty default, never as itself. These four feed State's
-- copy functions, which do not type-check their input; a string
-- or number here used to error every Recompute.
function ApiCompat.GetDungeonModes()
  if type(ForeverGuideCharDB) == "table" and type(ForeverGuideCharDB.dungeonModes) == "table" then
    return ForeverGuideCharDB.dungeonModes
  end
  return {}
end

function ApiCompat.GetRunIntent()
  if type(ForeverGuideCharDB) == "table" and type(ForeverGuideCharDB.runIntent) == "table" then
    return ForeverGuideCharDB.runIntent
  end
  return {}
end

function ApiCompat.GetPinnedStops()
  if type(ForeverGuideCharDB) == "table" and type(ForeverGuideCharDB.pinnedStops) == "table" then
    return ForeverGuideCharDB.pinnedStops
  end
  return {}
end

function ApiCompat.GetSkippedStops()
  if type(ForeverGuideCharDB) == "table" and type(ForeverGuideCharDB.skippedStops) == "table" then
    return ForeverGuideCharDB.skippedStops
  end
  return {}
end

function ApiCompat.GetDataVersions()
  local dv = type(FG) == "table" and FG.Data and FG.Data.manifest and FG.Data.manifest.data_version
  local tv = type(FG) == "table" and FG.Tuning and FG.Tuning.version
  return dv or "unknown", tv or "unknown"
end

-- The user-facing build version from the toc, announced to the
-- duo partner in the PartySync HELLO (fix pass 16) so an outdated
-- partner build can be named in the old-version warning;
-- "unknown" when the metadata API is unavailable (test harness).
function ApiCompat.GetBuildVersion()
  if type(GetAddOnMetadata) == "function" then
    local v = GetAddOnMetadata("ForeverGuide", "Version")
    if type(v) == "string" and v ~= "" then return v end
  end
  -- C_AddOns fallback (fix pass 18, api F6): the legacy global
  -- was missing on the Forever beta; C_AddOns.GetAddOnMetadata
  -- mirrors its (addonName, field) signature.
  if type(C_AddOns) == "table"
      and type(C_AddOns.GetAddOnMetadata) == "function" then
    local v = C_AddOns.GetAddOnMetadata("ForeverGuide", "Version")
    if type(v) == "string" and v ~= "" then return v end
  end
  return "unknown"
end

function ApiCompat.HighlightQuestRewardChoice(choiceIndex)
  if type(_G["QuestInfoRewardsFrame"]) ~= "table" or choiceIndex == nil then return end
  local btn = _G["QuestInfoRewardsFrameQuestInfoItem" .. tostring(choiceIndex)]
  if type(btn) == "table" and type(btn.LockHighlight) == "function" then
    btn:LockHighlight()
  end
end

function ApiCompat.GetGossipQuests()
  local active, available = {}, {}
  if type(C_GossipInfo) == "table" then
    if type(C_GossipInfo.GetActiveQuests) == "function" then
      for _, info in ipairs(C_GossipInfo.GetActiveQuests() or {}) do
        active[#active + 1] = {
          questId = safeSecret(info.questID),
          isComplete = info.isComplete == true,
          title = safeSecret(info.title),
        }
      end
    end
    if type(C_GossipInfo.GetAvailableQuests) == "function" then
      for _, info in ipairs(C_GossipInfo.GetAvailableQuests() or {}) do
        available[#available + 1] = {
          questId = safeSecret(info.questID),
          isRepeatable = info.repeatable == true,
          title = safeSecret(info.title),
        }
      end
    end
  end
  return active, available
end

function ApiCompat.SelectGossipActiveQuest(questId)
  if type(C_GossipInfo) == "table" and type(C_GossipInfo.SelectActiveQuest) == "function" then
    C_GossipInfo.SelectActiveQuest(questId)
    return true
  end
  return false
end

function ApiCompat.SelectGossipAvailableQuest(questId)
  if type(C_GossipInfo) == "table" and type(C_GossipInfo.SelectAvailableQuest) == "function" then
    C_GossipInfo.SelectAvailableQuest(questId)
    return true
  end
  return false
end

function ApiCompat.GetGreetingQuests()
  local active, available = {}, {}
  if type(GetNumActiveQuests) == "function" then
    for i = 1, GetNumActiveQuests() do
      local title, isComplete = GetActiveTitle(i)
      local activeId = nil
      if type(GetActiveQuestID) == "function" then
        activeId = safeSecret(GetActiveQuestID(i))
      end
      active[#active + 1] = {
        index = i, title = safeSecret(title),
        isComplete = isComplete == true, questId = activeId,
      }
    end
  end
  if type(GetNumAvailableQuests) == "function" then
    for i = 1, GetNumAvailableQuests() do
      local title = GetAvailableTitle(i)
      local questId, isRepeatable = nil, false
      if type(GetAvailableQuestInfo) == "function" then
        local _, _, rep, _, qid = GetAvailableQuestInfo(i)
        isRepeatable = rep == true
        questId = safeSecret(qid)
      end
      available[#available + 1] = {
        index = i,
        title = safeSecret(title),
        isRepeatable = isRepeatable,
        questId = questId,
      }
    end
  end
  return active, available
end

function ApiCompat.SelectGreetingActiveQuest(index)
  if type(SelectActiveQuest) == "function" then SelectActiveQuest(index); return true end
  return false
end

function ApiCompat.SelectGreetingAvailableQuest(index)
  if type(SelectAvailableQuest) == "function" then SelectAvailableQuest(index); return true end
  return false
end

local function splitTaxiName(rawName)
  -- Taxi display names are "Location, Zone" (the zone part may be
  -- absent). Returns the lowercased location and zone parts.
  local s = string.lower(rawName or "")
  local loc, zone = string.match(s, "^(.-)%s*,%s*(.-)%s*$")
  if loc == nil then
    return (string.match(s, "^%s*(.-)%s*$") or ""), nil
  end
  return loc, zone
end

-- Flight discovery (fix pass 8, api-compat F2; regular-node
-- matching repaired in fix pass 9, wave F, F06). What the taxi map
-- API surface available to this adapter can enumerate about the
-- opened map: NumTaxiNodes, TaxiNodeGetType, and TaxiNodeName give
-- each presented node's type (CURRENT, REACHABLE, DISTANT) and its
-- "Location, Zone" display name. Nothing in the code or its stubs
-- exposes a per node taxi id, faction, or position. Matching is
-- therefore by display name, and it stays fail closed:
--   * regular nodes record only when the presented node's location
--     part equals, case-insensitively, the travel node's name or
--     one of its shipped location_aliases (the guide point names
--     the data carries for zone-named nodes, so "Darkshire,
--     Duskwood" matches the Duskwood node through its Darkshire
--     alias), the zone agrees (the taxi name's zone part when it
--     carries one, else the player's current zone), and the node's
--     faction is the player's faction or Both, so an opened map
--     never records another faction's node;
--   * created fm_guide_ nodes, whose name field is also the zone,
--     record only when they sit in the presented node's zone and
--     their faction is the player's faction or Both (unchanged
--     from fix pass 8).
-- Limitations of the fallback: a zone holding two same-faction
-- fm_guide_ points records both when either is opened, and nodes
-- that share a name and a zone cannot be told apart by a taxi
-- label (in Moonglade, fm_11798 is Both faction and named
-- Moonglade, so it records alongside the player's faction twin).
-- Both close only when the client exposes a per node identifier.
function ApiCompat.RecordDiscoveredFlightNodes(flightPathsOut)
  if type(NumTaxiNodes) ~= "function" or type(flightPathsOut) ~= "table" then return 0 end
  local nodes = type(FG) == "table" and FG.Data and FG.Data.travel and FG.Data.travel.nodes
  if nodes == nil then return 0 end
  if type(TaxiNodeName) ~= "function" then return 0 end
  local ps = ApiCompat.GetPlayerState()
  local curZone = ps and ps.zoneId or nil
  local playerFaction = ps and ps.faction or nil
  local areaNames = type(FG) == "table" and FG.Data and FG.Data.zones and FG.Data.zones.area_names or {}
  local added = 0
  local function record(node)
    for _, reqId in ipairs(node.requires) do
      if not flightPathsOut[reqId] then
        flightPathsOut[reqId] = true
        added = added + 1
      end
    end
  end
  local function factionOk(node)
    local f = node.faction
    if f == nil or f == "" or f == "Both" then return true end
    return playerFaction ~= nil and f == playerFaction
  end
  local function locationMatches(node, loc)
    if string.lower(node.name or "") == loc then return true end
    if type(node.location_aliases) == "table" then
      for _, alias in ipairs(node.location_aliases) do
        if type(alias) == "string" and string.lower(alias) == loc then
          return true
        end
      end
    end
    return false
  end
  local function zoneIdForName(zoneNameLower)
    if zoneNameLower == nil or zoneNameLower == "" then return nil end
    for zid, nm in pairs(areaNames) do
      if type(nm) == "string" and string.lower(nm) == zoneNameLower then
        return zid
      end
    end
    return nil
  end
  local count = NumTaxiNodes() or 0
  for i = 1, count do
    local t = TaxiNodeGetType and TaxiNodeGetType(i)
    if t == "CURRENT" or t == "REACHABLE" then
      local loc, zoneName = splitTaxiName(safeSecret(TaxiNodeName(i)) or "")
      if loc ~= "" then
        local entryZone = zoneIdForName(zoneName)
        for nodeId, node in pairs(nodes) do
          if node.requires ~= nil and #node.requires > 0
              and (node.kind == nil or node.kind == "flight") then
            if type(nodeId) == "string"
                and string.sub(nodeId, 1, 9) == "fm_guide_" then
              local z = entryZone or curZone
              if t == "CURRENT" and curZone ~= nil then z = curZone end
              if z ~= nil and node.zone_id == z and factionOk(node) then
                record(node)
              end
            else
              local zoneOk = true
              if entryZone ~= nil then
                zoneOk = node.zone_id == entryZone
              elseif curZone ~= nil then
                zoneOk = node.zone_id == curZone
              end
              if zoneOk and factionOk(node) and locationMatches(node, loc) then
                record(node)
              end
            end
          end
        end
      end
    end
  end
  return added
end

-- Taxi destination lookup (fix pass 20, item 2): the index of
-- the presented taxi node that a travel node corresponds to, so
-- the UI can highlight the destination on the open taxi map.
-- The matching discipline is the one RecordDiscoveredFlightNodes
-- applies to regular nodes: the presented node's location part
-- equals, case-insensitively, the travel node's name or one of
-- its location_aliases; the zone agrees (the taxi name's zone
-- part when it carries one, mapped through the shipped area
-- names, else the player's current zone); and the node's
-- faction is the player's faction or Both. For the display
-- lookup, any presented node type (CURRENT, REACHABLE, DISTANT)
-- may be the destination: highlighting where a flight would go
-- is harmless even when the flight cannot be taken yet. A
-- caller that will act on the index, the TaxiHighlight
-- auto-take path, passes opts.reachableOnly, and then only a
-- REACHABLE node matches (fix pass 45, intake P1.5): a CURRENT
-- node is the one the player stands at and a DISTANT node is
-- undiscovered, so an automatic purchase must never fire on
-- either. Fail closed throughout: a missing API, a nil node,
-- or no match reads as nil, never an error and never a guess.
function ApiCompat.GetTaxiNodeIndexForNode(node, opts)
  if type(node) ~= "table" then return nil end
  if type(NumTaxiNodes) ~= "function" then return nil end
  if type(TaxiNodeName) ~= "function" then return nil end
  if type(TaxiNodeGetType) ~= "function" then return nil end
  local ps = ApiCompat.GetPlayerState()
  local curZone = ps and ps.zoneId or nil
  local playerFaction = ps and ps.faction or nil
  local areaNames = type(FG) == "table" and FG.Data and FG.Data.zones and FG.Data.zones.area_names or {}
  local function factionOk(n)
    local f = n.faction
    if f == nil or f == "" or f == "Both" then return true end
    return playerFaction ~= nil and f == playerFaction
  end
  local function locationMatches(n, loc)
    if string.lower(n.name or "") == loc then return true end
    if type(n.location_aliases) == "table" then
      for _, alias in ipairs(n.location_aliases) do
        if type(alias) == "string" and string.lower(alias) == loc then
          return true
        end
      end
    end
    return false
  end
  local function zoneIdForName(zoneNameLower)
    if zoneNameLower == nil or zoneNameLower == "" then return nil end
    for zid, nm in pairs(areaNames) do
      if type(nm) == "string" and string.lower(nm) == zoneNameLower then
        return zid
      end
    end
    return nil
  end
  if not factionOk(node) then return nil end
  local reachableOnly = type(opts) == "table"
    and opts.reachableOnly == true
  local count = NumTaxiNodes() or 0
  for i = 1, count do
    local t = TaxiNodeGetType(i)
    if (reachableOnly and t == "REACHABLE")
        or (not reachableOnly
          and (t == "CURRENT" or t == "REACHABLE"
            or t == "DISTANT")) then
      local loc, zoneName = splitTaxiName(safeSecret(TaxiNodeName(i)) or "")
      if loc ~= "" and locationMatches(node, loc) then
        local entryZone = zoneIdForName(zoneName)
        local zoneOk = true
        if entryZone ~= nil then
          zoneOk = node.zone_id == entryZone
        elseif curZone ~= nil then
          zoneOk = node.zone_id == curZone
        end
        if zoneOk then return i end
      end
    end
  end
  return nil
end

-- Take a taxi node by its presented index (fix pass 36): the
-- documented surface is the legacy global TakeTaxiNode(index),
-- which starts the flight to the node at that index on the open
-- taxi map. The call is pcall-guarded; when the global is
-- absent, the index is nil, or the call errors, this returns
-- false and no flight is started.
function ApiCompat.TakeTaxiNodeByIndex(index)
  if index == nil then return false end
  if type(TakeTaxiNode) ~= "function" then return false end
  local ok = pcall(TakeTaxiNode, index)
  return ok == true
end

function ApiCompat.GetLivePlayerPosition()
  if type(C_Map) ~= "table" or type(C_Map.GetBestMapForUnit) ~= "function" then
    return nil
  end
  local uiMapId = C_Map.GetBestMapForUnit("player")
  if uiMapId == nil then return nil end
  local pos = C_Map.GetPlayerMapPosition(uiMapId, "player")
  if pos == nil then return nil end
  local px, py = pos:GetXY()
  if px == nil or py == nil then return nil end
  return {
    -- Zone (fix pass 30, L5-05): an unmapped map yields a nil
    -- zone, never the uiMap id and never a fabricated 0 with real
    -- coordinates behind it. State.NoteFreshPosition already
    -- refuses a non-number zone, so the fresh-position note simply
    -- does not land until a mapped map is read.
    zoneId = ApiCompat.UiMapToArea(uiMapId),
    uiMapId = uiMapId,
    x = math.floor(px * 10000 + 0.5) / 100,
    y = math.floor(py * 10000 + 0.5) / 100,
  }
end

--- Compute true yard distance and world-space directional vector (dNorth, dWest)
--- between two points, using C_Map.GetWorldPosFromMapPos when available.
function ApiCompat.GetWorldDistanceAndVector(zoneA, xA, yA, zoneB, xB, yB)
  if zoneA == nil or xA == nil or yA == nil or zoneB == nil or xB == nil or yB == nil then
    return nil, nil, nil
  end
  if type(C_Map) == "table" and type(C_Map.GetWorldPosFromMapPos) == "function"
      and type(CreateVector2D) == "function" then
    local mapA = ApiCompat.AreaToUiMap(zoneA)
    local mapB = ApiCompat.AreaToUiMap(zoneB)
    if type(mapA) == "number" and type(mapB) == "number" then
      local cA, wA = C_Map.GetWorldPosFromMapPos(mapA, CreateVector2D(xA / 100, yA / 100))
      local cB, wB = C_Map.GetWorldPosFromMapPos(mapB, CreateVector2D(xB / 100, yB / 100))
      if cA ~= nil and cA == cB and wA ~= nil and wB ~= nil then
        -- World positions are Vector2D values: read them
        -- through the GetXY() accessor used everywhere else
        -- in this file, never raw fields (fix pass 18, api F8).
        local wAx, wAy = wA:GetXY()
        local wBx, wBy = wB:GetXY()
        if wAx ~= nil and wAy ~= nil and wBx ~= nil and wBy ~= nil then
          local dNorth = wBx - wAx
          local dWest = wBy - wAy
          return math.sqrt(dNorth * dNorth + dWest * dWest), dNorth, dWest
        end
      end
    end
  end
  if zoneA ~= zoneB then return nil, nil, nil end
  local scale = (type(FG) == "table" and FG.Tuning and FG.Tuning.mapUnitYards) or 10
  -- Same-zone fallback, per-axis zone dimensions (fix pass 19,
  -- item 4): when the shared FG.Distance helper and the shipped
  -- zone_dimensions data are both available, the yard distance
  -- comes from FG.Distance.Yards and the directional vector is
  -- derived from the same per-axis conversion it uses, so the
  -- arrow/compass direction stays consistent with the distance
  -- text. Without either, the flat mapUnitYards scale below is
  -- the result, exactly as before. Display side only: every
  -- consumer of this fallback is UI.
  local dims = type(FG) == "table" and FG.Data and FG.Data.zones
    and FG.Data.zones.zone_dimensions or nil
  if type(FG) == "table" and type(FG.Distance) == "table"
      and type(FG.Distance.Yards) == "function"
      and type(dims) == "table" then
    local rect = dims[zoneA] or dims[tostring(zoneA)]
    local xSpan = scale * 100
    local ySpan = xSpan
    if type(rect) == "table" then
      if type(rect.x_span) == "number" then xSpan = rect.x_span end
      if type(rect.y_span) == "number" then ySpan = rect.y_span end
    end
    local dWestD = -(xB - xA) / 100 * xSpan
    local dNorthD = -(yB - yA) / 100 * ySpan
    local okDist, dist = pcall(FG.Distance.Yards,
      zoneA, xA, yA, xB, yB, dims, FG.Tuning)
    if okDist and type(dist) == "number" then
      return dist, dNorthD, dWestD
    end
  end
  local dNorth = -(yB - yA) * scale
  local dWest = -(xB - xA) * scale
  return math.sqrt(dNorth * dNorth + dWest * dWest), dNorth, dWest
end

function ApiCompat.RegisterAddonPrefix()
  return ensurePrefix()
end

function ApiCompat.CanCompleteActiveQuest()
  return type(IsQuestCompletable) == "function" and IsQuestCompletable() == true
end

function ApiCompat.AbandonQuest(questId)
  if ApiCompat.IsInCombatLockdown() or questId == nil then return false end
  if type(C_QuestLog) == "table"
      and type(C_QuestLog.SetSelectedQuest) == "function"
      and type(C_QuestLog.SetAbandonQuest) == "function"
      and type(C_QuestLog.AbandonQuest) == "function" then
    C_QuestLog.SetSelectedQuest(questId)
    C_QuestLog.SetAbandonQuest()
    C_QuestLog.AbandonQuest()
    return true
  end
  -- Legacy abandon path (fix pass 10 Wave 4, arming corrected in
  -- fix pass 11): when the C_QuestLog surface is incomplete, fall
  -- back the way the legacy quest log snapshot reader does,
  -- scanning the log with the plain globals
  -- GetNumQuestLogEntries and GetQuestLogTitle to find the
  -- quest's log index. Selection alone does not arm an abandon:
  -- the legacy AbandonQuest global acts on the quest armed by
  -- SetAbandonQuest, so the found index is selected first and
  -- then armed through SetAbandonQuest. SetAbandonQuest is in
  -- the required-function guard below (fix pass 18, api F3):
  -- without the arming step the call would abandon nothing, or
  -- worse, a different quest armed earlier in the session, so
  -- a surface missing it fails closed instead of firing unarmed.
  -- Limitation: the legacy path cannot verify the abandon took
  -- effect, so the true returned here means the sequence ran,
  -- not that the quest is confirmed gone. Every global is
  -- guarded: when any part of the legacy surface is missing, or
  -- the quest is not in the log, the operation honestly cannot
  -- complete and this returns false.
  if type(GetNumQuestLogEntries) == "function"
      and type(GetQuestLogTitle) == "function"
      and type(SelectQuestLogEntry) == "function"
      and type(SetAbandonQuest) == "function"
      and type(AbandonQuest) == "function" then
    local numEntries = GetNumQuestLogEntries() or 0
    for i = 1, numEntries do
      local _, _, _, isHeader, _, _, _, entryQuestId =
        GetQuestLogTitle(i)
      local qid = safeSecret(entryQuestId)
      if not isHeader and qid == questId then
        SelectQuestLogEntry(i)
        SetAbandonQuest()
        AbandonQuest()
        return true
      end
    end
  end
  return false
end

-- Quest share support (fix pass 20, item 3): find a quest's
-- 1-based log index by id, preferring the modern C_QuestLog
-- surface when both of its readers exist and falling back to
-- the legacy GetQuestLogTitle scan otherwise. Guarded the
-- fp11 way: any absent surface or failed read yields nil.
function ApiCompat.GetQuestLogIndex(questId)
  if questId == nil then return nil end
  if type(C_QuestLog) == "table"
      and type(C_QuestLog.GetNumQuestLogEntries) == "function"
      and type(C_QuestLog.GetInfo) == "function" then
    local okCount, count = pcall(C_QuestLog.GetNumQuestLogEntries)
    if not okCount or type(count) ~= "number" then return nil end
    for i = 1, count do
      local okInfo, info = pcall(C_QuestLog.GetInfo, i)
      if not okInfo or type(info) ~= "table" then return nil end
      if not info.isHeader and not info.isHidden
          and safeSecret(info.questID) == questId then
        return i
      end
    end
    return nil
  end
  if type(GetNumQuestLogEntries) == "function"
      and type(GetQuestLogTitle) == "function" then
    local okCount, count = pcall(GetNumQuestLogEntries)
    if not okCount or type(count) ~= "number" then return nil end
    for i = 1, count do
      local okTitle, _, _, _, isHeader, _, _, _, entryQuestId =
        pcall(GetQuestLogTitle, i)
      if not okTitle then return nil end
      if not isHeader and safeSecret(entryQuestId) == questId then
        return i
      end
    end
    return nil
  end
  return nil
end

-- Whether the game will let the local player share a quest is
-- the game's call, never a guess: the modern IsPushableQuest
-- boolean where it exists, else the legacy GetQuestLogPushable
-- read (1 or boolean true when pushable, nil otherwise) at
-- the quest's log
-- index. With neither surface the answer is honestly unknown
-- and this returns nil.
function ApiCompat.CanShareQuest(questId)
  if questId == nil then return nil end
  if type(C_QuestLog) == "table"
      and type(C_QuestLog.IsPushableQuest) == "function" then
    local ok, pushable = pcall(C_QuestLog.IsPushableQuest, questId)
    if ok then return pushable == true end
  end
  if type(GetQuestLogPushable) == "function" then
    local index = ApiCompat.GetQuestLogIndex(questId)
    if index == nil then return false end
    local ok, pushable = pcall(GetQuestLogPushable, index)
    if ok then return pushable == 1 or pushable == true end
    return nil
  end
  return nil
end

-- Push the local player's quest to group members.
-- QuestLogPushQuest pushes the selected entry, so the quest
-- must be selected first: the modern surface is preferred,
-- mirroring AbandonQuest above, with the previous selection
-- saved through C_QuestLog.GetSelectedQuest where available
-- and restored after the push. The legacy
-- SelectQuestLogEntry(index) select is the fallback when the
-- C_QuestLog selection surface is absent. Runs only from an
-- explicit click; returns false when the quest is not in the
-- log or the push global is absent.
function ApiCompat.PushQuest(questId)
  if questId == nil then return false end
  local index = ApiCompat.GetQuestLogIndex(questId)
  if index == nil then return false end
  local restoreSelection = nil
  if type(C_QuestLog) == "table"
      and type(C_QuestLog.SetSelectedQuest) == "function" then
    if type(C_QuestLog.GetSelectedQuest) == "function" then
      local okPrev, prev = pcall(C_QuestLog.GetSelectedQuest)
      if okPrev and prev ~= nil then restoreSelection = prev end
    end
    pcall(C_QuestLog.SetSelectedQuest, questId)
  elseif type(SelectQuestLogEntry) == "function" then
    pcall(SelectQuestLogEntry, index)
  end
  local pushed = false
  if type(QuestLogPushQuest) == "function" then
    local ok = pcall(QuestLogPushQuest)
    pushed = ok == true
  end
  if restoreSelection ~= nil then
    pcall(C_QuestLog.SetSelectedQuest, restoreSelection)
  end
  return pushed
end

function ApiCompat.GetPartyLeaderName()
  -- Secret-value discipline (fix pass 48, Opus intake V1):
  -- UnitIsGroupLeader is secret-annotated on this client, and
  -- a secret return is truthy, so the old bare truthiness
  -- test named the local player leader whenever their own
  -- read came back secret, even when a party member actually
  -- led. Both reads go through pcall + safeSecret and only a
  -- plain true counts, the same discipline IsGroupLeaderOrSolo
  -- applies to its leader read.
  -- Guardedness (fix pass 49, deep review 7 F1): the sibling
  -- reads in this function get the same discipline. UnitName
  -- is secret-annotated too, and safeSecret on the return
  -- does nothing when the call itself raises, so the name,
  -- existence and group count reads are all pcall wrapped.
  -- A failed or secret name read names nobody; a failed or
  -- secret existence read skips the slot; a failed, secret
  -- or absent group count reads as no roster to scan, the
  -- same nil the absent global has always produced here.
  local function isLeader(unit)
    if type(UnitIsGroupLeader) ~= "function" then
      return false
    end
    local ok, v = pcall(UnitIsGroupLeader, unit)
    if not ok then return false end
    return safeSecret(v) == true
  end
  local function unitName(unit)
    if type(UnitName) ~= "function" then return nil end
    local ok, name = pcall(UnitName, unit)
    if not ok then return nil end
    return safeSecret(name)
  end
  local function unitExists(unit)
    if type(UnitExists) ~= "function" then return true end
    local ok, v = pcall(UnitExists, unit)
    if not ok then return false end
    v = safeSecret(v)
    return v ~= nil and v ~= false
  end
  if isLeader("player") then
    return unitName("player")
  end
  local count = nil
  if type(GetNumGroupMembers) == "function" then
    local ok, rawCount = pcall(GetNumGroupMembers)
    if ok then
      rawCount = safeSecret(rawCount)
      if type(rawCount) == "number" then count = rawCount end
    end
  end
  if count ~= nil and count > 0 then
    for i = 1, math.min(count, 4) do
      local unit = "party" .. i
      if unitExists(unit) and isLeader(unit) then
        return unitName(unit)
      end
    end
  end
  return nil
end

-- Target name (fix pass 36): the documented surface is
-- UnitName("target"), read through safeSecret like the sibling
-- unit reads above. Returns the target's name, or nil when the
-- global is absent, the call errors, there is no target, or the
-- name does not read as a non-empty string.
function ApiCompat.GetTargetName()
  if type(UnitName) ~= "function" then return nil end
  local ok, name = pcall(UnitName, "target")
  if not ok then return nil end
  name = safeSecret(name)
  if type(name) ~= "string" or name == "" then return nil end
  return name
end

-- Whether the player can attack the current target (fix pass
-- 39, R14): the documented surfaces are
-- UnitCanAttack("player", "target"), which answers directly,
-- and UnitReaction("target", "player"), whose scale runs 1 to
-- 3 for hostile, 4 for neutral, and 5 to 8 for friendly.
-- UnitCanAttack is preferred where it exists; the reaction
-- read is the fallback. Both calls are pcall-guarded. Returns
-- true only when a read proves the target attackable or
-- hostile; when neither surface can prove it, including when
-- both are absent, this returns false, never a guessed yes.
function ApiCompat.IsTargetAttackable()
  if type(UnitCanAttack) == "function" then
    local ok, canAttack = pcall(UnitCanAttack, "player", "target")
    if ok then
      -- Fix pass 45 (intake 2.4(i)): route the result through
      -- safeSecret like the UnitReaction fallback below. A
      -- secret result proves nothing, so the fallback read
      -- decides instead of a raw comparison answering false.
      canAttack = safeSecret(canAttack)
      if canAttack ~= nil then return canAttack == true end
    end
  end
  if type(UnitReaction) == "function" then
    local ok, reaction = pcall(UnitReaction, "target", "player")
    if ok then
      reaction = safeSecret(reaction)
      if type(reaction) == "number" then return reaction <= 3 end
    end
  end
  return false
end

-- Target raid marker index (fix pass 36): the documented
-- surface is GetRaidTargetIndex("target"), which returns the
-- marker index set on the target, or 0 when no marker is set.
-- Returns the index as a number, or nil when the global is
-- absent, the call errors, or no marker is set (a 0 or
-- non-number read is no marker, never a guessed index).
function ApiCompat.GetTargetRaidIndex()
  if type(GetRaidTargetIndex) ~= "function" then return nil end
  local ok, index = pcall(GetRaidTargetIndex, "target")
  if not ok then return nil end
  index = safeSecret(index)
  if type(index) ~= "number" or index == 0 then return nil end
  return index
end

-- There is deliberately no plain-code raid marker setter in
-- this file, and there is no marking anywhere else in the
-- guide either (marker fallback, Nov 26, 2026). The setter
-- this wrapper used to expose called the restricted marker
-- global from ordinary addon code, and on this client that
-- call is blocked with the action-forbidden dialog regardless
-- of combat state: the function is declared with
-- HasRestrictions for this build
-- (RaidMarkersDocumentation.lua:113 in the pinned catalog),
-- and the owner's live test on Nov 26 produced the dialog on
-- a single out-of-combat Target-button click. pcall cannot
-- intercept that block, and neither could the fix pass 44
-- combat gate: the restriction is on the execution context,
-- not the moment. The marker hotfix then moved the call into
-- the Target button's secure macro as a script line, and the
-- owner's live test of that build the same day reported the
-- same issue, so the in-macro route is closed here too. The
-- guide does not mark: the button targets, the Init hint
-- reminds, and the player marks by hand. The legacy fallback
-- global the old wrapper tried second is not declared
-- anywhere in the pinned catalog for this build. The read
-- surface above (GetTargetRaidIndex) is unrestricted and
-- stays.

-- Group leadership or solo (fix pass 36): the documented
-- surfaces are GetNumGroupMembers(), which returns 0 when the
-- player is not in a group, and UnitIsGroupLeader("player").
-- Returns true when the group count reads as 0 (solo) or the
-- leader read proves leadership; when neither surface can prove
-- either fact, including when both surfaces are absent, this
-- returns false, never a claim of leadership that was not read.
function ApiCompat.IsGroupLeaderOrSolo()
  if type(GetNumGroupMembers) == "function" then
    local okCount, count = pcall(GetNumGroupMembers)
    if okCount and type(count) == "number" and count == 0 then
      return true
    end
  end
  if type(UnitIsGroupLeader) == "function" then
    local ok, isLeader = pcall(UnitIsGroupLeader, "player")
    -- Fix pass 49 (deep review 7 F3): the return is
    -- secret-annotated, so route it through safeSecret
    -- before the comparison, exactly as the isLeader
    -- helper in GetPartyLeaderName does. Only a plain
    -- true counts; a secret true proves nothing here.
    if ok and safeSecret(isLeader) == true then return true end
  end
  return false
end

-- Group member count (fix pass 39, R15): the documented
-- surface is GetNumGroupMembers(), which counts the whole
-- group including the player and returns 0 when the player
-- is not in a group. The read is pcall-guarded in the same
-- style as IsGroupLeaderOrSolo above. Returns the count as a
-- number, or nil when the surface is absent, the call
-- errors, or the value does not read as a number: an
-- unreadable count is unknown, never a guessed size.
function ApiCompat.GetGroupMemberCount()
  if type(GetNumGroupMembers) ~= "function" then return nil end
  local ok, count = pcall(GetNumGroupMembers)
  if not ok then return nil end
  count = safeSecret(count)
  if type(count) ~= "number" then return nil end
  return count
end

function ApiCompat.IsOnTaxi()
  return type(UnitOnTaxi) == "function" and UnitOnTaxi("player") == true
end

function ApiCompat.IsInDungeonInstance()
  if type(IsInInstance) == "function" then
    local inInst, instType = IsInInstance()
    return inInst == true and (instType == "party" or instType == "raid")
  end
  return false
end

-- Numeric addon-message results (fix pass 39, R04): on the
-- C_ChatInfo surface these calls answer with a number, not a
-- boolean. SendAddonMessage returns an
-- Enum.SendAddonMessageResult (Success = 0; every other value,
-- such as InvalidPrefix or ChannelThrottle, is a refusal), and
-- RegisterAddonMessagePrefix returns an
-- Enum.RegisterAddonMessagePrefixResult (Success = 0,
-- DuplicatePrefix = 1, InvalidPrefix = 2, MaxPrefixes = 3).
-- The legacy globals document a boolean result instead. The
-- decoders below are the whole contract: a send is accepted
-- only on numeric 0 or boolean true, and a registration is
-- usable only on numeric 0, numeric 1 (DuplicatePrefix: the
-- prefix is registered, so sends can use it), or boolean true.
-- Every other return, including false and nil, is a refusal,
-- so a numeric failure code can no longer pass a ~= false
-- test and read as accepted.
local function sendResultAccepted(result)
  return result == true or result == 0
end

local function registerResultUsable(result)
  return result == true or result == 0 or result == 1
end

ensurePrefix = function()
  if prefixRegistered then return true end
  if type(C_ChatInfo) == "table"
      and type(C_ChatInfo.RegisterAddonMessagePrefix) == "function" then
    prefixRegistered = registerResultUsable(
      C_ChatInfo.RegisterAddonMessagePrefix(ADDON_PREFIX))
    return prefixRegistered
  end
  if type(RegisterAddonMessagePrefix) == "function" then
    -- Honor the documented boolean result the same way the
    -- C_ branch above does (fix pass 18, api F10), through the
    -- shared decoder (fix pass 39, R04).
    prefixRegistered = registerResultUsable(
      RegisterAddonMessagePrefix(ADDON_PREFIX))
    return prefixRegistered
  end
  return false
end

function ApiCompat.SendPartyMessage(payloadString)
  if type(payloadString) ~= "string" then return false end
  ensurePrefix()
  local channel = "PARTY"
  if type(IsInGroup) == "function" then
    if LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then
      channel = "INSTANCE_CHAT"
    elseif not IsInGroup() then
      return false
    end
  end
  if type(C_ChatInfo) == "table" and type(C_ChatInfo.SendAddonMessage) == "function" then
    return sendResultAccepted(
      C_ChatInfo.SendAddonMessage(ADDON_PREFIX, payloadString, channel))
  elseif type(SendAddonMessage) == "function" then
    SendAddonMessage(ADDON_PREFIX, payloadString, channel)
    return true
  end
  return false
end

function ApiCompat.SendWhisperMessage(partnerName, payloadString)
  if type(partnerName) ~= "string" or type(payloadString) ~= "string" then
    return false
  end
  ensurePrefix()
  if type(C_ChatInfo) == "table" and type(C_ChatInfo.SendAddonMessage) == "function" then
    return sendResultAccepted(C_ChatInfo.SendAddonMessage(
      ADDON_PREFIX, payloadString, "WHISPER", partnerName))
  elseif type(SendAddonMessage) == "function" then
    SendAddonMessage(ADDON_PREFIX, payloadString, "WHISPER", partnerName)
    return true
  end
  return false
end

function ApiCompat.IsInCombatLockdown()
  if type(InCombatLockdown) == "function" then
    return InCombatLockdown() == true
  end
  return false
end

function ApiCompat.GetTimeSeconds()
  if type(GetTime) == "function" then
    return GetTime()
  end
  return 0
end

-- Server time (corrective pass 5 closure, D10): the one
-- clock both clients share. GetServerTime is pinned for
-- this client in the Forever API catalog
-- (wow-api-settings-system, SystemTimeDocumentation.lua,
-- Forever target; returns epoch seconds). It exists ONLY
-- for cross-client measurements (the position sample
-- stamp): every local elapsed-time calculation keeps
-- GetTimeSeconds above, whose uptime origin is per-client
-- and therefore meaningless across clients. Nil when the
-- surface is unavailable, so callers can fall back to
-- "unknown" instead of fabricating a stamp.
function ApiCompat.GetServerTimeSeconds()
  if type(GetServerTime) == "function" then
    local t = GetServerTime()
    if type(t) == "number" then return t end
  end
  return nil
end

-- ---------------------------------------------------------------------------
-- Live Client Helpers (Navigation, Corpse Run, Automation, Secure Buttons)
-- ---------------------------------------------------------------------------

function ApiCompat.IsShiftPaused()
  return type(IsShiftKeyDown) == "function" and IsShiftKeyDown() == true
end

function ApiCompat.GetPlayerFacing()
  if type(GetPlayerFacing) == "function" then
    return GetPlayerFacing()
  end
  return nil
end

function ApiCompat.IsPlayerDeadOrGhost()
  if type(UnitIsDeadOrGhost) == "function" then
    return UnitIsDeadOrGhost("player") == true
  end
  return false
end

-- Optional death skips require an affirmative read of the game
-- rules, group, quest timers and current map. Never infer a release
-- destination from the closest cemetery. Secret values, exceptions
-- and absent APIs all withhold the hint, including on older clients.
local function skipPoint(vector, zone)
  vector = safeSecret(vector)
  if not vector then return nil end
  local x,y = vector:GetXY()
  x,y = safeSecret(x),safeSecret(y)
  if type(x) == "number" and x > 0 and x < 1 and type(y) == "number" and y > 0 and y < 1 then
    return {zoneId=zone, x=x*100, y=y*100}
  end
end

local function readDeathSkip(extended)
  if not C_GameRules or type(C_GameRules.IsHardcoreActive) ~= "function"
      or safeSecret(C_GameRules.IsHardcoreActive()) ~= false then
    return nil,"Hardcore is active or cannot be ruled out."
  end
  local level = safeSecret(UnitLevel("player"))
  if type(level) ~= "number" or not (level >= 1 and level <= (extended and 59 or 9) and level % 1 == 0) then
    return nil,extended and "Only available while leveling." or "Only available at levels 1 to 9."
  end
  if ApiCompat.GetGroupMemberCount() ~= 0 then return nil,"Requires confirmed solo play." end
  if safeSecret(IsInInstance()) ~= false or safeSecret(UnitOnTaxi("player")) ~= false
      or safeSecret(UnitIsPVP("player")) ~= false or safeSecret(UnitAffectingCombat("player")) ~= false
      or safeSecret(IsFalling("player")) ~= false or safeSecret(IsFlying("player")) ~= false
      or safeSecret(IsMounted()) ~= false then
    return nil,"Only available on foot outdoors, outside combat and PvP."
  end
  local timers = safeSecret(C_QuestLog.GetQuestTimers())
  if type(timers) ~= "table" or next(timers) ~= nil then
    return nil,"A quest timer is running or cannot be ruled out."
  end
  local dead,ghost = safeSecret(UnitIsDeadOrGhost("player")),safeSecret(UnitIsGhost("player"))
  if type(dead) ~= "boolean" or type(ghost) ~= "boolean" or (ghost and not dead) then
    return nil,"Life state unknown."
  end
  if not dead and safeSecret(IsResting()) ~= false then return nil,"Rest area or unknown rest state." end
  local map = safeSecret(C_Map.GetBestMapForUnit("player"))
  local zone = type(map) == "number" and ApiCompat.UiMapToArea(map)
  if not zone or ApiCompat.AreaToUiMap(zone) ~= map then return nil,"No matching outdoor map." end
  local here = skipPoint(C_Map.GetPlayerMapPosition(map,"player"),zone)
  if not here then return nil,"Position unavailable." end
  if ghost then
    local corpse = skipPoint(C_DeathInfo.GetCorpseMapPosition(map),zone)
    if not corpse then return nil,"No corpse position on this map." end
    return {phase="ghost",level=level,origin=corpse,release=here}
  end
  local release = C_DeathInfo and type(C_DeathInfo.GetDeathReleasePosition) == "function"
    and skipPoint(C_DeathInfo.GetDeathReleasePosition(map),zone)
  if not release then return nil,"The client has no release point on this map." end
  return {phase=dead and "dead" or "alive",level=level,origin=here,release=release}
end

function ApiCompat.GetDeathSkipContext(extended)
  local ok,value,why = pcall(readDeathSkip,extended==true)
  if not ok then return nil,"The client did not allow all required reads." end
  return value,why
end

function ApiCompat.GetCorpsePosition()
  if type(C_Map) ~= "table" or type(C_DeathInfo) ~= "table"
      or type(C_Map.GetBestMapForUnit) ~= "function"
      or type(C_DeathInfo.GetCorpseMapPosition) ~= "function" then
    return nil
  end
  local uiMapId = C_Map.GetBestMapForUnit("player")
  if uiMapId == nil then return nil end
  local pos = C_DeathInfo.GetCorpseMapPosition(uiMapId)
  if pos ~= nil then
    local x, y = pos:GetXY()
    if x ~= nil and y ~= nil then
      return {
        zoneId = ApiCompat.UiMapToArea(uiMapId),
        uiMapId = uiMapId,
        x = x * 100,
        y = y * 100,
      }
    end
  end
  return nil
end

-- Minimap view radius in yards (fix pass 39, intake R10):
-- how far from the player the minimap edge sits at the
-- current zoom, which is what a world distance must be
-- divided by to project onto minimap pixels. Preferred
-- surface: C_Minimap.GetViewRadius(), the client's own
-- radius read (the surface HereBeDragons-Pins prefers where
-- it exists), pcall-guarded. Fallback: Minimap:GetZoom()
-- mapped through the per-zoom diameter table in yards from
-- the same HereBeDragons convention, halved to a radius;
-- indoor and outdoor zooms cover different ground, told
-- apart by the minimapZoom CVar holding the outdoor zoom
-- (when it equals the current zoom, the view is the outdoor
-- one). Returns the radius as a number, or nil when no
-- surface reads: callers fall back to their own default
-- rather than a guessed radius.
local MINIMAP_VIEW_DIAMETERS = {
  outdoor = {
    [0] = 466 + 2 / 3, [1] = 400, [2] = 333 + 1 / 3,
    [3] = 266 + 2 / 3, [4] = 200, [5] = 133 + 1 / 3,
  },
  indoor = {
    [0] = 300, [1] = 240, [2] = 180,
    [3] = 120, [4] = 80, [5] = 50,
  },
}

function ApiCompat.GetMinimapViewRadius()
  if type(C_Minimap) == "table"
      and type(C_Minimap.GetViewRadius) == "function" then
    local ok, radius = pcall(C_Minimap.GetViewRadius)
    if ok then
      radius = safeSecret(radius)
      if type(radius) == "number" and radius > 0 then
        return radius
      end
    end
  end
  if Minimap ~= nil and type(Minimap.GetZoom) == "function"
      and type(GetCVar) == "function" then
    local okZoom, zoom = pcall(function() return Minimap:GetZoom() end)
    local okCVar, zoomCVar = pcall(GetCVar, "minimapZoom")
    if okZoom and okCVar then
      zoom = safeSecret(zoom)
      local outdoor = tonumber(safeSecret(zoomCVar)) == zoom
      local diameters = outdoor and MINIMAP_VIEW_DIAMETERS.outdoor
        or MINIMAP_VIEW_DIAMETERS.indoor
      local diameter = type(zoom) == "number" and diameters[zoom] or nil
      if type(diameter) == "number" and diameter > 0 then
        return diameter / 2
      end
    end
  end
  return nil
end

function ApiCompat.SetNativeWaypoint(zoneId, x, y)
  if type(C_Map) ~= "table" or type(C_Map.SetUserWaypoint) ~= "function"
      or type(UiMapPoint) ~= "table" then
    return false
  end
  if zoneId == nil or x == nil or y == nil then return false end
  local uiMapId = ApiCompat.AreaToUiMap(zoneId)
  if type(uiMapId) ~= "number" or type(C_Map.CanSetUserWaypointOnMap) == "function"
      and not C_Map.CanSetUserWaypointOnMap(uiMapId) then
    return false
  end
  local pt = UiMapPoint.CreateFromCoordinates(uiMapId, x / 100, y / 100)
  -- Result and pcall discipline (fix pass 18, api F7):
  -- C_Map.SetUserWaypoint returns a success boolean, and that
  -- boolean is this function's result - a rejected waypoint is
  -- not reported as set. The supertrack call is pcall'd: it is
  -- fail-silent/protected on this client, and its error must
  -- never propagate into the caller.
  local okSet, setResult = pcall(C_Map.SetUserWaypoint, pt)
  if not okSet or setResult == false then return false end
  if type(C_SuperTrack) == "table"
      and type(C_SuperTrack.SetSuperTrackedUserWaypoint) == "function" then
    pcall(C_SuperTrack.SetSuperTrackedUserWaypoint, true)
  end
  return true
end

function ApiCompat.ClearNativeWaypoint()
  if type(C_Map) == "table" and type(C_Map.ClearUserWaypoint) == "function" then
    C_Map.ClearUserWaypoint()
  end
end

function ApiCompat.GetPartyMemberInfo()
  local members = {}
  if type(GetNumGroupMembers) ~= "function" or GetNumGroupMembers() == 0 then
    return members
  end
  local classMap = {
    WARRIOR = "Warrior", PALADIN = "Paladin", HUNTER = "Hunter",
    ROGUE = "Rogue", PRIEST = "Priest", DEATHKNIGHT = "DeathKnight",
    SHAMAN = "Shaman", MAGE = "Mage", WARLOCK = "Warlock",
    MONK = "Monk", DRUID = "Druid", DEMONHUNTER = "DemonHunter",
    EVOKER = "Evoker",
  }
  local count = GetNumGroupMembers()
  for i = 1, math.min(count, 4) do
    local unit = "party" .. i
    -- Member-existence guard: a roster slot whose unit does not
    -- exist (mid roster update, disconnected member) is skipped,
    -- never indexed for name, level, class, or position.
    -- Fix pass 45 (intake 2.4(iv)): the existence and level
    -- reads get the house discipline, pcall plus safeSecret,
    -- like the sibling unit reads in this file. An erroring or
    -- secret existence read proves nothing, so the slot is
    -- skipped; an erroring or secret level read falls back to
    -- 1, the fallback this reader has always used.
    local exists = false
    if type(UnitExists) == "function" then
      local okExists, rawExists = pcall(UnitExists, unit)
      if okExists then exists = safeSecret(rawExists) == true end
    end
    if exists then
      -- Fix pass 49 (deep review 7 F2): the remaining reads
      -- in this loop get the fp45 discipline too. A failed
      -- name read leaves the name nil, so the slot is
      -- skipped by the gate below; a failed map or position
      -- read leaves the member without coordinates; a
      -- failed class read leaves the class fields unset.
      local name = nil
      if type(UnitName) == "function" then
        local okName, rawName = pcall(UnitName, unit)
        if okName then name = safeSecret(rawName) end
      end
      if name ~= nil then
        local mapId = nil
        if type(C_Map) == "table"
            and type(C_Map.GetBestMapForUnit) == "function" then
          local okMap, rawMap = pcall(C_Map.GetBestMapForUnit, unit)
          if okMap then mapId = safeSecret(rawMap) end
        end
        local x, y = nil, nil
        if mapId ~= nil and type(C_Map.GetPlayerMapPosition) == "function" then
          local okPos, pos = pcall(C_Map.GetPlayerMapPosition, mapId, unit)
          if okPos and pos ~= nil then
            local okXY, px, py = pcall(function() return pos:GetXY() end)
            if okXY and px and py then x, y = px * 100, py * 100 end
          end
        end
        local classFile = nil
        if type(UnitClass) == "function" then
          local okClass, _, cf = pcall(UnitClass, unit)
          if okClass then classFile = cf end
        end
        local level = 1
        if type(UnitLevel) == "function" then
          local okLevel, rawLevel = pcall(UnitLevel, unit)
          if okLevel then
            rawLevel = safeSecret(rawLevel)
            if rawLevel ~= nil then level = rawLevel or 1 end
          end
        end
        members[#members + 1] = {
          unit = unit,
          name = name,
          level = level,
          class = classMap[classFile or ""] or classFile,
          zoneId = ApiCompat.UiMapToArea(mapId),
          x = x,
          y = y,
        }
      end
    end
  end
  return members
end

function ApiCompat.GetActiveQuestId()
  if type(GetQuestID) == "function" then
    return safeSecret(GetQuestID())
  end
  return nil
end

function ApiCompat.AcceptActiveQuest()
  if type(AcceptQuest) == "function" then
    AcceptQuest()
    return true
  end
  return false
end

-- Active quest auto accept flag (fix pass 36): the documented
-- surface is the legacy global QuestGetAutoAccept(), which
-- returns true when the quest currently offered accepts itself
-- without a click. Returns that boolean, or false when the
-- global is absent or the call errors: no auto accept is the
-- honest default, never a guessed true.
function ApiCompat.IsActiveQuestAutoAccept()
  if type(QuestGetAutoAccept) == "function" then
    local ok, autoAccept = pcall(QuestGetAutoAccept)
    if ok then return autoAccept == true end
  end
  return false
end

-- Decline the active quest (fix pass 36): the documented
-- surface is the legacy global DeclineQuest(), which declines
-- the quest currently offered, mirroring AcceptActiveQuest's
-- shape above with the call pcall-guarded. Returns true when
-- the call was made without error, or false when the global is
-- absent or the call errors.
function ApiCompat.DeclineActiveQuest()
  if type(DeclineQuest) == "function" then
    local ok = pcall(DeclineQuest)
    return ok == true
  end
  return false
end

function ApiCompat.CompleteActiveQuest()
  if type(CompleteQuest) == "function" then
    CompleteQuest()
    return true
  end
  return false
end

function ApiCompat.GetQuestRewardCandidates()
  if type(GetNumQuestChoices) ~= "function" then return 0, {} end
  local n = GetNumQuestChoices() or 0
  local list = {}
  for i = 1, n do
    local link = type(GetQuestItemLink) == "function" and GetQuestItemLink("choice", i) or nil
    local _, _, _, _, isUsable = nil, nil, nil, nil, true
    if type(GetQuestItemInfo) == "function" then
      local _, _, _, _, usable = GetQuestItemInfo("choice", i)
      isUsable = usable == true
    end
    local ilvl, vendor = 0, 0
    -- Item record (fix pass 18, api F5): C_Item.GetItemInfo is
    -- the fallback when the legacy global is absent; it returns
    -- the same positional list, so itemLevel is fourth and
    -- sellPrice eleventh on either surface.
    local itemInfoFn = nil
    if type(GetItemInfo) == "function" then
      itemInfoFn = GetItemInfo
    elseif type(C_Item) == "table"
        and type(C_Item.GetItemInfo) == "function" then
      itemInfoFn = C_Item.GetItemInfo
    end
    if link ~= nil and itemInfoFn ~= nil then
      local _, _, _, itemLevel, _, _, _, _, _, _, sellPrice =
        itemInfoFn(link)
      ilvl = itemLevel or 0
      vendor = sellPrice or 0
    end
    list[#list + 1] = {
      index = i,
      isUsable = isUsable,
      ilvl = ilvl,
      vendorCopper = vendor,
    }
  end
  return n, list
end

function ApiCompat.FinishActiveQuest(choiceIndex)
  if type(GetQuestReward) == "function" then
    GetQuestReward(choiceIndex or 0)
    return true
  end
  return false
end

-- Bag scan (fix pass 35): every occupied bag slot's item name
-- and link, bags 0 to 4, feeding the quest starter alert. The
-- container surface prefers C_Container (GetContainerNumSlots /
-- GetContainerItemLink) and falls back to the legacy globals of
-- the same names; every call is pcall-guarded. The item name
-- comes from the link's bracket text (|h[name]|h); when a link
-- carries no bracket text, the name falls back to GetItemInfo /
-- C_Item.GetItemInfo on the link, whose first return is the
-- item name. Empty slots and items whose name does not resolve
-- are skipped, and no container surface at all yields an empty
-- list, never an error.
function ApiCompat.ScanBagItems()
  local out = {}
  local numSlotsFn, itemLinkFn = nil, nil
  if type(C_Container) == "table"
      and type(C_Container.GetContainerNumSlots) == "function"
      and type(C_Container.GetContainerItemLink) == "function" then
    numSlotsFn = C_Container.GetContainerNumSlots
    itemLinkFn = C_Container.GetContainerItemLink
  elseif type(GetContainerNumSlots) == "function"
      and type(GetContainerItemLink) == "function" then
    numSlotsFn = GetContainerNumSlots
    itemLinkFn = GetContainerItemLink
  end
  if numSlotsFn == nil then return out end
  for bag = 0, 4 do
    local okCount, slots = pcall(numSlotsFn, bag)
    if okCount and type(slots) == "number" then
      for slot = 1, slots do
        local okLink, link = pcall(itemLinkFn, bag, slot)
        if okLink and type(link) == "string" and link ~= "" then
          local name = string.match(link, "|h%[(.-)%]|h")
          if name == nil or name == "" then
            name = nil
            local infoFn = nil
            if type(GetItemInfo) == "function" then
              infoFn = GetItemInfo
            elseif type(C_Item) == "table"
                and type(C_Item.GetItemInfo) == "function" then
              infoFn = C_Item.GetItemInfo
            end
            if infoFn ~= nil then
              local okInfo, itemName = pcall(infoFn, link)
              if okInfo and type(itemName) == "string"
                  and itemName ~= "" then
                name = itemName
              end
            end
          end
          if name ~= nil and name ~= "" then
            name = safeSecret(name)
            if type(name) == "string" then
              out[#out + 1] = { name = name, link = link }
            end
          end
        end
      end
    end
  end
  return out
end

-- Bag-only observations for local deliveries. Read the stack itself
-- so banked items, equipped gear and spell charges cannot contribute.
-- No item names, tooltips, sale prices or saved inventory are needed.
local function readCarriedItems()
  if ApiCompat.GetGroupMemberCount() ~= 0 or not C_Container then return end
  local counts = {}
  for bag = 0, 4 do
    local n = safeSecret(C_Container.GetContainerNumSlots(bag))
    if type(n) ~= "number" or n < 0 or n > 128 or n % 1 ~= 0 then return end
    for slot = 1, n do
      local info = safeSecret(C_Container.GetContainerItemInfo(bag, slot))
      if info and safeSecret(info.isLocked) == false then
        local id, count = safeSecret(info.itemID), safeSecret(info.stackCount)
        if type(id) == "number" and id > 0 and id % 1 == 0
            and type(count) == "number" and count > 0 and count % 1 == 0 then
          counts[id] = (counts[id] or 0) + count
        end
      end
    end
  end
  return counts
end

function ApiCompat.GetCarriedItems()
  local ok, counts = pcall(readCarriedItems)
  if ok then return counts end
end

-- Detailed bag scan (fix pass 36): every occupied bag slot,
-- bags 0 to 4, with the fields the merchant and inventory
-- consumers need: bag, slot, link, name, quality, count, and
-- sellPrice. The container info surface prefers
-- C_Container.GetContainerItemInfo(bag, slot), which returns a
-- table carrying itemLink, quality, and itemCount (stackCount
-- on some clients), read defensively field by field; the
-- legacy GetContainerItemInfo(bag, slot) global is the
-- fallback, with positional returns texture, itemCount, locked,
-- quality, readable, lootable, itemLink, isFiltered, noValue,
-- itemID. The slot count surface prefers
-- C_Container.GetContainerNumSlots with the legacy
-- GetContainerNumSlots global as fallback, as in ScanBagItems
-- above. The item name comes from the link's bracket text
-- (|h[name]|h), with a GetItemInfo / C_Item.GetItemInfo
-- fallback on the link, exactly as ScanBagItems does; the sell
-- price is the eleventh return of that same item info read on
-- the link. The locked state rides along as isLocked (fix
-- pass 37): the C_Container info table's isLocked field, or
-- the legacy locked return; it stays nil when neither surface
-- reports it as a boolean. The no-value state rides along as
-- hasNoValue (fix pass 39, R13): the C_Container info table's
-- hasNoValue field, read defensively because the exact client
-- field name cannot be verified from this tree, or the legacy
-- noValue return; it stays nil when neither surface reports
-- it as a boolean. Every call is pcall-guarded. A
-- field that does not read stays nil: quality and sellPrice
-- are nil when unreadable, never guessed, and no container
-- surface at all yields an empty list, never an error.
function ApiCompat.GetBagItemsDetailed()
  local out = {}
  local numSlotsFn = nil
  if type(C_Container) == "table"
      and type(C_Container.GetContainerNumSlots) == "function" then
    numSlotsFn = C_Container.GetContainerNumSlots
  elseif type(GetContainerNumSlots) == "function" then
    numSlotsFn = GetContainerNumSlots
  end
  local hasCInfo = type(C_Container) == "table"
    and type(C_Container.GetContainerItemInfo) == "function"
  local hasLegacyInfo = type(GetContainerItemInfo) == "function"
  if numSlotsFn == nil or (not hasCInfo and not hasLegacyInfo) then
    return out
  end
  for bag = 0, 4 do
    local okCount, slots = pcall(numSlotsFn, bag)
    if okCount and type(slots) == "number" then
      for slot = 1, slots do
        local link, quality, count, locked, noValue =
          nil, nil, nil, nil, nil
        if hasCInfo then
          local okInfo, info =
            pcall(C_Container.GetContainerItemInfo, bag, slot)
          if okInfo and type(info) == "table" then
            link = safeSecret(info.itemLink or info.hyperlink)
            quality = safeSecret(info.quality)
            count = safeSecret(info.itemCount or info.stackCount)
            locked = safeSecret(info.isLocked)
            noValue = safeSecret(info.hasNoValue)
          end
        else
          local okInfo, _, itemCount, itemLocked, itemQuality,
            _, _, itemLink, _, itemNoValue =
            pcall(GetContainerItemInfo, bag, slot)
          if okInfo then
            link = safeSecret(itemLink)
            quality = safeSecret(itemQuality)
            count = safeSecret(itemCount)
            locked = safeSecret(itemLocked)
            noValue = safeSecret(itemNoValue)
          end
        end
        if locked == 1 then locked = true end
        if type(locked) ~= "boolean" then locked = nil end
        if noValue == 1 then noValue = true end
        if type(noValue) ~= "boolean" then noValue = nil end
        if type(link) == "string" and link ~= "" then
          local name = string.match(link, "|h%[(.-)%]|h")
          if name == "" then name = nil end
          local sellPrice = nil
          local infoFn = nil
          if type(GetItemInfo) == "function" then
            infoFn = GetItemInfo
          elseif type(C_Item) == "table"
              and type(C_Item.GetItemInfo) == "function" then
            infoFn = C_Item.GetItemInfo
          end
          if infoFn ~= nil then
            local okInfo, itemName, _, _, _, _, _, _, _, _, _,
              sell = pcall(infoFn, link)
            if okInfo then
              if name == nil and type(itemName) == "string"
                  and itemName ~= "" then
                name = itemName
              end
              sell = safeSecret(sell)
              if type(sell) == "number" then sellPrice = sell end
            end
          end
          if type(name) == "string" then
            name = safeSecret(name)
          end
          if type(name) ~= "string" then name = nil end
          if type(quality) ~= "number" then quality = nil end
          if type(count) ~= "number" then count = nil end
          out[#out + 1] = {
            bag = bag, slot = slot, link = link, name = name,
            quality = quality, count = count,
            sellPrice = sellPrice, isLocked = locked,
            hasNoValue = noValue,
          }
        end
      end
    end
  end
  return out
end

-- Sell one bag slot at an open merchant (fix pass 36): the
-- documented surface is C_Container.UseContainerItem(bag,
-- slot) where present, which uses the item in that slot and so
-- sells it while a merchant is open; the legacy UseContainerItem
-- global is the fallback. The call is pcall-guarded. Returns
-- true only when a call was made and did not error, and false
-- when bag or slot is nil or neither surface exists.
function ApiCompat.SellBagItem(bag, slot)
  if bag == nil or slot == nil then return false end
  if type(C_Container) == "table"
      and type(C_Container.UseContainerItem) == "function" then
    local ok = pcall(C_Container.UseContainerItem, bag, slot)
    return ok == true
  end
  if type(UseContainerItem) == "function" then
    local ok = pcall(UseContainerItem, bag, slot)
    return ok == true
  end
  return false
end

-- Whether the open merchant offers repairs (fix pass 36): the
-- documented surface is the legacy global CanMerchantRepair().
-- Returns its boolean (true only when it reads exactly true),
-- or nil when the global is absent or the call errors.
function ApiCompat.CanMerchantRepairNow()
  if type(CanMerchantRepair) ~= "function" then return nil end
  local ok, canRepair = pcall(CanMerchantRepair)
  if not ok then return nil end
  return safeSecret(canRepair) == true
end

-- Cost to repair all items (fix pass 36): the documented
-- surface is the legacy global GetRepairAllCost(), which
-- returns (cost, canRepair), the total repair cost in copper
-- and whether the player can cover it. Returns those two
-- values, or nil when the global is absent, the call errors,
-- or the cost does not read as a number.
function ApiCompat.GetRepairAllCost()
  if type(GetRepairAllCost) ~= "function" then return nil end
  local ok, cost, canRepair = pcall(GetRepairAllCost)
  if not ok then return nil end
  cost = safeSecret(cost)
  if type(cost) ~= "number" then return nil end
  return cost, safeSecret(canRepair)
end

-- Repair all items (fix pass 36): the documented surface is
-- the legacy global RepairAllItems(useGuildFunds), whose
-- modern signature takes a boolean guild funds flag; only an
-- exact true argument asks for guild funds. The call is
-- pcall-guarded. Returns true when the call was made without
-- error, or false when the global is absent or the call errors.
function ApiCompat.RepairAllItems(useGuildFunds)
  if type(RepairAllItems) ~= "function" then return false end
  local ok = pcall(RepairAllItems, useGuildFunds == true)
  return ok == true
end

-- Whether the guild bank will pay for repairs (fix pass 37):
-- the documented surface is the legacy global
-- CanGuildBankRepair(). Returns its boolean (true only when
-- it reads exactly true), or nil when the global is absent or
-- the call errors, so callers can tell "refused" apart from
-- "unknown".
function ApiCompat.CanGuildBankRepair()
  if type(CanGuildBankRepair) ~= "function" then return nil end
  local ok, canRepair = pcall(CanGuildBankRepair)
  if not ok then return nil end
  return safeSecret(canRepair) == true
end

-- How much the player may still withdraw from the guild bank
-- (fix pass 37): the documented surface is the legacy global
-- GetGuildBankWithdrawMoney(), which returns the remaining
-- withdraw allowance in copper. Returns the amount as a
-- number, or nil when the global is absent, the call errors,
-- or the value does not read as a number.
function ApiCompat.GetGuildBankWithdrawMoney()
  if type(GetGuildBankWithdrawMoney) ~= "function" then return nil end
  local ok, amount = pcall(GetGuildBankWithdrawMoney)
  if not ok then return nil end
  amount = safeSecret(amount)
  if type(amount) ~= "number" then return nil end
  return amount
end

-- How much copper the guild bank actually holds (fix pass
-- 38): the documented surface is the legacy global
-- GetGuildBankMoney(). The withdraw allowance above is a
-- daily limit, not a balance, so a repair gate that reads
-- only the allowance can approve a repair the bank cannot
-- pay; Blizzard's own guild bank UI clamps the limit by this
-- balance. Returns the amount as a number, or nil when the
-- global is absent, the call errors, or the value does not
-- read as a number.
function ApiCompat.GetGuildBankMoney()
  if type(GetGuildBankMoney) ~= "function" then return nil end
  local ok, amount = pcall(GetGuildBankMoney)
  if not ok then return nil end
  amount = safeSecret(amount)
  if type(amount) ~= "number" then return nil end
  return amount
end

-- Player money (fix pass 36): the documented surface is the
-- legacy global GetMoney(), which returns the player's money
-- in copper, read through safeSecret like the sibling reads
-- above. Returns the amount as a number, or nil when the
-- global is absent, the call errors, or the value does not
-- read as a number.
function ApiCompat.GetPlayerMoney()
  if type(GetMoney) ~= "function" then return nil end
  local ok, money = pcall(GetMoney)
  if not ok then return nil end
  money = safeSecret(money)
  if type(money) ~= "number" then return nil end
  return money
end

-- Callback error log (fix pass 30, deep review 4 lens 5 L5-03):
-- a secure callback that errors is recorded here, capped, instead
-- of raising through its caller. RunOutOfCombat used to run the
-- immediate path bare and FlushCombatQueue ran each queued fn()
-- bare, so one throwing callback at combat exit (a Viewer.Refresh
-- error is enough, viewer_refresh is itself a queued callback)
-- stranded every callback queued behind it until the next combat
-- cycle, and aborted Init's PLAYER_REGEN_ENABLED dispatch at its
-- last line. Each callback now runs under its own pcall: the
-- flush always drains, and the failure is on record.
ApiCompat.callbackErrors = {}
local function recordCallbackError(key, err)
  local list = ApiCompat.callbackErrors
  list[#list + 1] = { key = key, error = tostring(err) }
  while #list > 20 do table.remove(list, 1) end
end

function ApiCompat.RunOutOfCombat(key, fn)
  if ApiCompat.IsInCombatLockdown() then
    pendingSecureCallbacks[key] = fn
    return false
  end
  pendingSecureCallbacks[key] = nil
  local ok, err = pcall(fn)
  if not ok then recordCallbackError(key, err) end
  return true
end

function ApiCompat.FlushCombatQueue()
  if ApiCompat.IsInCombatLockdown() then return end
  local keys = {}
  for key in pairs(pendingSecureCallbacks) do
    keys[#keys + 1] = key
  end
  for i = 1, #keys do
    local key = keys[i]
    local fn = pendingSecureCallbacks[key]
    if fn ~= nil then
      pendingSecureCallbacks[key] = nil
      local ok, err = pcall(fn)
      if not ok then recordCallbackError(key, err) end
    end
  end
end

-- Sound cue (fix pass 36): kind is one of "stepComplete",
-- "missingPickup", or "proposal". The documented surface is
-- the global PlaySound(idOrName). Resolution order, every step
-- pcall-guarded: first, when _G.SOUNDKIT is a table, the named
-- field for the kind (stepComplete reads IG_QUEST_LIST_COMPLETE,
-- missingPickup reads IG_QUEST_FAILED, proposal reads
-- IG_MAINMENU_OPEN) and PlaySound is called with that numeric
-- id; otherwise the legacy PlaySound string name for the kind
-- ("igQuestListComplete", "igQuestFailed", "igMainMenuOpen").
-- Returns true when a PlaySound call was made without error,
-- and false when the kind is unknown, PlaySound is absent, the
-- SOUNDKIT id does not read as a number, or the call errors.
local PLAY_CUE_SOUNDKIT_FIELDS = {
  stepComplete = "IG_QUEST_LIST_COMPLETE",
  missingPickup = "IG_QUEST_FAILED",
  proposal = "IG_MAINMENU_OPEN",
}

local PLAY_CUE_LEGACY_NAMES = {
  stepComplete = "igQuestListComplete",
  missingPickup = "igQuestFailed",
  proposal = "igMainMenuOpen",
}

function ApiCompat.PlayCue(kind)
  if type(PlaySound) ~= "function" then return false end
  local kit = nil
  if type(_G) == "table" then kit = _G.SOUNDKIT end
  if type(kit) == "table" then
    local field = PLAY_CUE_SOUNDKIT_FIELDS[kind]
    if field == nil then return false end
    local id = safeSecret(kit[field])
    if type(id) ~= "number" then return false end
    local ok = pcall(PlaySound, id)
    return ok == true
  end
  local name = PLAY_CUE_LEGACY_NAMES[kind]
  if name == nil then return false end
  local ok = pcall(PlaySound, name)
  return ok == true
end

if type(FG) == "table" then
  FG.ApiCompat = ApiCompat
end

return ApiCompat
