-- Metrics and equal-access price comparisons over measured quest actions.
local Metrics = {}
local Model = dofile("tools/journey_model.lua")

function Metrics.sample(state)
  local player, quests = state.player, state.fg.Data.quests
  local useful, size = 0, #state.log
  for _, entry in ipairs(state.log) do
    local quest = quests[entry.questId]
    local localWork = false
    if entry.readyToTurnIn then
      localWork = player.zoneId == (quest.turnin_zone_id or quest.zone_id)
        and quest.turnin_x ~= nil and quest.turnin_y ~= nil
    else
      for i, objective in ipairs(quest.objectives or {}) do
        if not entry.objectives[i].finished and objective.x and objective.y
            and player.zoneId == (objective.zone_id or quest.zone_id) then
          localWork = true
          break
        end
      end
    end
    if localWork then useful = useful + 1 end
  end
  state.logSamples = state.logSamples + 1
  state.logTotal = state.logTotal + size
  state.usefulLogTotal = state.usefulLogTotal + useful
  state.logPeak = math.max(state.logPeak, size)
  if size >= state.fg.Tuning.questLogMaxSlots then
    state.saturatedSamples = state.saturatedSamples + 1
  end
end

local function descendantCount(quests, root, completed)
  local seen, pending = { [root] = true }, { root }
  local count = 0
  while #pending > 0 do
    local id = table.remove(pending)
    for _, child in ipairs(quests[id] and quests[id].downstream_ids or {}) do
      if not seen[child] then
        seen[child] = true
        pending[#pending + 1] = child
        if completed[child] then count = count + 1 end
      end
    end
  end
  return count
end

function Metrics.summarize(state, profile, target, stall)
  local fg = state.fg
  local satellite, milestones = {}, {}
  for _, id in ipairs({ 95, 928, 1274, 99047 }) do
    satellite[tostring(id)] = {
      rootCompleted = state.completed[id] == true,
      downstreamCompleted = descendantCount(fg.Data.quests, id, state.completed),
    }
  end
  for level, seconds in pairs(state.milestoneSeconds) do
    milestones[tostring(level)] = seconds
  end
  local completed, levels = state.completedCount, state.player.level - 1
  local changes = 0
  for i=2,#state.actions do
    if state.actions[i-1].zoneId ~= state.actions[i].zoneId then changes = changes + 1 end
  end
  local samples = state.logSamples
  local emptyRevisit = state.wasRevisit and not state.visitHasWork and 1 or 0
  return {
    observations = state.observations, coverage = state.coverage, camps = state.camps,
    combat = state.observations and state.observations.combat and {
      fights = state.modeledFights, shared = state.sharedFights,
      killXp = state.modeledKillXp, dropXp = state.modeledDropXp,
    },
    observedKillXp = state.observations and state.observedKillXp,
    observedDropXp = state.observations and state.observations.dropXp and state.observedDropXp,
    acquisitionSeconds = state.observations and state.acquisitionSeconds,
    schema = 1, dataVersion = fg.Data.manifest.data_version,
    tuningVersion = fg.Tuning.version, profile = profile, targetLevel = target,
    level = state.player.level, completedQuests = completed,
    actions = state.actions, milestones = milestones, chainRoots = satellite,
    -- A multi-kill task can continue past the requested level. Keep the
    -- action clock for replay and report the actual crossing separately.
    targetSeconds = state.milestoneSeconds[target], questZoneChanges = changes,
    modeledSeconds = state.now, travelSeconds = state.travelSeconds,
    riskPenaltySeconds = state.riskPenaltySeconds or 0,
    zoneTransitions = state.zoneTransitions,
    transitionsPer100 = completed > 0 and state.zoneTransitions * 100 / completed or nil,
    travelPerLevel = levels > 0 and state.travelSeconds / levels or nil,
    revisitsWithoutWork = state.visitsWithoutWork + emptyRevisit,
    regionalRevisitsWithoutWork =
      (state.regionalVisitsWithoutWork or 0)
        + ((state.wasRegionRevisit and not state.regionVisitHasWork)
          and 1 or 0),
    regionTransitions = state.regionTransitions or 0,
    meanLog = samples > 0 and state.logTotal / samples or nil,
    meanUsefulLog = samples > 0 and state.usefulLogTotal / samples or nil,
    peakLog = state.logPeak, logSamples = samples,
    saturatedSamples = state.saturatedSamples, flightLegs = state.flightLegs,
    flightUnlocks = state.flightUnlocks, hearthUses = state.hearthUses,
    stall = stall, recoveries = state.recoveries,
  }
end

local function completedActions(report)
  local done, actions = {}, {}
  for _, action in ipairs(report.actions) do
    local id = action.questId
    local list = actions[id]
    if list == nil then list = {}; actions[id] = list end
    list[#list + 1] = action
    if action.kind == "TurnIn" then done[id] = list end
  end
  return done
end

local function sameWork(first, second)
  if #first ~= #second then return false end
  local function map(actions)
    local keys = {}
    for _, a in ipairs(actions) do
      keys[#keys + 1] = table.concat({a.kind, a.objectiveIndex,
        tostring(a.zoneId), tostring(a.x), tostring(a.y)}, ":")
    end
    table.sort(keys)
    return table.concat(keys, ",")
  end
  return map(first) == map(second)
end

-- Intersect only complete quests with identical work and coordinates.
-- This also supports fixed-basket comparisons across three or more orders.
function Metrics.commonWork(reports)
  local done = completedActions(assert(reports[1]))
  for i = 2, #reports do
    local other = completedActions(reports[i])
    for id, list in pairs(done) do
      if not other[id] or not sameWork(list,other[id]) then done[id] = nil end
    end
  end
  return done
end

local function price(actions, basket, fg, character)
  local initial = fg.Data.quests[character.start]
  local from = { zoneId = initial.giver_zone_id, x = initial.giver_x, y = initial.giver_y }
  local snapshot = { player = { level = 40, class = character.class, faction = character.faction },
    flightPaths = {}, hearthAvailable = false, hearthCooldownSeconds = 0 }
  for _, node in pairs(fg.Data.travel.nodes) do
    Model.learnFlight(snapshot.flightPaths, node, character.faction)
  end
  local seconds = 0
  for _, action in ipairs(actions) do
    if basket[action.questId] then
      local leg, _, _, risk = fg.TravelRouter.PriceLeg(from, action, snapshot, fg.Data, fg.Tuning)
      if leg == nil then return nil, action.questId .. ":" .. action.kind end
      seconds = seconds + leg - (risk or 0)
      from = action
    end
  end
  return seconds
end

local function sameInputs(a, b)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  for k, v in pairs(a) do if not sameInputs(v, b[k]) then return false end end
  for k in pairs(b) do if a[k] == nil then return false end end
  return true
end

-- Count visits at quest endpoints. A, B, A closes one excursion
-- through B. Consecutive actions in B belong to the same visit.
-- Include a job from its acceptance through its turn-in, inclusive.
local function projectedVisits(actions, basket)
  local visits = { count = 0, immediateReturns = 0, singleQuestReturns = 0, peakHeld = 0 }
  local previous, current, firstQuest, multiple
  local held, total, samples, crossingLoad = 0, 0, 0, 0
  visits.multiQuestCrossings = 0
  for _, action in ipairs(actions) do
    local id, zone = action.questId, action.zoneId
    if not basket or basket[id] then
      if zone ~= current then
        -- Sample the log before the arrival action. An arriving
        -- reward is still held, a pickup has yet to use a slot.
        if current then
          crossingLoad = crossingLoad + held
          if held >= 2 then visits.multiQuestCrossings = visits.multiQuestCrossings + 1 end
        end
        if previous and zone == previous then
          visits.immediateReturns = visits.immediateReturns + 1
          if not multiple then visits.singleQuestReturns = visits.singleQuestReturns + 1 end
        end
        visits.count = visits.count + 1
        previous, current, firstQuest, multiple = current, zone, id, false
      elseif id ~= firstQuest then
        multiple = true
      end
      if action.kind == "Accept" then held = held + 1 end
      visits.peakHeld = math.max(visits.peakHeld, held)
      total, samples = total + held, samples + 1
      if action.kind == "TurnIn" then held = held - 1 end
    end
  end
  if visits.count > 1 then visits.meanHeldAtCrossing = crossingLoad / (visits.count - 1) end
  visits.meanHeld = total / samples
  return visits
end

-- Compare actual simulated crossings separately from fixed-access
-- repricing. A stalled run has no time for its unreached target.
local function compareLevels(first, second)
  if not first.milestones or not second.milestones then return end
  local function crossing(report, level, previous)
    local seconds = report.milestones[tostring(level)]
    if seconds ~= nil then
      assert(type(seconds) == "number" and seconds >= previous and seconds < math.huge,
        "expected finite, nondecreasing milestone times")
    end
    return seconds
  end
  local result = { crossings = {}, slower = {}, firstOnly = {}, secondOnly = {} }
  local lastA, lastB = 0, 0
  for level = 2, first.targetLevel do
    local a = crossing(first, level, lastA)
    local b = crossing(second, level, lastB)
    if a and b then
      result.crossings[#result.crossings + 1] = {
        level = level, firstSeconds = a, secondSeconds = b, savedSeconds = a - b,
      }
      if b > a then result.slower[#result.slower + 1] = level end
      if level == first.targetLevel then result.targetSavedSeconds = a - b end
    elseif a or b then
      local only = a and result.firstOnly or result.secondOnly
      only[#only + 1] = level
    end
    lastA, lastB = a or lastA, b or lastB
  end
  return result
end

function Metrics.compare(first, second, fg)
  -- Timing of a camp recommendation is a planner choice. Its price,
  -- like every character input, must still match across runs.
  local function inputs(report)
    local result = {}
    for k,v in pairs(report.observations or {}) do
      if k ~= "campFallbackOnly" then result[k] = v end
    end
    return result
  end
  assert(sameInputs(inputs(first), inputs(second)),
    "compare the same journey observations and character")
  local character = Model.character(first.observations)
  assert(first.schema == 1 and second.schema == 1, "unsupported journey schema")
  assert(first.profile == second.profile and first.targetLevel == second.targetLevel,
    "compare the same journey profile and target")
  assert(type(first.targetLevel) == "number" and first.targetLevel >= 2
    and first.targetLevel <= 60 and first.targetLevel % 1 == 0, "invalid target level")
  local firstDone, secondDone = completedActions(first), completedActions(second)
  local basket, count = {}, 0
  for id, actions in pairs(firstDone) do
    if secondDone[id] and sameWork(actions, secondDone[id]) then
      basket[id], count = true, count + 1
    end
  end
  local function evaluate(report, done)
    local sequential = {}
    for _, action in ipairs(report.actions) do
      if action.kind == "TurnIn" and basket[action.questId] then
        for _, member in ipairs(done[action.questId]) do
          sequential[#sequential + 1] = member
        end
      end
    end
    local interleavedSeconds, interleavedGap = price(report.actions, basket, fg, character)
    local sequentialSeconds, sequentialGap = price(sequential, basket, fg, character)
    return {
      visits = projectedVisits(report.actions, basket),
      fullVisits = projectedVisits(report.actions),
      interleavedSeconds = interleavedSeconds, interleavedGap = interleavedGap,
      sequentialSeconds = sequentialSeconds, sequentialGap = sequentialGap,
    }
  end
  assert(count > 0, "no completed quests with identical measured action sets")
  local a, b = evaluate(first, firstDone), evaluate(second, secondDone)
  local function percentage(before, after)
    if before and before > 0 and after then return (after - before) / before * 100 end
  end
  return {
    quests = count, first = a, second = b, levels = compareLevels(first, second),
    firstQuestsOutsideBasket = first.completedQuests - count,
    secondQuestsOutsideBasket = second.completedQuests - count,
    interleavedChangePercent = percentage(a.interleavedSeconds, b.interleavedSeconds),
    sequentialChangePercent = percentage(a.sequentialSeconds, b.sequentialSeconds),
    pricingDataVersion = fg.Data.manifest.data_version,
    terrainVersion = fg.Data.terrain and fg.Data.terrain.version,
  }
end

Metrics.sameInputs = sameInputs
return Metrics
