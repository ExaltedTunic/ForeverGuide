-- Capture: Phase 3 telemetry collector for live runtime calibration.
-- Pure Lua, no WoW API calls, no file or os access.
-- Records Plan Section 2.9 observations into SavedVariables tables.
--
-- Fix pass 7 Wave D: the store carries a session id, the character,
-- and level at session start and end (plan 2.9). In-flight records
-- live in the persisted table, so StartSession drops them: their
-- timestamps belong to a previous session clock and would otherwise
-- produce 0-second and inflated samples after a relog. Every record
-- section is capped with oldest-first eviction. Failed pickups hold
-- only genuine game-reported failures, deduped; policy rejections
-- (the addon itself declining) are never recorded.

local _, FG = ...
local Capture = {}

Capture.MAX_RECORDS = 500
Capture.SCHEMA_VERSION = 1

-- Reasons produced by the addon's own policy layer (Automation)
-- that are deliberate choices: the player paused, the quest is on
-- the do-not-automate or skipped list, or the planner's own rules
-- (dungeon, repeatable, planned-only horizon, per-step gate, A8
-- hold) decline it. None of these is a failed pickup in the plan
-- 2.9 sense; the addon chose not to take the quest.
--
-- Fix pass 8 classification (report F5): the two unknown reasons
-- are NOT policy. "unknown_quest" and "unknown_quest_record" mean
-- the game offered a quest the compiled data does not know, so the
-- pickup failed for a data reason, not by anyone's choice. They are
-- genuine failed pickups and are recordable, as is any reason the
-- policy layer did not produce (for example a game-reported
-- "unavailable"). Plan 2.9 names "failed pickup attempts with quest
-- id and reason" as their own record, separate from policy
-- rejections, which are never recorded.
-- Fix pass 10 sweep (V3 P1-1): this table was re-enumerated
-- against every refusal reason Automation.ShouldAutoAccept and
-- its helpers can return, plus every reason Init passes to the
-- recorders. ShouldAutoAccept returns: paused, unknown_quest,
-- unknown_quest_record, dungeon_quest, do_not_automate, skipped
-- (the last three via IsQuestBlocked), needs_confirmation,
-- repeatable_quest, a8_discrepancy_hold,
-- step_auto_accept_not_allowed, and outside_horizon; Init's
-- planned-only hold in handleQuestDetail also produces
-- outside_horizon. Of these, only unknown_quest and
-- unknown_quest_record are NOT policy: they are data failures
-- (the F5 classification above) and stay recordable.
-- needs_confirmation was missing before this pass, so a quest
-- whose availability gate was merely unresolved was recorded as
-- a genuine failed pickup plus an A8 discrepancy; it is a policy
-- refusal (the addon declines until the player confirms) and is
-- now classified as one.
local POLICY_REASONS = {
  paused = true,
  do_not_automate = true,
  skipped = true,
  repeatable_quest = true,
  dungeon_quest = true,
  outside_horizon = true,
  step_auto_accept_not_allowed = true,
  a8_discrepancy_hold = true,
  needs_confirmation = true,
}

function Capture.IsPolicyRejection(reason)
  return reason ~= nil and POLICY_REASONS[reason] == true
end

local function appendCapped(store, field, rec)
  local list = store[field]
  list[#list + 1] = rec
  while #list > Capture.MAX_RECORDS do
    table.remove(list, 1)
  end
  return rec
end

function Capture.EnsureStore(db)
  if type(db) ~= "table" then return nil end
  db.capture = db.capture or {}
  local c = db.capture
  -- Schema version (fix pass 30, deep review 4 lens 5 L5-06):
  -- stamp only when the stored version is absent, wrong-typed, or
  -- older than this build's schema. A store written by a NEWER
  -- schema keeps its version: this function used to overwrite it
  -- unconditionally, so a downgrade silently reinterpreted a
  -- newer store as schema 1 and the ingest side's version check
  -- never saw the truth. Preserving the higher marker keeps the
  -- downgrade visible to ingest, which reports it as unsupported.
  if type(c.schemaVersion) ~= "number"
      or c.schemaVersion < Capture.SCHEMA_VERSION then
    c.schemaVersion = Capture.SCHEMA_VERSION
  end
  c.objectives = c.objectives or {}
  c.travelLegs = c.travelLegs or {}
  c.failedPickups = c.failedPickups or {}
  c.levelJumps = c.levelJumps or {}
  c.dungeonRuns = c.dungeonRuns or {}
  c.unknownQuests = c.unknownQuests or {}
  -- No mobSpawns section (fix pass 8, report F8): RecordMobSpawn
  -- was removed because no caller can exist in this architecture.
  -- Recorder.Observe sees quest log entries, not mob kills, and no
  -- combat or loot event is wired to a spawn record. A store from
  -- an older build may still carry the section; ingest reports it
  -- from the document itself, and an absent section is reported as
  -- unavailable, so the gap stays honest either way.
  c.discrepancies = c.discrepancies or {}
  c._activeObjectives = c._activeObjectives or {}
  c._activeLeg = c._activeLeg or nil
  return c
end

--- Begin a new capture session. Drops every in-flight record from a
--- previous session (their start timestamps are on a dead clock),
--- stamps the session id and character, and records the level at
--- session start. Completed records from earlier sessions are kept;
--- they carry their own session id.
function Capture.StartSession(store, sessionId, characterName, level, now)
  if store == nil then return nil end
  store._activeObjectives = {}
  store._activeLeg = nil
  store.sessionId = sessionId
  store.character = characterName
  store.levelAtStart = level
  store.levelAtEnd = level
  store.sessionStartedAt = now or 0
  return store
end

--- Re-stamp a session that started before player-state
--- hydration (fix pass 18, capture F8). Sessions begin at
--- ADDON_LOADED, when the character read can still come back
--- "unknown" with no level; the first initialized snapshot (via
--- Recorder.Observe) calls this with the real identity. Only a
--- session that actually started unknown is touched: the
--- character and the session-start level are filled in, and a
--- session id built from the unknown name is rebuilt from the
--- same start stamp and the real name, so the collision-prone
--- "s<low-int>-unknown" id does not survive the session.
--- Returns true when a restamp happened.
function Capture.RestampSession(store, characterName, level)
  if store == nil then return false end
  if store.character ~= nil and store.character ~= "unknown" then
    return false
  end
  if type(characterName) ~= "string" or characterName == ""
      or characterName == "unknown" then
    return false
  end
  store.character = characterName
  if store.levelAtStart == nil and level ~= nil then
    store.levelAtStart = level
  end
  if store.levelAtEnd == nil and level ~= nil then
    store.levelAtEnd = level
  end
  if type(store.sessionId) == "string"
      and store.sessionId:sub(-8) == "-unknown" then
    store.sessionId = "s"
      .. tostring(math.floor(store.sessionStartedAt or 0))
      .. "-" .. characterName
  end
  return true
end

function Capture.StartObjective(store, questId, objectiveIndex, kind, now)
  if store == nil or questId == nil then return end
  local key = tostring(questId) .. ":" .. tostring(objectiveIndex or 0)
  store._activeObjectives[key] = {
    questId = questId,
    objectiveIndex = objectiveIndex or 0,
    kind = kind or "unknown",
    startedAt = now or 0,
    sessionId = store.sessionId,
  }
end

function Capture.CompleteObjective(store, questId, objectiveIndex, now)
  if store == nil or questId == nil then return nil end
  local key = tostring(questId) .. ":" .. tostring(objectiveIndex or 0)
  local active = store._activeObjectives[key]
  if active == nil then return nil end
  store._activeObjectives[key] = nil
  -- A completion from a different session, or a negative span from a
  -- reset session clock, is not a sample: discard it, never clamp.
  if active.sessionId ~= store.sessionId then return nil end
  local elapsed = (now or 0) - (active.startedAt or 0)
  if elapsed < 0 then return nil end
  local rec = {
    questId = questId,
    objectiveIndex = active.objectiveIndex,
    kind = active.kind,
    elapsedSeconds = elapsed,
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
  }
  return appendCapped(store, "objectives", rec)
end

function Capture.StartTravelLeg(store, fromNodeId, zoneId, x, y, method, now)
  if store == nil then return end
  store._activeLeg = {
    fromNodeId = fromNodeId,
    fromZoneId = zoneId,
    fromX = x,
    fromY = y,
    method = method or "transit",
    startedAt = now or 0,
    sessionId = store.sessionId,
  }
end

--- Drop the in-flight travel leg without recording it. Used when
--- a ride ends somewhere no leg can be completed to (a zone with
--- no matching node), so the stranded start cannot pair with the
--- end of a later ride (fix pass 8, report F2).
function Capture.DiscardTravelLeg(store)
  if store == nil then return nil end
  local leg = store._activeLeg
  store._activeLeg = nil
  return leg
end

function Capture.CompleteTravelLeg(store, toNodeId, zoneId, x, y, now)
  if store == nil or store._activeLeg == nil then return nil end
  local leg = store._activeLeg
  store._activeLeg = nil
  if leg.sessionId ~= store.sessionId then return nil end
  local elapsed = (now or 0) - (leg.startedAt or 0)
  if elapsed < 0 then return nil end
  local rec = {
    fromNodeId = leg.fromNodeId,
    toNodeId = toNodeId,
    fromZoneId = leg.fromZoneId,
    toZoneId = zoneId,
    fromX = leg.fromX,
    fromY = leg.fromY,
    toX = x,
    toY = y,
    method = leg.method,
    elapsedSeconds = elapsed,
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
  }
  return appendCapped(store, "travelLegs", rec)
end

--- Record a genuine failed pickup: the game offered a quest the
--- addon could not take for a non-policy reason (see the
--- classification at POLICY_REASONS). Policy rejections return nil
--- and record nothing. The same quest and reason is recorded once
--- per session: repeat offers of the same failure within one
--- session do not add rows, but the same failure in a later
--- session is a new record (fix pass 8, report F5; the dedupe
--- previously spanned the whole retained store despite this
--- comment, so a failure could only ever be recorded once).
function Capture.RecordFailedPickup(store, questId, zoneId, x, y, reason, now)
  if store == nil or questId == nil then return nil end
  local why = reason or "unavailable"
  if Capture.IsPolicyRejection(why) then return nil end
  for i = 1, #store.failedPickups do
    local existing = store.failedPickups[i]
    if existing.questId == questId and existing.reason == why
        and existing.sessionId == store.sessionId then
      return existing
    end
  end
  local rec = {
    questId = questId,
    zoneId = zoneId,
    x = x,
    y = y,
    reason = why,
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
  }
  return appendCapped(store, "failedPickups", rec)
end

function Capture.RecordLevelJump(store, fromLevel, toLevel, now)
  if store == nil then return nil end
  local rec = {
    fromLevel = fromLevel,
    toLevel = toLevel,
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
  }
  if toLevel ~= nil then store.levelAtEnd = toLevel end
  return appendCapped(store, "levelJumps", rec)
end

function Capture.RecordDungeonEvent(store, dungeonId, eventType, now)
  if store == nil or dungeonId == nil then return nil end
  local rec = {
    dungeonId = dungeonId,
    eventType = eventType,
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
  }
  return appendCapped(store, "dungeonRuns", rec)
end

function Capture.RecordUnknownQuest(store, questId, title, zoneId, x, y, now)
  if store == nil or questId == nil then return nil end
  if store.unknownQuests[questId] == nil then
    -- Cap the map too: evict the oldest entry by timestamp.
    local count = 0
    local oldestId, oldestTs = nil, nil
    for qid, entry in pairs(store.unknownQuests) do
      count = count + 1
      local ts = entry.timestamp or 0
      if oldestTs == nil or ts < oldestTs then
        oldestTs = ts
        oldestId = qid
      end
    end
    if count >= Capture.MAX_RECORDS and oldestId ~= nil then
      store.unknownQuests[oldestId] = nil
    end
  end
  store.unknownQuests[questId] = {
    questId = questId,
    title = title or ("Unknown Quest " .. tostring(questId)),
    zoneId = zoneId,
    x = x,
    y = y,
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
  }
  return store.unknownQuests[questId]
end

-- RecordMobSpawn was removed in fix pass 8 (report F8). It had no
-- caller in Addon/ and none can be wired honestly: the only
-- observer, Recorder.Observe, diffs quest log snapshots and never
-- sees a mob kill or spawn, and Init registers no combat or loot
-- event that carries a spawn. Keeping a recorder that nothing can
-- call would keep promising instrumentation that does not exist.
-- The mobSpawns section's fate: no longer created by EnsureStore;
-- ingest still names mobSpawns as a gap (unavailable when absent,
-- recorded-but-uncalibrated when an older store carries rows).

--- A8 discrepancy record (plan 5.2 A8): quest id, the expected state,
--- and the observed state, deduped on the triple. Automation holds
--- the quest out of auto-accept until the snapshot facts change.
--- A repeat call for the same triple refreshes the record in place
--- (fix pass 8, report F5): a new facts key replaces the stored
--- one, and the session and timestamp move to the latest call, so
--- an A8 hold re-arms under the facts the discrepancy was most
--- recently observed with instead of staying pinned to the first
--- sighting's facts forever.
function Capture.RecordDiscrepancy(store, questId, expectedState, observedState, now, factsKey)
  if store == nil or questId == nil then return nil end
  for i = 1, #store.discrepancies do
    local existing = store.discrepancies[i]
    if existing.questId == questId
        and existing.expectedState == expectedState
        and existing.observedState == observedState then
      if factsKey ~= nil then existing.factsKey = factsKey end
      existing.sessionId = store.sessionId
      existing.character = store.character
      existing.timestamp = now or 0
      return existing
    end
  end
  local rec = {
    questId = questId,
    expectedState = expectedState or "unknown",
    observedState = observedState or "unknown",
    timestamp = now or 0,
    sessionId = store.sessionId,
    character = store.character,
    -- Snapshot facts key at record time (Automation.FactsKey). The
    -- A8 hold compares it against the current snapshot: equal means
    -- not re-offered, different means the facts changed.
    factsKey = factsKey,
  }
  return appendCapped(store, "discrepancies", rec)
end

function Capture.GetDiscrepancy(store, questId)
  if store == nil or questId == nil then return nil end
  for i = 1, #(store.discrepancies or {}) do
    if store.discrepancies[i].questId == questId then
      return store.discrepancies[i]
    end
  end
  return nil
end

if type(FG) == "table" then
  FG.Capture = Capture
end

return Capture
