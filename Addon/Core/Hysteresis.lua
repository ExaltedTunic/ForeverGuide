-- Hysteresis: decides whether a candidate horizon replaces the committed one.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- Contract: plan Sections 1.5 and 2.6 Step 7.
--
-- ShouldSwitch(currentHorizon, candidateHorizon, nowSeconds, tuning,
--   eventFacts) returns true or false plus a reason string, plus a switch
-- kind ("hard" for invalidations, "soft" for improvement switches).
-- eventFacts carries the event and eligibility facts the horizons alone
-- cannot show: completedQuests, logSet, logReady, blocked, playerLevel,
-- prevLevel. Without it, completion and level-jump invalidation cannot
-- be seen and only the horizon comparison runs.
-- Yoyo fix: eventFacts.logTrustConfirmed reports whether the caller
-- has seen the log absence observation behind the "current step
-- abandoned" verdict confirmed across
-- Tuning.hardInvalidationConfirmReads independent snapshots. When
-- the caller supplies false, that verdict does not fire: a single
-- degraded quest log read cannot discard the committed plan. The
-- Accept presence verdict is deliberately not gated: the evidenced
-- degradation mode is omission (reads going empty), which cannot
-- fabricate the committed quest's presence in the log, and that
-- presence is corroborated by the same snapshot's frontier, which
-- plans the quest as in-log work. Callers that omit the field
-- (unit isolation) keep the historical immediate behaviour; Init,
-- the only production caller, always supplies it.
-- Trust boundary (deep review 2026-11-28, R5): the
-- empty-candidate verdict is gated the same way in spirit.
-- eventFacts.candidateFactsTrusted reports whether the
-- snapshot the candidate was built from carried trustworthy
-- observations for the sources that can empty a plan (the
-- quest log, the completed set, the partner log). When the
-- caller supplies false, an empty candidate keeps the
-- committed horizon instead of hard-switching it away; and
-- an empty candidate never hard-switches while the
-- committed quest is still in the caller's log set and not
-- completed, because that shape contradicts the verdict's
-- own premise. A genuinely finished plan (committed quest
-- completed or truly gone, facts trusted) still hard
-- switches, so finished routes clear.
-- Round 2 (V4, Rowan Q3): the gate is the abandonment
-- contract itself, not a spirit of it. The verdict's
-- absence premise requires eventFacts.logTrustConfirmed
-- exactly as the abandonment verdict does, and a positively
-- completed committed quest switches immediately on
-- eventFacts.ownerCompletedTrusted, the caller's verdict
-- on the step owner's completed source. The full table is
-- stated at the empty-candidate branch in ShouldSwitch.
-- Cross-pricing-epoch guard (yoyo ordering pass addendum,
-- Rowan's review; owner ruling Nov 28, 2026): the soft
-- price comparison below runs only when the committed
-- horizon and the candidate carry the same
-- plannedTravelSig. The committed horizon's stored prices
-- were computed under its stamped travel facts, so a
-- candidate priced under different travel facts is not
-- comparable to them in either direction, and the locked
-- stale-price ruling (decision record R2) forbids
-- repricing the committed side to make them comparable.
-- Across a signature change the price verdict is refused
-- and the commitment is held; hard invalidation above is
-- untouched, and a genuinely new commitment establishes
-- its own pricing baseline. The owner declined the two
-- alternatives (one-time repricing on a signature change,
-- and a pricing-epoch reset accepting the fresh candidate
-- without comparison): the stale-price ruling stays
-- strict. The key is plannedTravelSig, not
-- plannedFactsSig: a completion or objective update
-- changes the facts without changing the pricing context.
-- A horizon carrying no plannedTravelSig has no
-- established pricing context to differ from, so the
-- guard does not fire for it.
-- Fix pass 7 Wave B: the full plan 1.5 split is built here. Tactical
-- switches (candidate current step in the same zone or the same
-- cluster as the committed current step) use the tactical bar and
-- dwell; strategic switches (zone or cluster change) use the
-- strategic bar and dwell, the strategic minimum interval, and the
-- strategic switch rate cap. The 5 second challenger check applies
-- to both: a challenger meeting its bar must still be better on
-- re-evaluation challengerRecheckSeconds later, which the caller
-- reports as challengerDurationSeconds in eventFacts. Every
-- threshold is read from Data/Tuning.lua; this file carries no
-- numeric threshold literals.

local _, FG = ...
local Hysteresis = {}

-- The steps of a horizon in order: current step plus next steps.
local function horizonSteps(horizon)
  local steps = {}
  if horizon == nil or horizon.currentStep == nil then return steps end
  steps[1] = horizon.currentStep
  local nextSteps = horizon.nextSteps or {}
  for i = 1, #nextSteps do steps[#steps + 1] = nextSteps[i] end
  return steps
end

-- An overlap block carries the full cost of all folded quests.
-- Same-quest objectives already belong to one quest estimate.
local function stepWorkUnits(step)
  if type(step.block) == "table"
      and type(step.block.members) == "table" then
    -- One unit for the step itself, plus one per folded
    -- cross-quest member: a folded quest's seconds were
    -- added into this step's estimatedSeconds when it
    -- folded, so the unit count keeps a prefix priced in
    -- work units comparing the same work before and after
    -- folding (fix pass 58 stage 3). Same-quest members
    -- (fix pass 63) add NO unit: their objectives' seconds
    -- were always inside this step's own estimate, because
    -- the quest's one fact prices every unfinished objective
    -- together; counting them would shrink the matched
    -- prefix and misquote every switch saving on a
    -- consolidated step (the f4 replay specimen).
    local units = 1
    for i = 1, #step.block.members do
      local m = step.block.members[i]
      if not m.lead and not m.sameQuest then
        units = units + 1
      end
    end
    return units
  end
  return 1
end

-- One step's XP evidence, through the same field chain
-- horizonXpTotal reads: the step xp, xpValue, or questXp
-- field, or a carried quest record's xp. Nil when the step
-- carries no XP evidence at all.
local function stepXpOf(step)
  local xp = step.xp
  if xp == nil then xp = step.xpValue end
  if xp == nil then xp = step.questXp end
  if xp == nil and type(step.quest) == "table" then
    xp = step.quest.xp
  end
  return xp
end

local function prefixPrices(steps)
  local prices, seconds, units = {}, 0, 0
  for _, step in ipairs(steps) do
    units = units + stepWorkUnits(step)
    if units > 4 then break end
    seconds = seconds and step.estimatedSeconds and (seconds + step.estimatedSeconds)
    prices[units] = seconds or false
  end
  return prices
end

-- The prefix profile: cumulative seconds AND cumulative XP
-- at each work-unit boundary, over the same walk
-- prefixPrices makes. A boundary's XP is recorded only
-- when EVERY step inside it carries XP evidence: a step
-- without evidence makes the prefix total unknowable, not
-- zero, and the soft comparison's progression terms must
-- not judge on a lower bound (corrective pass 3, G5).
local function prefixProfile(steps)
  local prices, xpAt, seconds, units = {}, {}, 0, 0
  local xpSum, xpAllKnown = 0, true
  for _, step in ipairs(steps) do
    units = units + stepWorkUnits(step)
    if units > 4 then break end
    seconds = seconds and step.estimatedSeconds and (seconds + step.estimatedSeconds)
    prices[units] = seconds or false
    local xp = stepXpOf(step)
    if xp == nil then xpAllKnown = false end
    if xpAllKnown then
      xpSum = xpSum + (xp or 0)
      xpAt[units] = xpSum
    end
  end
  return prices, xpAt
end

-- Compare the largest shared boundary. Charging a whole block across a
-- boundary inside it would quote savings for doing fewer quests.
function Hysteresis.MatchedPrefixSeconds(current, candidate)
  local old = prefixPrices(horizonSteps(current))
  local new = prefixPrices(horizonSteps(candidate))
  for units = 4, 1, -1 do
    if old[units] ~= nil and new[units] ~= nil then
      return old[units] or nil, new[units] or nil
    end
  end
end

-- The matched-prefix comparison (corrective pass 3, G5):
-- the same largest shared boundary MatchedPrefixSeconds
-- uses, returning both horizons' seconds and the XP each
-- delivers inside that boundary (nil for a side whose
-- prefix XP is not fully evidenced). The soft verdict
-- compares progression over this comparable prefix, not
-- only time (DR-R3-08 as settled by DR4-22).
function Hysteresis.MatchedPrefixComparison(current, candidate)
  local oldPrices, oldXp = prefixProfile(horizonSteps(current))
  local newPrices, newXp = prefixProfile(horizonSteps(candidate))
  for units = 4, 1, -1 do
    if oldPrices[units] ~= nil and newPrices[units] ~= nil then
      return oldPrices[units] or nil, newPrices[units] or nil,
        oldXp[units], newXp[units]
    end
  end
end

-- Total planned XP of a horizon over its full sequence (current
-- step plus every next step), the no-less-work guard input. A
-- step carries XP through its quest data: the step xp, xpValue,
-- or questXp field, a carried quest record's xp, or a horizon
-- level totalPlannedXp or plannedXp. A step whose XP is
-- unavailable contributes zero, which is conservative for the
-- candidate: a candidate that cannot show at least as much
-- planned work as the committed horizon does not switch on a
-- soft bar. When neither horizon carries any XP evidence both
-- totals are zero and the guard passes, so horizons priced
-- before steps carried XP behave exactly as before.
local function horizonXpTotal(horizon, steps)
  if horizon.totalPlannedXp ~= nil then return horizon.totalPlannedXp end
  if horizon.plannedXp ~= nil then return horizon.plannedXp end
  local total = 0
  for i = 1, #steps do
    local xp = stepXpOf(steps[i])
    if xp ~= nil then total = total + xp end
  end
  return total
end

-- The cluster a step belongs to, from whichever field the step
-- carries: cluster, clusterId, or cluster_id.
local function stepCluster(step)
  if step == nil then return nil end
  if step.cluster ~= nil then return step.cluster end
  if step.clusterId ~= nil then return step.clusterId end
  return step.cluster_id
end

-- The one strategic-switch classification (plan 1.5;
-- corrective pass 3, G3): a candidate step is "tactical"
-- when it sits in the same zone as the committed step, or
-- in the same cluster when both steps carry a cluster and
-- they match; anything else is "strategic". ShouldSwitch's
-- evaluation and Init's commit bookkeeping both consume
-- this function: the bookkeeping used to carry a local
-- copy whose tests (zone differs, cluster differs) were
-- not the complement of the tactical test, so the two
-- surfaces classified the same switch differently in both
-- directions (DR-R3-05). Returns nil when either step is
-- missing (no classification exists).
function Hysteresis.ClassifySwitch(currentStep, candidateStep)
  if currentStep == nil or candidateStep == nil then
    return nil
  end
  local sameZone = candidateStep.zoneId ~= nil
    and candidateStep.zoneId == currentStep.zoneId
  local currentCluster = stepCluster(currentStep)
  local candidateCluster = stepCluster(candidateStep)
  local sameCluster = currentCluster ~= nil
    and candidateCluster ~= nil
    and candidateCluster == currentCluster
  if sameZone or sameCluster then return "tactical" end
  return "strategic"
end

-- Step kinds whose action needs the quest in the log. An Accept step is
-- the opposite: its quest is not in the log yet.
local IN_LOG_KINDS = {
  Kill = true, Collect = true, Interact = true, Use = true, Explore = true,
}

-- Stored prefix prices include the approach from the planning
-- position. Never count ground already covered as a saving.
function Hysteresis.SamePriceOrigin(current, candidate)
  local a = current and current.plannedOrigin
  local b = candidate and candidate.plannedOrigin
  if not a or not b then return true end
  for i = 1, 6 do if a[i] ~= b[i] then return false end end
  return true
end

local function objectiveDone(logEntry, step)
  if logEntry == nil then return false end
  local progress = (logEntry.objectives or {})[step.objectiveIndex]
  if progress == nil then return false end
  return progress.finished == true
    or ((progress.need or 0) > 0 and (progress.have or 0) >= progress.need)
end

function Hysteresis.ShouldSwitch(currentHorizon, candidateHorizon,
    nowSeconds, tuning, eventFacts)
  -- Tuning is required (fix pass 3 F5): the duplicated fallback
  -- table was removed so Data/Tuning.lua is the only source, and the
  -- per-read defaults went with it, so a call without tuning fails
  -- with a named reason instead of silently running on stale
  -- constants. A missing tuning table is a refusal, like an
  -- unavailable candidate, not a switch.
  if tuning == nil then
    return false, "tuning is required", "soft"
  end
  local t = tuning
  local strategicDwell = t.minDwellSeconds
  local strategicPercent = t.softImprovementPercent
  local strategicSeconds = t.softDetourSeconds
  local tacticalDwell = t.tacticalDwellSeconds or t.challengerRecheckSeconds
  local tacticalPercent = t.tacticalImprovementPercent
  local tacticalSeconds = t.tacticalDetourSeconds
  local challengerSeconds = t.challengerRecheckSeconds
    or t.tacticalDwellSeconds
  local strategicInterval = t.strategicMinIntervalSeconds
  local strategicCap = t.maxStrategicSwitchesPer10Min

  -- The event facts are parsed before the horizon checks
  -- (yoyo trust boundary, R5): the empty-candidate verdict
  -- below consults them, so they must exist by then.
  local facts = eventFacts or {}
  local completed = facts.completedQuests or {}
  if currentHorizon == nil then
    return true, "no current horizon", "hard"
  end
  if candidateHorizon == nil then
    return false, "candidate horizon unavailable", "soft"
  end
  local current = currentHorizon.currentStep
  if current == nil then
    return true, "no current step", "hard"
  end
  local candidate = candidateHorizon.currentStep
  if candidate == nil then
    -- Empty-candidate verdict (yoyo trust boundary, R5;
    -- round 2, V4 and Rowan's Q3 owner table): an empty
    -- candidate is a destructive verdict, and it shares
    -- the abandonment contract below. The rows of the
    -- table, in the order they are judged:
    --   positively completed: an immediate legitimate
    --     switch. Completion is a positive fact, not an
    --     absence, and needs no confirmation count,
    --     provided the caller does not mark the
    --     completion's own owning source untrusted
    --     (eventFacts.ownerCompletedTrusted, judged by the
    --     caller on the step owner's completed set).
    --   untrusted facts: hold. A candidate whose facts the
    --     caller marks untrusted (stale, degraded, or
    --     unavailable owning observations among them)
    --     keeps the committed horizon.
    --   owner verdict (blocked with a hard-gate reason):
    --     hard switch (corrective pass 3, G2; DR-R3-04 as
    --     settled by DR4-19). The owner's own eligibility
    --     verdict on the committed quest is a positive
    --     destructive fact of the same standing as the
    --     blocked check on the non-empty path below, and
    --     it is judged BEFORE the still-in-log row: a
    --     failed quest stays in the log, so the row below
    --     would otherwise sustain the commitment against
    --     the verdict forever. The two trivial-block
    --     reasons the main blocked check excludes are
    --     excluded here on the same terms. Facts trusted
    --     is already established: the untrusted row above
    --     has passed.
    --   committed quest still in the log, not completed:
    --     hold. The candidate contradicts the log it was
    --     built from; the plan is not finished, whatever
    --     emptied the frontier.
    --   absence at confirmation count 1: hold. For in-log
    --     step kinds the verdict rests on the quest's
    --     absence, and absence must earn the same
    --     two-distinct-trusted-observation confirmation
    --     the abandonment verdict requires
    --     (eventFacts.logTrustConfirmed). One trusted
    --     absence observation never hard-switches.
    --   confirmed absence on trusted facts: hard switch,
    --     so genuinely finished or abandoned routes clear.
    -- Callers that supply none of the trust facts (unit
    -- isolation) keep the historical behaviour only when
    -- the log does not contradict the verdict either.
    if completed[current.questId]
        and facts.ownerCompletedTrusted ~= false then
      return true, "current step completed", "hard"
    end
    if facts.candidateFactsTrusted == false then
      return false,
        "horizon is empty: candidate facts untrusted", "soft"
    end
    local emptyBlocked = (facts.blocked or {})[current.questId]
    if emptyBlocked ~= nil
        and emptyBlocked ~= "low XP leaf, no downstream unlock"
        and emptyBlocked
          ~= "low XP joint prerequisite, no bridge credit" then
      return true,
        "current step no longer eligible: " .. emptyBlocked,
        "hard"
    end
    local emptyGated = facts.dungeonGated
    if emptyGated ~= nil and emptyGated[current.questId] then
      return true, "current step dungeon is Off", "hard"
    end
    local emptyCleanup = candidateHorizon.cleanupCandidates or {}
    for i = 1, #emptyCleanup do
      local entry = emptyCleanup[i]
      local id = entry
      if type(entry) == "table" then id = entry.questId end
      if id == current.questId then
        return true, "current step is an outleveled leaf", "hard"
      end
    end
    if current.stepKind == "Accept" and facts.logSet
        and facts.logSet[current.questId] then
      return true, "current step action completed", "hard"
    end
    if IN_LOG_KINDS[current.stepKind] then
      for _, entry in ipairs(facts.questLog or {}) do
        if entry.questId == current.questId and objectiveDone(entry, current) then
          return true, "current step objective completed", "hard"
        end
      end
    end
    if facts.logSet ~= nil and facts.logSet[current.questId]
        and not completed[current.questId] then
      return false,
        "horizon is empty: committed quest still in log", "soft"
    end
    local emptyKind = current.stepKind
    if (emptyKind == "TurnIn" or IN_LOG_KINDS[emptyKind])
        and facts.logSet ~= nil
        and not facts.logSet[current.questId]
        and facts.logTrustConfirmed == false then
      return false,
        "horizon is empty: absence unconfirmed", "soft"
    end
    local reason = "horizon is empty"
    if candidateHorizon.why ~= nil then
      reason = reason .. ": " .. candidateHorizon.why
    end
    return true, reason, "hard"
  end
  -- Hard invalidation from the event and eligibility facts, plan 1.5.
  -- The horizons alone cannot show these: a completed step still sits
  -- in the committed horizon until a switch moves it, and a level jump
  -- is not visible in either horizon.
  local qid = current.questId
  local kind = current.stepKind
  -- The completion verdict is destructive the same way
  -- the empty-candidate one is (round 3, W2, C2): when the
  -- caller marks the step owner's completed source
  -- untrusted for destructive use (a metadata-less legacy
  -- record whose freshness State labelled trusted, say),
  -- a positive entry in the relativized completed set does
  -- not authorize the switch. Callers that supply no such
  -- verdict (unit isolation) keep the historical behaviour,
  -- exactly as on the empty-candidate row above.
  if completed[qid] and facts.ownerCompletedTrusted ~= false then
    return true, "current step completed", "hard"
  end
  -- A missing log set means unknown, never an empty log: the log rules
  -- run only when the caller supplied the set.
  local logSet = facts.logSet
  -- Yoyo fix: the abandonment verdict below reads one snapshot's
  -- log set as proof the player abandoned the committed quest. A
  -- degraded read (the surface returning an empty or partial log
  -- once) satisfies that condition spuriously, so the verdict
  -- also requires the caller's cross-snapshot confirmation when
  -- it supplies one (see the header contract). The Accept
  -- presence verdict above it stays immediate, for the reason
  -- the header gives.
  local logTrustConfirmed = facts.logTrustConfirmed ~= false
  if kind == "Accept" and logSet ~= nil and logSet[qid] then
    return true, "current step action completed", "hard"
  end
  local logReady = facts.logReady
  if IN_LOG_KINDS[kind] and logReady ~= nil and logReady[qid] then
    return true, "current step completed", "hard"
  end
  if (kind == "TurnIn" or IN_LOG_KINDS[kind])
      and logSet ~= nil and not logSet[qid] and logTrustConfirmed then
    return true, "current step abandoned", "hard"
  end
  if IN_LOG_KINDS[kind] and facts.questLog ~= nil then
    for _, entry in ipairs(facts.questLog) do
      if entry.questId == qid and objectiveDone(entry, current) then
        return true, "current step objective completed", "hard"
      end
    end
  end
  -- An unplaced objective was only reachable with all its items.
  -- Refresh a changed quote for the same action, too. An unrelated
  -- bag change cannot break commitment to the current pickup.
  if kind == "Accept" and facts.candidateFactsTrusted ~= false
      and facts.bagDeliveries ~= nil
      and ((current.bagDelivery and not (facts.bagDeliveries and facts.bagDeliveries[qid]))
        or (candidate.questId == qid and candidate.stepKind == kind
          and current.bagDelivery ~= candidate.bagDelivery)) then
    return true, "pickup supplies changed", "hard"
  end
  if (current.block or candidate.block) and FG and FG.Planner and FG.Planner.BlockKey
      and facts.candidateFactsTrusted ~= false then
    local before, after = FG.Planner.BlockKey(current), FG.Planner.BlockKey(candidate)
    if before ~= after and candidate.questId == current.questId
        and candidate.objectiveIndex == current.objectiveIndex
        and candidate.stepKind == current.stepKind then
      return true, "current block membership changed", "hard"
    end
  end
  if candidate.questId == current.questId
      and candidate.objectiveIndex == current.objectiveIndex then
    if candidate.stepKind == current.stepKind then
      -- Same destination and action. Refresh an obsolete hearth
      -- instruction without comparing prices across travel epochs.
      if current.travelMethod ~= candidate.travelMethod
          and (current.travelMethod == "hearth" or candidate.travelMethod == "hearth")
          and currentHorizon.plannedTravelSig and candidateHorizon.plannedTravelSig
          and currentHorizon.plannedTravelSig ~= candidateHorizon.plannedTravelSig then
        return true, "current step hearth availability changed", "hard"
      end
      -- Fix pass 5 (F10): a pin the candidate could not take is
      -- named in the rejection reason, not only in the candidate
      -- why the replay discards when it keeps the committed route.
      -- The switch reason is the output the viewer receives on a
      -- rejected switch, so the reason for an explicit user action
      -- travels on it. The behavior does not change: the
      -- un-takeable pin still does not switch.
      local reason = "current step unchanged"
      local notes = candidateHorizon.pinNotes or {}
      if #notes > 0 then
        reason = reason .. ": " .. table.concat(notes, " ")
      end
      return false, reason, "soft"
    end
    if not IN_LOG_KINDS[kind] then
      return true, "current step action completed", "hard"
    end
  end
  -- An index change can be a different nearby camp. Only log progress
  -- or a ready turn-in establishes that the previous objective is done.
  -- A step merely absent from the candidate horizon is not hard
  -- invalidation: the horizon may have reordered, or the step may
  -- have fallen out of the five-step window while still eligible.
  -- Invalidation is driven by the event and the eligibility facts,
  -- not inferred from this list, so absence falls through to the
  -- dwell and soft-improvement checks below.
  local factsTrusted = facts.candidateFactsTrusted ~= false
  if factsTrusted then
    local cleanup = candidateHorizon.cleanupCandidates or {}
    for i = 1, #cleanup do
      local entry = cleanup[i]
      local id = entry
      if type(entry) == "table" then id = entry.questId end
      if id == current.questId then
        return true, "current step is an outleveled leaf", "hard"
      end
    end
    -- A blocked current step can no longer be done: skipped, exclusive
    -- branch taken, or another hard gate. The leaf reason is left to the
    -- cleanup check above, which already names it. The joint
    -- prerequisite reason (fix pass 8, routing-core F3) is the same
    -- trivial-block class, not a hard gate, so it is left to the same
    -- treatment: neither reason hard-switches on its own.
    local blocked = facts.blocked or {}
    local blockReason = blocked[qid]
    if blockReason ~= nil
        and blockReason ~= "low XP leaf, no downstream unlock"
        and blockReason ~= "low XP joint prerequisite, no bridge credit" then
      return true, "current step no longer eligible: " .. blockReason, "hard"
    end
    -- A dungeon-gated current step is a hard switch: the quest is not
    -- in the candidate horizon at all (it is in facts.dungeonGated, not
    -- in facts.blocked), so the blocked check above cannot see it. The
    -- dungeon was toggled Off after the step was committed.
  end
  local modesTrusted = facts.dungeonModesTrusted
  if modesTrusted == nil then modesTrusted = factsTrusted end
  if modesTrusted then
    local gated = facts.dungeonGated
    if gated ~= nil and gated[qid] then
      return true, "current step dungeon is Off", "hard"
    end
  end
  -- A newly pinned stop that becomes the candidate's current step is
  -- a hard switch. Pinning is a manual invalidation trigger in plan
  -- 1.5, so the switch fires when the pin displaces the committed
  -- step: whether the old step survives in nextSteps or falls out of
  -- the five step window, whether the pinned step was already
  -- displayed in the committed horizon or not, and whether one pin
  -- or several pins are new. The fix pass 3 multi-pin carve-out
  -- (a bulk re-pin of displayed stops dwells) is overturned by
  -- Finn's ruling on Sol's re-review 2: it contradicted 1.5, and the
  -- omission control is now an ordinary unpinned reorder, which
  -- still dwells. A pin is new only when the previous event did not
  -- have it; a missing previous pin set means unknown, so no pin
  -- switch fires.
  local pinned = facts.pinnedStops
  local prevPinned = facts.prevPinnedStops
  if pinned ~= nil and prevPinned ~= nil and candidate ~= nil
      and candidate.questId ~= qid
      and pinned[candidate.questId] ~= nil
      and prevPinned[candidate.questId] == nil then
    return true, "pinned stop " .. tostring(candidate.questId), "hard"
  end
  -- Entering or leaving an instance is a hard invalidation (plan
  -- 1.5): the route was planned for the other side of the door. An
  -- identical candidate already returned unchanged above, so this
  -- fires only when the candidate actually differs.
  if facts.instanceTransition then
    return true, "entered or exited an instance", "hard"
  end
  -- A level jump of 2 or more is a strategic invalidation (plan 1.5):
  -- it lifts the dwell gate, so a better hub can be taken at once. The
  -- soft bar below still applies; the jump alone never forces a switch
  -- to a worse route. An ordinary gain of 1 level is not a jump.
  local jump = nil
  if facts.playerLevel ~= nil and facts.prevLevel ~= nil then
    jump = facts.playerLevel - facts.prevLevel
  end
  local jumped = jump ~= nil and jump >= 2
  -- Tactical or strategic (plan 1.5): the shared
  -- classification (Hysteresis.ClassifySwitch, corrective
  -- pass 3 G3) that Init's commit bookkeeping also
  -- consumes, so evaluation and bookkeeping cannot
  -- classify the same switch differently.
  local tactical =
    Hysteresis.ClassifySwitch(current, candidate) == "tactical"
  local dwell = tactical and tacticalDwell or strategicDwell
  local improvementPercent = tactical and tacticalPercent
    or strategicPercent
  local detourSeconds = tactical and tacticalSeconds or strategicSeconds
  if improvementPercent == nil or detourSeconds == nil or dwell == nil
      or challengerSeconds == nil then
    return false, "tuning is incomplete", "soft"
  end
  -- Cross-pricing-epoch guard (see the header contract):
  -- both horizons carry a travel signature and they
  -- differ, so the stored committed prices and the fresh
  -- candidate prices belong to different pricing contexts
  -- and no soft price verdict may be drawn from comparing
  -- them, in either direction. The commitment is held.
  if currentHorizon.plannedTravelSig ~= nil
      and candidateHorizon.plannedTravelSig ~= nil
      and currentHorizon.plannedTravelSig
        ~= candidateHorizon.plannedTravelSig then
    return false, "travel signature changed: committed and "
      .. "candidate prices are not comparable", "soft"
  end
  local committedAt = currentHorizon.generatedAt
  local currentTime, candidateTime, currentPrefixXp,
      candidatePrefixXp =
    Hysteresis.MatchedPrefixComparison(currentHorizon,
      candidateHorizon)
  if currentTime == nil or candidateTime == nil or currentTime <= 0 then
    return false, "no time estimates to compare", "soft"
  end
  local saved = currentTime - candidateTime
  local improvement = saved / currentTime * 100
  local timeWin = Hysteresis.SamePriceOrigin(currentHorizon, candidateHorizon)
    and improvement >= improvementPercent
    and saved >= detourSeconds
  -- Comparable progression (corrective pass 3, G5; DR-R3-08
  -- as settled by DR4-22): the matched prefix is compared
  -- on the progression it delivers, not only its seconds.
  -- A challenger whose prefix delivers MORE XP at a better
  -- progression rate (XP per second over the matched
  -- prefix, improving by the same percent bar the time win
  -- uses) qualifies as a win even when it is not faster in
  -- raw seconds; the mirror refusal inside the branch
  -- below bars a challenger whose prefix delivers LESS.
  -- Both terms are inert when either prefix's XP is not
  -- fully evidenced. This is the comparison's accounting
  -- only: no price is recomputed and the cross-epoch guard
  -- above is untouched (the stale-price ruling stands).
  local progressionWin = false
  if currentPrefixXp ~= nil and candidatePrefixXp ~= nil
      and currentPrefixXp > 0 and candidateTime > 0
      and candidatePrefixXp > currentPrefixXp then
    local currentRate = currentPrefixXp / currentTime
    local candidateRate = candidatePrefixXp / candidateTime
    if candidateRate > currentRate
        and (candidateRate - currentRate) / currentRate * 100
          >= improvementPercent then
      progressionWin = true
    end
  end
  if timeWin or progressionWin then
    -- No-less-work guard (adversarial C-1): a soft switch also
    -- requires the candidate's total planned XP over its full
    -- sequence to be at least the committed horizon's total over
    -- its full sequence, so a shorter candidate cannot win on
    -- truncation alone even when its matched prefix is faster.
    -- This compares the horizons' own planned XP only; the
    -- committed sequence is never repriced (decision record R2).
    local candidateXp = horizonXpTotal(candidateHorizon, horizonSteps(candidateHorizon))
    local currentXp = horizonXpTotal(currentHorizon, horizonSteps(currentHorizon))
    if candidateXp < currentXp then
      return false, "candidate plans less work: "
        .. string.format("%.0f", candidateXp) .. " XP against "
        .. string.format("%.0f", currentXp) .. " XP planned", "soft"
    end
    -- Comparable-progression refusal (corrective pass 3,
    -- G5): a challenger that wins the matched prefix on
    -- time while delivering materially less progression
    -- inside that same prefix has not won the comparison;
    -- the "faster" verdict quoted a prefix that does less.
    if candidatePrefixXp ~= nil and currentPrefixXp ~= nil
        and candidatePrefixXp < currentPrefixXp then
      return false,
        "candidate delivers less progression over the "
          .. "comparable prefix: "
          .. string.format("%.0f", candidatePrefixXp)
          .. " XP against "
          .. string.format("%.0f", currentPrefixXp)
          .. " XP in the matched prefix", "soft"
    end
    if jumped then
      if timeWin then
        return true, "level jump of " .. jump .. " levels: candidate is "
          .. string.format("%.0f", improvement)
          .. "% faster, saves " .. string.format("%.0f", saved) .. " seconds",
          "hard"
      end
      return true, "level jump of " .. jump
        .. " levels: candidate delivers more progression over "
        .. "the comparable prefix: "
        .. string.format("%.0f", candidatePrefixXp)
        .. " XP against "
        .. string.format("%.0f", currentPrefixXp)
        .. " XP in the matched prefix", "hard"
    end
    local holdUntil = committedAt and (committedAt + dwell) or nil
    local duration = facts.challengerDurationSeconds
    if nowSeconds ~= nil and holdUntil ~= nil and nowSeconds < holdUntil then
      return false, "dwell not met: " .. string.format("%.0f", nowSeconds - committedAt)
        .. " seconds held, need " .. dwell, "soft", true,
        math.max(holdUntil, nowSeconds + math.max(0, challengerSeconds - (duration or 0)))
    end
    if duration ~= nil and duration < challengerSeconds then
      return false, "challenger window under "
        .. tostring(challengerSeconds) .. " seconds", "soft", true,
        nowSeconds and (nowSeconds + challengerSeconds - duration)
    end
    if not tactical then
      -- Strategic guards (plan 1.5), skipped entirely under a
      -- level jump, which is a strategic invalidation that lifts
      -- the interval (the jump branch returned above). The rate
      -- cap counts strategic switches only, excluding hard
      -- invalidations: the caller supplies that count as
      -- strategicSwitchesLast10Min.
      if strategicCap ~= nil
          and facts.strategicSwitchesLast10Min ~= nil
          and facts.strategicSwitchesLast10Min >= strategicCap then
        return false, "strategic switch rate limit reached", "soft", true
      end
      if strategicInterval ~= nil and facts.lastStrategicAt ~= nil
          and nowSeconds ~= nil
          and (nowSeconds - facts.lastStrategicAt) < strategicInterval then
        return false, "strategic interval under "
          .. tostring(strategicInterval) .. " seconds", "soft", true,
          facts.lastStrategicAt + strategicInterval
      end
    end
    if timeWin then
      return true, "candidate is " .. string.format("%.0f", improvement)
        .. "% faster, saves " .. string.format("%.0f", saved) .. " seconds",
        "soft", true
    end
    return true,
      "candidate delivers more progression over the "
        .. "comparable prefix: "
        .. string.format("%.0f", candidatePrefixXp)
        .. " XP against "
        .. string.format("%.0f", currentPrefixXp)
        .. " XP in the matched prefix", "soft", true
  end
  if not jumped and nowSeconds ~= nil and committedAt ~= nil
      and nowSeconds - committedAt < dwell then
    return false, "dwell not met: " .. string.format("%.0f", nowSeconds - committedAt)
      .. " seconds held, need " .. dwell, "soft"
  end
  return false, "candidate improvement below threshold", "soft"
end

if type(FG) == "table" then
  FG.Hysteresis = Hysteresis
end

return Hysteresis
