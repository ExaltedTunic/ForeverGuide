-- DungeonPanel: per-dungeon modes, run planning, and quest availability.

local _, FG = ...
local DungeonPanel = {}

local ROW_HEIGHT = 42
-- Eight rows fit between the preset bar and pagination.
local MAX_ROWS = 8

-- setPageButtonState is defined below; RenderPopover uses it at
-- call time through this forward declaration.
local setPageButtonState

-- Entries per popover page (fix pass 9, F12; fix pass 10). The
-- popover's usable body was only about 130px tall at the old
-- 200px total (raised to about 158px at 228 in fix pass 11),
-- and entries wrap to 2-3 lines each at the body width, so a
-- page is 6 entries: a full page fits the body instead of
-- drawing over the honesty line and the Prev/Next row. Every
-- page stays reachable through the Prev/Next controls.
DungeonPanel.POPOVER_PAGE = 6

-- Line budget per popover page (fix pass 18, F-06): the fp11
-- sizing assumed every entry wraps to at most 2 lines, but a
-- downstream entry naming two 55-char quests is about 176
-- chars, 3 lines at the 340px body width, so six of them
-- (18 lines, about 216px) overflowed the roughly 158px body
-- onto the honesty line and the Prev/Next row. Pages are now
-- filled by measured lines, and a page holds as many whole
-- entries as fit that budget, up to the POPOVER_PAGE entry
-- cap. Budget and chars per line are sized for 11pt (fix pass
-- 33): the line height is 13.2px, so the roughly 158px body
-- fits 11 lines (145px), not the 13 the 10pt metric allowed;
-- and 340px at 11pt averages roughly 57 to 61 characters for
-- narrow glyphs, so 55 budgets for wider text instead of
-- underestimating the wrap.
DungeonPanel.POPOVER_LINE_BUDGET = 11
DungeonPanel.POPOVER_CHARS_PER_LINE = 55
local POPOVER_CHARS_PER_LINE = DungeonPanel.POPOVER_CHARS_PER_LINE

-- A dungeon record carries no faction field in the shipped
-- data (fix pass 10), so the panel derives one from its
-- quests: the single non-"Both" faction among them, or "Both"
-- when its quests are mixed-faction or all "Both".
local function dungeonFaction(d, quests)
  local seen = nil
  for _, qid in ipairs(d.quest_ids or {}) do
    local q = quests[qid]
    if q ~= nil and q.faction ~= nil and q.faction ~= "Both" then
      if seen == nil then
        seen = q.faction
      elseif seen ~= q.faction then
        return "Both"
      end
    end
  end
  return seen or "Both"
end

-- Entry groups for the consequence popover (fix pass 9, F12):
-- each entry is badged by what it is, so a page of consequences
-- reads as pickups waiting, prerequisites outstanding, and
-- downstream quests an Off choice locks.
local POPOVER_BADGES = {
  ready = "[Ready pickup] ",
  prereq = "[Prerequisite] ",
  blocked = "[Unavailable] ",
  unconfirmed = "[Confirm pickup] ",
  progress = "[In progress] ",
  downstream = "[Downstream consequence] ",
}

local function popoverEntryLines(entry)
  local text = (POPOVER_BADGES[entry.group] or "") .. (entry.text or "")
  local lines = math.ceil(#text / POPOVER_CHARS_PER_LINE)
  if lines < 1 then lines = 1 end
  return lines
end

-- How many entries the page starting at offset (0-based entry
-- index) holds under the line budget and the entry cap.
local function popoverPageCount(entries, offset)
  local count = 0
  local lines = 0
  while offset + count < #entries
      and count < DungeonPanel.POPOVER_PAGE do
    local entryLines = popoverEntryLines(entries[offset + count + 1])
    if count > 0
        and lines + entryLines > DungeonPanel.POPOVER_LINE_BUDGET then
      break
    end
    lines = lines + entryLines
    count = count + 1
  end
  return count
end

-- The page start before offset, found by walking page starts
-- from the first entry: variable-size pages have no fixed
-- stride to subtract.
local function popoverPrevOffset(entries, offset)
  local start = 0
  local prev = 0
  while start < offset do
    prev = start
    local count = popoverPageCount(entries, start)
    if count <= 0 then break end
    start = start + count
  end
  return prev
end

-- Render the popover's current page from pop.entries, each entry
-- { text = ..., group = ... }. The honesty line names the exact
-- range shown out of the total, per page.
function DungeonPanel.RenderPopover()
  local f = DungeonPanel.frame
  if f == nil or f.popover == nil then return end
  local pop = f.popover
  local entries = pop.entries or {}
  if pop.offset == nil or pop.offset >= #entries then
    -- Land on the last page start (fix pass 18): pages are
    -- variable-size under the line budget, so the last page
    -- start is found by walking pages from the first entry.
    pop.offset = 0
    if #entries > 0 then
      local start = 0
      while start + popoverPageCount(entries, start) < #entries do
        local count = popoverPageCount(entries, start)
        if count <= 0 then break end
        start = start + count
      end
      pop.offset = start
    end
  end
  local pageCount = popoverPageCount(entries, pop.offset)
  pop._shownCount = pageCount
  local shown = {}
  for k = 1, pageCount do
    local entry = entries[pop.offset + k]
    if entry == nil then break end
    shown[#shown + 1] = (POPOVER_BADGES[entry.group] or "") .. entry.text
  end
  if #entries == 0 then
    pop.body:SetText("All of this dungeon's quests and prerequisites are completed.")
    pop.moreText:SetText("")
  else
    pop.body:SetText(table.concat(shown, "\n"))
    pop.moreText:SetText(string.format("Showing %d-%d of %d entries.",
      pop.offset + 1, pop.offset + #shown, #entries))
  end
  setPageButtonState(pop.prevBtn, pop.offset > 0)
  setPageButtonState(pop.nextBtn, pop.offset + pageCount < #entries)
end

-- Pagination disabled state (design review L6): a disabled page
-- button is flagged so its OnClick is a no-op, and its label is
-- dimmed to the muted text colour.
setPageButtonState = function(btn, enabled)
  if btn == nil then return end
  btn._disabled = not enabled
  if btn.label ~= nil and FG.Theme ~= nil and FG.Theme.Colors ~= nil then
    local c = enabled and FG.Theme.Colors.TextMain
      or FG.Theme.Colors.TextMuted
    if c ~= nil then btn.label:SetTextColor(c[1], c[2], c[3], c[4] or 1) end
  end
end

local DUNGEON_MODES = {
  { value = "Off", label = "Off", description = "Leave this dungeon out of the guide." },
  { value = "Pickup", label = "Quests Only",
    description = "Pick up quests along your route and leave the dungeon run for later." },
  { value = "Running", label = "Run Dungeon",
    description = "Include the dungeon and its quests in your route." },
}
local MODE_LABEL = {}
for _, mode in ipairs(DUNGEON_MODES) do MODE_LABEL[mode.value] = mode.label end

local function showModeMenu(panel, row)
  local menu = panel.modeMenu
  menu.dungeonId = row.dungeonId
  menu.title:SetText(row.dungeonName)
  if FG.Theme.Ellipsize then FG.Theme.Ellipsize(menu.title, 155) end
  menu:ClearAllPoints()
  if row.index <= 4 then
    menu:SetPoint("TOPRIGHT", row, "BOTTOMRIGHT", -6, -3)
  else
    menu:SetPoint("BOTTOMRIGHT", row, "TOPRIGHT", -6, 3)
  end
  for _, mode in ipairs(DUNGEON_MODES) do
    FG.Theme.SetButtonActive(menu.modes[mode.value], row.mode == mode.value)
  end
  menu.intentBtn.label:SetText(row.intent and "Cancel Planned Run" or "Plan a Run")
  FG.Theme.SetButtonActive(menu.intentBtn, row.intent)
  if FG.Theme.AttachTooltip then
    if row.intent then
      FG.Theme.AttachTooltip(menu.intentBtn, "Cancel Planned Run",
        "Clear the pending run plan for this dungeon.")
    else
      FG.Theme.AttachTooltip(menu.intentBtn, "Plan a Run",
        "Tell the guide you plan to run this dungeon soon, so it can suggest prerequisite quests.")
    end
  end
  menu:Show()
end

local function createModeMenu(panel)
  local theme = FG.Theme
  local menu = CreateFrame("Frame", "ForeverGuideDungeonModeMenu", panel,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  menu:SetSize(198, 151)
  menu:SetClampedToScreen(true)
  menu:EnableMouse(true)
  if menu.SetFrameLevel and panel.GetFrameLevel then
    menu:SetFrameLevel(panel:GetFrameLevel() + 8)
  end
  if type(UISpecialFrames) == "table" then
    UISpecialFrames[#UISpecialFrames + 1] = "ForeverGuideDungeonModeMenu"
  end
  theme.ApplyBackdrop(menu, theme.Colors.BgDark, theme.Colors.BorderPanel or theme.Colors.Border)
  menu.title = theme.CreateLabel(menu, 11, theme.Colors.Gold, "LEFT")
  menu.title:SetPoint("TOPLEFT", menu, "TOPLEFT", 9, -10)
  menu.title:SetWidth(155)
  menu.title:SetWordWrap(false)

  local close = theme.CreateButton(menu, 24, 24, "X")
  close:SetPoint("TOPRIGHT", menu, "TOPRIGHT", -4, -4)
  close:SetScript("OnClick", function() menu:Hide() end)

  menu.modes = {}
  for i, mode in ipairs(DUNGEON_MODES) do
    local value = mode.value
    local button = theme.CreateButton(menu, 182, 24, mode.label)
    button:SetPoint("TOPLEFT", menu, "TOPLEFT", 8, -29 - (i - 1) * 26)
    button:SetScript("OnClick", function()
      local dungeonId = menu.dungeonId
      menu:Hide()
      if dungeonId and FG.Init and FG.Init.SetDungeonMode then
        FG.Init.SetDungeonMode(dungeonId, value)
      end
    end)
    if theme.AttachTooltip then theme.AttachTooltip(button, mode.label, mode.description) end
    menu.modes[value] = button
  end

  menu.intentBtn = theme.CreateButton(menu, 182, 24, "Plan a Run")
  menu.intentBtn:SetPoint("BOTTOMLEFT", menu, "BOTTOMLEFT", 8, 9)
  menu.intentBtn:SetScript("OnClick", function()
    local dungeonId = menu.dungeonId
    menu:Hide()
    if dungeonId and FG.Init and FG.Init.ToggleDungeonIntent then
      FG.Init.ToggleDungeonIntent(dungeonId)
    end
  end)
  if theme.AttachTooltip then
    theme.AttachTooltip(close, "Close", "Close the dungeon mode menu.")
  end
  menu:Hide()
  return menu
end

function DungeonPanel.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideDungeonPanel", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(410, 488)
  f:SetPoint("CENTER", UIParent, "CENTER", -220, 40)
  f:SetFrameStrata("DIALOG")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("dungeonPanel", self)
    end
  end)
  local savedPos = ForeverGuideDB and ForeverGuideDB.frames
    and ForeverGuideDB.frames["dungeonPanel"]
  if savedPos ~= nil and savedPos.point ~= nil then
    f:ClearAllPoints()
    f:SetPoint(savedPos.point, UIParent, savedPos.relPoint or savedPos.point,
      savedPos.x or 0, savedPos.y or 0)
  end
  Theme.ApplyBackdrop(f, Theme.Colors.BgDark, Theme.Colors.BorderPanel or Theme.Colors.Border)
  if type(f.SetToplevel) == "function" then f:SetToplevel(true) end
  if type(UISpecialFrames) == "table" then
    UISpecialFrames[#UISpecialFrames + 1] = "ForeverGuideDungeonPanel"
  end

  -- Clean header band matching SettingsPanel
  local header = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  header:SetHeight(48)
  header:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -1)
  header:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -1)
  Theme.ApplyBackdrop(header, Theme.Colors.BgHeader,
    Theme.Colors.BorderNone or Theme.Colors.BorderSubtle)
  if Theme.CreateRule then
    header.rule = Theme.CreateRule(header, "BOTTOM", 0, Theme.Colors.Border)
  end
  f.header = header

  local title = (Theme.CreateDisplayLabel or Theme.CreateLabel)(header, 14, Theme.Colors.TextMain, "LEFT")
  title:SetPoint("TOPLEFT", header, "TOPLEFT", 12, -8)
  title:SetText("Dungeon Controls")

  local closeBtn = Theme.CreateButton(f, 24, 24, "X")
  closeBtn:SetPoint("TOPRIGHT", f, "TOPRIGHT", -10, -9)
  closeBtn:SetScript("OnClick", function() f:Hide() end)
  if Theme.AttachTooltip then
    Theme.AttachTooltip(closeBtn, "Close",
      "Hide the dungeon panel. Open it again from Settings or by right-clicking the minimap button.")
  end

  local scrollInfo = Theme.CreateLabel(header, 11, Theme.Colors.TextMuted, "LEFT")
  scrollInfo:SetPoint("TOPLEFT", header, "TOPLEFT", 12, -28)
  scrollInfo:SetWidth(386)
  if type(scrollInfo.SetWordWrap) == "function" then
    scrollInfo:SetWordWrap(false)
  end
  scrollInfo:SetText("Choose a preset or set the mode for each dungeon.")
  f.sortInfo = scrollInfo

  -- Quick global preset bar above the configurable per-dungeon list:
  -- No Dungeons (all Off), Quests Only (own-faction Pickup), All Dungeons (own-faction Running).
  local function applyPreset(mode)
    if FG.Data == nil or FG.Data.dungeons == nil then return end
    f.modeMenu:Hide()
    local dungeons = FG.Data.dungeons.dungeons or {}
    local quests = FG.Data.quests or {}
    local snapshot = FG.Init and FG.Init.lastSnapshot
    local viewerFaction = snapshot and snapshot.player and snapshot.player.faction
    local changes = {}
    for did, d in pairs(dungeons) do
      if d.activity_kind ~= "other" then
        local df = dungeonFaction(d, quests)
        local own = viewerFaction == nil or df == "Both" or df == viewerFaction
        changes[did] = own and mode or "Off"
      elseif mode == "Off" then
        changes[did] = "Off"
      end
    end
    if FG.Init and FG.Init.ApplyDungeonModes then
      FG.Init.ApplyDungeonModes(changes, mode == "Off")
    elseif FG.Init and FG.Init.SetDungeonMode then
      for did, nextMode in pairs(changes) do FG.Init.SetDungeonMode(did, nextMode) end
    end
    DungeonPanel.Refresh()
  end

  f.presetOffBtn = Theme.CreateButton(f, 124, 24, "No Dungeons")
  f.presetOffBtn:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -56)
  f.presetOffBtn:SetScript("OnClick", function() applyPreset("Off") end)

  f.presetPickupBtn = Theme.CreateButton(f, 124, 24, "Quests Only")
  f.presetPickupBtn:SetPoint("LEFT", f.presetOffBtn, "RIGHT", 6, 0)
  f.presetPickupBtn:SetScript("OnClick", function() applyPreset("Pickup") end)

  f.presetAllBtn = Theme.CreateButton(f, 126, 24, "All Dungeons")
  f.presetAllBtn:SetPoint("LEFT", f.presetPickupBtn, "RIGHT", 6, 0)
  f.presetAllBtn:SetScript("OnClick", function() applyPreset("Running") end)

  if Theme.AttachTooltip then
    Theme.AttachTooltip(f.presetOffBtn, "No Dungeons",
      "Set all dungeon modes to Off and cancel pending run plans.")
    Theme.AttachTooltip(f.presetPickupBtn, "Quests Only",
      "Set every dungeon for your faction to Quests Only: collect dungeon quests along your route without routing inside.")
    Theme.AttachTooltip(f.presetAllBtn, "All Dungeons",
      "Set every dungeon for your faction to Run Dungeon: route through dungeons as you reach their level range.")
  end

  f.rows = {}
  for i = 1, MAX_ROWS do
    local row = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
    row:SetSize(386, ROW_HEIGHT)
    row:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -88 - (i - 1) * (ROW_HEIGHT + 3))
    Theme.ApplyBackdrop(row, Theme.Colors.BgCard, Theme.Colors.BorderSubtle)

    row.index = i
    row.nameText = Theme.CreateLabel(row, 11, Theme.Colors.TextMain, "LEFT")
    row.nameText:SetPoint("TOPLEFT", row, "TOPLEFT", 8, -4)
    -- Width ends at x 182 (fix pass 33): the mode button's
    -- left edge is x 188, and the old 370px span ran the name
    -- under both right-hand buttons, grazing their top edge
    -- at 11pt. RenderRows ellipsizes to this same width.
    row.nameText:SetWidth(174)
    row.nameText:SetWordWrap(false)

    row.subText = Theme.CreateLabel(row, 11, Theme.Colors.TextMuted, "LEFT")
    row.subText:SetPoint("BOTTOMLEFT", row, "BOTTOMLEFT", 8, 8)
    row.subText:SetWidth(182)
    row.subText:SetWordWrap(false)

    row.missedBtn = Theme.CreateButton(row, 74, 22, "Quests (0)")
    row.missedBtn:SetPoint("BOTTOMRIGHT", row, "BOTTOMRIGHT", -6, 4)
    row.modeBtn = Theme.CreateButton(row, 112, 22, "Off")
    row.modeBtn:SetPoint("RIGHT", row.missedBtn, "LEFT", -6, 0)
    row.modeBtn:SetScript("OnClick", function()
      local menu = f.modeMenu
      if menu:IsShown() and menu.dungeonId == row.dungeonId then
        menu:Hide()
      elseif row.dungeonId then
        f.popover:Hide()
        showModeMenu(f, row)
      end
    end)
    -- The mode label is inset from the arrow zone (fix pass
    -- 33): CreateButton centers the label across the full
    -- 112px button, so at 11pt "Quests Only" and "Run Dungeon"
    -- crowded the 11px arrow occupying the rightmost 17px.
    if row.modeBtn.label ~= nil
        and type(row.modeBtn.label.ClearAllPoints) == "function" then
      row.modeBtn.label:ClearAllPoints()
      row.modeBtn.label:SetPoint("TOPLEFT", row.modeBtn, "TOPLEFT", 0, 0)
      row.modeBtn.label:SetPoint("BOTTOMRIGHT", row.modeBtn,
        "BOTTOMRIGHT", -17, 0)
    end
    local arrow = row.modeBtn:CreateTexture(nil, "OVERLAY")
    arrow:SetSize(11, 11)
    arrow:SetPoint("RIGHT", row.modeBtn, "RIGHT", -6, 0)
    arrow:SetTexture("Interface\\ChatFrame\\UI-ChatIcon-ScrollDown-Up")

    if Theme.AttachTooltip then
      Theme.AttachTooltip(row.modeBtn, "Dungeon mode", "Change the mode or plan a run.")
      Theme.AttachTooltip(row.missedBtn, "Dungeon quests",
        "See unfinished quests, their prerequisites, and what is available to pick up.")
    end

    f.rows[i] = row
  end

  -- Popover card for missed dungeon quests / shared prerequisites.
  -- It pages through ALL entries, POPOVER_PAGE at a time, with
  -- Prev/Next controls in the CleanupDrawer pagination pattern
  -- (fix pass 9, F12): the old card rendered the first 10 entries
  -- and the rest were unreachable (22 of 34 dungeons have more
  -- than 10; Blackrock Spire has 135).
  local pop = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  -- Height 228 (fix pass 11): the old 200 total left about
  -- 130px of usable body, but six 2-line entries need about
  -- 144px. 228 keeps the existing roughly 70px of chrome
  -- (title band, honesty line, Prev/Next row) and leaves
  -- about 158px of body, fitting six 2-line entries with
  -- margin.
  pop:SetSize(360, 228)
  pop:SetClampedToScreen(true)
  pop:SetPoint("TOPLEFT", f, "TOPRIGHT", 6, 0)
  Theme.ApplyBackdrop(pop, Theme.Colors.BgDark, Theme.Colors.BorderPanel or Theme.Colors.Border)
  pop.title = Theme.CreateLabel(pop, 12, Theme.Colors.Gold, "LEFT")
  pop.title:SetPoint("TOPLEFT", pop, "TOPLEFT", 10, -8)
  pop.body = Theme.CreateLabel(pop, 11, Theme.Colors.TextMain, "LEFT")
  pop.body:SetPoint("TOPLEFT", pop, "TOPLEFT", 10, -28)
  pop.body:SetWidth(340)
  pop.body:SetJustifyV("TOP")
  pop.moreText = Theme.CreateLabel(pop, 11, Theme.Colors.TextMuted, "LEFT")
  pop.moreText:SetPoint("BOTTOMLEFT", pop, "BOTTOMLEFT", 10, 30)
  pop.moreText:SetWidth(340)
  local popClose = Theme.CreateButton(pop, 24, 24, "X")
  popClose:SetPoint("TOPRIGHT", pop, "TOPRIGHT", -5, -5)
  popClose:SetScript("OnClick", function() pop:Hide() end)
  if Theme.AttachTooltip then
    Theme.AttachTooltip(popClose, "Close",
      "Hide this list. Select Quests on the dungeon row to open it again.")
  end
  local popPrev = Theme.CreateButton(pop, 64, 24, "< Prev")
  popPrev:SetPoint("BOTTOMLEFT", pop, "BOTTOMLEFT", 10, 6)
  local popNext = Theme.CreateButton(pop, 64, 24, "Next >")
  popNext:SetPoint("BOTTOMRIGHT", pop, "BOTTOMRIGHT", -10, 6)
  pop.prevBtn = popPrev
  pop.nextBtn = popNext
  pop.offset = 0
  pop.entries = {}
  popPrev:SetScript("OnClick", function()
    if popPrev._disabled then return end
    -- Variable-size pages (fix pass 18): the previous page
    -- start is walked from the first entry, not subtracted.
    pop.offset = popoverPrevOffset(pop.entries or {}, pop.offset or 0)
    DungeonPanel.RenderPopover()
  end)
  popNext:SetScript("OnClick", function()
    if popNext._disabled then return end
    pop.offset = pop.offset + (pop._shownCount or DungeonPanel.POPOVER_PAGE)
    DungeonPanel.RenderPopover()
  end)
  pop:Hide()
  f.popover = pop
  f.modeMenu = createModeMenu(f)
  f:SetScript("OnHide", function()
    f.modeMenu:Hide()
    pop:Hide()
  end)

  -- Pagination bar at bottom.
  f.offset = 0
  local prevBtn = Theme.CreateButton(f, 64, 24, "< Prev")
  prevBtn:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 12, 8)
  local nextBtn = Theme.CreateButton(f, 64, 24, "Next >")
  nextBtn:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -12, 8)
  f.prevBtn = prevBtn
  f.nextBtn = nextBtn
  f.pageLabel = Theme.CreateLabel(f, 11, Theme.Colors.TextMuted, "CENTER")
  f.pageLabel:SetPoint("BOTTOM", f, "BOTTOM", 0, 12)

  prevBtn:SetScript("OnClick", function()
    if prevBtn._disabled then return end
    f.offset = math.max(0, f.offset - MAX_ROWS)
    DungeonPanel.Refresh()
  end)
  nextBtn:SetScript("OnClick", function()
    if nextBtn._disabled then return end
    f.offset = f.offset + MAX_ROWS
    DungeonPanel.Refresh()
  end)

  f:Hide()
  DungeonPanel.frame = f
  return f
end

function DungeonPanel.Toggle()
  if DungeonPanel.frame == nil then DungeonPanel.Create() end
  local f = DungeonPanel.frame
  if f:IsShown() then
    f:Hide()
  else
    if not f._autoPaged and FG.Data and FG.Data.dungeons
        and FG.Init and FG.Init.lastSnapshot and FG.Init.lastSnapshot.player
        and type(FG.Init.lastSnapshot.player.level) == "number" then
      f._autoPaged = true
      local pLevel = FG.Init.lastSnapshot.player.level
      local pFaction = FG.Init.lastSnapshot.player.faction
      local quests = FG.Data.quests or {}
      local list = {}
      for did, d in pairs(FG.Data.dungeons.dungeons or {}) do
        list[#list + 1] = { id = did, rec = d, faction = dungeonFaction(d, quests) }
      end
      table.sort(list, function(a, b)
        local fa = (pFaction == nil or a.faction == nil or a.faction == "Both" or a.faction == pFaction) and 0 or 1
        local fb = (pFaction == nil or b.faction == nil or b.faction == "Both" or b.faction == pFaction) and 0 or 1
        if fa ~= fb then return fa < fb end
        local ra = a.rec.recommended_level or 99
        local rb = b.rec.recommended_level or 99
        if ra ~= rb then return ra < rb end
        local la = a.rec.min_level or 99
        local lb = b.rec.min_level or 99
        if la ~= lb then return la < lb end
        return a.id < b.id
      end)
      for idx, item in ipairs(list) do
        local isOwn = (pFaction == nil or item.faction == nil or item.faction == "Both" or item.faction == pFaction)
        if isOwn and (item.rec.recommended_level or 99) >= pLevel - 2 then
          f.offset = math.floor((idx - 1) / MAX_ROWS) * MAX_ROWS
          break
        end
      end
    end
    if FG.SettingsPanel and FG.SettingsPanel.frame
        and FG.SettingsPanel.frame:IsShown() then
      FG.SettingsPanel.frame:Hide()
    end
    DungeonPanel.Refresh()
    f:Show()
    if type(f.Raise) == "function" then f:Raise() end
  end
end

local function showQuestDetails(popover, dungeonId, details, offset)
  local suffix = details.mode == "Off" and " - Missed Quests" or " - Open Quests"
  popover.title:SetText(details.name .. suffix)
  local entries = {}
  for _, entry in ipairs(details.missed) do entries[#entries + 1] = entry end
  for _, entry in ipairs(details.locked) do entries[#entries + 1] = entry end
  popover._dungeonId = dungeonId
  popover.entries = entries
  popover.offset = offset
  DungeonPanel.RenderPopover()
  popover:Show()
end

function DungeonPanel.ShowQuests(id, primary)
  if not DungeonPanel.frame or not DungeonPanel.frame:IsShown() then DungeonPanel.Toggle() end
  DungeonPanel.Refresh(id, primary)
end

function DungeonPanel.Refresh(focusId, primary)
  local f = DungeonPanel.frame
  if f == nil or FG.Data == nil then return end
  -- Popover survival (fix pass 24, F09b): Refresh runs on every
  -- publish, including routine quest log updates, so an open
  -- detail popover is saved here and restored at the end of the
  -- refresh with content rebuilt from the fresh snapshot. It is
  -- only left hidden when its dungeon is no longer displayable
  -- on the current page.
  local savedPop = nil
  if f.popover ~= nil and f.popover:IsShown()
      and f.popover._dungeonId ~= nil then
    savedPop = { dungeonId = f.popover._dungeonId,
      offset = f.popover.offset or 0 }
  end
  if f.popover ~= nil then f.popover:Hide() end
  local dungeons = (FG.Data.dungeons and FG.Data.dungeons.dungeons) or {}
  local quests = FG.Data.quests or {}
  local snapshot = FG.Init and FG.Init.lastSnapshot
  local completed = (snapshot and snapshot.completedQuests) or {}
  local modes = (snapshot and snapshot.dungeonModes) or {}
  local intents = (snapshot and snapshot.runIntent) or {}

  local viewerFaction = snapshot and snapshot.player
    and snapshot.player.faction
  local function factionRank(faction)
    if viewerFaction == nil or faction == nil
        or faction == "Both" or faction == viewerFaction then
      return 0
    end
    return 1
  end
  local list = {}
  local ownCount, allOff, allPickup, allRunning = 0, true, true, true
  for did, d in pairs(dungeons) do
    local df = dungeonFaction(d, quests)
    list[#list + 1] = { id = did, rec = d, faction = df }
    if factionRank(df) == 0 and d.activity_kind ~= "other" then
      ownCount = ownCount + 1
      local m = modes[did] or "Off"
      if m ~= "Off" then allOff = false end
      if m ~= "Pickup" then allPickup = false end
      if m ~= "Running" then allRunning = false end
    end
  end
  for _, active in pairs(intents) do if active then allOff = false break end end
  if FG.Theme and FG.Theme.SetButtonActive then
    if f.presetOffBtn then FG.Theme.SetButtonActive(f.presetOffBtn, ownCount > 0 and allOff) end
    if f.presetPickupBtn then FG.Theme.SetButtonActive(f.presetPickupBtn, ownCount > 0 and allPickup) end
    if f.presetAllBtn then FG.Theme.SetButtonActive(f.presetAllBtn, ownCount > 0 and allRunning) end
  end

  table.sort(list, function(a, b)
    local fa = factionRank(a.faction)
    local fb = factionRank(b.faction)
    if fa ~= fb then return fa < fb end
    local ra = a.rec.recommended_level or 99
    local rb = b.rec.recommended_level or 99
    if ra ~= rb then return ra < rb end
    local la = a.rec.min_level or 99
    local lb = b.rec.min_level or 99
    if la ~= lb then return la < lb end
    return a.id < b.id
  end)

  if focusId then
    for index, item in ipairs(list) do
      if item.id == focusId then f.offset = math.floor((index-1) / MAX_ROWS) * MAX_ROWS break end
    end
  end
  if f.offset >= #list then f.offset = math.max(0, #list - MAX_ROWS) end
  if #list == 0 then
    f.pageLabel:SetText("0 of 0")
  else
    f.pageLabel:SetText(string.format("%d-%d of %d",
      f.offset + 1, math.min(#list, f.offset + MAX_ROWS), #list))
  end
  -- Pagination buttons show a disabled state at the ends (fix
  -- pass 8, design review L6).
  setPageButtonState(f.prevBtn, f.offset > 0)
  setPageButtonState(f.nextBtn, f.offset + MAX_ROWS < #list)

  -- Per-dungeon popover entries rebuilt by this refresh, kept
  -- so an open popover can be restored with fresh content
  -- (fix pass 24, F09b).
  local popoverData = {}
  local openMenu = f.modeMenu:IsShown() and f.modeMenu.dungeonId or nil
  local menuRow
  local readiness = FG.Eligibility and FG.Eligibility.PickupReadiness
    and FG.Eligibility.PickupReadiness(snapshot, FG.Data, FG.Tuning)

  for i = 1, MAX_ROWS do
    local row = f.rows[i]
    local item = list[f.offset + i]
    if item == nil then
      row.dungeonId = nil
      row:Hide()
    else
      row:Show()
      local did = item.id
      local d = item.rec
      local mode = modes[did] or "Off"
      local intent = intents[did] == true
      row.dungeonId, row.dungeonName = did, d.name or did
      row.mode, row.intent = mode, intent
      if openMenu == did then menuRow = row end

      -- One unified tracked set: outcome quests, shared
      -- prerequisites, and dungeon-only prerequisites, deduplicated.
      -- The subtext total and the open count both come from this
      -- set, so "open" can never exceed the total on the same line
      -- (fix pass 7 Wave E). The Missed list covers the same set,
      -- including dungeon_only_prerequisite_ids, which the old list
      -- never showed.
      local missed = {}
      local seen = {}
      local playerFaction = snapshot and snapshot.player and snapshot.player.faction
      local function sameFaction(q)
        return q == nil or playerFaction == nil or q.faction == nil
          or q.faction == "Both" or q.faction == playerFaction
      end
      local total = 0
      -- Player language (fix pass 8, design review M7): the quest
      -- name leads and the row reads as a sentence; the quest id
      -- stays only as a trailing reference, never leading and
      -- never in bracket shorthand like "[Pre 12345]".
      local function track(qid, isPrereq)
        if seen[qid] then return end
        local q = quests[qid]
        if not sameFaction(q) then return end
        seen[qid] = true
        total = total + 1
        if not completed[qid] then
          local qName = (q and q.name) or "Unknown quest"
          local text = qName
          if isPrereq then
            text = string.format("%s (do this one first, quest %d)", qName, qid)
          end
          local group, reason
          if readiness then group, reason = readiness(qid) end
          group = group or (isPrereq and "prereq" or "unconfirmed")
          if group == "ready" and q and q.giver_kind == "npc" and q.giver_x and q.giver_y
              and FG.Data.zones and FG.Data.zones.area_names then
            local zone = FG.Data.zones.area_names[q.giver_zone_id]
            if zone then text = text .. string.format(" (%s %.1f, %.1f)", zone, q.giver_x, q.giver_y) end
          end
          if isPrereq and group == "ready" then group = "prereq" end
          if reason then
            local explanation = reason
            if reason == "below min level" and q ~= nil and q.min_level ~= nil then
              explanation = "requires level " .. tostring(q.min_level)
            end
            text = text .. " (" .. explanation .. ")"
          end
          missed[#missed + 1] = { questId = qid, text = text,
            group = group }
        end
      end
      for _, qid in ipairs(d.quest_ids or {}) do track(qid, false) end
      for _, qid in ipairs(d.shared_prerequisite_ids or {}) do
        track(qid, true)
      end
      for _, qid in ipairs(d.dungeon_only_prerequisite_ids or {}) do
        track(qid, true)
      end

      -- Downstream chains an Off choice locks (plan 4.6: the viewer
      -- must show which later chain quests choosing Off locks the
      -- player out of). Walked from the dungeon-gated missed set
      -- over downstream links; only computed in Off mode, where
      -- the lock is real.
      --
      -- Fix pass 39, R08: the old walk seeded from the whole
      -- missed list, which includes shared prerequisites, and
      -- marked every downstream quest locked. A shared
      -- prerequisite is completable outdoors, so a quest whose
      -- only prereq path runs through one (quest 471 off
      -- outdoor quest 484, a shared prerequisite of Excavation
      -- Site: Wetlands) is not locked by the dungeon at all.
      -- A downstream quest is now only marked locked when
      -- every one of its prereq groups is blocked, where a
      -- group is blocked when every member is dungeon-gated:
      -- in the blocking set (this dungeon's own quest_ids and
      -- its dungeon-only prerequisites) or itself gated by the
      -- dungeon through its own prereq groups, recursively
      -- (quest 99435 off 6402, whose only prereq is Blackrock
      -- Spire quest 4322). A completed member unblocks its
      -- group. The walk still seeds from the whole missed list
      -- so chains passing through tracked shared prerequisites
      -- are reached, but it only propagates through quests it
      -- has marked locked.
      local locked = {}
      if mode == "Off" then
        local downstreamOf = function(qid)
          local pr = FG.Data and FG.Data.prereqs
          if pr and pr.downstream_ids and pr.downstream_ids[qid] then
            return pr.downstream_ids[qid]
          end
          local q = quests[qid]
          if q and q.downstream_ids then return q.downstream_ids end
          local out = {}
          for otherId, other in pairs(quests) do
            for _, group in ipairs(other.prereq_groups or {}) do
              for _, member in ipairs(group) do
                if member == qid then
                  out[#out + 1] = otherId
                  break
                end
              end
            end
          end
          return out
        end
        local prereqGroupsOf = function(qid)
          local q = quests[qid]
          if q and type(q.prereq_groups) == "table" then
            return q.prereq_groups
          end
          local pr = FG.Data and FG.Data.prereqs
          if pr and pr.prereq_groups then
            return pr.prereq_groups[qid]
          end
          return nil
        end
        local blocking = {}
        for _, qid in ipairs(d.quest_ids or {}) do
          blocking[qid] = true
        end
        for _, qid in ipairs(d.dungeon_only_prerequisite_ids or {}) do
          blocking[qid] = true
        end
        local gatedMemo = {}
        local gatedByDungeon
        local function groupBlocked(group, stack)
          if type(group) ~= "table" or #group == 0 then
            return false
          end
          for _, member in ipairs(group) do
            if completed[member] then return false end
            if not blocking[member]
                and not gatedByDungeon(member, stack) then
              return false
            end
          end
          return true
        end
        gatedByDungeon = function(qid, stack)
          if blocking[qid] then return true end
          if gatedMemo[qid] ~= nil then return gatedMemo[qid] end
          if stack[qid] then return false end
          stack[qid] = true
          local groups = prereqGroupsOf(qid)
          local result = false
          if type(groups) == "table" and #groups > 0 then
            result = true
            for _, group in ipairs(groups) do
              if not groupBlocked(group, stack) then
                result = false
                break
              end
            end
          end
          stack[qid] = nil
          gatedMemo[qid] = result
          return result
        end
        local lseen = {}
        for k in pairs(seen) do lseen[k] = true end
        local queue = {}
        for _, entry in ipairs(missed) do
          queue[#queue + 1] = entry.questId
        end
        while #queue > 0 do
          local current = table.remove(queue, 1)
          for _, nxt in ipairs(downstreamOf(current)) do
            local q = quests[nxt]
            if not lseen[nxt] and not completed[nxt] and sameFaction(q)
                and gatedByDungeon(nxt, {}) then
              lseen[nxt] = true
              local viaQ = quests[current]
              locked[#locked + 1] = {
                questId = nxt,
                group = "downstream",
                text = string.format(
                  "%s (locked while this dungeon is Off; it needs %s first, quest %d)",
                  (q and q.name) or "Unknown quest",
                  (viaQ and viaQ.name) or "an earlier quest", current),
              }
              queue[#queue + 1] = nxt
            end
          end
        end
        table.sort(locked, function(a, b) return a.questId < b.questId end)
      end
      popoverData[did] = { missed = missed, locked = locked,
        mode = mode, name = d.name or did }

      -- Opposite-faction rows are labelled with their faction
      -- name (fix pass 10), so a deprioritized dungeon never
      -- reads as a recommendation for this viewer.
      local name = row.dungeonName
      if viewerFaction and item.faction and item.faction ~= "Both"
          and item.faction ~= viewerFaction then
        name = name .. " (" .. item.faction .. ")"
      end
      row.nameText:SetText(name)
      if FG.Theme.Ellipsize then FG.Theme.Ellipsize(row.nameText, 174) end

      local minLevel, recommended = d.min_level or 1, d.recommended_level or 60
      local summary = minLevel == recommended and ("Lv " .. minLevel)
        or string.format("Lv %d-%d", minLevel, recommended)
      if intent then
        local pickups
        for _, proposal in ipairs((FG.Init and FG.Init.dungeonProposals) or {}) do
          if proposal.dungeonId == did then
            pickups = #(proposal.prerequisiteQuestIds or {})
            break
          end
        end
        if pickups and pickups > 0 then
          summary = summary .. " · " .. pickups .. (pickups == 1 and " pickup" or " pickups") .. " before run"
        else
          summary = summary .. " · Run planned"
        end
      elseif total > 0 then
        summary = summary .. string.format(" · %d/%d done", total - #missed, total)
      end
      row.subText:SetText(summary)
      if FG.Theme.Ellipsize then FG.Theme.Ellipsize(row.subText, 182) end

      row.modeBtn.label:SetText(MODE_LABEL[mode] or mode)
      FG.Theme.SetButtonActive(row.modeBtn, mode ~= "Off")
      row.missedBtn.label:SetText(string.format("Quests (%d)", #missed))

      row.missedBtn:SetScript("OnClick", function()
        f.modeMenu:Hide()
        -- Missed toggles its own popover shut (fix pass 18,
        -- F-16): re-clicking the row whose list is already
        -- open closes it instead of resetting and re-showing.
        -- A click for a different dungeon switches the list.
        if f.popover:IsShown() and f.popover._dungeonId == did then
          f.popover:Hide()
          return
        end
        showQuestDetails(f.popover, did, popoverData[did], 0)
      end)
    end
  end

  if menuRow then
    showModeMenu(f, menuRow)
  elseif openMenu then
    f.modeMenu:Hide()
  end

  -- Restore the popover saved at the top of this refresh (fix
  -- pass 24, F09b): same dungeon, same page offset, entries
  -- rebuilt from the fresh snapshot above. When the dungeon is
  -- no longer displayable on the current page there is no fresh
  -- entry set for it and the popover stays hidden.
  if focusId and popoverData[focusId] then
    local details = popoverData[focusId]
    for index, item in ipairs(details.missed) do
      if item.questId == primary then
        table.insert(details.missed, 1, table.remove(details.missed, index))
        break
      end
    end
    showQuestDetails(f.popover, focusId, details, 0)
  elseif savedPop and popoverData[savedPop.dungeonId] then
    showQuestDetails(f.popover, savedPop.dungeonId, popoverData[savedPop.dungeonId], savedPop.offset)
  end
end

if type(FG) == "table" then
  FG.DungeonPanel = DungeonPanel
end

return DungeonPanel
