-- State: thin snapshot builder over the adapter only.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- Contract: plan Sections 1.4 and 1.5, adapter contract M1 interim
-- decision (O-2). It never calls Planner. It sorts every list it emits
-- by ID, except pinnedStops which keeps pin order. It increments
-- stateVersion only when a game fact actually changes; the clock and the
-- carried committed horizon do not bump it. partner is nil in Milestone 1
-- because the stub adapter returns nil for party state.

local _, FG = ...
local State = {}

-- Pass D baseline instrumentation (default off): a probe may
-- install a counter table through SetPerfStats; the shortcut
-- readiness digest then counts its constructions and the
-- spellbook entries each construction traverses. With no
-- table installed (the default, and always in the client) the
-- only cost is one nil check per site and no behaviour
-- changes: counters never feed a state decision.
-- tools/perf_baseline.lua is the consumer.
local perfStats = nil

function State.SetPerfStats(t)
  perfStats = t
end

function State.PerfStats()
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

local function copySet(t)
  local out = {}
  if t then
    for k, v in pairs(t) do out[k] = v end
  end
  return out
end

local function copyList(t)
  local out = {}
  if t then
    for i = 1, #t do out[i] = t[i] end
  end
  return out
end

local function setsEqual(a, b)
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

local function tablesEqual(a, b)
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

-- Shortcut readiness digest (Gemini pass B round 2): one
-- seat's shortcut availability state as a comparable string,
-- two characters per known spell: the cooldown state (K no
-- cooldown capture, R ready, C cooling, U captured map with
-- no entry) and the usability state (K no usability
-- capture, R usable, D captured unusable, U captured map
-- with no entry). The version equality below compares
-- READINESS, not raw seconds: a cooldown counting down
-- (300 to 290) changes no state and must not replan every
-- second, while a readiness transition (cooling to ready,
-- ready to spent, usable to unusable) is a planning input
-- and must. The id set and sort mirror the signature
-- alphabets the Planner and router keep; the digest is
-- self-consistent, compared only against digests of the
-- same construction.
local function shortcutReadinessDigest(rec)
  if type(rec) ~= "table" then return "" end
  local spells = rec.knownSpells
  if type(spells) ~= "table" then return "" end
  perfInc("readinessDigestBuilds")
  local cds = rec.spellCooldownSeconds
  local usable = rec.spellUsable
  local ids = {}
  for id, known in pairs(spells) do
    if known == true then ids[#ids + 1] = id end
  end
  perfAdd("readinessDigestSpells", #ids)
  table.sort(ids, function(x, y)
    return tostring(x) < tostring(y)
  end)
  local parts = {}
  for i = 1, #ids do
    local id = ids[i]
    local cd = "K"
    if cds ~= nil then
      if cds[id] == 0 then
        cd = "R"
      elseif type(cds[id]) == "number" and cds[id] > 0 then
        cd = "C"
      else
        cd = "U"
      end
    end
    local use = "K"
    if usable ~= nil then
      if usable[id] == true then
        use = "R"
      elseif usable[id] == false then
        use = "D"
      else
        use = "U"
      end
    end
    parts[#parts + 1] = tostring(id) .. cd .. use
  end
  return table.concat(parts, ",")
end

-- Partner equality, by value rather than by reference: the live
-- adapter hands State a fresh partner record on every read, so two
-- reads of the same partner are different tables. The record shape
-- is the PartySync record from plan Section 1.4 (nil in Milestone 1,
-- when the stub returns nil for party state), so the comparison
-- recurses into nested tables instead of assuming flat fields. A
-- partner-only change (duo forms or disbands, partner state changes)
-- must bump stateVersion and trigger a replan.
-- The partner's shortcut cooldown and usability maps are
-- compared by READINESS DIGEST, not by value (Gemini pass B
-- round 2): round 1 deep-compared the raw seconds, so every
-- countdown tick in the partner's published state bumped
-- the version and forced a replan, while the local seat's
-- map was excluded entirely. Both seats now compare the
-- same way: readiness transitions bump, ticks do not.
-- Observation metadata on a partner record (corrective
-- pass 5, Stage S4; DR-R4-05): fields that describe the
-- record's observation and publication bookkeeping, not
-- its planning content. A fresh observation of identical
-- contents advances several of them (the applied-frame
-- stamps, the source generation counters, the revision
-- marks), and counting that as a content change made
-- every idle observation bump the snapshot version and
-- sustain replanning. The trust STATUSES are deliberately
-- not in this set: planning consumes them (destructive
-- verdicts gate on them), so a status change still bumps.
local PARTNER_META_KEYS = {
  logObsSession = true, logObsSeq = true,
  completedObsSession = true, completedObsSeq = true,
  logSrcGen = true, completedSrcGen = true,
  hash = true, stateVersion = true,
  announcedRev = true, projectionRev = true,
  positionSampledAt = true, buildMismatch = true,
}

local function partnerEqual(a, b, topLevel)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  if type(a) ~= "table" or type(b) ~= "table" then return a == b end
  if a.knownSpells ~= nil or a.spellCooldownSeconds ~= nil
      or a.spellUsable ~= nil or b.knownSpells ~= nil
      or b.spellCooldownSeconds ~= nil
      or b.spellUsable ~= nil then
    if shortcutReadinessDigest(a) ~= shortcutReadinessDigest(b) then
      return false
    end
  end
  for k, v in pairs(a) do
    if k ~= "spellCooldownSeconds" and k ~= "spellUsable"
        and not (topLevel and PARTNER_META_KEYS[k]) then
      if not partnerEqual(v, b[k]) then return false end
    end
  end
  for k, v in pairs(b) do
    if k ~= "spellCooldownSeconds" and k ~= "spellUsable"
        and not (topLevel and PARTNER_META_KEYS[k]) then
      if not partnerEqual(v, a[k]) then return false end
    end
  end
  return true
end

-- Deep copy of a partner record (fix pass 7 Wave A2, party-sync F8).
-- The adapter hands State the live PartySync partner record, and
-- PartySync DELTA handling mutates that record in place. Storing it
-- by reference aliased every built snapshot to the live record:
-- later mutations rewrote already-built snapshots, and partnerEqual
-- compared the table to itself, so partner-only changes never
-- bumped stateVersion. The copy duplicates every nested table
-- (completedQuests set, questLog entries with their objectives,
-- flightPaths, skippedStops, pinnedStops, dungeonModes, and any
-- other table field) so a built snapshot is frozen at build time.
local function copyPartnerRecord(record)
  if type(record) ~= "table" then return record end
  local out = {}
  for k, v in pairs(record) do
    if type(v) == "table" then
      out[k] = copyPartnerRecord(v)
    else
      out[k] = v
    end
  end
  return out
end

-- Pet equality for the stateVersion chain (fix pass 14): hasPet,
-- family, level, and completeness are facts the pet suggestion
-- layer reads, so a change in any of them, or in the known
-- skills map, bumps stateVersion. attackSpeed is deliberately
-- NOT compared: it moves with buffs and auras, and including it
-- would replan on every haste proc for a field no suggestion
-- decision is keyed to alone.
local function petEqual(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  return a.hasPet == b.hasPet
    and a.family == b.family
    and a.level == b.level
    and a.complete == b.complete
    and tablesEqual(a.skills, b.skills)
end

local function locationEqual(a, b)
  if a == nil and b == nil then return true end
  if a == nil or b == nil then return false end
  return a.zoneId == b.zoneId and a.x == b.x and a.y == b.y
end

local function idsEqual(a, b)
  if a == nil then a = {} end
  if b == nil then b = {} end
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function questLogEqual(a, b)  if a == nil then a = {} end
  if b == nil then b = {} end
  if #a ~= #b then return false end
  for i = 1, #a do
    local ea = a[i]
    local eb = b[i]
    if ea.questId ~= eb.questId
        or ea.readyToTurnIn ~= eb.readyToTurnIn
        or ea.title ~= eb.title
        or (ea.isFailed == true) ~= (eb.isFailed == true) then
      return false
    end
    local oa = ea.objectives or {}
    local ob = eb.objectives or {}
    if #oa ~= #ob then return false end
    for j = 1, #oa do
      if oa[j].text ~= ob[j].text or oa[j].have ~= ob[j].have
          or oa[j].need ~= ob[j].need
          or (oa[j].finished == true) ~= (ob[j].finished == true) then
        return false
      end
    end
  end
  return true
end

-- Freshest polled position (fix pass 18, capture F9): the
-- position poll reads the player's position far more often than
-- the event-driven snapshot build, so Init notes each fresh
-- poll here and Build prefers the note over the adapter's
-- event-stale position when the note is newer than the last
-- build. The note carries a sequence stamp in place of a clock
-- read (State reads no clock of its own): a note is newer
-- exactly when it arrived after the previous Build consumed
-- the notes before it, and a consumed note never overrides a
-- later build on its own.
local freshPosition = nil
local freshPositionSeq = 0
local consumedPositionSeq = 0

function State.NoteFreshPosition(zoneId, x, y)
  if type(zoneId) ~= "number" or type(x) ~= "number"
      or type(y) ~= "number" then
    return
  end
  freshPositionSeq = freshPositionSeq + 1
  freshPosition = {
    zoneId = zoneId, x = x, y = y, seq = freshPositionSeq,
  }
end

-- Calls an adapter method safely. Returns the method results, or nil plus
-- an error string when the call fails or reports failure.
local function callAdapter(adapter, name, ...)
  local method = adapter[name]
  if type(method) ~= "function" then
    return nil, "adapter has no " .. name
  end
  local ok, result, err = pcall(method, adapter, ...)
  if not ok then return nil, tostring(result) end
  if result == nil and err ~= nil then return nil, tostring(err) end
  return result, err
end

-- Keep only fully supplied, same-map hand-ins. Neither the whole
-- inventory nor changes to surplus stock enter the snapshot. Wait
-- to read bags until at least one local job could use the evidence.
local function localDeliveries(adapter, snap, data)
  local ids = data and data.manifest and data.manifest.bag_deliveries
  if not ids or type(adapter.GetCarriedItems) ~= "function"
      or snap.partner or snap.regionalPairedLatch or snap.questLogStatus ~= "trusted"
      or snap.completedStatus ~= "trusted" then return end
  local p = snap.player
  local counts, result
  for _, id in ipairs(ids) do
    local q = data.quests[id]
    if q and q.bag_delivery and q.giver_zone_id == p.zoneId
        and q.giver_npc_id and q.giver_npc_id == q.turnin_npc_id
        and q.turnin_zone_id == p.zoneId and q.giver_x and q.giver_y
        and q.giver_x == q.turnin_x and q.giver_y == q.turnin_y
        and (q.faction == "Both" or q.faction == p.faction)
        and p.level >= (q.min_level or 1) and not snap.completedQuests[id]
        and not snap.skippedStops[id] then
      if not counts then
        local read = callAdapter(adapter, "GetCarriedItems")
        if type(read) ~= "table" or not next(read) then return end
        counts = copySet(read)
        -- Reserve anything still owed to a quest in the log, even a
        -- ready one. A pending hand-in can consume the entire stack.
        for _, entry in ipairs(snap.questLog) do
          local active = data.quests[entry.questId]
          if not active then return end
          for _, o in ipairs(active.objectives or {}) do
            if o.target_item_id then counts[o.target_item_id] = nil end
          end
        end
      end
      local full = #(q.objectives or {}) > 0
      for _, o in ipairs(q.objectives or {}) do
        local n = counts[o.target_item_id]
        if o.kind ~= "collect" or not o.count or o.count < 1
            or type(n) ~= "number" or n % 1 ~= 0 or n < o.count then
          full = false
          break
        end
      end
      if full then
        result = result or {}
        result[id] = true
      end
    end
  end
  return result
end

-- Optional trust metadata for one adapter source (yoyo trust
-- boundary, deep review 2026-11-28): adapters under the trust
-- contract expose a meta getter per source returning a status
-- ("trusted", "degraded", or "unavailable") and a generation
-- (the observation identity). An adapter without the getter
-- carries no verdict; State then judges the source by content
-- against the previous snapshot, as the helpers below do.
local function readAdapterMeta(adapter, name)
  local method = adapter[name]
  if type(method) ~= "function" then return nil end
  local ok, meta = pcall(method, adapter)
  if ok and type(meta) == "table" then return meta end
  return nil
end

-- Remove every occurrence of a region identity from a
-- departed list (the fold's re-entry and recency moves;
-- the list holds distinct identities by construction, so
-- this removes at most one entry in practice).
local function removeRegion(list, region)
  for i = #list, 1, -1 do
    if list[i] == region then table.remove(list, i) end
  end
end

-- Unexplained log loss: a quest present in the previous log
-- is absent from the new read and did not enter the completed
-- set. Turn-ins explain a loss; nothing else in normal play
-- removes a quest silently, so an unexplained loss marks the
-- read as degraded for verdict-less sources. Adapters under
-- the trust contract judge this at the surface instead (a
-- genuine abandonment reads clean there and arrives trusted).
local function logUnexplainedLoss(prevLog, newEntries, completedSet)
  if prevLog == nil or newEntries == nil then return false end
  local present = {}
  for i = 1, #newEntries do
    present[newEntries[i].questId] = true
  end
  for i = 1, #prevLog do
    local qid = prevLog[i].questId
    if not present[qid]
        and not (completedSet and completedSet[qid]) then
      return true
    end
  end
  return false
end

-- Builds a snapshot from the adapter. previous is the last snapshot or
-- nil. On adapter failure it returns the previous snapshot unchanged
-- plus the error as the second value (fix pass 30, deep review 4
-- lens 5 L5-04): the snapshot value is exactly what it was, but the
-- caller can now surface the failure instead of discarding it and
-- republishing the stale snapshot as if it were fresh. With no
-- previous snapshot it returns nil plus the error, as before.
-- The data and tuning arguments (corrective pass 9, V3) are the
-- caller's shipped data and tuning tables, used only by the
-- regional-history fold at the end of the build; callers that
-- pass neither build snapshots whose regional history is
-- present but empty, because no observation can be proven
-- without the regional identity.
function State.Build(adapter, previous, data, tuning, opts)
  local peekOnly = type(opts) == "table" and opts.peekOnly == true
  if adapter == nil then
    return nil, "adapter required"
  end
  local completed, err = callAdapter(adapter, "GetCompletedQuestIds")
  if completed == nil then
    if previous ~= nil then
      return previous, err or "GetCompletedQuestIds failed"
    end
    return nil, err or "GetCompletedQuestIds failed"
  end
  -- Completed-set trust (yoyo trust boundary, R8): the
  -- adapter's verdict rides on the snapshot as completedStatus.
  -- A verdict-less source is judged by content: a completed
  -- set is monotonic within a session, so a shrink against
  -- the previous snapshot is a degraded read, and the
  -- last-known-good completions are preserved (unioned) and
  -- stamped degraded rather than silently lost.
  local completedMeta = readAdapterMeta(adapter,
    "GetCompletedHistoryMeta")
  local completedStatus = completedMeta ~= nil
    and completedMeta.status or nil
  local completedGeneration = completedMeta ~= nil
    and completedMeta.generation or nil
  -- Completed-history confidence (Corrective Pass 1 closure,
  -- DR-R4-12-A, the deep review's DR-R1-03): partiality is a
  -- semantic fact of this build, read from the same meta as
  -- the status above, and the snapshot carries it as its own
  -- field from construction. The version equality below
  -- compares it, so a confidence flip with an identical
  -- completed set advances stateVersion and the live
  -- recompute path rebuilds the frontier. Before this fix
  -- Init stamped the field onto the snapshot after Build
  -- had already compared it, so the flip was invisible to
  -- the one gate that decides whether anything recomputes.
  -- This is completion-history confidence only: it is not
  -- an observation-trust verdict, and no trust or
  -- generation ruling reads it.
  local completedPartial = completedMeta ~= nil
    and completedMeta.partial == true
  local completedSource = nil
  if completedMeta ~= nil then
    completedSource = completedMeta.source
  end
  if previous ~= nil and completedStatus == nil then
    local shrunk = false
    for qid in pairs(previous.completedQuests or {}) do
      if not completed[qid] then shrunk = true break end
    end
    if shrunk then
      local merged = copySet(previous.completedQuests)
      for qid, v in pairs(completed) do merged[qid] = v end
      completed = merged
      completedStatus = "degraded"
    end
  end
  if completedStatus == nil then completedStatus = "trusted" end
  local logEntries, logErr = callAdapter(adapter, "GetQuestLogSnapshot")
  -- Quest log trust (yoyo trust boundary, R1 and R3): a
  -- degraded read with a previous snapshot preserves the
  -- last-known-good log contents and stamps the snapshot
  -- questLogStatus = "degraded", so no downstream consumer
  -- can mistake the stale values for a fresh observation. A
  -- degraded read with no baseline is unavailable and fails
  -- the build under the existing failure contract. A
  -- verdict-less source is judged by content (unexplained
  -- loss, above) under the same preservation rule.
  local logMeta = readAdapterMeta(adapter, "GetQuestLogReadMeta")
  local logStatus = logMeta ~= nil and logMeta.status or nil
  local logGeneration = logMeta ~= nil and logMeta.generation or nil
  if logEntries == nil then
    if logStatus == "degraded" and previous ~= nil then
      logEntries = previous.questLog
    else
      if previous ~= nil then
        return previous, logErr or "GetQuestLogSnapshot failed"
      end
      return nil, logErr or "GetQuestLogSnapshot failed"
    end
  end
  if logStatus == nil and previous ~= nil
      and logUnexplainedLoss(previous.questLog, logEntries,
        completed) then
    logEntries = previous.questLog
    logStatus = "degraded"
  end
  if logStatus == nil then logStatus = "trusted" end
  local playerState, playerErr = callAdapter(adapter, "GetPlayerState")
  if playerState == nil then
    if previous ~= nil then
      return previous, playerErr or "GetPlayerState failed"
    end
    return nil, playerErr or "GetPlayerState failed"
  end
  if playerState.level == nil then
    if previous ~= nil then
      return previous, "GetPlayerState has no level"
    end
    return nil, "GetPlayerState has no level"
  end
  -- The later reads keep the previous snapshot on failure, exactly
  -- like the first three calls above. A nil result with an error
  -- string is a failed read; a nil result with no error string, or an
  -- empty table, is a successful empty result and is used as-is.
  local timeSeconds, timeErr = callAdapter(adapter, "GetTimeSeconds")
  if timeSeconds == nil and timeErr ~= nil then
    if previous ~= nil then return previous, timeErr end
    return nil, timeErr
  end
  if timeSeconds == nil then timeSeconds = 0 end
  -- Server clock (corrective pass 5 closure, D10): an
  -- optional adapter read, used only for the cross-client
  -- position-age measurement below. An adapter without the
  -- getter, or a failed read, leaves it nil and the age
  -- reads unknown; it never enters stateVersion (a clock
  -- reading is not a game fact) and never substitutes for
  -- timeSeconds in local elapsed-time work.
  local serverTimeSeconds = nil
  if type(adapter.GetServerTimeSeconds) == "function" then
    local okSrv, srv = pcall(adapter.GetServerTimeSeconds,
      adapter)
    if okSrv and type(srv) == "number" then
      serverTimeSeconds = srv
    end
  end
  local partner, partnerErr = callAdapter(adapter, "GetPartyState")
  if partner == nil and partnerErr ~= nil then
    if previous ~= nil then return previous, partnerErr end
    return nil, partnerErr
  end
  local dungeonModes, modesErr = callAdapter(adapter, "GetDungeonModes")
  if dungeonModes == nil and modesErr ~= nil then
    if previous ~= nil then return previous, modesErr end
    return nil, modesErr
  end
  if dungeonModes == nil then dungeonModes = {} end
  local runIntent, intentErr = callAdapter(adapter, "GetRunIntent")
  if runIntent == nil and intentErr ~= nil then
    if previous ~= nil then return previous, intentErr end
    return nil, intentErr
  end
  if runIntent == nil then runIntent = {} end
  local pinnedStops, pinsErr = callAdapter(adapter, "GetPinnedStops")
  if pinnedStops == nil and pinsErr ~= nil then
    if previous ~= nil then return previous, pinsErr end
    return nil, pinsErr
  end
  if pinnedStops == nil then pinnedStops = {} end
  local skippedStops, skippedErr = callAdapter(adapter, "GetSkippedStops")
  if skippedStops == nil and skippedErr ~= nil then
    if previous ~= nil then return previous, skippedErr end
    return nil, skippedErr
  end
  if skippedStops == nil then skippedStops = {} end
  -- Profession levels and reputation standings (fix pass 9, F02)
  -- are optional snapshot fields: an adapter without the getters,
  -- or one that supplies nothing, yields empty tables, never a
  -- failed build. Eligibility treats an absent skill or faction in
  -- these maps as unresolved, so empty means unknown, not zero.
  -- Fix pass 10 (V3 P1-1): the profession getter's second return
  -- value is the read's completeness, threaded onto the snapshot
  -- as professionsComplete; an adapter that returns only the map
  -- (every pre-fix-pass-10 adapter) leaves it false, so absence
  -- stays unresolved for those adapters. The known-spell capture
  -- follows the same contract: knownSpells plus
  -- knownSpellsComplete, both empty and false when the adapter
  -- has no getter.
  local professions = {}
  local professionsComplete = false
  if type(adapter.GetProfessionLevels) == "function" then
    local ok, profs, complete =
      pcall(adapter.GetProfessionLevels, adapter)
    if ok and type(profs) == "table" then
      professions = profs
      professionsComplete = complete == true
    end
  end
  local reputations = {}
  if type(adapter.GetReputationStandings) == "function" then
    local reps = callAdapter(adapter, "GetReputationStandings")
    if type(reps) == "table" then reputations = reps end
  end
  local knownSpells = {}
  local knownSpellsComplete = false
  if type(adapter.GetKnownSpells) == "function" then
    local ok, spells, complete =
      pcall(adapter.GetKnownSpells, adapter)
    if ok and type(spells) == "table" then
      knownSpells = spells
      knownSpellsComplete = complete == true
    end
  end
  -- Pet state (fix pass 14) is an optional snapshot field under
  -- the same contract: an adapter without the getter, or one
  -- whose read returns nothing usable, yields snapshot.pet nil,
  -- and the pet suggestion layer treats nil as silence. When the
  -- getter returns a table the snapshot carries a normalized
  -- copy, so later mutation of the adapter's table cannot
  -- rewrite a built snapshot.
  local pet = nil
  if type(adapter.GetPetState) == "function" then
    local ok, petState = pcall(adapter.GetPetState, adapter)
    if ok and type(petState) == "table" then
      pet = {
        hasPet = petState.hasPet == true,
        family = petState.family,
        level = petState.level,
        attackSpeed = petState.attackSpeed,
        skills = copySet(petState.skills),
        complete = petState.complete == true,
      }
    end
  end
  local dataVersion, tuningVersion = callAdapter(adapter,
    "GetDataVersions")
  if dataVersion == nil then
    -- A failed version read publishes nothing new: the previous
    -- snapshot is returned unchanged, with its stateVersion intact,
    -- under the same failure contract as every other adapter read,
    -- and the error rides along as the second value (fix pass 30).
    -- A failed first build has no previous snapshot, so it returns
    -- nil plus the error.
    if previous ~= nil then
      return previous, tuningVersion or "GetDataVersions failed"
    end
    return nil, tuningVersion or "GetDataVersions failed"
  elseif tuningVersion == nil and previous ~= nil then
    tuningVersion = previous.tuningVersion
  end

  local defaultsApplied = {}
  -- Position default (fix pass 8, api-compat F4): the adapter
  -- reports an unread position as nil zone and coordinates rather
  -- than fabricating a zone 0 centre point, so a missing position
  -- is defaulted here (zone 0, x 50, y 50) and recorded under
  -- "position", through the same nil field mechanism as race,
  -- class, and faction below.
  local posZoneId = playerState.zoneId
  local posX = playerState.x
  local posY = playerState.y
  -- Fresh polled position (fix pass 18, capture F9): a note
  -- that arrived after the previous build is newer than the
  -- adapter's event-stale position and wins over it, including
  -- over a nil adapter read (which then never reaches the
  -- fabricated default below).
  if freshPosition ~= nil
      and freshPosition.seq > consumedPositionSeq then
    if not peekOnly then consumedPositionSeq = freshPosition.seq end
    posZoneId = freshPosition.zoneId
    posX = freshPosition.x
    posY = freshPosition.y
  end
  if posZoneId == nil or posX == nil or posY == nil then
    defaultsApplied[#defaultsApplied + 1] = "position"
    if posZoneId == nil then posZoneId = 0 end
    if posX == nil then posX = 50 end
    if posY == nil then posY = 50 end
  end
  -- Name (fix pass 30, L5-01): the adapter used to fabricate
  -- "Player" for a failed name read before State ever saw it.
  -- Now that the adapter reports a failed name as nil, the
  -- snapshot carries the nil through: nil is the explicit
  -- unknown, and every consumer already handles it (Planner's
  -- assignee fallback, PartySync's no-default session name,
  -- Capture's restampable "unknown" session character). Unlike
  -- race, class, and faction below, the name is deliberately NOT
  -- defaulted to "Unknown" here: those three are compared
  -- against eligibility tables where a sentinel is the honest
  -- shape, while the name is an identity other layers key on,
  -- and substituting a sentinel would change duo step assignment
  -- for a merely unread name.
  local name = playerState.name
  local race = playerState.race
  if race == nil then
    race = "Unknown"
    defaultsApplied[#defaultsApplied + 1] = "race"
  end
  local class = playerState.class
  if class == nil then
    class = "Unknown"
    defaultsApplied[#defaultsApplied + 1] = "class"
  end
  local faction = playerState.faction
  if faction == nil then
    faction = "Unknown"
    defaultsApplied[#defaultsApplied + 1] = "faction"
  end
  if dataVersion == nil then
    dataVersion = "unknown"
    defaultsApplied[#defaultsApplied + 1] = "dataVersion"
  end
  if tuningVersion == nil then
    tuningVersion = "unknown"
    defaultsApplied[#defaultsApplied + 1] = "tuningVersion"
  end
  -- Plan line 411: a hearth edge is available only when
  -- hearth_available is true and the cooldown is 0. A missing field
  -- defaults to false and is recorded (plan 1.4), so a nil cooldown
  -- never means available downstream.
  local hearthAvailable = playerState.hearthAvailable
  if hearthAvailable == nil then
    hearthAvailable = false
    defaultsApplied[#defaultsApplied + 1] = "hearthAvailable"
  end
  -- A missing cooldown is recorded the same way (fix pass 4, Wave 4
  -- round 1): the value stays nil, which the legSeconds checks fail
  -- closed on (nil is never == 0), and the recording says the field
  -- was missing rather than measured. No numeric default is invented:
  -- any invented number would claim a cooldown nobody measured.
  if playerState.hearthCooldownSeconds == nil then
    defaultsApplied[#defaultsApplied + 1] = "hearthCooldownSeconds"
  end
  -- Shortcut spell cooldowns (Gemini pass B): the snapshot
  -- carries the adapter's map with only its numeric entries
  -- copied, so a later mutation of the adapter's table cannot
  -- rewrite a built snapshot. A missing map defaults to the
  -- empty map and is recorded: the router's capability
  -- contract reads an empty map as captured-but-unknown for
  -- every spell and fails closed, so an adapter that supplies
  -- nothing offers no shortcuts rather than offering them on
  -- knowledge alone.
  local spellCooldowns = {}
  if type(playerState.spellCooldownSeconds) == "table" then
    for spellId, seconds in pairs(playerState.spellCooldownSeconds) do
      if type(seconds) == "number" then
        spellCooldowns[spellId] = seconds
      end
    end
  else
    defaultsApplied[#defaultsApplied + 1] = "spellCooldownSeconds"
  end
  -- Shortcut spell usability (Gemini pass B round 2): the
  -- second evidence dimension, copied with only its boolean
  -- entries, under a different absence rule than the
  -- cooldown map above. A missing map stays NIL and is
  -- recorded as a default: nil is the honest representation
  -- of "this dimension was never captured" (the adapter's
  -- client has no usability surface), and the eligibility
  -- contract passes an uncaptured dimension while failing a
  -- captured map whose entry is missing or false. Defaulting
  -- to the empty map here would silently convert every
  -- uncaptured client to fail-closed.
  local spellUsable = nil
  if type(playerState.spellUsable) == "table" then
    spellUsable = {}
    for spellId, usable in pairs(playerState.spellUsable) do
      if type(usable) == "boolean" then
        spellUsable[spellId] = usable
      end
    end
  else
    defaultsApplied[#defaultsApplied + 1] = "spellUsable"
  end
  table.sort(defaultsApplied)

  local questLog = {}
  for i = 1, #logEntries do
    local entry = logEntries[i]
    local objectives = {}
    if entry.objectives then
      for j = 1, #entry.objectives do
        local objective = entry.objectives[j]
        objectives[#objectives + 1] = {
          text = objective.text,
          have = objective.have or 0,
          need = objective.need or 0,
          -- Per-objective finished flag (fix pass 18, capture
          -- F11): the adapter reports it and State used to drop
          -- it, so completion was re-derived from counts alone.
          finished = objective.finished == true,
        }
      end
    end
    questLog[#questLog + 1] = {
      questId = entry.questId,
      -- Title (fix pass 18, capture F5): Recorder names
      -- unknown-quest records from the log entry, and dropping
      -- the title forced every such record onto the
      -- "Unknown Quest <id>" fallback.
      title = entry.title,
      -- Failed flag (fix pass 18, capture F1): copied
      -- defensively, so an adapter that predates the field
      -- reads as not failed.
      isFailed = entry.isFailed == true,
      objectives = objectives,
      readyToTurnIn = entry.readyToTurnIn or false,
    }
  end
  table.sort(questLog, function(a, b) return a.questId < b.questId end)

  -- Ready-since stamps (corrective pass 9, V2; DR2-03): a
  -- ready entry carries the snapshot clock value at its
  -- first ready observation, carried forward from the
  -- previous snapshot while the quest stays ready, so the
  -- Planner can price how long a ready turn-in has been
  -- held. The stamp is session-local bookkeeping on the
  -- built entries only: it is not a log fact, questLogEqual
  -- does not compare it, it never enters the state version,
  -- and it is not read off the wire (partner entries are
  -- built by PartySync and never stamped, so a partner
  -- fact's age reads as unknown and earns no staleness
  -- treatment). A quest that leaves the log and becomes
  -- ready again starts a fresh stamp.
  local prevReadySince = {}
  if previous ~= nil and type(previous.questLog) == "table" then
    for i = 1, #previous.questLog do
      local pe = previous.questLog[i]
      if pe.readyToTurnIn and type(pe.readySince) == "number" then
        prevReadySince[pe.questId] = pe.readySince
      end
    end
  end
  for i = 1, #questLog do
    local e = questLog[i]
    if e.readyToTurnIn then
      e.readySince = prevReadySince[e.questId] or timeSeconds
    end
  end

  local hearthLocation = nil
  if playerState.hearthstoneLocation ~= nil then
    hearthLocation = {
      zoneId = playerState.hearthstoneLocation.zoneId,
      x = playerState.hearthstoneLocation.x,
      y = playerState.hearthstoneLocation.y,
    }
  end

  local xpVal = playerState.xp
  local xpMaxVal = playerState.xpMax
  local restedVal = playerState.restedXp
  if xpVal == nil and type(adapter.GetXpState) == "function" then
    local okXp, xpState = pcall(adapter.GetXpState, adapter)
    if okXp and type(xpState) == "table" then
      xpVal = xpState.xp
      xpMaxVal = xpState.xpMax
      restedVal = xpState.restedXp
    end
  end

  local function xpBucketFor(p)
    if p == nil or type(p.xp) ~= "number" or type(p.xpMax) ~= "number"
        or p.xpMax <= 0 then
      return nil
    end
    local rem = p.xpMax - p.xp
    -- Finer 1% granularity within 30% of leveling so ding-aware
    -- turn-in transitions trigger cleanly; coarse 5% buckets
    -- earlier in the bar so routine mob kills don't churn plans.
    if rem <= p.xpMax * 0.30 then
      return math.floor(p.xp / p.xpMax * 100)
    end
    return math.floor(p.xp / p.xpMax * 20) * 5
  end

  local function xpStateEqual(a, b)
    local ba, bb = xpBucketFor(a), xpBucketFor(b)
    if ba ~= bb then return false end
    local ra = (a ~= nil and type(a.restedXp) == "number" and a.restedXp > 0)
    local rb = (b ~= nil and type(b.restedXp) == "number" and b.restedXp > 0)
    return ra == rb
  end

  -- Hearth read honesty (fix pass 61): the snapshot claims a
  -- real hearth and bind read only when the adapter actually
  -- supplied the bind location and neither hearth field had
  -- to be defaulted above. The location is never fabricated
  -- (it is copied or left nil), and the two fields record
  -- their defaulting in defaultsApplied, so the three facts
  -- together separate a measured read from a filled-in one.
  -- Init's hydration gate reads this flag: a build that
  -- merely defaulted the hearth fields no longer proves the
  -- read happened.
  local hearthWasRead = hearthLocation ~= nil
  if hearthWasRead then
    for _, field in ipairs(defaultsApplied) do
      if field == "hearthAvailable"
          or field == "hearthCooldownSeconds" then
        hearthWasRead = false
        break
      end
    end
  end

  local snapshot = {
    version = 1,
    stateVersion = 1,
    player = {
      name = name,
      level = playerState.level,
      class = class,
      faction = faction,
      race = race,
      zoneId = posZoneId,
      x = posX,
      y = posY,
      xp = type(xpVal) == "number" and xpVal or nil,
      xpMax = type(xpMaxVal) == "number" and xpMaxVal or nil,
      restedXp = type(restedVal) == "number" and restedVal or nil,
    },
    completedQuests = copySet(completed),
    questLog = questLog,
    professions = copySet(professions),
    professionsComplete = professionsComplete,
    reputations = copySet(reputations),
    knownSpells = copySet(knownSpells),
    knownSpellsComplete = knownSpellsComplete,
    pet = pet,
    hearthAvailable = hearthAvailable,
    hearthCooldownSeconds = playerState.hearthCooldownSeconds,
    spellCooldownSeconds = spellCooldowns,
    spellUsable = spellUsable,
    hearthstoneLocation = hearthLocation,
    hearthWasRead = hearthWasRead,
    flightPaths = copySet(playerState.flightPaths),
    dungeonModes = copySet(dungeonModes),
    runIntent = copySet(runIntent),
    pinnedStops = copyList(pinnedStops),
    skippedStops = copySet(skippedStops),
    partner = copyPartnerRecord(partner),
    dataVersion = dataVersion,
    tuningVersion = tuningVersion,
    timeSeconds = timeSeconds,
    serverTimeSeconds = serverTimeSeconds,
    committedHorizon = nil,
    defaultsApplied = defaultsApplied,
    -- Per-source trust stamps (yoyo trust boundary): the
    -- status each source's observation carries on this
    -- snapshot, plus the observation generation where the
    -- adapter supplies one. Metadata only: contents are
    -- compared for stateVersion as before, never the stamps.
    questLogStatus = logStatus,
    questLogGeneration = logGeneration,
    completedStatus = completedStatus,
    completedGeneration = completedGeneration,
    -- Completed-history confidence (DR-R4-12-A): unlike the
    -- trust stamps above, partiality IS compared for
    -- stateVersion (see the equality below and the note at
    -- the meta read), because Eligibility's prerequisite
    -- classification is a function of it.
    completedHistoryPartial = completedPartial,
    completedHistorySource = completedSource,
    partnerLogStatus = nil,
    partnerCompletedStatus = nil,
    partnerPositionAgeSeconds = nil,
    partnerRevisionStale = false,
  }
  -- Partner log trust (yoyo trust boundary): the partner
  -- record arrives over PartySync, outside the adapter's
  -- degraded contract, and the wire carries no verdict. What
  -- the receiver does hold is an observation identity:
  -- PartySync stamps the record with the applied-frame
  -- identity (remoteSessionId, seq) of the latest applied
  -- log-bearing frame (publication contract D13: a SNAPSHOT,
  -- or a QUEST_ACCEPT, QUEST_COMPLETE, or QUEST_ABANDON
  -- delta). The record's stateVersion is NOT that identity:
  -- it steps on any sender rebuild, position included, so a
  -- rebuild that changes no log facts must not read as a new
  -- observation of the log. The stamp therefore names
  -- freshness, in the six-state model's partner terms:
  -- "trusted" is a valid partner observation (a distinct
  -- log-bearing frame identity, contents as received, the
  -- only stamp that can serve as evidence of the partner's
  -- CURRENT log); "stale" is the same log observation
  -- re-consumed (identity unchanged from the previous
  -- snapshot's record, whatever else moved: useful
  -- information, never fresh evidence, and it must not
  -- advance a destructive decision as if it were a new
  -- confirmation); "degraded" is a record that contradicts
  -- itself (duplicate quest rows, the wire shape of a torn
  -- read), where the last-known-good log is preserved for
  -- planning and the stamp blocks destructive use. A quest
  -- simply leaving the partner log is NOT degradation here:
  -- on a distinct log observation that is the partner's
  -- current log saying so, and a genuine partner abandonment
  -- must be able to confirm across two such observations.
  -- No record at all leaves the stamp nil: unavailable
  -- partner state. Records carrying no frame identity (a
  -- harness double, an older build) fall back to keying
  -- freshness on stateVersion, the pre-D13 behaviour. The
  -- judgement runs before the equality comparison below, so
  -- a preservation does not churn stateVersion.
  if snapshot.partner ~= nil then
    local record = snapshot.partner
    local seenPartner = {}
    local duplicate = false
    for _, e in ipairs(record.questLog or {}) do
      if e.questId ~= nil then
        if seenPartner[e.questId] then
          duplicate = true
          break
        end
        seenPartner[e.questId] = true
      end
    end
    local function sameLogObservation(a, b)
      if a == nil or b == nil then return false end
      -- Round 2 (V6): the sender's source generation,
      -- scoped to the remote session, is the observation
      -- identity when both records carry it. Frame identity
      -- is the fallback for records whose publications
      -- carry no source metadata, and stateVersion the
      -- fallback behind that; the fallbacks judge planning
      -- freshness only, and Init never counts destructive
      -- confirmations on them (Rowan Q2).
      if a.logSrcGen ~= nil and b.logSrcGen ~= nil then
        return a.logSrcGen == b.logSrcGen
          and a.logSrcSession == b.logSrcSession
      end
      if a.logSrcGen ~= nil or b.logSrcGen ~= nil then
        return false
      end
      if a.logObsSeq ~= nil and b.logObsSeq ~= nil then
        return a.logObsSeq == b.logObsSeq
          and a.logObsSession == b.logObsSession
      end
      if a.logObsSeq ~= nil or b.logObsSeq ~= nil then
        return false
      end
      return a.stateVersion ~= nil and b.stateVersion ~= nil
        and a.stateVersion == b.stateVersion
    end
    local function sameCompletedObservation(a, b)
      if a == nil or b == nil then return false end
      if a.completedSrcGen ~= nil and b.completedSrcGen ~= nil then
        return a.completedSrcGen == b.completedSrcGen
          and a.completedSrcSession == b.completedSrcSession
      end
      if a.completedSrcGen ~= nil or b.completedSrcGen ~= nil then
        return false
      end
      if a.completedObsSeq ~= nil and b.completedObsSeq ~= nil then
        return a.completedObsSeq == b.completedObsSeq
          and a.completedObsSession == b.completedObsSession
      end
      if a.completedObsSeq ~= nil or b.completedObsSeq ~= nil then
        return false
      end
      return a.stateVersion ~= nil and b.stateVersion ~= nil
        and a.stateVersion == b.stateVersion
    end
    -- The partner completed set's own trust verdict (round
    -- 2, V7): the two partner sources are independent, so
    -- the completed set is judged on its own identity and
    -- its own carried status, never on the log's. A
    -- degraded carried status degrades the verdict; the
    -- same observation re-consumed is stale; a distinct
    -- one is trusted.
    -- Staged generation (round 3, W3): while PartySync
    -- holds a newer completed generation at its completion
    -- boundary (completedSrcStaged on the record), the
    -- published observation is still the previous one, so
    -- the previous completed set and its identities are
    -- served and the stamp is stale: the consumer cannot
    -- observe a partially applied generation in contents,
    -- identity, or verdict. With no previous record there
    -- is no complete observation to serve, and the stamp
    -- is degraded rather than trusted.
    -- Preservation at the staging boundary (round 4, X1
    -- and D1): the staged marker now carries the source's
    -- pre-generation contents, preserved by PartySync from
    -- the pre-application record when staging began. When
    -- it does, those contents are what is served: they are
    -- the record's own last complete observation, so they
    -- hold on the first build of a session (no previous
    -- snapshot exists in the startup sequence, and round
    -- 3's restore served the torn set there) and when the
    -- previous snapshot predates an intervening snapshot
    -- publication (where the restore silently reverted
    -- that publication). The record's published identities
    -- already name that observation and are not restored.
    -- The stamp follows the observation served: degraded
    -- when the staged generation failed validation (round
    -- 4, X2), stale when the observation was already
    -- consumed, trusted on its first consumption. The
    -- round 3 restore below remains as the fallback for a
    -- marker that carries no preserved contents.
    local completedPending = record.completedSrcStaged ~= nil
    if completedPending then
      local staged = record.completedSrcStaged
      if type(staged) == "table"
          and type(staged.prev) == "table" then
        record.completedQuests = copySet(staged.prev)
        if staged.degraded then
          snapshot.partnerCompletedStatus = "degraded"
        elseif previous ~= nil and previous.partner ~= nil
            and sameCompletedObservation(record,
              previous.partner) then
          snapshot.partnerCompletedStatus =
            (peekOnly and previous.partnerCompletedStatus) or "stale"
        else
          snapshot.partnerCompletedStatus = "trusted"
        end
      elseif previous ~= nil and previous.partner ~= nil
          and type(previous.partner.completedQuests) == "table" then
        local prev = copyPartnerRecord(previous.partner)
        record.completedQuests = prev.completedQuests
        record.completedObsSession = prev.completedObsSession
        record.completedObsSeq = prev.completedObsSeq
        record.completedSrcSession = prev.completedSrcSession
        record.completedSrcGen = prev.completedSrcGen
        record.completedSrcStatus = prev.completedSrcStatus
        snapshot.partnerCompletedStatus = "stale"
      else
        snapshot.partnerCompletedStatus = "degraded"
      end
    elseif record.completedSrcStatus ~= nil
        and record.completedSrcStatus ~= "trusted" then
      snapshot.partnerCompletedStatus = "degraded"
    elseif previous ~= nil and previous.partner ~= nil
        and sameCompletedObservation(record, previous.partner) then
      snapshot.partnerCompletedStatus =
        (peekOnly and previous.partnerCompletedStatus) or "stale"
    else
      snapshot.partnerCompletedStatus = "trusted"
    end
    if duplicate then
      if previous ~= nil and previous.partner ~= nil
          and type(previous.partner.questLog) == "table" then
        local prev = copyPartnerRecord(previous.partner)
        record.questLog = prev.questLog
        -- Generation discipline (Rowan's hard rule): a
        -- degraded partner observation must not mint a new
        -- observation identity. PartySync stamped the applied
        -- frame's identity on the wire record, but the
        -- identity this snapshot publishes for the LOG is
        -- the last trusted one, so no consumer can count the
        -- degraded frame as a fresh observation of the log.
        record.logObsSession = prev.logObsSession
        record.logObsSeq = prev.logObsSeq
        record.logSrcSession = prev.logSrcSession
        record.logSrcGen = prev.logSrcGen
        record.logSrcStatus = prev.logSrcStatus
        -- The completed set is NOT restored (round 2, V7):
        -- its contents and both of its identities are its
        -- own observation, judged by the verdict above. The
        -- round 1 whole-record restore left new completed
        -- contents carrying the old identity, a value
        -- wearing another observation's name; source
        -- independence is the fix, not a wider restore.
      end
      snapshot.partnerLogStatus = "degraded"
    elseif record.logSrcStaged ~= nil then
      -- Staged generation (round 3, W3): the log source's
      -- newer generation has not reached its completion
      -- boundary on the receiver, so the published
      -- observation is still the previous one. Serve the
      -- previous complete log under its own identities and
      -- stamp stale, exactly the preservation shape the
      -- degraded branch above uses, so no consumer can
      -- observe the partially applied generation. With no
      -- previous record the partial contents stand, but
      -- the stamp is degraded, never trusted.
      -- Preservation at the staging boundary (round 4, X1
      -- and D1): as with the completed source above, the
      -- staged marker carries the log's pre-generation
      -- contents, preserved by PartySync when staging
      -- began, and those are served when present: the
      -- startup sequence's first build has no previous
      -- snapshot to restore from, and a previous snapshot
      -- that predates an intervening snapshot publication
      -- would revert that publication. The stamp follows
      -- the observation served (degraded on a validation
      -- failure, stale on re-consumption, trusted on
      -- first consumption), and the round 3 restore
      -- remains as the fallback for a marker without
      -- preserved contents.
      local staged = record.logSrcStaged
      if type(staged) == "table"
          and type(staged.prev) == "table" then
        record.questLog = staged.prev
        if staged.degraded then
          snapshot.partnerLogStatus = "degraded"
        elseif previous ~= nil and previous.partner ~= nil
            and sameLogObservation(record, previous.partner) then
          snapshot.partnerLogStatus =
            (peekOnly and previous.partnerLogStatus) or "stale"
        else
          snapshot.partnerLogStatus = "trusted"
        end
      elseif previous ~= nil and previous.partner ~= nil
          and type(previous.partner.questLog) == "table" then
        local prev = copyPartnerRecord(previous.partner)
        record.questLog = prev.questLog
        record.logObsSession = prev.logObsSession
        record.logObsSeq = prev.logObsSeq
        record.logSrcSession = prev.logSrcSession
        record.logSrcGen = prev.logSrcGen
        record.logSrcStatus = prev.logSrcStatus
        if type(staged) == "table" and staged.degraded then
          snapshot.partnerLogStatus = "degraded"
        else
          snapshot.partnerLogStatus = "stale"
        end
      else
        snapshot.partnerLogStatus = "degraded"
      end
    elseif record.logSrcStatus ~= nil
        and record.logSrcStatus ~= "trusted" then
      -- A publication whose source observation was itself
      -- degraded (round 2, V6): the contents are the
      -- sender's last-known-good, fit for planning, but the
      -- observation is degraded and mints no confirmation.
      snapshot.partnerLogStatus = "degraded"
    elseif previous ~= nil and previous.partner ~= nil
        and sameLogObservation(record, previous.partner) then
      snapshot.partnerLogStatus =
        (peekOnly and previous.partnerLogStatus) or "stale"
    else
      snapshot.partnerLogStatus = "trusted"
    end
    -- Position age (publication contract D10, corrected
    -- in the pass 5 closure): the record's position
    -- sample time against this build's SERVER clock. The
    -- stamp and the comparison both live in server time
    -- (GetServerTime, pinned for this client), the one
    -- clock both clients share; the earlier form compared
    -- against timeSeconds, a per-client uptime, so the
    -- difference of two clients' uptimes could be
    -- negative or absurd and meant nothing. Guards for a
    -- mixed pair: a legacy peer's stamp is an
    -- uptime-scale value, which lands far outside any
    -- plausible age window under this comparison, and a
    -- stamp ahead of this client's server clock is
    -- likewise unusable; both read nil (unknown), never
    -- negative and never absurd. The window is one hour:
    -- a position older than that is stale for planning
    -- long before its exact age matters, and PartySync's
    -- own stale timeout fires at 60 s.
    if record.positionSampledAt ~= nil
        and snapshot.serverTimeSeconds ~= nil then
      local age = snapshot.serverTimeSeconds
        - record.positionSampledAt
      if age >= 0 and age <= 3600 then
        snapshot.partnerPositionAgeSeconds = age
      end
    end
    -- Revision freshness (contract D12, DR4-08): the
    -- partner has announced a newer planning revision
    -- than the one this record incorporates, so the held
    -- projection is stale by the contract's bookkeeping
    -- even though its per-source stamps may read trusted.
    -- A freshness fact, not a trust verdict: planning may
    -- proceed from the record, and the horizon stamps the
    -- revision it priced from (D14).
    snapshot.partnerRevisionStale =
      record.announcedRev ~= nil
      and record.projectionRev ~= nil
      and record.announcedRev > record.projectionRev
    -- Build classification (contract D17): at equal
    -- protocol, a partner on a different build is degraded
    -- for trust purposes, whatever its per-source stamps
    -- say. Sync continues and planning proceeds; no
    -- destructive verdict or confirmation may rest on the
    -- observation.
    if record.buildMismatch == true then
      snapshot.partnerLogStatus = "degraded"
      snapshot.partnerCompletedStatus = "degraded"
    end
  end
  -- Observed regional history (corrective pass 9, family
  -- V3, increment 3; DR-R2-09): the local player's observed
  -- regional occupancy, folded from one build to the next
  -- on the readySince carry-forward pattern and carried on
  -- the snapshot as regionalHistory, with the paired latch
  -- beside it as regionalPairedLatch. The value is the
  -- local seat's alone: .local holds { current, departed }
  -- and .partner is always nil (no wire carriage, the
  -- design's Q1 ruling). Neither field enters the
  -- stateVersion equality below: history-driven ordering
  -- differences surface only at replans a material fact
  -- already triggered, the boundary V2-F1 established for
  -- readySince.
  --
  -- The fold runs only while no partner session is
  -- admitted. Admission comes from the adapter's
  -- party-session meta when it supplies one: production
  -- Init answers it from the PartySync session lifecycle,
  -- so a temporarily unavailable partner record (stale
  -- handling, partial hydration, resync) never reads as a
  -- session end. Without the meta, admission is inferred
  -- from a partner record on this or the previous snapshot
  -- and the inference latches: once a session has been
  -- seen, a later partnerless snapshot does not release
  -- it. The paired-session lifecycle governs accumulation;
  -- the Planner's read-point gate governs consumption and
  -- is the second, independent guard.
  --
  -- Admission VOIDS the accumulated history (it does not
  -- suspend it), and the first build after the session
  -- ends restarts from empty, seeding current from that
  -- build's own observation: no pre-pairing history can
  -- reactivate, and none accumulates during the session.
  --
  -- An observation is proven only when the position's
  -- region is known AND the position was not defaulted
  -- in this build: the fabricated zone-0 default and
  -- any regionless zone are unproven, and so is a valid
  -- zone id whose coordinates were unread, which the
  -- position defaulting above records as "position" in
  -- this build's defaultsApplied while supplying
  -- fabricated coordinates (corrective pass 9, family
  -- V3-F1: the fold reads that established marker, the
  -- same record TownStop and Eligibility consume; no
  -- parallel position-confidence mechanism is kept). A proven observation
  -- after an unproven one re-seeds current WITHOUT
  -- recording an inferred departure, and removes the
  -- observed region from departed if present (the
  -- observation-gap invariant, Rowan's qualification A:
  -- A then B gives current B, departed {A}; an unproven
  -- observation gives current unknown, departed {A}; A
  -- again gives current A, departed EMPTY). Missing
  -- observations never infer continuous movement.
  local sessionMeta = readAdapterMeta(adapter,
    "GetPartySessionMeta")
  local prevLatch = previous ~= nil
    and previous.regionalPairedLatch == true
  local pairedNow
  if sessionMeta ~= nil then
    pairedNow = sessionMeta.admitted == true
  else
    pairedNow = snapshot.partner ~= nil or prevLatch
  end
  snapshot.regionalPairedLatch = pairedNow
  snapshot.bagDeliveries = localDeliveries(adapter, snapshot, data)
  local histLocal = { current = nil, departed = {} }
  if not pairedNow and not prevLatch
      and previous ~= nil
      and type(previous.regionalHistory) == "table"
      and type(previous.regionalHistory["local"]) == "table" then
    local pl = previous.regionalHistory["local"]
    histLocal.current = pl.current
    if type(pl.departed) == "table" then
      for i = 1, #pl.departed do
        histLocal.departed[i] = pl.departed[i]
      end
    end
  end
  if not pairedNow then
    local regionsMod = nil
    if type(FG) == "table" then regionsMod = FG.Regions end
    local positionDefaulted = false
    for _, field in ipairs(defaultsApplied) do
      if field == "position" then
        positionDefaulted = true
        break
      end
    end
    local observed = nil
    if regionsMod ~= nil and data ~= nil
        and not positionDefaulted then
      observed = regionsMod.RegionOf(posZoneId, data)
    end
    if observed == nil then
      -- Unproven observation: the chain breaks and
      -- departed is preserved exactly.
      histLocal.current = nil
    elseif histLocal.current == nil then
      -- Seed, or re-seed after a gap: no departure is
      -- recorded, and the observed region leaves departed
      -- if it was there (qualification A).
      removeRegion(histLocal.departed, observed)
      histLocal.current = observed
    elseif histLocal.current ~= observed then
      -- A proven transition: the old current departs (to
      -- the most-recent end), the observed region leaves
      -- departed if present (re-entry), and the retention
      -- cap evicts whole least-recent entries.
      local old = histLocal.current
      removeRegion(histLocal.departed, old)
      histLocal.departed[#histLocal.departed + 1] = old
      removeRegion(histLocal.departed, observed)
      histLocal.current = observed
      local cap = tuning ~= nil
        and tuning.regionalHistoryMaxRegions or nil
      if type(cap) ~= "number" or cap < 0 then cap = 50 end
      while #histLocal.departed > cap do
        table.remove(histLocal.departed, 1)
        perfInc("regionalHistoryEvictions")
      end
    else
      -- Same region as current: the invariant guard (the
      -- current region is never also departed).
      removeRegion(histLocal.departed, observed)
    end
  end
  snapshot.regionalHistory = { ["local"] = histLocal,
    partner = nil }

  if previous ~= nil then
    snapshot.committedHorizon = previous.committedHorizon
    local function regionalHistoryEqual(a, b)
      local al = type(a) == "table" and a["local"] or nil
      local bl = type(b) == "table" and b["local"] or nil
      if al == nil and bl == nil then return true end
      if al == nil or bl == nil then return false end
      if al.current ~= bl.current then return false end
      return idsEqual(al.departed, bl.departed)
    end
    local same = snapshot.player.name == previous.player.name
      and snapshot.player.level == previous.player.level
      and snapshot.player.class == previous.player.class
      and snapshot.player.faction == previous.player.faction
      and snapshot.player.race == previous.player.race
      and snapshot.player.zoneId == previous.player.zoneId
      and snapshot.player.x == previous.player.x
      and snapshot.player.y == previous.player.y
      and idsEqual(snapshot.defaultsApplied, previous.defaultsApplied)
      and regionalHistoryEqual(snapshot.regionalHistory, previous.regionalHistory)
      and xpStateEqual(snapshot.player, previous.player)
      and setsEqual(snapshot.completedQuests, previous.completedQuests)
      and (snapshot.completedHistoryPartial == true)
        == (previous.completedHistoryPartial == true)
      and questLogEqual(snapshot.questLog, previous.questLog)
      and (snapshot.bagDeliveries == previous.bagDeliveries
        or setsEqual(snapshot.bagDeliveries, previous.bagDeliveries))
      and tablesEqual(snapshot.professions, previous.professions)
      and snapshot.professionsComplete == previous.professionsComplete
      and tablesEqual(snapshot.reputations, previous.reputations)
      and setsEqual(snapshot.knownSpells, previous.knownSpells)
      and shortcutReadinessDigest(snapshot)
        == shortcutReadinessDigest(previous)
      and snapshot.knownSpellsComplete == previous.knownSpellsComplete
      and petEqual(snapshot.pet, previous.pet)
      and snapshot.hearthAvailable == previous.hearthAvailable
      and snapshot.hearthCooldownSeconds
        == previous.hearthCooldownSeconds
      and locationEqual(snapshot.hearthstoneLocation,
        previous.hearthstoneLocation)
      and setsEqual(snapshot.flightPaths, previous.flightPaths)
      and tablesEqual(snapshot.dungeonModes, previous.dungeonModes)
      and tablesEqual(snapshot.runIntent, previous.runIntent)
      and idsEqual(snapshot.pinnedStops, previous.pinnedStops)
      and setsEqual(snapshot.skippedStops, previous.skippedStops)
      and partnerEqual(snapshot.partner, previous.partner, true)
      and snapshot.dataVersion == previous.dataVersion
      and snapshot.tuningVersion == previous.tuningVersion
    if same then
      snapshot.stateVersion = previous.stateVersion
    else
      snapshot.stateVersion = previous.stateVersion + 1
    end
  end
  return snapshot
end

if type(FG) == "table" then
  FG.State = State
end

return State
