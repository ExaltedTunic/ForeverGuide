-- ActionPrompt: floating action prompt for the current step.
-- Display and interaction only: it mirrors the Viewer's own
-- arming conditions and presents the current step's action as a
-- prominent standalone button.
--
-- Click path (fix pass 28, deep review 4 investigation 10b):
-- the prompt frame is itself a SecureActionButtonTemplate
-- button carrying its OWN secure attributes, mirrored from the
-- same Viewer.ResolveActions result the card buttons are armed
-- from: type "item" with the resolved item string for hearth
-- and Use steps, type "macro" with the resolved macrotext for
-- target steps, type "spell" with the resolved spell id for
-- portal and teleport legs (Gemini pass C). Disarm clears
-- type, item, macrotext, spell, and the fg-action guard
-- attribute, then hides. The combat state
-- driver is installed at Create (Viewer.InstallCombatGuard);
-- Refresh keeps fg-action equal to the armed kind, so the
-- driver nils the prompt's type in combat for item arms and
-- restores the current arm afterwards; a macro arm keeps its
-- type under lockdown and stays dispatchable with its frozen
-- macrotext (fix pass 66), exactly as on the card buttons.
-- History: fix pass 21 used a plain button whose OnClick called
-- the secure button's Click method from insecure code, which
-- carries no hardware-event trust and silently never ran. Fix
-- pass 22 armed the prompt as a click proxy (type "click",
-- its click target attribute pointing at the card button);
-- that chain has the only live failure on record and was
-- removed here in favour of the mirrored arm. There is
-- deliberately no OnClick handler and no programmatic click
-- in this module.
--
-- Because the prompt is a protected frame, every attribute
-- write, show/hide, re-anchor, and resize runs inside
-- ApiCompat.RunOutOfCombat, the same arming discipline the
-- Viewer applies to its own secure buttons; during combat the
-- last armed state stands until the regen flush.

local _, FG = ...
local ActionPrompt = {}

ActionPrompt.TOOLTIP_BODY = "Runs the current step's action: the same button as on the step card. Drag with the right mouse button to move this prompt."

-- Shipped area name for a zone, or nil when the table has none,
-- mirroring the Viewer's areaName helper.
local function areaName(zoneId)
  local names = FG.Data and FG.Data.zones and FG.Data.zones.area_names
  if names ~= nil and zoneId ~= nil then return names[zoneId] end
  return nil
end

local function inCombat()
  return FG.ApiCompat ~= nil
    and FG.ApiCompat.IsInCombatLockdown ~= nil
    and FG.ApiCompat.IsInCombatLockdown()
end

-- Run fn under the out-of-combat arming discipline when the
-- ApiCompat surface is present; fall back to running it inline
-- (load order guarantees ApiCompat in game; the fallback keeps
-- partial harnesses honest rather than stuck).
local function armOutOfCombat(fn)
  if FG.ApiCompat ~= nil and FG.ApiCompat.RunOutOfCombat ~= nil then
    FG.ApiCompat.RunOutOfCombat("action_prompt", fn)
  else
    fn()
  end
end

-- Clear every executable payload on the prompt frame and
-- hide it (corrective pass 6 follow-up, DR-R5-10): the
-- prompt's disarmed state, written by Disarm, by the
-- disabled-setting branch, by the no-arm branch of
-- Refresh, and by the publication failure path below, so
-- the state has one definition.
local function disarmWrites(f)
  f:SetAttribute("fg-action", nil)
  f:SetAttribute("type", nil)
  f:SetAttribute("item", nil)
  f:SetAttribute("macrotext", nil)
  f:SetAttribute("spell", nil)
  f:Hide()
end

-- The publication attempt this Refresh belongs to, read
-- at Refresh time (corrective pass 6 follow-up): the
-- write may execute much later, at combat-queue drain,
-- and it reports against the attempt that queued it,
-- never against a later cycle's.
local function openAttemptId()
  if FG.Publication ~= nil
      and type(FG.Publication.OpenAttemptId) == "function" then
    return FG.Publication.OpenAttemptId()
  end
  return nil
end

-- Run one prompt publication write under the arming
-- discipline, with its outcome reported at the point of
-- execution (corrective pass 6 follow-up, DR-R5-10,
-- Gaps 2 and 3). ApiCompat.RunOutOfCombat executes its
-- callback under its own pcall and records errors instead
-- of propagating them, so no caller's pcall can see a
-- fault inside the write, synchronously or at drain. The
-- write therefore runs under its own pcall INSIDE the
-- deferred unit: the outcome exists at the exact point
-- the write executes, after every outer wrapper has
-- returned, and is reported to the publication
-- coordinator, which resolves the pair (a failure disarms
-- both surfaces and never stamps; see
-- Core/Publication.lua). A failed write also disarms the
-- prompt itself here, immediately, before the report: the
-- surface that faulted does not wait on the coordinator
-- to stop being executable. A write whose pair already
-- failed before it ran (the card side faulted at drain
-- first) disarms instead of arming.
local function publishWrite(body, attemptId)
  armOutOfCombat(function()
    if FG.Publication ~= nil
        and type(FG.Publication.PairStandingFailed)
          == "function"
        and FG.Publication.PairStandingFailed()
        and not (type(FG.Publication.AttemptExecuting)
            == "function"
          and FG.Publication.AttemptExecuting(attemptId))
        then
      -- A write that does not belong to the currently
      -- EXECUTING transaction must not arm while the
      -- last pair stands failed (corrective pass 6,
      -- final correction; the queued binding is the
      -- prompt recovery guard, E3W (d)). Two bindings
      -- reach here: no attempt at all (a prompt-only
      -- republication: the SettingsPanel visibility
      -- toggle calls Refresh directly, and the failed
      -- pair's attempt is settled, so Refresh read no
      -- open attempt to bind), and a QUEUED recovery
      -- attempt's id (an independent Refresh during the
      -- combat that queued the recovery), which is open
      -- but not executing and so holds no execution
      -- authority. Without this guard either write arms
      -- the prompt alone beside a card the failure
      -- disarmed: an independent rearm of a step whose
      -- publication failed. The card's writer refuses
      -- on the same distinction through PairFailed.
      -- Disarm instead; the prompt arms again only as
      -- a member of the executing recovery transaction.
      -- Disarm writes themselves (the disabled-setting
      -- branch) land on the same state, so hiding stays
      -- free.
      pcall(disarmWrites, ActionPrompt.frame)
      return
    end
    if attemptId ~= nil and FG.Publication ~= nil
        and type(FG.Publication.AttemptFailed) == "function"
        and FG.Publication.AttemptFailed(attemptId) then
      pcall(disarmWrites, ActionPrompt.frame)
      return
    end
    local ok, err = pcall(body)
    if ok then
      if FG.Publication ~= nil
          and type(FG.Publication.ReportPrompt) == "function" then
        FG.Publication.ReportPrompt(true, nil, attemptId)
      end
    else
      pcall(disarmWrites, ActionPrompt.frame)
      if FG.Publication ~= nil
          and type(FG.Publication.ReportPrompt) == "function" then
        FG.Publication.ReportPrompt(false, err, attemptId)
      end
    end
  end)
end

function ActionPrompt.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Button", "ForeverGuideActionPrompt", UIParent,
    "SecureActionButtonTemplate,SecureHandlerStateTemplate,BackdropTemplate")
  f:SetSize(260, 38)
  f:SetPoint("TOP", UIParent, "TOP", 0, -110)
  -- Layering matches the step card (fix pass 67): the card
  -- sits at MEDIUM, the same strata as the game's bag
  -- windows, so guide UI and bags share one layer and the
  -- bags are never covered. This prompt used to sit at HIGH,
  -- which drew it over an open backpack.
  f:SetFrameStrata("MEDIUM")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  -- Register both down and up edges so SecureActionButton_OnClick fires
  -- regardless of the ActionButtonUseKeyDown CVar (default 1 in modern WoW).
  f:RegisterForClicks("AnyDown", "AnyUp")
  f:SetMovable(true)
  -- Drag on RightButton (with type2 cleared below) so repositioning never
  -- accidentally fires Hearthstone/Item on left mouse-down.
  f:RegisterForDrag("RightButton")
  -- Dragging a protected frame is restricted during combat
  -- lockdown; the drag simply does not start there.
  f:SetScript("OnDragStart", function(self)
    if inCombat() then return end
    self:StartMoving()
  end)
  f:SetScript("OnDragStop", function(self)
    if inCombat() then return end
    self:StopMovingOrSizing()
    if FG.Init then FG.Init.SaveFramePos("actionPrompt", self) end
  end)
  -- Design pass 2: a floating EllesmereUI frame, black 1px edge
  -- and a 1px accent rule on top; the icon says what the action is.
  local edge = Theme.Colors.BorderPanel or Theme.Colors.BorderAccent
  Theme.ApplyBackdrop(f, Theme.Colors.BgCard, edge)
  f._baseBg = Theme.Colors.BgCard
  f._baseBd = edge
  if Theme.AttachAccentBar then
    f.accentBar = Theme.AttachAccentBar(f, 1)
  end
  f:SetScript("OnEnter", function(self)
    Theme.ApplyBackdrop(self, Theme.Colors.BgHover,
      self._baseBd or edge)
  end)
  f:SetScript("OnLeave", function(self)
    Theme.ApplyBackdrop(self, self._baseBg or Theme.Colors.BgCard,
      self._baseBd or edge)
  end)
  if Theme.AttachTooltip then
    Theme.AttachTooltip(f, "Step Action", ActionPrompt.TOOLTIP_BODY)
  end

  -- Install the combat state driver at creation (load time,
  -- out of combat). The prompt starts disarmed: no type, no
  -- fg-action; Refresh arms it per step and keeps fg-action
  -- equal to the armed kind, which is what the driver restores
  -- the type from when combat ends.
  if FG.Viewer and FG.Viewer.InstallCombatGuard then
    FG.Viewer.InstallCombatGuard(f)
  end
  f:SetAttribute("type2", "")
  -- No PostClick marking (marker hotfix, Nov 26, 2026): a
  -- PostClick handler is plain addon code, and the restricted
  -- marker call from that context is what this client blocked.
  -- The macrotext this prompt arms from Viewer.ResolveActions
  -- is target-only (marker fallback, Nov 26, 2026): the guide
  -- does not mark on this client.

  local iconBg = CreateFrame("Frame", nil, f,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  iconBg:SetSize(18, 18)
  iconBg:SetPoint("LEFT", f, "LEFT", 8, 0)
  Theme.ApplyBackdrop(iconBg, Theme.Colors.BgHeader, Theme.Colors.BorderSubtle, true, true)
  local icon = iconBg:CreateTexture(nil, "ARTWORK")
  if type(icon.SetPoint) == "function" then
    icon:SetPoint("TOPLEFT", iconBg, "TOPLEFT", 1, -1)
    icon:SetPoint("BOTTOMRIGHT", iconBg, "BOTTOMRIGHT", -1, 1)
  end
  if Theme.CropIcon then Theme.CropIcon(icon) end
  f.iconBg = iconBg
  f.icon = icon

  local label = Theme.CreateLabel(f, 12, Theme.Colors.TextMain, "LEFT")
  label:SetPoint("LEFT", iconBg, "RIGHT", 6, 0)
  label:SetPoint("RIGHT", f, "RIGHT", -8, 0)
  if type(label.SetWordWrap) == "function" then
    label:SetWordWrap(false)
  end
  f.label = label
  ActionPrompt.label = label

  f:Hide()
  ActionPrompt.frame = f
  return f
end

function ActionPrompt.SetActionsPaused(paused)
  local frame = ActionPrompt.frame
  if frame and FG.Theme ~= nil and FG.Theme.SetActionPaused ~= nil
      and (frame:IsShown() or not paused) then
    FG.Theme.SetActionPaused(frame, paused, "Paused", FG.Theme.Colors.TextMain)
  end
end

-- Disarm and hide without re-resolving (corrective pass 6
-- closure, DR-R5-10): the fail-closed half of a presentation
-- cycle whose card publication faulted. The card and this
-- prompt are one publication generation, so when the card's
-- publish fails the prompt must neither keep a previous
-- step's arm nor publish the new step's arm beside a card
-- that offers none: Init's presentation sequence calls this
-- instead of Refresh for that cycle, and the generation
-- publishes whole on the next clean refresh or not at all.
-- The writes are the Refresh disarm branch's own, under the
-- same out-of-combat arming discipline.
function ActionPrompt.Disarm()
  local f = ActionPrompt.frame
  if f == nil then return end
  armOutOfCombat(function()
    local ok, err = pcall(disarmWrites, f)
    if not ok and FG.Publication ~= nil
        and type(FG.Publication.NoteFailure) == "function" then
      -- Disarm is a resolution action, not a pair report,
      -- but its own fault is not allowed to vanish either:
      -- it lands on the same failure record.
      FG.Publication.NoteFailure("prompt disarm", err)
    end
  end)
end

function ActionPrompt.Refresh()
  local f = ActionPrompt.frame
  if f == nil or FG.Init == nil then return end
  if type(ForeverGuideDB) == "table" and ForeverGuideDB.showActionPrompt == false then
    -- An intentional empty publication: the prompt is off
    -- by the player's setting, so the pair's prompt side
    -- is a successful disarm, reported like any write.
    publishWrite(function() disarmWrites(f) end,
      openAttemptId())
    return
  end
  if inCombat() then ActionPrompt.SetActionsPaused(true) end
  local horizon = FG.Init.committedHorizon
  local route = FG.Init.activeRoute
  local snapshot = FG.Init.lastSnapshot
  local step = horizon and horizon.currentStep

  local action = FG.Viewer and FG.Viewer.ResolveActions and FG.Viewer.ResolveActions(step, route) or {}
  local labelText, armKind, armItem, armMacro, armSpell, iconPath, accentColor
  local Theme = FG.Theme
  local icons = Theme and Theme.StepIcons or {}
  local colors = Theme and Theme.Colors or {}
  if action.hearth then
    local leg = route.activeLeg or (route.legs or {})[route.activeLegIndex or 1]
    local bind = snapshot and (snapshot.hearthstoneLocation
      or (snapshot.player and snapshot.player.hearthstoneLocation))
    local dest = (bind and bind.name) or areaName(bind and bind.zoneId)
      or areaName(leg and leg.toZoneId)
    labelText = dest and ("Use Hearthstone to " .. dest) or "Use Hearthstone"
    armKind, armItem = "item", action.hearthItem
    iconPath = icons.Hearth or "Interface\\Icons\\INV_Misc_Rune_01"
    accentColor = colors.Accent or colors.BorderAccent
  elseif action.spell then
    -- Portal and teleport legs (Gemini pass C, G11): the same
    -- spell arm the card's spell button carries, resolved by
    -- Viewer.ResolveActions from the leg contract. A
    -- partner-caster leg resolves no spell action, so the
    -- prompt stays disarmed and hidden for it, exactly as the
    -- card arms no local button.
    labelText = action.spellLabel or "Cast Spell"
    armKind, armSpell = "spell", action.spellAttr
    iconPath = icons.Travel or "Interface\\Icons\\Ability_Tracking"
    accentColor = colors.Accent or colors.BorderAccent
  elseif action.item then
    labelText = action.toolName and ("Use " .. action.toolName) or "Use Quest Item"
    armKind, armItem = "item", action.itemAttr
    if type(GetItemIcon) == "function" and action.item ~= nil then
      iconPath = GetItemIcon(action.item)
    end
    iconPath = iconPath or icons.Use or "Interface\\Icons\\INV_Misc_Bag_08"
    accentColor = colors.Accent or colors.BorderAccent
  elseif action.target then
    if type(action.targets) == "table" and #action.targets > 1 then
      labelText = string.format("Target %s (+%d)",
        action.target, #action.targets - 1)
    else
      labelText = "Target " .. action.target
    end
    armKind, armMacro = "macro", action.targetMacro
    iconPath = icons.Target or "Interface\\Icons\\Ability_Hunter_SniperShot"
    accentColor = colors.BorderAccent
  end

  -- Position rule: with no saved position, follow the Arrow
  -- when it is shown, else the Create default. Once a position
  -- is saved, Refresh never re-anchors. Re-anchoring a protected
  -- frame is combat-restricted, so it rides the arming callback
  -- with the attribute writes and show/hide. The callback runs
  -- through publishWrite (corrective pass 6 follow-up): its
  -- outcome is reported to the publication coordinator at
  -- execution, since RunOutOfCombat would otherwise swallow a
  -- fault inside it. The attempt id is captured now, before
  -- the write can defer.
  local attemptId = openAttemptId()
  publishWrite(function()
    ActionPrompt.SetActionsPaused(false)
    local savedPos = nil
    if type(ForeverGuideDB) == "table" and ForeverGuideDB.frames ~= nil then
      savedPos = ForeverGuideDB.frames.actionPrompt
    end
    if savedPos == nil then
      f:ClearAllPoints()
      local arrowFrame = FG.Arrow and FG.Arrow.frame
      if arrowFrame ~= nil
          and (type(arrowFrame.IsShown) ~= "function" or arrowFrame:IsShown()) then
        f:SetPoint("TOP", arrowFrame, "BOTTOM", 0, -2)
      else
        f:SetPoint("TOP", UIParent, "TOP", 0, -110)
      end
    end

    if labelText == nil or armKind == nil then
      disarmWrites(f)
      return
    end

    f.label:SetText(labelText)
    if f.icon ~= nil and iconPath ~= nil and type(f.icon.SetTexture) == "function" then
      f.icon:SetTexture(iconPath)
    end
    if accentColor ~= nil then
      local edge = colors.BorderPanel or accentColor
      f._baseBd = edge
      if Theme and Theme.ApplyBackdrop then
        Theme.ApplyBackdrop(f, f._baseBg or colors.BgCard, edge)
        if f.iconBg ~= nil then
          Theme.ApplyBackdrop(f.iconBg, colors.BgHeader,
            colors.BorderSubtle or accentColor, true)
        end
      end
      if Theme and Theme.SetAccentBarColor and f.accentBar ~= nil then
        Theme.SetAccentBarColor(f.accentBar, accentColor, 0.80)
      end
    end
    f:SetAttribute("fg-action", armKind)
    f:SetAttribute("type", armKind)
    f:SetAttribute("item", armItem)
    f:SetAttribute("macrotext", armMacro)
    f:SetAttribute("spell", armSpell)
    -- Width from measured label text plus 40px anchored chrome
    -- (8px left + 18px icon + 6px gap + 8px right) and 8px slack
    -- so WoW's native FontString clipper never cuts the last letters.
    local width = nil
    local measureFn = nil
    if type(f.label.GetUnboundedStringWidth) == "function" then
      measureFn = f.label.GetUnboundedStringWidth
    elseif type(f.label.GetStringWidth) == "function" then
      measureFn = f.label.GetStringWidth
    end
    if measureFn ~= nil then
      local measured = measureFn(f.label)
      if type(measured) == "number" then width = math.ceil(measured) + 48 end
    end
    if width == nil then width = #labelText * 6 + 48 end
    if width < 180 then width = 180 end
    if width > 340 then width = 340 end
    if f._fgWidth ~= width then
      f._fgWidth = width
      f:SetSize(width, 38)
    end
    if FG.Theme and FG.Theme.Ellipsize then
      FG.Theme.Ellipsize(f.label, width - 42)
    end
    -- A cut label is readable in full on hover (design pass 2);
    -- multi-mob blocks list every target mob in the tooltip.
    if FG.Theme and FG.Theme.AttachTooltip then
      local multiTargets = type(action.targets) == "table" and #action.targets > 1
      local tipBody = ActionPrompt.TOOLTIP_BODY
      if multiTargets then
        tipBody = "Targets any nearby block mob: "
          .. table.concat(action.targets, ", ") .. ". " .. tipBody
      end
      if f.label:GetText() ~= labelText then
        FG.Theme.AttachTooltip(f, labelText, tipBody)
      elseif multiTargets then
        FG.Theme.AttachTooltip(f,
          string.format("Step Action (%d targets)", #action.targets), tipBody)
      else
        FG.Theme.AttachTooltip(f, "Step Action", tipBody)
      end
    end
    f:Show()
  end, attemptId)
end

if type(FG) == "table" then
  FG.ActionPrompt = ActionPrompt
end

return ActionPrompt
