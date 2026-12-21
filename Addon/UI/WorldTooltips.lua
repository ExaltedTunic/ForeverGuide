-- WorldTooltips: in-world GameTooltip hooks (fix pass 20).
-- When the player hovers an NPC or an item that a step in the
-- committed horizon targets, the GameTooltip gains one
-- ForeverGuide line naming the step and, when the owning
-- seat's observed log on the snapshot carries live counts for
-- that objective, the have/need progress. Everything here is best effort: any unreadable state
-- (no Init, no horizon, no quest data) means no line and no
-- error, and the handler bodies run under pcall so a failure can
-- never break the game's own tooltip.

local _, FG = ...
local WorldTooltips = {}

-- Secret-value discipline (fix pass 44, deep review 6 item 5):
-- UnitGUID and UnitName returns carry secret annotations on
-- this client, and this module used to parse and lowercase
-- them raw. Every unit value read here routes through
-- ApiCompat's safeSecret wrapper first; a secret value reads
-- as nil and the hover simply gets no guide line. In the
-- shipped toc order ApiCompat always loads first, so the
-- wrapper is the path taken in game; the local fallback below
-- applies the identical issecretvalue predicate for the
-- module's standalone use, never a raw pass-through of a
-- value the predicate flags.
local function safeSecret(val)
  local api = FG.ApiCompat
  if api ~= nil and type(api.SafeSecretValue) == "function" then
    return api.SafeSecretValue(val)
  end
  if type(issecretvalue) == "function" and issecretvalue(val) then
    return nil
  end
  return val
end

-- Matching index over the horizon steps, rebuilt lazily. The
-- cache key is the committed horizon table itself, plus the
-- data table (Gemini pass C, G15): Init publishes a horizon
-- by wholesale replacement (Init.committedHorizon = candidate)
-- and never mutates a committed horizon's steps in place, and
-- FG.Data is assembled once at load, so identity covers every
-- field the index consumes: each step's questId,
-- objectiveIndex, and stepKind, its block members, and the
-- quest records. The horizon's planHash would NOT cover them:
-- Planner's hashSteps carries no block member fields, so a
-- member change under an identical step sequence would hash
-- equal and serve a stale index. An identity hit builds no
-- table and no string, so the index lookup itself is
-- allocation-free on a hit (the hover handler still builds
-- its presentation strings below; the claim covers the
-- lookup, not the whole hover); the previous key rebuilt a
-- parts table and a concatenated string on every hover, hits
-- included.
local cachedHorizon = nil
local cachedData = nil
local byNpcId = {}
local byNpcName = {}
local byItemId = {}

local function horizonSteps()
  local init = FG.Init
  if type(init) ~= "table" then return nil end
  local horizon = init.committedHorizon
  if type(horizon) ~= "table" then return nil end
  local steps = {}
  if horizon.currentStep ~= nil then
    steps[#steps + 1] = { step = horizon.currentStep, stepNumber = 1 }
  end
  if type(horizon.nextSteps) == "table" then
    for i, step in ipairs(horizon.nextSteps) do
      steps[#steps + 1] = { step = step, stepNumber = i + 1 }
    end
  end
  return steps
end

-- A target shared by several horizon steps keeps the entry
-- with the lowest stepNumber: the current step (stepNumber 1)
-- is what the player is working on, so a later step targeting
-- the same NPC, name, or item must never hide it.
local function addEntry(map, key, entry)
  if key == nil then return end
  local existing = map[key]
  if existing == nil or entry.stepNumber < existing.stepNumber then
    map[key] = entry
  end
end

local function addNpc(entry, npcId, npcName)
  addEntry(byNpcId, npcId, entry)
  if type(npcName) == "string" then
    addEntry(byNpcName, string.lower(npcName), entry)
  end
end

-- Index one step-like table's objective targets (its quest's
-- objective at objectiveIndex). Block members have the same
-- questId and objectiveIndex shape as steps, so the member
-- path reuses this with the member as the step-like table;
-- the entry's step field is what snapshotObjective reads.
local function indexObjective(stepLike, quest, stepNumber, parentAssignee)
  if type(quest.objectives) ~= "table" then return end
  local objective = quest.objectives[stepLike.objectiveIndex or 1]
  if type(objective) ~= "table" then return end
  local entry = {
    stepNumber = stepNumber,
    questId = stepLike.questId,
    questName = quest.name,
    step = stepLike,
    assignee = stepLike.assignee or parentAssignee,
  }
  addNpc(entry, objective.target_npc_id,
    objective.target_npc_name)
  addEntry(byItemId, objective.target_item_id, entry)
end

local function rebuildIndex(steps, quests)
  byNpcId = {}
  byNpcName = {}
  byItemId = {}
  for _, item in ipairs(steps) do
    local step = item.step
    local quest = quests[step.questId]
    if type(quest) == "table" then
      -- The indexing model (Gemini pass C, G12): a step
      -- indexes the NPCs and items it sends the player to. A
      -- work step indexes its objective's targets. An Accept
      -- step indexes the quest giver and a TurnIn step the
      -- turn-in NPC (the quest record's giver_npc_id and
      -- turnin_npc_id), not its first objective: accepting
      -- and turning in are conversations with those NPCs, and
      -- the work objectives belong to the work steps. A
      -- consolidated block step additionally indexes every
      -- member's objective targets under the block's own step
      -- number: the block is the step, so a member's target
      -- resolves to the block's line.
      if step.stepKind == "Accept" then
        local entry = {
          stepNumber = item.stepNumber,
          questId = step.questId,
          questName = quest.name,
          step = step,
          assignee = step.assignee,
        }
        addNpc(entry, quest.giver_npc_id, quest.giver_npc_name)
      elseif step.stepKind == "TurnIn" then
        local entry = {
          stepNumber = item.stepNumber,
          questId = step.questId,
          questName = quest.name,
          step = step,
          assignee = step.assignee,
        }
        addNpc(entry, quest.turnin_npc_id,
          quest.turnin_npc_name)
      else
        indexObjective(step, quest, item.stepNumber, step.assignee)
      end
      if type(step.block) == "table"
          and type(step.block.members) == "table" then
        for _, member in ipairs(step.block.members) do
          local memberQuest = quests[member.questId]
          if type(memberQuest) == "table" then
            indexObjective(member, memberQuest, item.stepNumber, step.assignee)
          end
        end
      end
    end
  end
end

-- Returns true when a usable index is in place for the current
-- horizon (rebuilding it first when the horizon changed).
local function ensureIndex()
  local init = FG.Init
  if type(init) ~= "table" then return false end
  local horizon = init.committedHorizon
  if type(horizon) ~= "table" then return false end
  if type(FG.Data) ~= "table" or type(FG.Data.quests) ~= "table" then
    return false
  end
  if cachedHorizon == horizon and cachedData == FG.Data then
    return true
  end
  local steps = horizonSteps()
  if steps == nil then return false end
  rebuildIndex(steps, FG.Data.quests)
  cachedHorizon = horizon
  cachedData = FG.Data
  return true
end

-- The objective record for a quest in ONE seat's observed
-- log, or nil when that log carries no live counts for it.
local function logObjective(log, questId, objectiveIndex)
  if type(log) ~= "table" then return nil end
  for _, logEntry in ipairs(log) do
    if logEntry.questId == questId then
      local objectives = logEntry.objectives
      if type(objectives) ~= "table" then return nil end
      local obj = objectives[objectiveIndex or 1]
      if obj ~= nil and (obj.need or 0) > 0 then return obj end
      return nil
    end
  end
  return nil
end

-- Which seat's observed progress an entry presents, from the
-- entry step's (or block member's) assignee: the ownership
-- contract the card reads (Viewer.ownerName and
-- horizonCounts). "Both" is shared; a name other than the
-- local player's is the partner's; the local name, or no
-- assignee at all, is the local player's.
local function entryOwner(entry, snapshot)
  local step = entry.step
  local assignee = entry.assignee
    or (type(step) == "table" and step.assignee or nil)
  if assignee == "Both" then return "both" end
  if type(assignee) == "string" then
    local myName = snapshot.player and snapshot.player.name
    if myName == nil or assignee ~= myName then
      return "partner"
    end
  end
  return "local"
end

-- The observed objectives an entry may present, one per seat
-- its owner calls for: { local = obj, partner = obj }, either
-- field nil when that seat's log carries no counts for the
-- objective, and the whole result nil when neither seat has
-- counts (Gemini pass C follow-up). The partner's counts come
-- from the partner record on the same snapshot
-- (snapshot.partner.questLog), never from the local log: a
-- missing partner observation yields no partner counts, not
-- the local player's numbers under the partner's step.
-- Accept, TurnIn, and Travel entries present no objective
-- progress at all (the card's rule, Viewer.stepObjective):
-- those steps are conversations and journeys, so their NPCs
-- carry the step line instead of a work objective's counts.
local function snapshotObjectives(entry)
  local init = FG.Init
  if type(init) ~= "table" then return nil end
  local snapshot = init.lastSnapshot
  if type(snapshot) ~= "table" then return nil end
  local step = entry.step
  local kind = type(step) == "table" and step.stepKind or nil
  if kind == "Accept" or kind == "TurnIn" or kind == "Travel" then
    return nil
  end
  local owner = entryOwner(entry, snapshot)
  local objectiveIndex = type(step) == "table"
    and step.objectiveIndex or nil
  local found = {}
  if owner == "local" or owner == "both" then
    found["local"] = logObjective(snapshot.questLog,
      entry.questId, objectiveIndex)
  end
  if owner == "partner" or owner == "both" then
    local partner = snapshot.partner
    if type(partner) == "table" then
      found.partner = logObjective(partner.questLog,
        entry.questId, objectiveIndex)
    end
  end
  if found["local"] == nil and found.partner == nil then
    return nil
  end
  return found
end

local function effectiveHave(obj)
  local need = obj.need or 0
  if obj.finished == true and need > 0 then return need end
  return obj.have or 0
end

local function lineFor(entry)
  local found = snapshotObjectives(entry)
  if found ~= nil then
    local primary = found["local"]
    local partnerOnly = false
    if primary == nil then
      primary = found.partner
      partnerOnly = true
    end
    local label = primary.text
    if label ~= nil then
      label = string.gsub(label, ":%s*%d+%s*/%s*%d+%s*$", "")
      if label == "" then label = nil end
    end
    if label == nil then label = entry.questName end
    if label == nil then return nil end
    if partnerOnly then
      return string.format(
        "ForeverGuide [Step %d]: Partner %d/%d %s",
        entry.stepNumber, effectiveHave(primary),
        primary.need or 0, label)
    end
    local line = string.format("ForeverGuide [Step %d]: %d/%d %s",
      entry.stepNumber, effectiveHave(primary), primary.need or 0,
      label)
    if found.partner ~= nil then
      -- Shared objective (assignee "Both"): the partner's
      -- counts ride as an identified suffix, the card's shape
      -- (Viewer.partnerProgressSuffix), so neither seat's
      -- numbers are presented as the other's.
      line = line .. string.format(" (Partner %d/%d)",
        effectiveHave(found.partner), found.partner.need or 0)
    end
    return line
  end
  if entry.questName == nil then return nil end
  if entry.stepNumber == 1 then
    return string.format("ForeverGuide [Step 1]: %s", entry.questName)
  end
  return string.format("ForeverGuide [Upcoming]: %s", entry.questName)
end

local function accentColor()
  local theme = FG.Theme
  if type(theme) == "table" and type(theme.Colors) == "table" then
    local accent = theme.Colors.Accent
    if type(accent) == "table" and accent[1] ~= nil
      and accent[2] ~= nil and accent[3] ~= nil then
      return accent[1], accent[2], accent[3]
    end
  end
  return 1, 0.82, 0.30
end

local function addGuideLine(text)
  if text == nil then return end
  local numLines = 0
  if type(GameTooltip.NumLines) == "function" then
    numLines = GameTooltip:NumLines() or 0
  end
  for i = 1, numLines do
    local fs = _G["GameTooltipTextLeft" .. i]
    if fs ~= nil and type(fs.GetText) == "function" then
      local existing = fs:GetText()
      if type(existing) == "string"
        and string.sub(existing, 1, 14) == "ForeverGuide [" then
        return
      end
    end
  end
  local r, g, b = accentColor()
  GameTooltip:AddLine(text, r, g, b)
  GameTooltip:Show()
end

-- The npc id from a Creature or Vehicle GUID: the documented
-- layout is type, zero, server, instance, zone, npcId, spawnUid,
-- so the id is the sixth dash separated token. Returns nil for
-- any other GUID shape.
local function npcIdFromGuid(guid)
  if type(guid) ~= "string" then return nil end
  local tokens = {}
  for token in string.gmatch(guid, "[^-]+") do
    tokens[#tokens + 1] = token
  end
  if tokens[1] ~= "Creature" and tokens[1] ~= "Vehicle" then
    return nil
  end
  return tonumber(tokens[6])
end

local function onUnitBody()
  if type(ForeverGuideDB) == "table" and ForeverGuideDB.showWorldTooltips == false then return end
  if type(GameTooltip.GetUnit) ~= "function" then return end
  local name, unitId = GameTooltip:GetUnit()
  if unitId == nil then return end
  -- Routed through safeSecret like the GUID and name reads
  -- below (fix pass 45, intake 2.4(ii)): consistency
  -- hardening with the file's discipline, so a secret return
  -- reads as nil here instead of driving the branch raw.
  if type(UnitIsPlayer) == "function"
      and safeSecret(UnitIsPlayer(unitId)) then
    return
  end
  if not ensureIndex() then return end
  local entry = nil
  local npcId = nil
  if type(UnitGUID) == "function" then
    npcId = npcIdFromGuid(safeSecret(UnitGUID(unitId)))
  end
  if npcId ~= nil then
    entry = byNpcId[npcId]
  end
  if entry == nil then
    -- A parsed GUID whose NPC id has no index entry falls
    -- through to the name index (Gemini pass C, G12): an
    -- objective known only by target_npc_name, or a creature
    -- id variant of a named target, must still resolve. The
    -- previous else shape ran the name lookup only when no
    -- GUID parsed at all.
    local unitName = nil
    if type(UnitName) == "function" then
      unitName = safeSecret(UnitName(unitId))
    end
    if unitName == nil then unitName = safeSecret(name) end
    if type(unitName) == "string" then
      entry = byNpcName[string.lower(unitName)]
    end
  end
  if entry ~= nil then
    addGuideLine(lineFor(entry))
  end
end

local function onItemBody()
  if type(ForeverGuideDB) == "table" and ForeverGuideDB.showWorldTooltips == false then return end
  if type(GameTooltip.GetItem) ~= "function" then return end
  local _, rawLink = GameTooltip:GetItem()
  local link = safeSecret(rawLink)
  if type(link) ~= "string" then return end
  local idText = string.match(link, "item:(%d+)")
  if idText == nil then return end
  if not ensureIndex() then return end
  local entry = byItemId[tonumber(idText)]
  if entry ~= nil then
    addGuideLine(lineFor(entry))
  end
end

local function hookScript(name, body)
  if GameTooltip == nil then return end
  if type(GameTooltip.HookScript) ~= "function" then return end
  local handler = function() pcall(body) end
  pcall(function() GameTooltip:HookScript(name, handler) end)
end

hookScript("OnTooltipSetUnit", onUnitBody)
hookScript("OnTooltipSetItem", onItemBody)

if type(FG) == "table" then
  FG.WorldTooltips = WorldTooltips
end
return WorldTooltips
