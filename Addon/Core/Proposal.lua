-- Proposal: describes a soft-switch proposal for the player.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- The benefit math mirrors Hysteresis exactly: the matched-prefix
-- pricing and the full-sequence planned XP totals use the same
-- field chains Hysteresis uses (see its MatchedPrefixSeconds and
-- horizonXpTotal), so a proposal never quotes a benefit the
-- switch decision did not itself measure.

local _, FG = ...
local Proposal = {}
local matchedPrefixSeconds = FG.Hysteresis.MatchedPrefixSeconds

local function horizonSteps(horizon)
  local steps = {}
  if horizon == nil or horizon.currentStep == nil then return steps end
  steps[1] = horizon.currentStep
  local nextSteps = horizon.nextSteps or {}
  for i = 1, #nextSteps do steps[#steps + 1] = nextSteps[i] end
  return steps
end

local function horizonXpTotal(horizon, steps)
  if horizon == nil then return 0 end
  if horizon.totalPlannedXp ~= nil then return horizon.totalPlannedXp end
  if horizon.plannedXp ~= nil then return horizon.plannedXp end
  local total = 0
  for i = 1, #steps do
    local step = steps[i]
    local xp = step.xp
    if xp == nil then xp = step.xpValue end
    if xp == nil then xp = step.questXp end
    if xp == nil and type(step.quest) == "table" then xp = step.quest.xp end
    if xp ~= nil then total = total + xp end
  end
  return total
end

local function questName(data, questId)
  local quest = data and data.quests and data.quests[questId]
  if quest ~= nil and quest.name ~= nil then return quest.name end
  return "Quest " .. tostring(questId)
end

local function logSetOf(snapshot)
  local set = {}
  if snapshot == nil then return set end
  for _, entry in ipairs(snapshot.questLog or {}) do
    if entry ~= nil and entry.questId ~= nil then
      set[entry.questId] = entry
    end
  end
  return set
end

local function isLootObjective(objective)
  if type(objective) ~= "table" then return false end
  local kind = objective.type or objective.kind or objective.objectiveType
  if type(kind) ~= "string" then return false end
  kind = string.lower(kind)
  return kind == "item" or kind == "collect" or kind == "collection"
    or kind == "loot"
end

function Proposal.Describe(prevSnapshot, snapshot, committedHorizon,
    candidateHorizon, data, opts)
  opts = opts or {}
  local triggerText = nil

  if prevSnapshot ~= nil and snapshot ~= nil then
    -- 1. A quest newly completed, preferring one in the committed
    -- horizon's steps (in horizon order).
    local prevCompleted = prevSnapshot.completedQuests or {}
    local nowCompleted = snapshot.completedQuests or {}
    local picked = nil
    for _, step in ipairs(horizonSteps(committedHorizon)) do
      local qid = step.questId
      if qid ~= nil and nowCompleted[qid] and not prevCompleted[qid] then
        picked = qid
        break
      end
    end
    if picked == nil then
      local ids = {}
      for qid in pairs(nowCompleted) do
        if not prevCompleted[qid] then ids[#ids + 1] = qid end
      end
      table.sort(ids, function(a, b) return tostring(a) < tostring(b) end)
      picked = ids[1]
    end
    if picked ~= nil then
      triggerText = "Completed '" .. questName(data, picked) .. "'"
    end

    -- 2. A quest newly accepted into the log.
    if triggerText == nil then
      local prevLog = logSetOf(prevSnapshot)
      for _, entry in ipairs(snapshot.questLog or {}) do
        if entry ~= nil and entry.questId ~= nil
            and prevLog[entry.questId] == nil then
          triggerText = "Accepted '"
            .. questName(data, entry.questId) .. "'"
          break
        end
      end
    end

    -- 3. Objective progress on a quest in both logs.
    if triggerText == nil then
      local prevLog = logSetOf(prevSnapshot)
      for _, entry in ipairs(snapshot.questLog or {}) do
        if triggerText == nil and entry ~= nil and entry.questId ~= nil then
          local prevEntry = prevLog[entry.questId]
          if prevEntry ~= nil then
            local prevObjectives = prevEntry.objectives or {}
            for j, objective in ipairs(entry.objectives or {}) do
              local prevObjective = prevObjectives[j]
              if prevObjective ~= nil
                  and (objective.have or 0) > (prevObjective.have or 0) then
                if isLootObjective(objective) then
                  triggerText = "Looted '"
                    .. questName(data, entry.questId) .. "'"
                else
                  triggerText = "Progress on '"
                    .. questName(data, entry.questId) .. "'"
                end
                break
              end
            end
          end
        end
      end
    end

    -- 4. A level gain.
    if triggerText == nil then
      local prevLevel = prevSnapshot.player and prevSnapshot.player.level
      local level = snapshot.player and snapshot.player.level
      if level ~= nil and prevLevel ~= nil and level > prevLevel then
        triggerText = "Reached level " .. tostring(level)
      end
    end
  end

  if triggerText == nil and opts.dungeonModesChanged then
    triggerText = "Dungeon mode changed"
  end
  if triggerText == nil and opts.partnerChanged then
    triggerText = "Partner changed"
  end
  if triggerText == nil then
    triggerText = "Route improved"
  end

  local committedSteps = horizonSteps(committedHorizon)
  local candidateSteps = horizonSteps(candidateHorizon)
  local committedTime, candidateTime, committedPrefixXp, candidatePrefixXp
  if FG.Hysteresis ~= nil
      and type(FG.Hysteresis.MatchedPrefixComparison) == "function" then
    committedTime, candidateTime, committedPrefixXp, candidatePrefixXp =
      FG.Hysteresis.MatchedPrefixComparison(committedHorizon, candidateHorizon)
  else
    committedTime, candidateTime =
      matchedPrefixSeconds(committedHorizon, candidateHorizon)
  end
  local secondsSaved = nil
  if committedTime ~= nil and candidateTime ~= nil
      and (not FG.Hysteresis or not FG.Hysteresis.SamePriceOrigin
        or FG.Hysteresis.SamePriceOrigin(committedHorizon, candidateHorizon)) then
    secondsSaved = committedTime - candidateTime
  end
  local xpGain
  if committedPrefixXp ~= nil and candidatePrefixXp ~= nil then
    xpGain = candidatePrefixXp - committedPrefixXp
  else
    xpGain = horizonXpTotal(candidateHorizon, candidateSteps)
      - horizonXpTotal(committedHorizon, committedSteps)
  end

  local parts = {}
  if xpGain ~= nil and xpGain > 0 then
    parts[#parts + 1] = "+" .. string.format("%.0f", xpGain) .. " XP"
  end
  if secondsSaved ~= nil then
    if secondsSaved > 0 then
      parts[#parts + 1] = "saves ~"
        .. string.format("%.0f", secondsSaved) .. "s"
    elseif secondsSaved == 0 then
      parts[#parts + 1] = "no detour"
    end
  end

  return {
    triggerText = triggerText,
    benefitText = table.concat(parts, ", "),
    xpGain = xpGain,
    secondsSaved = secondsSaved,
  }
end

if type(FG) == "table" then
  FG.Proposal = Proposal
end

return Proposal
