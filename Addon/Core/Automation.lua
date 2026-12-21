-- Automation: safe quest automation policy evaluator.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- Enforces plan Section 4:
--   - Never auto-accept dungeon quests (autoAcceptAllowed = false on dungeon_id).
--   - Never auto-pick multi-choice gear/reward choices (highlight best only).
--   - Never auto-abandon log quests (Cleanup drawer only).
--   - Hold Shift to pause automation; enforce per-quest do-not-automate list.

local _, FG = ...
local Automation = {}

function Automation.IsPaused(isShiftDown, manualPaused)
  return isShiftDown == true or manualPaused == true
end

function Automation.IsQuestBlocked(questId, quest, snapshot, doNotAutomate)
  if quest ~= nil and quest.dungeon_id ~= nil then
    return true, "dungeon_quest"
  end
  if doNotAutomate ~= nil and doNotAutomate[questId] then
    return true, "do_not_automate"
  end
  if snapshot ~= nil and snapshot.skippedStops ~= nil
      and snapshot.skippedStops[questId] then
    return true, "skipped"
  end
  return false, nil
end

function Automation.IsInHorizon(questId, horizon)
  if horizon == nil then return false end
  if horizon.currentStep ~= nil and horizon.currentStep.questId == questId then
    return true
  end
  local nextSteps = horizon.nextSteps or {}
  for i = 1, #nextSteps do
    if nextSteps[i].questId == questId then
      return true
    end
  end
  return false
end

function Automation.HorizonStep(questId, horizon)
  if horizon == nil then return nil end
  if horizon.currentStep ~= nil and horizon.currentStep.questId == questId then
    return horizon.currentStep
  end
  local nextSteps = horizon.nextSteps or {}
  for i = 1, #nextSteps do
    if nextSteps[i].questId == questId then
      return nextSteps[i]
    end
  end
  return nil
end

--- Stable serialization of an id to value map: the pairs sorted
--- by numeric id, each rendered "id=value", joined with commas.
--- Sorting makes the result independent of Lua's pairs order, so
--- the same facts always produce the same string.
local function sortedMapKey(map)
  if type(map) ~= "table" then return "" end
  local ids = {}
  for id in pairs(map) do
    local n = tonumber(id)
    if n ~= nil then ids[#ids + 1] = n end
  end
  table.sort(ids)
  local parts = {}
  for i = 1, #ids do
    parts[#parts + 1] =
      tostring(ids[i]) .. "=" .. tostring(map[ids[i]])
  end
  return table.concat(parts, ",")
end

--- Stable key over the facts an A8 discrepancy hold depends on:
--- player level, the completed set, the log set, and (fix pass
--- 10, V3 P1-1) the profession and reputation maps. Before this
--- pass a discrepancy recorded under a profession or reputation
--- dependent refusal kept holding after the player learned the
--- profession or moved the standing, because neither map was an
--- input; now either change produces a new key and the hold
--- lifts, the same rule the level and quest sets already had.
function Automation.FactsKey(snapshot)
  if snapshot == nil then return "none" end
  local level = snapshot.player and snapshot.player.level or 0
  local compCount, compSum = 0, 0
  for qid in pairs(snapshot.completedQuests or {}) do
    compCount = compCount + 1
    compSum = compSum + (tonumber(qid) or 0)
  end
  local logCount, logSum = 0, 0
  for i = 1, #(snapshot.questLog or {}) do
    local qid = snapshot.questLog[i].questId
    if qid ~= nil then
      logCount = logCount + 1
      logSum = logSum + qid
    end
  end
  local spellIds = {}
  for id, v in pairs(snapshot.knownSpells or {}) do
    if v then
      local n = tonumber(id)
      if n ~= nil then spellIds[#spellIds + 1] = n end
    end
  end
  table.sort(spellIds)
  local spellParts = {}
  for i = 1, #spellIds do spellParts[i] = tostring(spellIds[i]) end
  return string.format("lvl%d:c%d:%d:l%d:%d:p[%s]:pc%s:r[%s]:s[%s]:sc%s",
    level, compCount, compSum, logCount, logSum,
    sortedMapKey(snapshot.professions),
    tostring(snapshot.professionsComplete == true),
    sortedMapKey(snapshot.reputations),
    table.concat(spellParts, ","),
    tostring(snapshot.knownSpellsComplete == true))
end

--- Normalize a snapshot map's keys the way Eligibility does
--- (fix pass 49, D-C2): JSON-decoded snapshots carry string keys
--- ("202") where the gates read numbers, so numeric-looking keys
--- become numbers and anything else passes through unchanged.
local function numberKeys(t)
  local out = {}
  if t then
    for k, v in pairs(t) do out[tonumber(k) or k] = v end
  end
  return out
end

--- Unresolved availability gates on a quest under a snapshot
--- (fix pass 9, F02): the skill and reputation gates whose facts
--- the snapshot does not carry. Reuses Eligibility's helper when
--- the module is loaded in the same namespace (the shipped load
--- order guarantees it); the local fallback mirrors that helper
--- exactly for standalone callers. parent_quest always resolves
--- from the log and completed sets, so it never appears here.
local function unresolvedAvailabilityGates(quest, snapshot)
  local elig = type(FG) == "table" and FG.Eligibility or nil
  if elig ~= nil and type(elig.UnresolvedAvailabilityGates) == "function" then
    return elig.UnresolvedAvailabilityGates(quest, snapshot)
  end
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
  -- Fix pass 10 mirrors: an incomplete spell capture leaves
  -- required_spell unresolved; required_specialization and
  -- required_ranks have no honest snapshot fact on this client
  -- and are always unresolved.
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
  -- Unknown minimum level (fix pass 18, mirrored in fix pass
  -- 49, D-C2): a derived floor of 1 is unresolved, never a
  -- confirmed floor, exactly as the canonical helper rules.
  if quest.min_level_known == false then
    unresolved[#unresolved + 1] = "min_level"
  end
  return unresolved
end

--- Decide whether a quest offer shown at an NPC/gossip should be auto-accepted.
function Automation.ShouldAutoAccept(questId, quest, horizon, snapshot, isShiftDown, doNotAutomate, manualPaused)
  if Automation.IsPaused(isShiftDown, manualPaused) then
    return false, "paused"
  end
  if questId == nil then
    return false, "unknown_quest"
  end
  if quest == nil then
    return false, "unknown_quest_record"
  end
  local blocked, reason = Automation.IsQuestBlocked(questId, quest, snapshot, doNotAutomate)
  if blocked then
    return false, reason
  end
  -- Unresolved availability (fix pass 9, F02): a quest whose skill
  -- or reputation gate cannot be resolved from the snapshot is
  -- never auto-accepted; the player confirms the pickup. Quests
  -- with no availability fields, and quests whose gates all
  -- resolve, are unaffected.
  if snapshot ~= nil
      and #unresolvedAvailabilityGates(quest, snapshot) > 0 then
    return false, "needs_confirmation"
  end
  -- Item starters with no giver coordinates (fix pass 10
  -- Wave 4): the quest starts by using an item, and neither the
  -- snapshot's bag facts nor its log facts can prove the player
  -- holds that item (the shipped record carries no starter item
  -- id to check against), so the pickup is never automatic. The
  -- player confirms it by using the item, after which the quest
  -- is in the log and plans normally.
  if quest.giver_kind == "item"
      and quest.giver_x == nil and quest.giver_y == nil then
    return false, "needs_confirmation"
  end
  if quest.is_repeatable then
    return false, "repeatable_quest"
  end
  -- A8 hold: a quest with a recorded discrepancy is not re-offered
  -- until the facts it was recorded under change (plan 5.2 A8).
  if snapshot ~= nil and snapshot.a8Discrepancies ~= nil then
    local disc = snapshot.a8Discrepancies[questId]
    if disc ~= nil and disc.factsKey == Automation.FactsKey(snapshot) then
      return false, "a8_discrepancy_hold"
    end
  end
  -- Per-step gate (plan 1.5): when the offered quest is a horizon
  -- Accept step, the step's own autoAcceptAllowed decides. The
  -- Planner emits it (false for dungeon quests and for every
  -- non-Accept step); Init enriches it for the committed horizon.
  local step = Automation.HorizonStep(questId, horizon)
  if step ~= nil and step.stepKind == "Accept"
      and step.autoAcceptAllowed ~= true then
    return false, "step_auto_accept_not_allowed"
  end
  -- Planned-only gate (fix pass 8, report F1): when planned-only is
  -- on, a quest outside the horizon is rejected regardless of the
  -- horizon's shape. A nil horizon and an idle horizon (no current
  -- step) contain no quests, so every offer is outside them; the
  -- earlier double condition let both shapes through unconstrained.
  if snapshot ~= nil and snapshot.autoAcceptPlannedOnly == true
      and not Automation.IsInHorizon(questId, horizon) then
    return false, "outside_horizon"
  end
  return true, "safe_non_dungeon"
end

--- Dungeon run proposals (plan 5.2 A7, intent half). When a dungeon
--- mode is Off but runIntent is set, propose the run: list the
--- prerequisite pickups the run would take (shared plus dungeon-only
--- prerequisites, minus completed and in-log quests), and collect no
--- outcome quests. Returns a list of proposal tables, sorted by
--- dungeon id for determinism.
function Automation.BuildRunProposals(snapshot, data)
  local proposals = {}
  if snapshot == nil or data == nil or data.dungeons == nil then
    return proposals
  end
  -- Shape normalization (fix pass 9, F11): the shipped payload
  -- wraps the records one level deep, FG.Data.dungeons.dungeons,
  -- the shape DungeonPanel reads. Callers that hand the inner map
  -- directly at data.dungeons (the older phase tests) keep
  -- working: the wrapper is recognized by its inner table.
  local dungeonMap = data.dungeons
  if type(dungeonMap.dungeons) == "table" then
    dungeonMap = dungeonMap.dungeons
  end
  local modes = snapshot.dungeonModes or {}
  local intent = snapshot.runIntent or {}
  local completed = snapshot.completedQuests or {}
  local inLog = {}
  for i = 1, #(snapshot.questLog or {}) do
    inLog[snapshot.questLog[i].questId] = true
  end
  local dungeonIds = {}
  for dungeonId in pairs(dungeonMap) do
    dungeonIds[#dungeonIds + 1] = dungeonId
  end
  table.sort(dungeonIds, function(a, b) return tostring(a) < tostring(b) end)
  for i = 1, #dungeonIds do
    local dungeonId = dungeonIds[i]
    local dungeon = dungeonMap[dungeonId]
    local mode = modes[dungeonId] or "Off"
    if mode == "Off" and intent[dungeonId] == true then
      local seen = {}
      local prereqs = {}
      local function addPrereqs(list)
        for j = 1, #(list or {}) do
          local qid = list[j]
          if not seen[qid] then
            seen[qid] = true
            if not completed[qid] and not inLog[qid] then
              prereqs[#prereqs + 1] = qid
            end
          end
        end
      end
      addPrereqs(dungeon.prerequisite_ids)
      addPrereqs(dungeon.shared_prerequisite_ids)
      addPrereqs(dungeon.dungeon_only_prerequisite_ids)
      table.sort(prereqs)
      local outcomes = {}
      for j = 1, #(dungeon.quest_ids or {}) do
        outcomes[#outcomes + 1] = dungeon.quest_ids[j]
      end
      table.sort(outcomes)
      proposals[#proposals + 1] = {
        dungeonId = dungeonId,
        dungeonName = dungeon.name,
        mode = "Off",
        runIntent = true,
        proposed = true,
        collectsOutcomes = false,
        prerequisiteQuestIds = prereqs,
        outcomeQuestIds = outcomes,
      }
    end
  end
  return proposals
end

function Automation.BuildRunProposal(snapshot, data, dungeonId)
  local proposals = Automation.BuildRunProposals(snapshot, data)
  for i = 1, #proposals do
    if proposals[i].dungeonId == dungeonId then
      return proposals[i]
    end
  end
  return nil
end

--- Score multi-choice rewards deterministically. The basis, in
--- order: usable by the character, then item level, then vendor
--- value. This is a heuristic highlight, not an upgrade
--- judgement: it never compares item stats against equipped
--- gear (no stat source exists yet, fix pass 15), and the
--- in-game message states this basis where the highlight shows.
--- Each candidate: { index = 1..n, isUsable = bool, vendorCopper = number, ilvl = number }
function Automation.BestRewardIndex(rewardCandidates)
  if rewardCandidates == nil or #rewardCandidates == 0 then
    return 1
  end
  local bestIdx = 1
  local bestScore = -1
  for i = 1, #rewardCandidates do
    local c = rewardCandidates[i]
    local idx = c.index or i
    local usableBonus = c.isUsable and 100000 or 0
    local ilvlBonus = (c.ilvl or 0) * 100
    local vendorScore = c.vendorCopper or 0
    local score = usableBonus + ilvlBonus + vendorScore
    if score > bestScore or (score == bestScore and idx < bestIdx) then
      bestScore = score
      bestIdx = idx
    end
  end
  return bestIdx
end

--- Decide what to do on QUEST_COMPLETE turn-in frame.
--- Zero or 1 choice completes automatically (unless Shift paused or blocked);
--- 2+ choices NEVER auto-select and return highlightIndex for the UI glow.
function Automation.EvaluateTurnIn(questId, numChoices, rewardCandidates, isShiftDown, doNotAutomate, manualPaused)
  if Automation.IsPaused(isShiftDown, manualPaused) then
    return { action = "pause", reason = "paused" }
  end
  if questId ~= nil and doNotAutomate ~= nil and doNotAutomate[questId] then
    return { action = "skip", reason = "do_not_automate" }
  end
  local choices = numChoices or 0
  if choices <= 0 then
    return { action = "complete", choiceIndex = 0, reason = "no_choice_reward" }
  end
  if choices == 1 then
    return { action = "complete", choiceIndex = 1, reason = "single_reward" }
  end
  local best = Automation.BestRewardIndex(rewardCandidates)
  return {
    action = "highlight_only",
    highlightIndex = best,
    reason = "multi_choice_requires_player",
  }
end

if type(FG) == "table" then
  FG.Automation = Automation
end

return Automation
