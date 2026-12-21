-- MinimapButton: lightweight draggable minimap orb for ForeverGuide.

local _, FG = ...
local MinimapButton = {}

local angleRad = math.rad(215)

local function updatePos(btn)
  if Minimap == nil then return end
  -- Radius derives from the minimap's current size (fix pass
  -- 10): half its width plus the 10px the old hardcoded 80 sat
  -- outside the default 140px minimap's edge. A missing width
  -- falls back to that same 80.
  local radius = 80
  if type(Minimap.GetWidth) == "function" then
    local w = Minimap:GetWidth()
    if type(w) == "number" and w > 0 then radius = (w / 2) + 10 end
  end
  btn:ClearAllPoints()
  btn:SetPoint("CENTER", Minimap, "CENTER",
    math.cos(angleRad) * radius, math.sin(angleRad) * radius)
end

function MinimapButton.SetEnabled(enabled)
  if MinimapButton.button ~= nil then
    if enabled then
      MinimapButton.button:Show()
    else
      MinimapButton.button:Hide()
    end
  end
end

function MinimapButton.Create()
  if Minimap == nil then return nil end
  if ForeverGuideDB and ForeverGuideDB.minimapAngle then
    angleRad = ForeverGuideDB.minimapAngle
  end

  local btn = CreateFrame("Button", "ForeverGuideMinimapButton", Minimap)
  btn:SetSize(32, 32)
  btn:SetFrameStrata("MEDIUM")
  btn:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  btn:RegisterForDrag("LeftButton")

  local icon = btn:CreateTexture(nil, "BACKGROUND")
  icon:SetSize(20, 20)
  icon:SetPoint("CENTER")
  icon:SetTexture("Interface\\Icons\\INV_Misc_Map02")
  -- Inset crop (fix pass 10): the standard minimap-button crop
  -- trims the icon's square edges so it sits inside the round
  -- tracking border instead of poking out of it.
  if type(icon.SetTexCoord) == "function" then
    icon:SetTexCoord(0.08, 0.92, 0.08, 0.92)
  end
  btn.icon = icon

  -- Hover highlight (fix pass 10): the button had no highlight
  -- at all, only the tooltip.
  if type(btn.SetHighlightTexture) == "function" then
    btn:SetHighlightTexture("Interface\\Minimap\\UI-Minimap-ZoomButton-Highlight")
  end

  local border = btn:CreateTexture(nil, "OVERLAY")
  border:SetSize(52, 52)
  border:SetPoint("TOPLEFT")
  border:SetTexture("Interface\\Minimap\\MiniMap-TrackingBorder")

  btn:SetScript("OnDragStart", function(self)
    self:SetScript("OnUpdate", function()
      local mx, my = Minimap:GetCenter()
      local cx, cy = GetCursorPosition()
      -- Cursor conversion uses the MINIMAP's effective scale
      -- (fix pass 10): GetCenter is expressed in the minimap's
      -- own scale, so dividing the cursor by UIParent's scale
      -- made the button lag or lead the cursor whenever the
      -- minimap was rescaled.
      local scale = Minimap:GetEffectiveScale()
      angleRad = math.atan2((cy / scale) - my, (cx / scale) - mx)
      if ForeverGuideDB then ForeverGuideDB.minimapAngle = angleRad end
      updatePos(self)
    end)
  end)
  btn:SetScript("OnDragStop", function(self)
    self:SetScript("OnUpdate", nil)
  end)

  btn:SetScript("OnClick", function(_, button)
    if button == "RightButton" then
      if type(IsShiftKeyDown) == "function" and IsShiftKeyDown() then
        if FG.SettingsPanel and FG.SettingsPanel.Toggle then FG.SettingsPanel.Toggle() end
      else
        if FG.DungeonPanel then FG.DungeonPanel.Toggle() end
      end
    else
      if FG.Viewer and FG.Viewer.frame then
        if FG.Viewer.SetShown then
          FG.Viewer.SetShown(not FG.Viewer.frame:IsShown())
        elseif FG.Viewer.frame:IsShown() then
          FG.Viewer.frame:Hide()
        else
          FG.Viewer.frame:Show()
        end
      end
    end
  end)

  btn:SetScript("OnEnter", function(self)
    if GameTooltip then
      local colors = FG.Theme and FG.Theme.Colors or {}
      local accent = colors.Accent or { 0.95, 0.78, 0.28, 1.00 }
      local neutral = colors.TextNeutral or { 0.90, 0.91, 0.94, 1.00 }
      local slate = colors.TextSlate or { 0.62, 0.66, 0.74, 1.00 }
      GameTooltip:SetOwner(self, "ANCHOR_LEFT")
      GameTooltip:AddLine("ForeverGuide", accent[1], accent[2], accent[3])
      local step = FG.Init and FG.Init.committedHorizon and FG.Init.committedHorizon.currentStep
      if step then
        GameTooltip:AddLine(string.format("Step: %s", step.targetName or tostring(step.questId)), neutral[1], neutral[2], neutral[3])
      end
      GameTooltip:AddLine("Left-Click: Toggle Viewer", slate[1], slate[2], slate[3])
      GameTooltip:AddLine("Right-Click: Dungeons Panel", slate[1], slate[2], slate[3])
      GameTooltip:AddLine("Shift+Right-Click: Settings", slate[1], slate[2], slate[3])
      GameTooltip:AddLine("Chat: type /fg help for the command list", slate[1], slate[2], slate[3])
      GameTooltip:Show()
    end
  end)
  btn:SetScript("OnLeave", function()
    if GameTooltip then GameTooltip:Hide() end
  end)

  updatePos(btn)
  MinimapButton.button = btn
  if type(ForeverGuideDB) == "table" and ForeverGuideDB.showMinimapButton == false then
    btn:Hide()
  end
  return btn
end

if type(FG) == "table" then
  FG.MinimapButton = MinimapButton
end

return MinimapButton
