-- Compass: a slim strip at the top center of the screen naming
-- where the guide is sending the player, how far it is, and a
-- rough time to get there (design pass 1). Target sourcing
-- mirrors the waypoint arrow: the active leg of a reachable
-- route first, else the committed current step. Corpse runs
-- are the arrow's business, not the compass's.

local _, FG = ...
local Compass = {}

local elapsed = 0

function Compass.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideCompassFrame", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(380, 24)
  f:SetPoint("TOP", UIParent, "TOP", 0, -18)
  f:SetFrameStrata("MEDIUM")
  -- Clamped (fix pass 11): the strip is movable and persists
  -- its position, so without this it could be dragged off
  -- screen and stay there, like the Arrow before fix pass 10.
  f:SetClampedToScreen(true)
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("compass", self)
    end
  end)
  Theme.ApplyBackdrop(f, Theme.Colors.BgDark, Theme.Colors.BorderPanel or Theme.Colors.Border)

  f.label = Theme.CreateLabel(f, 12, Theme.Colors.TextMain, "CENTER")
  -- Inset anchors (fix pass 11) instead of SetAllPoints, so
  -- centered text keeps 8px of padding at both frame edges.
  -- The LEFT/RIGHT pair keeps the label vertically centered.
  f.label:SetPoint("LEFT", f, "LEFT", 8, 0)
  f.label:SetPoint("RIGHT", f, "RIGHT", -8, 0)
  f.label:SetWordWrap(false)

  elapsed = 0
  f:SetScript("OnUpdate", function(self, dt)
    elapsed = elapsed + (dt or 0)
    if elapsed >= 0.2 then
      elapsed = 0
      Compass.Refresh()
    end
  end)

  f:Hide()
  Compass.frame = f
  return f
end

function Compass.Refresh()
  local f = Compass.frame
  if f == nil then return end
  -- Hide toggle (fix pass 11), mirroring the Arrow's showArrow
  -- flag: /fg compass flips ForeverGuideDB.showCompass.
  if ForeverGuideDB and ForeverGuideDB.showCompass == false then
    f:Hide()
    return
  end
  local init = FG.Init
  if init == nil then
    f:Hide()
    return
  end
  local playerPos = init.lastPlayerPos

  -- The live block pick (corrective pass 6, DR-R5-05): the
  -- card and the Arrow resolve the current block target from
  -- the live snapshot through Viewer.ResolveBlockPick; the
  -- strip resolves the same pick and substitutes it at the
  -- same two points the Arrow does, so a repick moves every
  -- consumer together. A nil pick keeps the frozen target.
  local function livePick()
    local step = init.committedHorizon
      and init.committedHorizon.currentStep
    if step == nil or FG.Viewer == nil
        or type(FG.Viewer.ResolveBlockPick) ~= "function" then
      return nil
    end
    return FG.Viewer.ResolveBlockPick(step, init.lastSnapshot)
  end

  local target = nil
  local route = init.activeRoute
  if route ~= nil and route.reachable and FG.TravelRouter ~= nil then
    local wp = FG.TravelRouter.ActiveWaypoint(route, playerPos)
    -- Self-cast legs (fix pass 48, Opus intake addition, for
    -- hearth; Gemini pass C extends the set to portal and
    -- teleport, matching the Arrow's isSelfCast set): the
    -- Arrow hides for these legs because there is no direction
    -- to walk and the Viewer button carries the action; the
    -- compass strip kept rendering a heading and an ETA for
    -- the same leg. Stand down the same way.
    if wp ~= nil and (wp.kind == "hearth" or wp.kind == "portal"
        or wp.kind == "teleport") then
      f:Hide()
      return
    end
    if wp ~= nil and wp.x ~= nil and wp.y ~= nil then
      target = {
        zoneId = wp.zoneId, x = wp.x, y = wp.y, label = wp.label,
      }
      -- Final leg of a ground route: the route's last leg IS
      -- the step, so the pick substitutes when it is in the
      -- waypoint's zone (the Arrow's rule, fix pass 66).
      if route.method == "ground"
          and (route.activeLegIndex or 1) >= #(route.legs or {}) then
        local pick = livePick()
        if pick ~= nil and wp.zoneId == pick.zoneId then
          target = {
            zoneId = pick.zoneId, x = pick.x, y = pick.y,
            label = pick.name,
          }
        end
      end
    end
  end
  if target == nil then
    local step = init.committedHorizon
      and init.committedHorizon.currentStep
    -- The step fallback follows the Arrow's rule (fix pass
    -- 48): a held hearth step hides the strip only while the
    -- stone is usable under the Planner's predicate (present,
    -- cooldown known to be 0); an unknown or spent stone
    -- keeps the strip pointing at the step.
    if step ~= nil and (step.travelMethod == "portal"
        or step.travelMethod == "teleport") then
      f:Hide()
      return
    end
    if step ~= nil and step.travelMethod == "hearth" then
      local snap = init.lastSnapshot
      if snap ~= nil and snap.hearthAvailable == true
          and snap.hearthCooldownSeconds == 0 then
        f:Hide()
        return
      end
    end
    if step ~= nil and step.x ~= nil and step.y ~= nil then
      target = {
        zoneId = step.zoneId, x = step.x, y = step.y,
        label = step.targetName,
      }
      -- No route: the step fallback is the step itself, so
      -- the pick substitutes whole, name and coordinates
      -- together (the Arrow's rule).
      local pick = livePick()
      if pick ~= nil then
        target = {
          zoneId = pick.zoneId, x = pick.x, y = pick.y,
          label = pick.name,
        }
      end
    end
  end
  if target == nil then
    f:Hide()
    return
  end

  local names = FG.Data and FG.Data.zones
    and FG.Data.zones.area_names
  local zoneName = nil
  if names ~= nil and target.zoneId ~= nil then
    zoneName = names[target.zoneId]
  end
  local label = target.label or zoneName or "Waypoint"

  local yards = nil
  if playerPos ~= nil and FG.ApiCompat ~= nil
      and FG.ApiCompat.GetWorldDistanceAndVector ~= nil then
    yards = FG.ApiCompat.GetWorldDistanceAndVector(
      playerPos.zoneId, playerPos.x, playerPos.y,
      target.zoneId, target.x, target.y)
  end

  -- Concept format: yards, place, zone, ETA. The zone segment
  -- appears when the label does not already carry it.
  local text
  if type(yards) == "number" then
    -- ETA from the player's actual speed when the client
    -- reports one (fix pass 11), mirroring the Arrow: the
    -- Tuning constant (7 yd/s, on foot) is only the fallback
    -- for a zero or unavailable reading, so the compass and
    -- the arrow agree on the same target.
    local speed = (FG.Tuning
      and FG.Tuning.groundSpeedYardsPerSecond) or 7
    if type(GetUnitSpeed) == "function" then
      -- Secret-value discipline (fix pass 44, deep review 6
      -- item 5): same treatment as the Arrow; the GetUnitSpeed
      -- return is secret-annotated, so it passes through
      -- ApiCompat's safeSecret wrapper before any comparison
      -- or division, and a secret reading keeps the fallback.
      local live = GetUnitSpeed("player")
      if FG.ApiCompat ~= nil
          and type(FG.ApiCompat.SafeSecretValue) == "function" then
        live = FG.ApiCompat.SafeSecretValue(live)
      end
      if type(live) == "number" and live > 0 then speed = live end
    end
    local eta = math.max(1, math.floor(yards / speed + 0.5))
    text = string.format("%d yd · %s",
      math.floor(yards + 0.5), label)
    if zoneName ~= nil
        and string.find(label, zoneName, 1, true) == nil then
      text = text .. " · " .. zoneName
    end
    text = text .. string.format(" · ~%ds", eta)
  else
    text = label
    if zoneName ~= nil
        and string.find(label, zoneName, 1, true) == nil then
      text = text .. " · " .. zoneName
    end
  end
  -- Cache the raw composed text (fix pass 19, item 10):
  -- Refresh runs on a 0.2s tick and the distance/ETA segments
  -- usually have not changed, so when the newly composed text
  -- equals the cache the SetText + Ellipsize pair is skipped
  -- entirely. The cache key is the raw string BEFORE
  -- ellipsizing, because the label itself holds the cut form
  -- and comparing against it would never match a long raw
  -- text. The label is mutated nowhere else in Refresh, so a
  -- cache hit leaves the shown (ellipsized) text correct.
  if f._fgLastCompassText ~= text then
    f._fgLastCompassText = text
    f.label:SetText(text)
    -- Ellipsized to the strip (fix pass 18, F-02): the composed
    -- label (yards, leg label, zone, ETA) runs to about 110
    -- chars, about 600px, against 364px of usable strip
    -- (380 frame minus the 8px insets). The fp11 inset anchors
    -- stopped text touching the frame edges; they did nothing
    -- for text 1.6x the frame, centered and spilling both ways.
    if FG.Theme and FG.Theme.Ellipsize then
      FG.Theme.Ellipsize(f.label, 364)
    end
    -- A cut strip is readable in full on hover (design pass 2).
    if FG.Theme and FG.Theme.AttachTooltip then
      if f.label:GetText() ~= text then
        FG.Theme.AttachTooltip(f, "Compass", text)
      else
        FG.Theme.AttachTooltip(f, "Compass", "Distance and direction to the current step. Drag to move.")
      end
    end
  end
  f:Show()
end

function Compass.Toggle()
  if ForeverGuideDB == nil then ForeverGuideDB = {} end
  ForeverGuideDB.showCompass = (ForeverGuideDB.showCompass == false)
  Compass.Refresh()
end

if type(FG) == "table" then
  FG.Compass = Compass
end

return Compass
