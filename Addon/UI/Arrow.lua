-- Arrow: clean, transparent floating directional waypoint chevron.
-- 0.05s facing rotation update, 0.2s target/corpse-run refresh.
-- Automatically hides on non-directional steps (e.g. Hearthstone or
-- cross-continent legs with no local vector to point toward).

local _, FG = ...
local Arrow = {}

Arrow.TEXTURE_PATH = "Interface\\AddOns\\ForeverGuide\\Media\\Arrow"

local activeTarget = nil
local elapsedRot = 0
local elapsedDist = 0
local lastTitleRaw = nil
local targetAngle = nil
local displayAngle = nil
local pulsePhase = 0
local nearArrival = false

local function normalizeAngle(rad)
  local twoPi = math.pi * 2
  rad = (rad + math.pi) % twoPi
  if rad < 0 then rad = rad + twoPi end
  return rad - math.pi
end

local function lerpColor(c1, c2, t)
  if t < 0 then t = 0 elseif t > 1 then t = 1 end
  return c1[1] + (c2[1] - c1[1]) * t,
         c1[2] + (c2[2] - c1[2]) * t,
         c1[3] + (c2[3] - c1[3]) * t,
         1
end

local function isHearthLeg(route, wp)
  local function isSelfCast(kind)
    return kind == "hearth" or kind == "portal" or kind == "teleport"
  end
  if wp ~= nil and isSelfCast(wp.kind) then return true end
  if route ~= nil and type(route.legs) == "table" then
    local leg = route.legs[route.activeLegIndex or 1]
    if leg ~= nil and isSelfCast(leg.kind) then return true end
  end
  return false
end

function Arrow.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideArrowFrame", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(220, 92)
  f:SetPoint("TOP", UIParent, "TOP", 0, -110)
  if type(f.SetFrameStrata) == "function" then
    f:SetFrameStrata("HIGH")
  end
  f:SetClampedToScreen(true)
  f:SetMovable(true)
  local locked = ForeverGuideDB and ForeverGuideDB.framesLocked == true
  f:EnableMouse(not locked)
  if type(f.SetHitRectInsets) == "function" then
    -- Limit drag/hover hit area strictly to the 52x52 chevron so the
    -- wide text band never intercepts world clicks or camera drags.
    f:SetHitRectInsets(84, 84, 2, 38)
  end
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(self)
    if not (ForeverGuideDB and ForeverGuideDB.framesLocked == true) then
      self:StartMoving()
    end
  end)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init then FG.Init.SaveFramePos("arrow", self) end
  end)

  f:SetScript("OnEnter", function(self)
    if not (ForeverGuideDB and ForeverGuideDB.framesLocked == true)
        and GameTooltip then
      local colors = FG.Theme and FG.Theme.Colors or {}
      local acc = colors.Accent or { 1, 0.82, 0.30 }
      local soft = colors.TextSoft or { 0.84, 0.87, 0.93 }
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText("Waypoint Arrow", acc[1], acc[2], acc[3])
      -- A cut destination name is readable in full here
      -- (design pass 2).
      if lastTitleRaw ~= nil and self.title ~= nil
          and self.title:GetText() ~= lastTitleRaw then
        GameTooltip:AddLine(lastTitleRaw, 1, 1, 1, true)
      end
      GameTooltip:AddLine("Drag to move. Lock frames in Settings or /fg lock.",
        soft[1], soft[2], soft[3], true)
      GameTooltip:Show()
    end
  end)
  f:SetScript("OnLeave", function()
    if GameTooltip then GameTooltip:Hide() end
  end)

  local pointer = f:CreateTexture(nil, "OVERLAY")
  pointer:SetSize(52, 52)
  pointer:SetPoint("TOP", f, "TOP", 0, -2)
  pointer:SetTexture(Arrow.TEXTURE_PATH)
  f.pointer = pointer

  f.title = Theme.CreateLabel(f, 13, Theme.Colors.Gold, "CENTER", "OUTLINE")
  f.title:SetPoint("TOP", pointer, "BOTTOM", 0, -2)
  f.title:SetWidth(216)
  if type(f.title.SetWordWrap) == "function" then
    f.title:SetWordWrap(false)
  end

  f.dist = Theme.CreateLabel(f, 12, Theme.Colors.TextMain, "CENTER", "OUTLINE")
  f.dist:SetPoint("TOP", f.title, "BOTTOM", 0, -2)
  f.dist:SetWidth(216)
  if type(f.dist.SetWordWrap) == "function" then
    f.dist:SetWordWrap(false)
  end

  f:SetScript("OnUpdate", function(self, dt)
    elapsedRot = elapsedRot + dt
    elapsedDist = elapsedDist + dt
    if elapsedRot >= 0.03 then
      elapsedRot = 0
      Arrow.UpdateHeading(true)
    end
    if targetAngle ~= nil then
      if displayAngle == nil then
        displayAngle = targetAngle
      else
        local diff = normalizeAngle(targetAngle - displayAngle)
        local alpha = 1 - math.exp(-dt * 18)
        if math.abs(diff) < 0.004 then
          displayAngle = targetAngle
        else
          displayAngle = normalizeAngle(displayAngle + diff * alpha)
        end
      end
      if type(self.pointer.SetRotation) == "function" then
        self.pointer:SetRotation(displayAngle)
      end
    end
    if nearArrival and type(self.pointer.SetSize) == "function" then
      pulsePhase = pulsePhase + dt * 5.0
      local sz = 52 + math.sin(pulsePhase) * 2.5
      self.pointer:SetSize(sz, sz)
    elseif pulsePhase ~= 0 and type(self.pointer.SetSize) == "function" then
      pulsePhase = 0
      self.pointer:SetSize(52, 52)
    end
    if elapsedDist >= 0.2 then
      elapsedDist = 0
      Arrow.RefreshTarget()
    end
  end)

  f:Hide()
  Arrow.frame = f
  return f
end

local function setArrowTitle(rawText, color)
  if Arrow.frame == nil then return end
  local text = rawText or "Waypoint"
  if lastTitleRaw ~= text then
    lastTitleRaw = text
    Arrow.frame.title:SetText(text)
    if FG.Theme and FG.Theme.Ellipsize then
      FG.Theme.Ellipsize(Arrow.frame.title, 216)
    end
  end
  if color ~= nil then
    Arrow.frame.title:SetTextColor(color[1], color[2], color[3], color[4] or 1)
  end
end

function Arrow.RefreshTarget()
  if Arrow.frame == nil then return end
  if ForeverGuideDB and ForeverGuideDB.showArrow == false then
    if FG.Navigation then FG.Navigation.Clear() end
    Arrow.frame:Hide()
    return
  end

  local Api = FG.ApiCompat
  -- Corpse run takes highest visual priority when dead/ghost.
  if Api ~= nil and Api.IsPlayerDeadOrGhost() then
    local corpse = Api.GetCorpsePosition()
    if corpse ~= nil then
      activeTarget = {
        zoneId = corpse.zoneId,
        x = corpse.x,
        y = corpse.y,
        label = "Corpse Run",
        isCorpse = true,
      }
      setArrowTitle("CORPSE RUN", FG.Theme.Colors.Red)
      Arrow.frame:Show()
      return
    end
  end

  local init = FG.Init
  local route = init and init.activeRoute
  local playerPos = init and init.lastPlayerPos
  local step = init and init.committedHorizon and (init.committedHorizon.currentStep or init.committedHorizon.camp)

  -- Fix pass 66: a consolidated block step keeps one identity
  -- across objective re-picks (fix pass 63), so the committed
  -- step's targetName/x/y, and the solved route's destination
  -- with them, stay frozen on the pick from plan time. The
  -- card's Target button re-derives the current pick from the
  -- block members and the live snapshot on every Refresh; the
  -- arrow now resolves the same pick (Viewer.ResolveBlockPick)
  -- and points at it, so clearing an objective moves the
  -- arrow to the next mob with no plan change. Only the local
  -- ground destination is overridden below: intermediate
  -- travel legs keep their own waypoints.
  local pick = nil
  if step ~= nil and FG.Viewer ~= nil
      and type(FG.Viewer.ResolveBlockPick) == "function" then
    pick = FG.Viewer.ResolveBlockPick(step,
      init and init.lastSnapshot)
  end

  -- Never show a floating directional arrow for a Hearthstone leg:
  -- there is no direction to walk and the Viewer already shows the
  -- one-click Use Hearthstone button.
  if route ~= nil and route.reachable and FG.TravelRouter ~= nil then
    local wp = FG.TravelRouter.ActiveWaypoint(route, playerPos)
    if isHearthLeg(route, wp) then
      activeTarget = nil
      if FG.Navigation then FG.Navigation.Clear() end
      Arrow.frame:Hide()
      return
    end
    if wp ~= nil and wp.x ~= nil and wp.y ~= nil then
      -- On the final leg of a ground route the waypoint IS
      -- the step destination; a live block pick replaces its
      -- frozen name and coordinates (fix pass 66).
      local dest, destLabel = wp, wp.label
      if pick ~= nil and route.method == "ground"
          and (route.activeLegIndex or 1) >= #(route.legs or {})
          and wp.zoneId == pick.zoneId then
        dest, destLabel = pick, pick.name
      end
      -- Also verify we have a measurable world vector when live
      -- position is available; cross-continent unmeasurable jumps
      -- shouldn't show a dead north-pointing arrow.
      if Api ~= nil and playerPos ~= nil and playerPos.x ~= nil
          and playerPos.y ~= nil and Api.GetWorldDistanceAndVector ~= nil then
        local yards = Api.GetWorldDistanceAndVector(
          playerPos.zoneId, playerPos.x, playerPos.y,
          dest.zoneId, dest.x, dest.y)
        if yards == nil then
          activeTarget = nil
          if FG.Navigation then FG.Navigation.Clear() end
          Arrow.frame:Hide()
          return
        end
      end
      activeTarget = {
        zoneId = dest.zoneId,
        x = dest.x,
        y = dest.y,
        label = destLabel,
        walk = wp.kind == "ground" or wp.kind == "zone_border",
      }
      setArrowTitle(destLabel or "Waypoint", FG.Theme.Colors.Gold)
      Arrow.frame:Show()
      return
    end
  end


  -- A hearth step hides the arrow only while the stone can
  -- actually be used (fix pass 47): the committed step can
  -- outlive the hearth it was priced on, and a held step
  -- whose stone is spent or missing must point the way on
  -- foot instead of hiding. The predicate matches the
  -- publish layer's composition gate: the snapshot's
  -- hearthstone is present with a cooldown known to be 0.
  -- Fix pass 48 (Opus intake D3): the fix pass 47 form also
  -- admitted an unknown cooldown (nil); the Planner's rule
  -- (plan line 411) requires == 0, so an unreadable cooldown
  -- keeps the arrow up, like a spent stone.
  -- (On this client hearthAvailable tracks the stone's
  -- presence in the bags, not its readiness, so the cooldown
  -- half is load-bearing; see ApiCompat.GetPlayerState.)
  local snap = init and init.lastSnapshot
  local hearthUsable = snap ~= nil
    and snap.hearthAvailable == true
    and snap.hearthCooldownSeconds == 0
  if step ~= nil and ((step.travelMethod == "hearth" and hearthUsable)
      or step.travelMethod == "portal"
      or step.travelMethod == "teleport") then
    activeTarget = nil
    if FG.Navigation then FG.Navigation.Clear() end
    Arrow.frame:Hide()
    return
  end
  if step ~= nil and step.x ~= nil and step.y ~= nil then
    -- A live block pick replaces the step's frozen target
    -- fields whole (name and coordinates move together,
    -- fix pass 66).
    local ax, ay, azone, alabel =
      step.x, step.y, step.zoneId, step.targetName
    if pick ~= nil then
      ax, ay, azone, alabel = pick.x, pick.y, pick.zoneId, pick.name
    end
    if Api ~= nil and playerPos ~= nil and playerPos.x ~= nil
        and playerPos.y ~= nil and Api.GetWorldDistanceAndVector ~= nil then
      local yards = Api.GetWorldDistanceAndVector(
        playerPos.zoneId, playerPos.x, playerPos.y,
        azone, ax, ay)
      if yards == nil then
        activeTarget = nil
        if FG.Navigation then FG.Navigation.Clear() end
        Arrow.frame:Hide()
        return
      end
    end
    activeTarget = {
      zoneId = azone,
      x = ax,
      y = ay,
      label = alabel,
      walk = step.travelMethod == "ground",
    }
    setArrowTitle(alabel or "Objective", FG.Theme.Colors.Gold)
    Arrow.frame:Show()
  else
    activeTarget = nil
    if FG.Navigation then FG.Navigation.Clear() end
    Arrow.frame:Hide()
  end
end

function Arrow.UpdateHeading(smooth)
  if Arrow.frame == nil or activeTarget == nil or not Arrow.frame:IsShown() then
    return
  end
  local Api = FG.ApiCompat
  local init = FG.Init
  if Api == nil or init == nil or init.lastPlayerPos == nil then return end
  local pos = init.lastPlayerPos
  if pos.x == nil or pos.y == nil then return end

  local yards, dNorth, dWest = Api.GetWorldDistanceAndVector(
    pos.zoneId, pos.x, pos.y,
    activeTarget.zoneId, activeTarget.x, activeTarget.y)

  if FG.Navigation then
    local player = init.lastSnapshot and init.lastSnapshot.player
    local routeYards, north, west = FG.Navigation.Aim(pos, activeTarget,
      player and player.faction, GetTime and GetTime() or 0)
    if routeYards then yards, dNorth, dWest = routeYards, north, west end
  end

  if yards == nil then
    -- No directional vector (different continent / instance): hide cleanly
    -- instead of displaying a frozen upward-pointing arrow.
    targetAngle = nil
    displayAngle = nil
    nearArrival = false
    if FG.Navigation then FG.Navigation.Clear() end
    Arrow.frame:Hide()
    return
  end

  local speed = FG.Tuning and FG.Tuning.groundSpeedYardsPerSecond or 7
  if type(GetUnitSpeed) == "function" then
    -- Secret-value discipline (fix pass 44, deep review 6
    -- item 5): the GetUnitSpeed return is annotated
    -- SecretWhenUnitStatsRestricted, so it routes through
    -- ApiCompat's safeSecret wrapper before the comparison;
    -- a secret reading falls back to the Tuning speed.
    local live = GetUnitSpeed("player")
    if type(Api.SafeSecretValue) == "function" then
      live = Api.SafeSecretValue(live)
    end
    if type(live) == "number" and live > 0 then speed = live end
  end
  local eta = math.max(1, math.floor(yards / speed + 0.5))

  local facing = Api.GetPlayerFacing()
  local rel = nil
  if facing ~= nil and dNorth ~= nil and dWest ~= nil then
    local angleToTarget = math.atan2(dWest, dNorth)
    rel = normalizeAngle(angleToTarget - facing)
    targetAngle = rel
    if not smooth or displayAngle == nil then
      displayAngle = rel
      Arrow.frame.pointer:SetRotation(rel)
    end
  end

  nearArrival = yards <= 12
  if yards <= 8 then
    Arrow.frame.dist:SetText("Arrived!")
    local green = FG.Theme.Colors.Green
    Arrow.frame.pointer:SetVertexColor(green[1], green[2], green[3], green[4] or 1)
  else
    Arrow.frame.dist:SetText(string.format("%.0f yd · ~%ds", yards, eta))
    if activeTarget.isCorpse then
      local red = FG.Theme.Colors.Red
      Arrow.frame.pointer:SetVertexColor(red[1], red[2], red[3], red[4] or 1)
    elseif rel ~= nil then
      local absRel = math.abs(rel)
      local r, g, b, a
      if absRel <= 0.25 then
        local c = FG.Theme.Colors.Green
        r, g, b, a = c[1], c[2], c[3], c[4] or 1
      elseif absRel < 0.65 then
        r, g, b, a = lerpColor(FG.Theme.Colors.Green, FG.Theme.Colors.Accent,
          (absRel - 0.25) / (0.65 - 0.25))
      elseif absRel <= 1.57 then
        local c = FG.Theme.Colors.Accent
        r, g, b, a = c[1], c[2], c[3], c[4] or 1
      elseif absRel < 2.35 then
        r, g, b, a = lerpColor(FG.Theme.Colors.Accent, FG.Theme.Colors.Red,
          (absRel - 1.57) / (2.35 - 1.57))
      else
        local c = FG.Theme.Colors.Red
        r, g, b, a = c[1], c[2], c[3], c[4] or 1
      end
      Arrow.frame.pointer:SetVertexColor(r, g, b, a)
    else
      local accent = FG.Theme.Colors.Accent
      Arrow.frame.pointer:SetVertexColor(accent[1], accent[2], accent[3], accent[4] or 1)
    end
  end
end

function Arrow.Toggle()
  if ForeverGuideDB == nil then ForeverGuideDB = {} end
  ForeverGuideDB.showArrow = (ForeverGuideDB.showArrow == false)
  Arrow.RefreshTarget()
end

if type(FG) == "table" then
  FG.Arrow = Arrow
end

return Arrow
