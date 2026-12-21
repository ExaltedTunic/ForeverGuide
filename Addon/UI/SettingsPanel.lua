-- SettingsPanel: clean modal customization window for ForeverGuide.
-- Houses all HUD toggles, layout scale/opacity/lock controls,
-- automation preferences, and quick maintenance actions so the main
-- Viewer stays slim and focused on your current step.

local _, FG = ...
local SettingsPanel = {}

local function ensureDB()
  if type(ForeverGuideDB) ~= "table" then ForeverGuideDB = {} end
  return ForeverGuideDB
end

local function applyOpacityToPanels()
  local Theme = FG.Theme
  if Theme == nil or Theme.ApplyBackdrop == nil then return end
  -- Each entry repeats the colors its frame's Create applies
  -- (design pass 2: floating frames take the black BorderPanel
  -- edge, inner sections hairlines, header and footer bands no
  -- border), so an opacity change never repaints an old look.
  local C = Theme.Colors
  local edge = C.BorderPanel or C.Border
  local none = C.BorderNone or C.BorderSubtle
  local securePanels = {
    { FG.ActionPrompt and FG.ActionPrompt.frame, C.BgCard, edge },
    { FG.StarterAlert and FG.StarterAlert.frame, C.BgCard, edge },
  }
  local panels = {
    { FG.Viewer and FG.Viewer.frame, C.BgDark, edge },
    { FG.Viewer and FG.Viewer.frame and FG.Viewer.frame.header, C.BgHeader, none },
    { FG.Viewer and FG.Viewer.frame and FG.Viewer.frame.card, C.BgCard, C.BorderSubtle },
    -- Sub-bands and strips that carry the same backdrop
    -- colors (fix pass 42, cluster C).
    { FG.PartyStatus and FG.PartyStatus.frame, C.BgCard, C.BorderSubtle },
    { FG.Viewer and FG.Viewer.frame and FG.Viewer.frame.notice, C.AccentBg, C.BorderSubtle },
    { FG.Viewer and FG.Viewer.frame and FG.Viewer.frame.footer, C.BgHeader, none },
    { FG.Viewer and FG.Viewer.frame and FG.Viewer.frame.partnerLine, C.BgCard, C.BorderSubtle },
    { FG.Viewer and FG.Viewer.frame and FG.Viewer.frame.coldHint, C.BgCard, C.BorderSubtle },
    { FG.Compass and FG.Compass.frame, C.BgDark, edge },
    { FG.DungeonPanel and FG.DungeonPanel.frame, C.BgDark, edge },
    { FG.DungeonPanel and FG.DungeonPanel.frame and FG.DungeonPanel.frame.header, C.BgHeader, none },
    { FG.CleanupDrawer and FG.CleanupDrawer.frame, C.BgDark, edge },
    { FG.TownStopPanel and FG.TownStopPanel.frame, C.BgDark, edge },
    { FG.ShareOfferPrompt and FG.ShareOfferPrompt.frame, C.BgCard, edge },
    { SettingsPanel.frame, C.BgDark, edge },
    -- The SettingsPanel's own header band (fix pass 42,
    -- cluster C).
    { SettingsPanel.frame and SettingsPanel.frame.header, C.BgHeader, none },
  }
  for _, p in ipairs(panels) do
    if p[1] ~= nil then
      Theme.ApplyBackdrop(p[1], p[2], p[3])
    end
  end
  local function paintSecure()
    for _, p in ipairs(securePanels) do
      if p[1] ~= nil then
        Theme.ApplyBackdrop(p[1], p[2], p[3])
      end
    end
  end
  if FG.ApiCompat ~= nil
      and type(FG.ApiCompat.IsInCombatLockdown) == "function"
      and FG.ApiCompat.IsInCombatLockdown()
      and type(FG.ApiCompat.RunOutOfCombat) == "function" then
    FG.ApiCompat.RunOutOfCombat("settings_opacity_secure", paintSecure)
  else
    paintSecure()
  end
  if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
end

function SettingsPanel.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideSettingsPanel", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(396, 668)
  f:SetPoint("CENTER", UIParent, "CENTER", 0, 20)
  f:SetFrameStrata("DIALOG")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("settingsPanel", self)
    end
  end)
  local savedPos = ForeverGuideDB and ForeverGuideDB.frames
    and ForeverGuideDB.frames["settingsPanel"]
  if savedPos ~= nil and savedPos.point ~= nil then
    f:ClearAllPoints()
    f:SetPoint(savedPos.point, UIParent, savedPos.relPoint or savedPos.point,
      savedPos.x or 0, savedPos.y or 0)
  end
  Theme.ApplyBackdrop(f, Theme.Colors.BgDark, Theme.Colors.BorderPanel or Theme.Colors.Border)
  if type(f.SetToplevel) == "function" then f:SetToplevel(true) end
  if type(UISpecialFrames) == "table" then
    UISpecialFrames[#UISpecialFrames + 1] = "ForeverGuideSettingsPanel"
  end

  -- Header band
  local header = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  header:SetHeight(46)
  header:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -1)
  header:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -1)
  Theme.ApplyBackdrop(header, Theme.Colors.BgHeader,
    Theme.Colors.BorderNone or Theme.Colors.BorderSubtle)
  if Theme.CreateRule then
    header.rule = Theme.CreateRule(header, "BOTTOM", 0, Theme.Colors.Border)
  end
  f.header = header

  local title = Theme.CreateDisplayLabel(header, 14, Theme.Colors.TextMain, "LEFT")
  title:SetPoint("TOPLEFT", header, "TOPLEFT", 14, -8)
  title:SetText("ForeverGuide Settings")

  local subtitle = Theme.CreateLabel(header, 11, Theme.Colors.TextMuted, "LEFT")
  subtitle:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -3)
  subtitle:SetText("Customize HUD overlays, layout, and quest automation")

  local closeBtn = Theme.CreateButton(header, 24, 24, "X")
  closeBtn:SetPoint("TOPRIGHT", header, "TOPRIGHT", -10, -11)
  closeBtn:SetScript("OnClick", function() f:Hide() end)
  f.closeBtn = closeBtn

  local SCROLL_VIEW_H = 594
  local scroll = CreateFrame("ScrollFrame", nil, f,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  scroll:SetSize(372, SCROLL_VIEW_H)
  scroll:SetPoint("TOPLEFT", f, "TOPLEFT", 0, -46)
  if type(scroll.EnableMouseWheel) == "function" then
    scroll:EnableMouseWheel(true)
  end
  local body = CreateFrame("Frame", nil, scroll)
  body:SetWidth(372)
  body:SetPoint("TOPLEFT", scroll, "TOPLEFT", 0, 0)
  if type(scroll.SetScrollChild) == "function" then
    scroll:SetScrollChild(body)
  end
  local function onSettingsWheel(_, delta)
    local maxScroll = math.max(0, body:GetHeight() - scroll:GetHeight())
    local cur = 0
    if type(scroll.GetVerticalScroll) == "function" then
      cur = scroll:GetVerticalScroll() or 0
    end
    local nxt = cur - (delta or 0) * 24
    if nxt < 0 then nxt = 0 end
    if nxt > maxScroll then nxt = maxScroll end
    if type(scroll.SetVerticalScroll) == "function" then
      scroll:SetVerticalScroll(nxt)
    end
  end
  scroll:SetScript("OnMouseWheel", onSettingsWheel)
  if type(body.EnableMouseWheel) == "function" then
    body:EnableMouseWheel(true)
    body:SetScript("OnMouseWheel", onSettingsWheel)
  end
  if type(f.EnableMouseWheel) == "function" then
    f:EnableMouseWheel(true)
    f:SetScript("OnMouseWheel", onSettingsWheel)
  end
  f.settingsScroll = scroll
  f.settingsBody = body
  local up = Theme.CreateButton(f, 20, 22, "^")
  local down = Theme.CreateButton(f, 20, 22, "v")
  up:SetPoint("TOPRIGHT", f, "TOPRIGHT", -6, -52)
  down:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -6, 32)
  up:SetScript("OnClick", function() onSettingsWheel(up, 1) end)
  down:SetScript("OnClick", function() onSettingsWheel(down, -1) end)
  f.scrollUp, f.scrollDown = up, down
  f:SetScript("OnSizeChanged", function()
    scroll:SetHeight(math.max(1, f:GetHeight() - 74))
    local overflow = body:GetHeight() > scroll:GetHeight()
    if overflow then
      up:Show()
      down:Show()
    else
      up:Hide()
      down:Hide()
    end
    onSettingsWheel(scroll, 0)
  end)

  local contentW = 344
  local y = -12

  -- Muted inline description under a control: indented to line up
  -- with the checkbox label text, wrapped, and advances the layout.
  -- The box height and the advance are sized from the measured
  -- text (fix pass 33): the old fixed 22px box and 26px advance
  -- were sized for 10pt, so at 11pt (13.2px a line, the metric
  -- TownStopPanel uses) two-line descriptions overflowed their
  -- box into the next control and three-line ones clipped.
  -- minLines sizes a description whose text Refresh replaces
  -- later (duo status, route hints note) for the longest text it
  -- can carry, since its advance is fixed here at Create.
  local DESC_LINE_H = 13.2
  local function createDescription(text, minLines)
    local fs = Theme.CreateLabel(body, 11, Theme.Colors.TextMuted, "LEFT")
    fs:SetPoint("TOPLEFT", body, "TOPLEFT", 14 + 23, y)
    if type(fs.SetWidth) == "function" then fs:SetWidth(contentW - 23) end
    if type(fs.SetWordWrap) == "function" then fs:SetWordWrap(true) end
    fs:SetText(text or "")
    local textW = nil
    if type(fs.GetUnboundedStringWidth) == "function" then
      textW = fs:GetUnboundedStringWidth()
    elseif type(fs.GetStringWidth) == "function" then
      textW = fs:GetStringWidth()
    end
    if type(textW) ~= "number" then textW = #(text or "") * 5.5 end
    local lines = math.ceil(textW / (contentW - 23))
    if lines < (minLines or 1) then lines = minLines or 1 end
    -- Cap raised from 3 to 4 (fix pass 37, intake E): the
    -- partner share description below measures 4 lines at
    -- this module's own metric and clipped its last line.
    -- No other shipped description wraps past 3 lines at
    -- the metric, so the higher cap changes the layout
    -- advance for that one description only.
    if lines > 4 then lines = 4 end
    if lines < 1 then lines = 1 end
    local boxH = math.ceil(lines * DESC_LINE_H)
    if type(fs.SetHeight) == "function" then fs:SetHeight(boxH) end
    y = y - (boxH + 5)
    return fs
  end

  -- Section 1: Display & HUD
  local secDisplay = Theme.CreateSectionHeader(body, contentW, "Display & HUD")
  secDisplay:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.arrowCheck = Theme.CreateCheckbox(body, contentW, "Floating Waypoint Arrow", function(checked)
    local db = ensureDB()
    db.showArrow = checked
    if FG.Arrow and FG.Arrow.RefreshTarget then FG.Arrow.RefreshTarget() end
    if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
  end)
  f.arrowCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.compassCheck = Theme.CreateCheckbox(body, contentW, "Top Compass Strip", function(checked)
    local db = ensureDB()
    db.showCompass = checked
    if FG.Compass and FG.Compass.Refresh then FG.Compass.Refresh() end
    if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
  end)
  f.compassCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.townStopCheck = Theme.CreateCheckbox(body, contentW, "Town Services Card (Repair / Ammo / Inn)", function(checked)
    if FG.TownStopPanel ~= nil then
      if FG.TownStopPanel.SetEnabled ~= nil then
        -- The checkbox writes the persisted enable flag
        -- directly (fix pass 33). The old handler toggled, and
        -- Toggle branched on the card's visibility, so
        -- unchecking outside town silently left the card on.
        FG.TownStopPanel.SetEnabled(checked)
      else
        local isHidden = FG.TownStopPanel.IsManuallyHidden and FG.TownStopPanel.IsManuallyHidden()
        if (checked and isHidden) or (not checked and not isHidden) then
          if FG.TownStopPanel.Toggle then FG.TownStopPanel.Toggle() end
        end
      end
    end
    if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
  end)
  f.townStopCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.promptCheck = Theme.CreateCheckbox(body, contentW, "Floating Action Prompt", function(checked)
    local db = ensureDB()
    db.showActionPrompt = checked
    if FG.ActionPrompt and FG.ActionPrompt.Refresh then FG.ActionPrompt.Refresh() end
  end)
  f.promptCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.minimapCheck = Theme.CreateCheckbox(body, contentW, "Minimap Button", function(checked)
    local db = ensureDB()
    db.showMinimapButton = checked
    if FG.MinimapButton and FG.MinimapButton.SetEnabled then FG.MinimapButton.SetEnabled(checked) end
  end)
  f.minimapCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.starterCheck = Theme.CreateCheckbox(body, contentW, "Bag Quest Starter Alerts", function(checked)
    local db = ensureDB()
    db.showStarterAlerts = checked
    if FG.StarterAlert and FG.StarterAlert.Refresh then FG.StarterAlert.Refresh() end
  end)
  f.starterCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.spawnDotsCheck = Theme.CreateCheckbox(body, contentW, "Map Spawn Dots for Kill Steps", function(checked)
    local db = ensureDB()
    db.showSpawnDots = checked
    if FG.MapPins and FG.MapPins.Update and FG.Init then
      FG.MapPins.Update(FG.Init.committedHorizon, FG.Init.activeRoute)
    end
  end)
  f.spawnDotsCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  -- Scope note (fix pass 37, intake G4): the spawn data
  -- behind these dots is beast spawn data today, so the
  -- toggle states plainly who sees dots and who does not.
  f.spawnDotsDesc = createDescription(
    "Spawn dots come from the shipped beast spawn data, so today they appear for Hunters on beast kill quests. Other classes will not see them until objective spawn data ships.")

  f.partnerPinCheck = Theme.CreateCheckbox(body, contentW, "Duo Partner Map Pin", function(checked)
    local db = ensureDB()
    db.showPartnerPin = checked
    if FG.MapPins and FG.MapPins.Update and FG.Init then
      FG.MapPins.Update(FG.Init.committedHorizon, FG.Init.activeRoute)
    end
  end)
  f.partnerPinCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.tooltipsCheck = Theme.CreateCheckbox(body, contentW, "World Tooltip Quest Tags", function(checked)
    local db = ensureDB()
    db.showWorldTooltips = checked
  end)
  f.tooltipsCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.tooltipsDesc = createDescription(
    "Adds your current step's progress to the tooltips of mobs and items.")

  f.taxiCheck = Theme.CreateCheckbox(body, contentW, "Flight Map Destination Highlight", function(checked)
    local db = ensureDB()
    db.showTaxiHighlight = checked
  end)
  f.taxiCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.dungeonBtn = Theme.CreateButton(body, 168, 24, "Dungeon Panel")
  f.dungeonBtn:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  f.dungeonBtn:SetScript("OnClick", function()
    f:Hide()
    if FG.DungeonPanel and FG.DungeonPanel.Toggle then FG.DungeonPanel.Toggle() end
  end)

  f.cleanupBtn = Theme.CreateButton(body, 168, 24, "Cleanup List")
  f.cleanupBtn:SetPoint("LEFT", f.dungeonBtn, "RIGHT", 6, 0)
  f.cleanupBtn:SetScript("OnClick", function()
    f:Hide()
    if FG.CleanupDrawer and FG.CleanupDrawer.Toggle then FG.CleanupDrawer.Toggle() end
  end)
  y = y - 32

  -- Section 2: Layout & Appearance
  local secLayout = Theme.CreateSectionHeader(body, contentW, "Layout & Appearance")
  secLayout:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 26

  f.scaleStepper = Theme.CreateStepperRow(body, contentW, "UI Scale", 0.80, 1.20, 0.05,
    function(v) return string.format("%d%%", math.floor(v * 100 + 0.5)) end,
    function(v)
      local db = ensureDB()
      db.frameScale = v
      if FG.Init and FG.Init.ApplyFrameSettings then FG.Init.ApplyFrameSettings() end
    end)
  f.scaleStepper:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 26

  f.opacityStepper = Theme.CreateStepperRow(body, contentW, "Window Opacity", 0.80, 1.00, 0.05,
    function(v) return string.format("%d%%", math.floor(v * 100 + 0.5)) end,
    function(v)
      local db = ensureDB()
      db.bgAlpha = v
      applyOpacityToPanels()
    end)
  f.opacityStepper:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 26

  f.upcomingStepper = Theme.CreateStepperRow(body, contentW, "Upcoming Steps Shown", 1, 6, 1,
    function(v) return string.format("%d", math.floor(v + 0.5)) end,
    function(v)
      local db = ensureDB()
      db.upcomingSteps = math.floor(v + 0.5)
      if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
    end)
  f.upcomingStepper:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 26

  f.lockCheck = Theme.CreateCheckbox(body, contentW, "Lock Frame Positions", function(checked)
    local db = ensureDB()
    db.framesLocked = checked
    if FG.Init and FG.Init.ApplyFrameSettings then FG.Init.ApplyFrameSettings() end
  end)
  f.lockCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  -- EllesmereUI matching (design pass 2): the guide reads the
  -- live accent and global font from EllesmereUI when it is
  -- loaded. On by default; labels pick up a font change on reload.
  f.matchEuiCheck = Theme.CreateCheckbox(body, contentW, "Match EllesmereUI Font and Color", function(checked)
    local db = ensureDB()
    db.matchEllesmere = checked
    if FG.Theme and FG.Theme.SyncExternalStyle then FG.Theme.SyncExternalStyle() end
    if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
  end)
  f.matchEuiCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24
  f.matchEuiDesc = createDescription(
    "Uses EllesmereUI's font and accent color when EllesmereUI is loaded. Reload the interface to restyle every panel.", 2)
  y = y - 6

  -- Section 3: Automation & Planning
  local secAuto = Theme.CreateSectionHeader(body, contentW, "Automation & Planning")
  secAuto:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoCheck = Theme.CreateCheckbox(body, contentW, "Auto Accept & Turn-In (Hold Shift to Pause)", function(checked)
    local db = ensureDB()
    local currentlyOn = not db.autoDisabled
    if checked ~= currentlyOn and FG.Init and FG.Init.ToggleAuto then
      FG.Init.ToggleAuto()
    else
      db.autoDisabled = not checked
      if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
    end
  end)
  f.autoCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoDesc = createDescription(
    "Automatically accept and hand in quests when you talk to the quest giver. Hold Shift to pause it.")

  f.plannedOnlyCheck = Theme.CreateCheckbox(body, contentW, "Only Auto-Accept Quests in Current Plan", function(checked)
    local db = ensureDB()
    db.autoAcceptPlannedOnly = checked
    if FG.Init and FG.Init.Recompute then FG.Init.Recompute(true) end
  end)
  f.plannedOnlyCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.plannedOnlyDesc = createDescription(
    "On by default, this limits auto-accept to quests in your current plan, so quests outside the plan are not picked up.")

  f.autoShareCheck = Theme.CreateCheckbox(body, contentW, "Auto-Share Quests With Partner", function(checked)
    local db = ensureDB()
    db.autoShareQuests = checked
  end)
  f.autoShareCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoAcceptShareCheck = Theme.CreateCheckbox(body, contentW, "Auto-Accept Partner's Shared Quests", function(checked)
    local db = ensureDB()
    db.autoAcceptPartnerShares = checked
  end)
  f.autoAcceptShareCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoAcceptShareDesc = createDescription(
    "On-plan quests passing checks are accepted without asking, even partner shares, no NPC dialog open: the game cannot tell a share from an NPC offer. Off-plan, a share asks with a one-click prompt if your synced partner has the quest.")

  f.autoSellCheck = Theme.CreateCheckbox(body, contentW, "Auto-Sell Gray Items", function(checked)
    local db = ensureDB()
    db.autoSellGrayItems = checked
  end)
  f.autoSellCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoRepairCheck = Theme.CreateCheckbox(body, contentW, "Auto-Repair at Merchants", function(checked)
    local db = ensureDB()
    db.autoRepairAtMerchants = checked
  end)
  f.autoRepairCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.guildRepairCheck = Theme.CreateCheckbox(body, contentW, "Use Guild Bank Funds for Repairs", function(checked)
    local db = ensureDB()
    db.autoRepairGuildFunds = checked
  end)
  f.guildRepairCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoFlightCheck = Theme.CreateCheckbox(body, contentW, "Auto-Take Highlighted Flight", function(checked)
    local db = ensureDB()
    db.autoTakeFlight = checked
    -- No refresh call here (fix pass 37, intake H1): the
    -- old handler called a Refresh method on TaxiHighlight
    -- that the module never had, behind a guard that kept
    -- it from ever firing. The flag is read live when the
    -- taxi map opens, so the toggle needs no re-evaluation
    -- call.
  end)
  f.autoFlightCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.autoMarkCheck = Theme.CreateCheckbox(body, contentW, "Mark Hint for Targeted Quest Mobs", function(checked)
    local db = ensureDB()
    db.autoMarkTarget = checked
  end)
  f.autoMarkCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.soundCheck = Theme.CreateCheckbox(body, contentW, "Sound Cues", function(checked)
    local db = ensureDB()
    db.soundCues = checked
  end)
  f.soundCheck:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.soundDesc = createDescription(
    "Short sounds when a step completes, when your partner is missing a pickup, and when a new route is proposed.")

  -- Confirm on clear-all (fix pass 59): the button is
  -- arm/confirm through the Theme helper. restoreClearArm is
  -- shared by the confirm path and the panel's OnHide.
  local function restoreClearArm()
    if Theme.DisarmConfirm then Theme.DisarmConfirm(f.clearPinsBtn) end
    if f.clearDesc ~= nil and f._fgClearDescBase ~= nil then
      f.clearDesc:SetText(f._fgClearDescBase)
    end
  end

  f.clearPinsBtn = Theme.CreateButton(body, 168, 24, "Clear Pins and Skips")
  f.clearPinsBtn:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  f.clearPinsBtn:SetScript("OnClick", function()
    -- The first click arms: the label names what will be
    -- cleared, with counts, and the description below spells
    -- it out. Only a second click inside the 5 second arm
    -- window clears, exactly once; an expired arm re-arms
    -- with fresh counts instead of clearing.
    if Theme.ConfirmClick == nil then return end
    local charDB = type(ForeverGuideCharDB) == "table"
      and ForeverGuideCharDB or {}
    local pinCount = #(charDB.pinnedStops or {})
    local skipCount = 0
    for _, on in pairs(charDB.skippedStops or {}) do
      if on then skipCount = skipCount + 1 end
    end
    local armLabel = string.format("Clear %d %s, %d %s?",
      pinCount, pinCount == 1 and "pin" or "pins",
      skipCount, skipCount == 1 and "skip" or "skips")
    if Theme.ConfirmClick(f.clearPinsBtn, "clearPinsAndSkips",
        armLabel) then
      restoreClearArm()
      if FG.Init and FG.Init.ClearPinsAndSkips then
        FG.Init.ClearPinsAndSkips()
      end
      SettingsPanel.Refresh()
    elseif f.clearDesc ~= nil then
      if f._fgClearDescBase == nil then
        f._fgClearDescBase = f.clearDesc:GetText()
      end
      f.clearDesc:SetText(string.format(
        "Click again within 5 seconds to forget %d pinned and"
          .. " %d skipped quests. This cannot be undone.",
        pinCount, skipCount))
    end
  end)
  y = y - 30

  f.clearDesc = createDescription(
    "Forget every step you pinned or skipped yourself and let the planner decide again.")

  -- Hiding the panel disarms a pending clear (fix pass 59).
  f:SetScript("OnHide", function()
    restoreClearArm()
  end)

  -- Section: Duo Sync (fix pass 32, F05). Pairing engages only
  -- through an explicit click on a current group member's name
  -- below, which calls the same Init.ManualSync entry point as
  -- /fg sync <name>. There is no default or fallback partner.
  local secDuo = Theme.CreateSectionHeader(body, contentW, "Duo Sync")
  secDuo:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  -- Sized for three lines at Create (fix pass 33): Refresh
  -- replaces this text with status strings up to that length.
  f.duoStatus = createDescription("", 3)

  -- Pick list: up to four group members in a two by two grid.
  -- Refresh fills labels and visibility from the live roster.
  local duoBtnY = y
  f.duoMemberBtns = {}
  for i = 1, 4 do
    local btn = Theme.CreateButton(body, 168, 24, "")
    if i % 2 == 1 then
      btn:SetPoint("TOPLEFT", body, "TOPLEFT", 14, duoBtnY - math.floor((i - 1) / 2) * 32)
    else
      btn:SetPoint("LEFT", f.duoMemberBtns[i - 1], "RIGHT", 6, 0)
    end
    btn:SetScript("OnClick", function(self)
      if self._duoName ~= nil and FG.Init and FG.Init.ManualSync then
        FG.Init.ManualSync(self._duoName)
      end
      SettingsPanel.Refresh()
    end)
    btn:Hide()
    f.duoMemberBtns[i] = btn
  end

  f.duoNone = Theme.CreateLabel(body, 11, Theme.Colors.TextMuted, "LEFT")
  f.duoNone:SetPoint("TOPLEFT", body, "TOPLEFT", 14 + 23, duoBtnY)
  if type(f.duoNone.SetWidth) == "function" then f.duoNone:SetWidth(contentW - 23) end
  if type(f.duoNone.SetWordWrap) == "function" then f.duoNone:SetWordWrap(true) end
  f.duoNone:SetText("No group members right now. This list fills in when you join a group.")
  -- The empty-state label's wrapped height, measured the same
  -- way createDescription measures: when nobody is grouped the
  -- Duo block collapses to this height instead of reserving
  -- the full pick grid (fix pass 33, see _duoRelayout below).
  local duoNoneH = 27
  if type(f.duoNone.GetStringWidth) == "function" then
    local nw = f.duoNone:GetStringWidth()
    if type(nw) == "number" and nw > 0 then
      duoNoneH = math.ceil(math.ceil(nw / (contentW - 23)) * DESC_LINE_H)
    end
  end
  f._duoNoneH = duoNoneH
  y = duoBtnY - 64

  f.duoSoloBtn = Theme.CreateButton(body, 168, 24, "Stop syncing for now")
  f.duoSoloBtn:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  f.duoSoloBtn:SetScript("OnClick", function()
    -- The same two calls the /fg solo command runs.
    if FG.Init and FG.Init.partySession
        and FG.PartySync and FG.PartySync.Disconnect then
      FG.PartySync.Disconnect(FG.Init.partySession, true)
    end
    if FG.Init and FG.Init.Recompute then FG.Init.Recompute(true) end
    SettingsPanel.Refresh()
  end)
  f.duoSoloBtn:Hide()
  y = y - 32

  -- Everything below the Duo block is recorded against the
  -- block's static end so Refresh can re-anchor it when the
  -- block collapses or expands (fix pass 33): the static
  -- layout always reserved the full 64px pick grid plus the
  -- 32px solo row, padding the scroll range by about 69px
  -- for a solo player who uses neither.
  local duoBlockEndY = y
  local belowDuo = {}
  local function noteBelowDuo(el, x, atY)
    belowDuo[#belowDuo + 1] = { el = el, x = x, dy = atY - duoBlockEndY }
  end

  -- Section 4: Maintenance
  local secMaint = Theme.CreateSectionHeader(body, contentW, "Maintenance")
  noteBelowDuo(secMaint, 14, y)
  secMaint:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  y = y - 24

  f.resetPosBtn = Theme.CreateButton(body, 168, 24, "Reset Positions")
  noteBelowDuo(f.resetPosBtn, 14, y)
  f.resetPosBtn:SetPoint("TOPLEFT", body, "TOPLEFT", 14, y)
  f.resetPosBtn:SetScript("OnClick", function()
    if FG.Init and FG.Init.ResetFramePositions then FG.Init.ResetFramePositions() end
  end)

  f.resetHintsBtn = Theme.CreateButton(body, 168, 24, "Reset Hints")
  f.resetHintsBtn:SetPoint("LEFT", f.resetPosBtn, "RIGHT", 6, 0)
  f.resetHintsBtn:SetScript("OnClick", function()
    if type(ForeverGuideCharDB) == "table" then
      ForeverGuideCharDB.flightHintDismissed = nil
      ForeverGuideCharDB.dismissedPetSuggestions = {}
      ForeverGuideCharDB.townStopDismissal = nil
    end
    if FG.Init and FG.Init.Recompute then FG.Init.Recompute(true) end
    if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
    if FG.TownStopPanel and FG.TownStopPanel.Refresh then FG.TownStopPanel.Refresh(true) end
  end)
  y = y - 30

  local maintDescY = y
  f.maintDesc = createDescription(
    "Reset Hints brings back the tips and suggestions you dismissed on this character.")
  noteBelowDuo(f.maintDesc, 14 + 23, maintDescY)

  -- Route hints status (fix pass 32, F04): Reset Hints does not
  -- touch route hints, so the Maintenance section states plainly
  -- whether any are loaded. Refresh sets the exact text.
  local hintsNoteY = y
  f.hintsNote = createDescription("Route hints: none loaded.", 2)
  noteBelowDuo(f.hintsNote, 14 + 23, hintsNoteY)

  local slashNoteY = y
  f.slashNote = createDescription(
    "Chat commands: type /fg help in chat to see every command, including /fg sync <name> and /fg solo.")
  noteBelowDuo(f.slashNote, 14 + 23, slashNoteY)

  -- Re-anchor everything below the Duo block for a block that
  -- actually occupies gridH plus the solo row when shown, and
  -- size the scroll body to match (fix pass 33). With the full
  -- grid and the solo row shown this reproduces the static
  -- layout exactly; solo it reclaims the unused reservation.
  local tailDy = y - duoBlockEndY
  f._duoRelayout = function(gridH, soloShown)
    local blockEnd = duoBtnY - gridH - (soloShown and 32 or 0)
    if type(f.duoSoloBtn.ClearAllPoints) == "function" then
      f.duoSoloBtn:ClearAllPoints()
      f.duoSoloBtn:SetPoint("TOPLEFT", body, "TOPLEFT", 14, duoBtnY - gridH)
    end
    for _, item in ipairs(belowDuo) do
      if type(item.el.ClearAllPoints) == "function" then
        item.el:ClearAllPoints()
        item.el:SetPoint("TOPLEFT", body, "TOPLEFT", item.x,
          blockEnd + item.dy)
      end
    end
    body:SetHeight(-(blockEnd + tailDy) + 8)
  end
  -- Initial layout is the solo state: no members, no solo row.
  f._duoRelayout(duoNoneH, false)

  -- Helpful footer note
  local footerNote = Theme.CreateLabel(f, 11, Theme.Colors.TextMuted, "LEFT")
  footerNote:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 14, 12)
  footerNote:SetText("Click an upcoming step to pin it. Right-click to skip.")

  if Theme.AttachTooltip then
    Theme.AttachTooltip(f.closeBtn, "Close", "Close ForeverGuide Settings (or press Escape).")
    Theme.AttachTooltip(f.arrowCheck, "Floating Waypoint Arrow",
      "Show the directional floating arrow for ground/flight legs. Automatically hides on Hearthstone steps.")
    Theme.AttachTooltip(f.compassCheck, "Top Compass Strip",
      "Show the compact destination strip at the top of the screen.")
    Theme.AttachTooltip(f.townStopCheck, "Town Services Card",
      "Show repair, ammo, trainer, and inn reminders when entering a friendly town.")
    Theme.AttachTooltip(f.promptCheck, "Floating Action Prompt",
      "Show the floating button that runs the current step's action.")
    Theme.AttachTooltip(f.minimapCheck, "Minimap Button",
      "Show the ForeverGuide button on the minimap.")
    Theme.AttachTooltip(f.upcomingStepper, "Upcoming Steps Shown",
      "How many upcoming steps the Viewer lists below the current step.")
    Theme.AttachTooltip(f.tooltipsCheck, "World Tooltip Quest Tags",
      "Append active ForeverGuide step objectives to NPC and item tooltips.")
    Theme.AttachTooltip(f.taxiCheck, "Flight Map Destination Highlight",
      "Highlight your route's target flight node when opening a Flight Master.")
    Theme.AttachTooltip(f.dungeonBtn, "Dungeons",
      "Choose per dungeon: Off, Quests Only (collect its quests only), or Run Dungeon (route through it).")
    Theme.AttachTooltip(f.cleanupBtn, "Cleanup List",
      "Quests the guide suggests abandoning: low XP and they unlock nothing further. Nothing is abandoned unless you click Abandon yourself.")
    Theme.AttachTooltip(f.lockCheck, "Lock Frame Positions",
      "Prevent accidentally dragging the Viewer, Arrow, Compass, or popups during gameplay.")
    Theme.AttachTooltip(f.clearPinsBtn, "Clear Pins & Skips",
      "Remove all manually pinned and skipped quests so the planner routes freely again.")
    Theme.AttachTooltip(f.autoShareCheck, "Auto-Share Quests With Partner",
      "Share quests you pick up with your duo partner automatically, when the game allows sharing them, your duo session is synced, and your group has exactly two members.")
    Theme.AttachTooltip(f.autoAcceptShareCheck, "Auto-Accept Partner's Shared Quests",
      "A quest shared with you that is outside your plan asks with a one-click prompt if your synced partner already has the quest. On-plan quests are accepted without a prompt when they pass the automation checks.")
    Theme.AttachTooltip(f.autoSellCheck, "Auto-Sell Gray Items",
      "Sell gray items in your bags automatically when you talk to a merchant.")
    Theme.AttachTooltip(f.autoRepairCheck, "Auto-Repair at Merchants",
      "Repair your gear automatically when you talk to a merchant who can repair.")
    Theme.AttachTooltip(f.guildRepairCheck, "Use Guild Bank Funds for Repairs",
      "Use guild bank funds for automatic repairs when your guild allows it.")
    Theme.AttachTooltip(f.autoFlightCheck, "Auto-Take Highlighted Flight",
      "Take the highlighted flight automatically when you talk to a flight master.")
    Theme.AttachTooltip(f.autoMarkCheck, "Mark Hint for Targeted Quest Mobs",
      "Print a chat reminder when a targeted quest mob carries no marker. The guide cannot set raid markers on this client, so marking itself is manual.")
    Theme.AttachTooltip(f.soundCheck, "Sound Cues",
      "Play short sounds for step completion, a partner pickup warning, and a new route proposal.")
    Theme.AttachTooltip(f.resetPosBtn, "Reset Positions",
      "Restore all ForeverGuide windows back to their default screen positions.")
    Theme.AttachTooltip(f.resetHintsBtn, "Reset Hints",
      "Restore dismissed cold-start tips, pet suggestions, and town-stop dismissals for this character. It does not change route hints.")
  end

  f:Hide()
  SettingsPanel.frame = f
  return f
end

function SettingsPanel.Layout()
  local f = SettingsPanel.frame
  if not f or not UIParent or not UIParent.GetHeight then return end
  local parentHeight = UIParent:GetHeight()
  if not parentHeight or parentHeight <= 0 then return end
  local scale = (ForeverGuideDB and ForeverGuideDB.frameScale) or 1
  local height = math.min(668, (parentHeight - 16) / math.max(0.8, math.min(1.2, scale)))
  f:SetHeight(math.max(120, height))
  f.settingsScroll:SetHeight(math.max(1, f:GetHeight() - 74))
  local overflow = f.settingsBody:GetHeight() > f.settingsScroll:GetHeight()
  if overflow then
    f.scrollUp:Show()
    f.scrollDown:Show()
  else
    f.scrollUp:Hide()
    f.scrollDown:Hide()
  end
end

function SettingsPanel.Refresh()
  local f = SettingsPanel.frame
  if f == nil then return end
  local db = type(ForeverGuideDB) == "table" and ForeverGuideDB or {}

  f.arrowCheck:SetChecked(db.showArrow ~= false)
  f.compassCheck:SetChecked(db.showCompass ~= false)
  local townOn = true
  if FG.TownStopPanel ~= nil and FG.TownStopPanel.IsManuallyHidden ~= nil then
    townOn = not FG.TownStopPanel.IsManuallyHidden()
  end
  f.townStopCheck:SetChecked(townOn)
  f.tooltipsCheck:SetChecked(db.showWorldTooltips ~= false)
  f.taxiCheck:SetChecked(db.showTaxiHighlight ~= false)
  f.promptCheck:SetChecked(db.showActionPrompt ~= false)
  f.minimapCheck:SetChecked(db.showMinimapButton ~= false)
  f.starterCheck:SetChecked(db.showStarterAlerts ~= false)
  f.spawnDotsCheck:SetChecked(db.showSpawnDots ~= false)
  f.partnerPinCheck:SetChecked(db.showPartnerPin ~= false)
  f.scaleStepper:SetValue(type(db.frameScale) == "number" and db.frameScale or 1.0)
  f.opacityStepper:SetValue(type(db.bgAlpha) == "number" and db.bgAlpha or 0.90)
  f.upcomingStepper:SetValue(type(db.upcomingSteps) == "number" and db.upcomingSteps or 4)
  f.lockCheck:SetChecked(db.framesLocked == true)
  if f.matchEuiCheck ~= nil then
    f.matchEuiCheck:SetChecked(db.matchEllesmere ~= false)
  end
  if f.matchEuiDesc ~= nil then
    local loaded = FG.Theme and FG.Theme.EllesmereLoaded
      and FG.Theme.EllesmereLoaded()
    f.matchEuiDesc:SetText(loaded
      and "Uses EllesmereUI's font and accent color when EllesmereUI is loaded. Reload the interface to restyle every panel."
      or "EllesmereUI is not loaded, so the guide uses its own matching defaults.")
  end
  f.autoCheck:SetChecked(not db.autoDisabled)
  f.plannedOnlyCheck:SetChecked(db.autoAcceptPlannedOnly ~= false)
  f.autoShareCheck:SetChecked(db.autoShareQuests == true)
  f.autoAcceptShareCheck:SetChecked(db.autoAcceptPartnerShares == true)
  f.autoSellCheck:SetChecked(db.autoSellGrayItems == true)
  f.autoRepairCheck:SetChecked(db.autoRepairAtMerchants == true)
  f.guildRepairCheck:SetChecked(db.autoRepairGuildFunds == true)
  f.autoFlightCheck:SetChecked(db.autoTakeFlight == true)
  f.autoMarkCheck:SetChecked(db.autoMarkTarget == true)
  f.soundCheck:SetChecked(db.soundCues == true)

  -- Route hints note (fix pass 32, F04). FG.Data may be absent
  -- in headless harnesses; that reads as no hints loaded.
  if f.hintsNote ~= nil then
    local hintsData = FG.Data and FG.Data.hints
    if hintsData == nil then
      f.hintsNote:SetText("Route hints: none loaded.")
    else
      local n = 0
      if type(hintsData.hints) == "table" then
        for _ in pairs(hintsData.hints) do n = n + 1 end
      end
      if n == 0 then
        f.hintsNote:SetText("Route hints: this build ships with no route hints loaded, so hints are not holding out any steps.")
      else
        f.hintsNote:SetText(string.format("Route hints: %d loaded.", n))
      end
    end
  end

  -- Duo Sync section (fix pass 32, F05). Every collaborator is
  -- guarded: headless harnesses load this panel with partial
  -- stubs, and Refresh must not error on a missing one.
  local session = FG.Init and FG.Init.partySession or nil
  if f.duoStatus ~= nil then
    local partnerName = "your partner"
    if session ~= nil then
      partnerName = session.partnerName
        or session.configuredPartnerName or "your partner"
    end
    local st = session and session.status or nil
    local text
    if session == nil then
      text = "Not synced. Group with your partner, then pick their name below to plan together."
    elseif st == "synced" then
      text = "Synced with " .. partnerName .. "."
    elseif st == "connecting" then
      text = "Connecting to " .. partnerName .. "..."
    elseif st == "stale" then
      text = "No reply from " .. partnerName .. " for 60 seconds. Still trying to reach them."
    elseif st == "stale_fallback" then
      text = partnerName .. " timed out. You are planning solo now."
    elseif st == "protocol_mismatch" or st == "version_mismatch" then
      text = session.statusMessage or ""
    elseif st == "solo" and session.offerPartnerName ~= nil then
      text = session.offerPartnerName .. " is in your group. Pick their name below to plan together."
    elseif st == "solo" and session.configuredPartnerName ~= nil then
      text = "Partner: " .. session.configuredPartnerName .. ". Sync restarts on its own when you group together."
    elseif st == "solo" then
      text = "Not synced. Group with your partner, then pick their name below to plan together."
    else
      text = session.statusMessage
        or "Not synced. Group with your partner, then pick their name below to plan together."
    end
    f.duoStatus:SetText(text)
  end

  local members = {}
  if FG.ApiCompat and FG.ApiCompat.GetPartyMemberInfo then
    members = FG.ApiCompat.GetPartyMemberInfo() or {}
  end
  if f.duoMemberBtns ~= nil then
    for i = 1, 4 do
      local btn = f.duoMemberBtns[i]
      local member = members[i]
      if btn ~= nil then
        if member ~= nil and member.name ~= nil then
          local name = member.name
          if FG.PartySync and FG.PartySync.StripRealm then
            name = FG.PartySync.StripRealm(name) or name
          end
          btn._duoName = name
          if btn.label ~= nil then btn.label:SetText(name) end
          btn:Show()
        else
          btn._duoName = nil
          btn:Hide()
        end
      end
    end
  end
  if f.duoNone ~= nil then
    if #members == 0 then f.duoNone:Show() else f.duoNone:Hide() end
  end
  local showSolo = false
  if f.duoSoloBtn ~= nil then
    showSolo = session ~= nil
      and session.configuredPartnerName ~= nil
      and session.status ~= "solo"
    if showSolo then f.duoSoloBtn:Show() else f.duoSoloBtn:Hide() end
  end
  -- Collapse or expand the Duo block to what this state uses
  -- (fix pass 33): the pick grid rows actually shown, or the
  -- empty-state label's height when nobody is grouped, plus
  -- the solo row only while it is visible.
  if f._duoRelayout ~= nil then
    local gridH = f._duoNoneH or 27
    if #members > 0 then
      gridH = math.ceil(math.min(#members, 4) / 2) * 32
    end
    f._duoRelayout(gridH, showSolo)
  end
end

function SettingsPanel.Toggle()
  if SettingsPanel.frame == nil then SettingsPanel.Create() end
  if SettingsPanel.frame:IsShown() then
    SettingsPanel.frame:Hide()
  else
    if FG.DungeonPanel and FG.DungeonPanel.frame and FG.DungeonPanel.frame:IsShown() then
      FG.DungeonPanel.frame:Hide()
    end
    if FG.CleanupDrawer and FG.CleanupDrawer.frame and FG.CleanupDrawer.frame:IsShown() then
      FG.CleanupDrawer.frame:Hide()
    end
    -- Refresh before Layout (fix pass 33): Refresh collapses
    -- or expands the Duo block and resizes the scroll body, and
    -- Layout's overflow decision reads that body height.
    SettingsPanel.Refresh()
    SettingsPanel.Layout()
    SettingsPanel.frame:Show()
    if type(SettingsPanel.frame.Raise) == "function" then SettingsPanel.frame:Raise() end
  end
end

if type(FG) == "table" then
  FG.SettingsPanel = SettingsPanel
end

return SettingsPanel
