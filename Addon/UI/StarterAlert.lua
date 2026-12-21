-- StarterAlert: bag quest-starter item alert (fix pass 35).
--
-- Data scope: the shipped quest records carry the starts-quest
-- relation keyed by item NAME, not item id. 391 of 6,080 quests
-- have giver_kind == "item" with giver_entity_name set (the
-- starter item's name), across 371 distinct names, 19 of them
-- shared by more than one quest (faction and chain variants).
-- The item id itself was dropped at ingest, so an ID-exact join
-- is what the shipped data lacks; this module matches on the
-- name, which is the shipped-data scope, and lets the faction,
-- level, log, completion, and prereq filters in FindCandidates
-- sort out the shared-name variants.
--
-- Secure discipline mirrors ActionPrompt: the alert frame is
-- itself a SecureActionButtonTemplate button armed with type
-- "item" and the candidate's item name, the combat guard is
-- installed at Create through Viewer.InstallCombatGuard with
-- the kind passed (fix pass 33 signature: fg-action is written
-- before the driver registers), and every attribute write,
-- show, and hide runs inside ApiCompat.RunOutOfCombat. The
-- dismiss control is a small insecure button whose only job is
-- bookkeeping (record the dismissal, Refresh again); there is
-- deliberately no OnClick on the secure button and no
-- programmatic click anywhere in this module. When the item is
-- used the quest enters the log, FindCandidates drops it, and
-- the next bag event clears the alert naturally.

local _, FG = ...
local StarterAlert = {}

StarterAlert.TOOLTIP_BODY = "An item in your bags starts a quest. Click to use the item and begin it. The small x dismisses this quest's alert for the session."

local itemIndex = nil
local dismissed = {}
local currentQuestId = nil

-- Run fn under the out-of-combat arming discipline when the
-- ApiCompat surface is present; fall back to running it inline
-- (load order guarantees ApiCompat in game; the fallback keeps
-- partial harnesses honest rather than stuck).
local function armOutOfCombat(fn)
  if FG.ApiCompat ~= nil and FG.ApiCompat.RunOutOfCombat ~= nil then
    FG.ApiCompat.RunOutOfCombat("starter_alert", fn)
  else
    fn()
  end
end

local function inCombat()
  return FG.ApiCompat ~= nil
    and FG.ApiCompat.IsInCombatLockdown ~= nil
    and FG.ApiCompat.IsInCombatLockdown()
end

-- Class and race id resolution mirroring Eligibility (fix
-- pass 37, intake H2): the snapshot carries class and race
-- names (or numeric ids), and quest records gate on numeric
-- ids, so the names resolve through the same tables the
-- planner gates with. Skyborne resolves by faction, exactly
-- as Eligibility's resolveRaceId does.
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

local function resolveClassId(class)
  if type(class) == "number" then return class end
  if type(class) == "string" then return CLASS_IDS[class] end
  return nil
end

-- Lazily built index: starter item name -> sorted list of
-- quest ids whose record names that item as their giver.
local function buildIndex()
  itemIndex = {}
  local quests = FG.Data and FG.Data.quests
  if type(quests) ~= "table" then return itemIndex end
  for qid, quest in pairs(quests) do
    if type(quest) == "table" and quest.giver_kind == "item"
        and type(quest.giver_entity_name) == "string"
        and quest.giver_entity_name ~= "" then
      local id = tonumber(qid) or qid
      local list = itemIndex[quest.giver_entity_name]
      if list == nil then
        list = {}
        itemIndex[quest.giver_entity_name] = list
      end
      list[#list + 1] = id
    end
  end
  for _, list in pairs(itemIndex) do
    table.sort(list, function(a, b) return a < b end)
  end
  return itemIndex
end

function StarterAlert.QuestsForItemName(name)
  if itemIndex == nil then buildIndex() end
  if type(name) ~= "string" then return nil end
  return itemIndex[name]
end

-- Pure candidate filter. snapshot shape:
--   { player = { level = ..., faction = ..., class = ...,
--                race = ... },
--     questLog = { { questId = ... }, ... },
--     completedQuests = <set qid -> true> }
-- bagItems is the ScanBagItems shape: { { name, link }, ... }.
-- A quest is skipped when it is in the log or completed, when
-- its faction is set and the known player faction differs
-- (faction "Both" matches either player faction, fix pass 39
-- R05), when its class_ids or race_ids (or the singular
-- class_id or race_id) exclude the player, when the known
-- player level is below its min_level, or when it has prereq
-- groups and none is satisfied (a group is satisfied when any
-- member is completed; a member merely in the log is progress,
-- never prereq satisfaction, matching Eligibility's gates,
-- fix pass 39 R05). A gated quest whose player class
-- or race cannot be resolved is skipped, mirroring
-- Eligibility's unknown class and unknown race answers.
-- Returns { questId, questName, itemName } entries sorted by
-- questId, deduped by questId.
function StarterAlert.FindCandidates(snapshot, bagItems)
  local out = {}
  if type(snapshot) ~= "table" or type(bagItems) ~= "table" then
    return out
  end
  if itemIndex == nil then buildIndex() end
  local quests = FG.Data and FG.Data.quests
  if type(quests) ~= "table" then return out end
  local player = type(snapshot.player) == "table"
    and snapshot.player or {}
  local inLog = {}
  if type(snapshot.questLog) == "table" then
    for _, entry in ipairs(snapshot.questLog) do
      if type(entry) == "table" and entry.questId ~= nil then
        inLog[entry.questId] = true
      end
    end
  end
  local completed = type(snapshot.completedQuests) == "table"
    and snapshot.completedQuests or {}

  -- Mirrors Eligibility's groupsSatisfied over the completed
  -- set: in-log membership is deliberately not consulted here.
  local function groupSatisfied(group)
    if type(group) ~= "table" then return false end
    for _, member in ipairs(group) do
      if completed[member] then return true end
    end
    return false
  end

  local seen = {}
  for _, item in ipairs(bagItems) do
    local itemName = type(item) == "table" and item.name or nil
    local ids = type(itemName) == "string"
      and itemIndex[itemName] or nil
    if ids ~= nil then
      for _, qid in ipairs(ids) do
        if not seen[qid] then
          local quest = quests[qid]
          if type(quest) == "table"
              and not inLog[qid] and not completed[qid] then
            local ok = true
            if quest.faction ~= nil and quest.faction ~= "Both"
                and player.faction ~= nil
                and quest.faction ~= player.faction then
              ok = false
            end
            if ok and quest.class_ids ~= nil then
              local classId = resolveClassId(player.class)
              if classId == nil then
                ok = false
              else
                local inList = false
                for i = 1, #quest.class_ids do
                  if quest.class_ids[i] == classId then
                    inList = true
                    break
                  end
                end
                if not inList then ok = false end
              end
            elseif ok and quest.class_id ~= nil then
              local classId = resolveClassId(player.class)
              if classId == nil or classId ~= quest.class_id then
                ok = false
              end
            end
            if ok and quest.race_ids ~= nil then
              local raceId = resolveRaceId(player.race, player.faction)
              if raceId == nil then
                ok = false
              else
                local inList = false
                for i = 1, #quest.race_ids do
                  if quest.race_ids[i] == raceId then
                    inList = true
                    break
                  end
                end
                if not inList then ok = false end
              end
            elseif ok and quest.race_id ~= nil then
              local raceId = resolveRaceId(player.race, player.faction)
              if raceId == nil or raceId ~= quest.race_id then
                ok = false
              end
            end
            if ok and type(player.level) == "number"
                and type(quest.min_level) == "number"
                and player.level < quest.min_level then
              ok = false
            end
            if ok and type(quest.prereq_groups) == "table"
                and #quest.prereq_groups > 0 then
              local allGroups = true
              for _, group in ipairs(quest.prereq_groups) do
                if not groupSatisfied(group) then
                  allGroups = false
                  break
                end
              end
              if not allGroups then ok = false end
            end
            if ok then
              seen[qid] = true
              out[#out + 1] = {
                questId = qid,
                questName = quest.name,
                itemName = itemName,
              }
            end
          end
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.questId < b.questId end)
  return out
end

function StarterAlert.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Button", "ForeverGuideStarterAlert", UIParent,
    "SecureActionButtonTemplate,SecureHandlerStateTemplate,BackdropTemplate")
  f:SetSize(280, 38)
  -- Anchor below the ActionPrompt (fix pass 37, intake D):
  -- the Arrow spans TOP -110 to -202 and the ActionPrompt
  -- under it spans about -204 to -242, so the alert sits at
  -- -244 (span -244 to -282), clear of both.
  f:SetPoint("TOP", UIParent, "TOP", 0, -244)
  f:SetFrameStrata("MEDIUM")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  -- Drag on RightButton (with type2 cleared below) so
  -- repositioning never accidentally uses the starter item
  -- on left mouse-down, the ActionPrompt pattern for secure
  -- prompt frames.
  f:RegisterForDrag("RightButton")
  f:SetScript("OnDragStart", function(self)
    if inCombat() then return end
    self:StartMoving()
  end)
  f:SetScript("OnDragStop", function(self)
    if inCombat() then return end
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("starterAlert", self)
    end
  end)
  -- Register both down and up edges so SecureActionButton_OnClick
  -- fires regardless of the ActionButtonUseKeyDown CVar, the
  -- same registration the ActionPrompt uses.
  f:RegisterForClicks("AnyDown", "AnyUp")
  Theme.ApplyBackdrop(f, Theme.Colors.BgCard, Theme.Colors.BorderPanel or Theme.Colors.Border)
  if Theme.AttachAccentBar then
    f.accentBar = Theme.AttachAccentBar(f, 1)
  end
  if Theme.AttachTooltip then
    Theme.AttachTooltip(f, "Quest Starter Item", StarterAlert.TOOLTIP_BODY)
  end

  -- The armed kind never changes (always "item"), so it is
  -- passed at Create: InstallCombatGuard writes fg-action
  -- before registering the driver (fix pass 33), and Refresh
  -- keeps fg-action equal to the arm on every later write.
  if FG.Viewer and FG.Viewer.InstallCombatGuard then
    FG.Viewer.InstallCombatGuard(f, "item")
  end
  f:SetAttribute("type2", "")

  local label = Theme.CreateLabel(f, 12, Theme.Colors.TextMain, "CENTER")
  -- The label region stops short of the dismiss button at
  -- the top right (fix pass 37, intake D): 10px on the left,
  -- 26px on the right, so the text never runs under the
  -- 18x18 dismiss control. Refresh sizes the frame from the
  -- measured text and ellipsizes to this same region.
  label:SetPoint("TOPLEFT", f, "TOPLEFT", 10, 0)
  label:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -26, 0)
  if type(label.SetWordWrap) == "function" then
    label:SetWordWrap(false)
  end
  f.label = label
  StarterAlert.label = label

  -- Small insecure dismiss button: bookkeeping only. It
  -- records the shown quest id in the session dismissed set
  -- and Refreshes, which advances to the next candidate.
  local dismiss = CreateFrame("Button", nil, f)
  dismiss:SetSize(20, 20)
  dismiss:SetPoint("TOPRIGHT", f, "TOPRIGHT", -2, -2)
  dismiss:EnableMouse(true)
  local dismissLabel = Theme.CreateLabel(dismiss, 11,
    Theme.Colors.TextMain, "CENTER")
  dismissLabel:SetAllPoints(dismiss)
  dismissLabel:SetText("x")
  dismiss:SetScript("OnClick", function()
    if currentQuestId ~= nil then
      dismissed[currentQuestId] = true
    end
    StarterAlert.Refresh()
  end)
  f.dismissBtn = dismiss
  StarterAlert.dismissButton = dismiss

  f:Hide()
  StarterAlert.frame = f
  return f
end

-- Combat pause in the ActionPrompt pattern (fix pass 37,
-- intake D): dim the shown alert's label to "Paused" while
-- actions are paused and restore it afterwards, through the
-- same Theme helper. The secure state driver already nils
-- the frame's type in combat; this is the visible half.
function StarterAlert.SetActionsPaused(paused)
  local frame = StarterAlert.frame
  if frame and FG.Theme ~= nil and FG.Theme.SetActionPaused ~= nil
      and (frame:IsShown() or not paused) then
    FG.Theme.SetActionPaused(frame, paused, "Paused", FG.Theme.Colors.TextMain)
  end
end

local function disarmAndHide(f)
  currentQuestId = nil
  StarterAlert.currentCandidate = nil
  armOutOfCombat(function()
    f:SetAttribute("fg-action", nil)
    f:SetAttribute("type", nil)
    f:SetAttribute("item", nil)
    f:Hide()
  end)
end

function StarterAlert.Refresh()
  local f = StarterAlert.frame
  if f == nil then return end
  if type(ForeverGuideDB) == "table"
      and ForeverGuideDB.showStarterAlerts == false then
    disarmAndHide(f)
    return
  end
  local snapshot = FG.Init and FG.Init.lastSnapshot or nil
  local bagItems = {}
  if FG.ApiCompat ~= nil and FG.ApiCompat.ScanBagItems ~= nil then
    bagItems = FG.ApiCompat.ScanBagItems() or {}
  end
  local candidates = StarterAlert.FindCandidates(snapshot, bagItems)
  local chosen = nil
  for _, candidate in ipairs(candidates) do
    if not dismissed[candidate.questId] then
      chosen = candidate
      break
    end
  end
  if chosen == nil then
    disarmAndHide(f)
    return
  end
  currentQuestId = chosen.questId
  StarterAlert.currentCandidate = chosen
  local labelText = "New quest: "
    .. (chosen.questName or ("Quest " .. tostring(chosen.questId)))
    .. " (use " .. chosen.itemName .. ")"
  armOutOfCombat(function()
    -- Belt-and-suspenders pause restore (fix pass 38, Gemini
    -- intake claim 2), matching ActionPrompt.Refresh: a pause
    -- taken on the previous candidate stores its label, and
    -- the IsShown gate in SetActionsPaused can leave that
    -- stored label behind when the alert was hidden at combat
    -- end, where a later unpause would restore the old text
    -- over this candidate's. Clearing the pause first, while
    -- the frame is in its arming state, drops the stale label
    -- before the new text lands.
    StarterAlert.SetActionsPaused(false)
    f.label:SetText(labelText)
    f:SetAttribute("fg-action", "item")
    f:SetAttribute("type", "item")
    f:SetAttribute("item", chosen.itemName)
    -- Width from the measured label text, the ActionPrompt
    -- treatment (fix pass 37, intake D): the unbounded
    -- measure is preferred, the per-character estimate is
    -- the fallback, and the frame is clamped to the same
    -- 180 to 340 band. The 36px added over the measured
    -- text is the label's own horizontal reserve (10px
    -- left inset plus 26px for the dismiss button), and
    -- the label is ellipsized to that text region so a
    -- long quest or item name never bleeds past the frame.
    local width = nil
    local measureFn = nil
    if type(f.label.GetUnboundedStringWidth) == "function" then
      measureFn = f.label.GetUnboundedStringWidth
    elseif type(f.label.GetStringWidth) == "function" then
      measureFn = f.label.GetStringWidth
    end
    if measureFn ~= nil then
      local measured = measureFn(f.label)
      if type(measured) == "number" then width = measured + 36 end
    end
    if width == nil then width = #labelText * 6 + 36 end
    if width < 180 then width = 180 end
    if width > 340 then width = 340 end
    if f._fgWidth ~= width then
      f._fgWidth = width
      f:SetSize(width, 38)
    end
    if FG.Theme and FG.Theme.Ellipsize then
      FG.Theme.Ellipsize(f.label, width - 36)
    end
    -- A cut label is readable in full on hover (design pass 2).
    if FG.Theme and FG.Theme.AttachTooltip then
      local tipTitle = "Quest Starter Item"
      if f.label:GetText() ~= labelText then tipTitle = labelText end
      FG.Theme.AttachTooltip(f, tipTitle, StarterAlert.TOOLTIP_BODY)
    end
    f:Show()
  end)
end

if type(FG) == "table" then
  FG.StarterAlert = StarterAlert
end

return StarterAlert
