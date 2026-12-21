-- TownStopPanel: the town-stop services card (fix pass 17).
-- A standalone Viewer-family panel that renders the pure model
-- from Core/TownStop.lua: repair, ammo, training, pet, inn, and
-- stable lines, each naming its nearest shipped provider. The
-- panel is display-only: it reads through ApiCompat, builds the
-- model, and draws it. It never alters the committed plan,
-- fires a proposal, or touches PartySync.
--
-- Dismissal: the X button records the current true-set and zone
-- in ForeverGuideCharDB.townStopDismissal. The card stays hidden
-- while the model matches that record exactly and re-arms on
-- its own when the true-set changes or the zone changes (the
-- record is cleared on the first non-matching model).
--
-- Refresh rides Init.publishDerived (forced) and the position
-- poll (throttled here to about once a second), because the
-- card's facts (durability, ammo count, pet happiness) are not
-- part of the State snapshot and must not move plan hashes.

local _, FG = ...
local TownStopPanel = {}

local MAX_LINES = 6
local ROW_HEIGHT = 34
local REFRESH_SECONDS = 1

local frame = nil
local currentModel = nil
local lastRefreshAt = nil
-- Manual hide (fix pass 18, F-15), persisted (fix pass 33):
-- the enable state lives in ForeverGuideDB.showTownStop and is
-- on unless explicitly false, the settings pattern the other
-- HUD toggles use. It used to be a file-local flag that Toggle
-- flipped by branching on the frame's visibility, which made
-- the Settings checkbox a no-op outside town (the card is
-- hidden there, so unchecking took the show branch and the box
-- silently stayed on) and lost the choice on every /reload.
-- Hiding through the toggle is still not a dismissal: the
-- current needs stay undismissed, only the card is put away.
local function townStopEnabled()
  if type(ForeverGuideDB) ~= "table" then return true end
  return ForeverGuideDB.showTownStop ~= false
end

function TownStopPanel.IsManuallyHidden()
  return not townStopEnabled()
end

-- The Settings checkbox writes through here: the persisted
-- flag changes first, then the card follows it.
function TownStopPanel.SetEnabled(enabled)
  if type(ForeverGuideDB) ~= "table" then ForeverGuideDB = {} end
  ForeverGuideDB.showTownStop = enabled == true
  if enabled then
    TownStopPanel.Refresh(true)
  elseif frame ~= nil then
    frame:Hide()
  end
end

local function storedDismissal()
  if type(ForeverGuideCharDB) ~= "table" then return nil end
  local record = ForeverGuideCharDB.townStopDismissal
  if type(record) ~= "table" then return nil end
  return record
end

function TownStopPanel.Create()
  if frame ~= nil then return frame end
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideTownStop", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(330, 120)
  f:SetPoint("CENTER", UIParent, "CENTER", 230, 120)
  f:SetFrameStrata("DIALOG")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("townStop", self)
    end
  end)
  local savedPos = ForeverGuideDB and ForeverGuideDB.frames
    and ForeverGuideDB.frames["townStop"]
  if savedPos ~= nil and savedPos.point ~= nil then
    f:ClearAllPoints()
    f:SetPoint(savedPos.point, UIParent, savedPos.relPoint
      or savedPos.point, savedPos.x or 0, savedPos.y or 0)
  end
  Theme.ApplyBackdrop(f, Theme.Colors.BgDark, Theme.Colors.BorderPanel or Theme.Colors.Border)
  -- ESC closes the panel, like every other game panel (fix
  -- pass 18, F-15; the fp8 registration its sibling panels
  -- got, missed when this panel shipped in fix pass 17).
  if type(UISpecialFrames) == "table" then
    UISpecialFrames[#UISpecialFrames + 1] = "ForeverGuideTownStop"
  end

  local title = Theme.CreateLabel(f, 12, Theme.Colors.TextMain, "LEFT")
  title:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -8)
  title:SetText("Town Services")
  f.title = title
  -- The title tooltip lives on a mouse-enabled overlay
  -- covering the title (fix pass 19, item 8), never on the
  -- FontString itself: FontStrings are Regions with no
  -- SetScript in the real client, so attaching there was a
  -- silent no-op in game. Same overlay shape as PartyStatus's
  -- full-text tooltips. The title band carries no clickable
  -- control (the close button sits at the panel's top right,
  -- clear of the title text at the top left), so the overlay
  -- swallows no clicks meant for anything else.
  local titleOverlay = CreateFrame("Frame", nil, f)
  if type(titleOverlay.SetAllPoints) == "function" then
    titleOverlay:SetAllPoints(title)
  end
  if type(titleOverlay.EnableMouse) == "function" then
    titleOverlay:EnableMouse(true)
  end
  f.titleOverlay = titleOverlay
  Theme.AttachTooltip(titleOverlay, "Town Services",
    "Repair, ammo, training, pet, inn, and stable needs, "
      .. "checked against the services near you.")

  local closeBtn = Theme.CreateButton(f, 24, 24, "X")
  closeBtn:SetPoint("TOPRIGHT", f, "TOPRIGHT", -4, -4)
  Theme.AttachTooltip(closeBtn, "Dismiss",
    "Hide this card until these needs change or you change zone.")
  closeBtn:SetScript("OnClick", function()
    TownStopPanel.Dismiss()
  end)

  f.rows = {}
  for i = 1, MAX_LINES do
    local label = Theme.CreateLabel(f, 11, Theme.Colors.TextMain, "LEFT")
    label:SetPoint("TOPLEFT", f, "TOPLEFT", 10,
      -30 - (i - 1) * ROW_HEIGHT)
    label:SetWidth(310)
    if type(label.SetWordWrap) == "function" then
      label:SetWordWrap(true)
    end
    label:Hide()
    f.rows[i] = label
  end

  f:Hide()
  frame = f
  TownStopPanel.frame = f
  return f
end

-- Gather the card's facts through ApiCompat and rebuild the
-- model. Any unreadable fact arrives as nil and silences only
-- its own line inside the model builder.
local function gatherModel()
  local Init = FG.Init
  local ApiCompat = FG.ApiCompat
  if Init == nil or ApiCompat == nil or FG.TownStop == nil then
    return nil
  end
  local snapshot = Init.lastSnapshot
  if type(snapshot) ~= "table" then return nil end
  -- Proximity runs on the live polled position when there is
  -- one: the snapshot's position is only as fresh as the last
  -- recompute, and walking across a town is exactly the card's
  -- case. A live position is a real read, so it also replaces a
  -- defaulted snapshot position (and clears that default flag).
  local live = Init.lastPlayerPos
  if type(live) == "table" and type(live.x) == "number"
      and type(live.y) == "number"
      and type(live.zoneId) == "number"
      and type(snapshot.player) == "table" then
    local player = {}
    for k, v in pairs(snapshot.player) do player[k] = v end
    player.x, player.y, player.zoneId = live.x, live.y, live.zoneId
    local defaults = {}
    if type(snapshot.defaultsApplied) == "table" then
      for _, key in ipairs(snapshot.defaultsApplied) do
        if key ~= "position" then defaults[#defaults + 1] = key end
      end
    end
    local copy = {}
    for k, v in pairs(snapshot) do copy[k] = v end
    copy.player = player
    copy.defaultsApplied = defaults
    snapshot = copy
  end
  local service = {}
  if type(ApiCompat.GetDurabilityState) == "function" then
    service.durability = ApiCompat.GetDurabilityState()
  end
  if type(ApiCompat.GetAmmoState) == "function" then
    service.ammo = ApiCompat.GetAmmoState()
  end
  if type(ApiCompat.GetPetHappiness) == "function" then
    service.petHappiness = ApiCompat.GetPetHappiness()
  end
  if type(ApiCompat.GetBindLocationName) == "function" then
    service.bindLocationName = ApiCompat.GetBindLocationName()
  end
  if type(ApiCompat.GetLearnableSpellCount) == "function"
      and type(snapshot.player) == "table" then
    local count, complete =
      ApiCompat.GetLearnableSpellCount(snapshot.player.level)
    if complete then service.learnableCount = count end
  end
  return FG.TownStop.BuildModel(snapshot, service, FG.Data, FG.Tuning,
    Init.committedHorizon)
end

function TownStopPanel.Refresh(force)
  if frame == nil then return end
  -- A manual hide from the toggle wins over the refresh
  -- cycle (fix pass 18, F-15): the card stays away until the
  -- toggle brings it back, without the dismissal record the
  -- X button writes.
  if not townStopEnabled() then
    frame:Hide()
    return
  end
  local ApiCompat = FG.ApiCompat
  if not force and ApiCompat ~= nil
      and type(ApiCompat.GetTimeSeconds) == "function" then
    local now = ApiCompat.GetTimeSeconds()
    if type(now) == "number" and lastRefreshAt ~= nil
        and now - lastRefreshAt < REFRESH_SECONDS then
      return
    end
    if type(now) == "number" then lastRefreshAt = now end
  end
  local model = gatherModel()
  currentModel = model
  if model == nil then
    frame:Hide()
    return
  end
  if FG.TownStop.IsDismissed(model, storedDismissal()) then
    frame:Hide()
    return
  end
  -- A stored dismissal that no longer matches has re-armed:
  -- clear it so the record never outlives its true-set.
  if type(ForeverGuideCharDB) == "table"
      and ForeverGuideCharDB.townStopDismissal ~= nil then
    ForeverGuideCharDB.townStopDismissal = nil
  end
  -- Row heights from the measured text (fix pass 18, F-11):
  -- the fixed ROW_HEIGHT pitch assumed at most 2 lines per
  -- row, but the pet line reaches 3 lines at worst case
  -- (longest shipped diet plus the stable-master suffix,
  -- about 148 chars at the 310px label width), overdrawing
  -- the next row and, on the last row, the frame's bottom
  -- border. Each row now takes a slot of its measured height
  -- (capped at a 3-line budget) plus padding, with the old
  -- 34px pitch as the floor, and the frame height is the
  -- sum of the slots actually used.
  local y = -30
  local slotsTotal = 0
  for i = 1, MAX_LINES do
    local label = frame.rows[i]
    local line = model.lines[i]
    if line ~= nil then
      label:SetText(line.text)
      label:ClearAllPoints()
      label:SetPoint("TOPLEFT", frame, "TOPLEFT", 10, y)
      label:SetWidth(310)
      label:Show()
      local textH = 0
      if type(label.GetHeight) == "function" then
        textH = label:GetHeight() or 0
      end
      if type(textH) ~= "number" or textH <= 0 then textH = 13.2 end
      if textH > 3 * 13.2 then textH = 3 * 13.2 end
      local slot = textH + 7
      if slot < ROW_HEIGHT then slot = ROW_HEIGHT end
      y = y - slot
      slotsTotal = slotsTotal + slot
    else
      label:SetText("")
      label:Hide()
    end
  end
  frame:SetHeight(30 + slotsTotal + 8)
  frame:Show()
end

-- Toggle (fix pass 18, F-15; fix pass 33): flips the
-- persisted enable flag, never the frame's visibility. The
-- old branch on frame:IsShown() meant a toggle issued while
-- the card was hidden for any other reason (outside town, no
-- needs) always landed on "show", so the feature could not
-- be turned off from Settings away from a town.
function TownStopPanel.Toggle()
  if frame == nil then TownStopPanel.Create() end
  TownStopPanel.SetEnabled(not townStopEnabled())
end

function TownStopPanel.Dismiss()
  if currentModel ~= nil and FG.TownStop ~= nil
      and type(ForeverGuideCharDB) == "table" then
    ForeverGuideCharDB.townStopDismissal =
      FG.TownStop.DismissalRecord(currentModel)
  end
  if frame ~= nil then frame:Hide() end
end

if type(FG) == "table" then
  FG.TownStopPanel = TownStopPanel
end

return TownStopPanel
