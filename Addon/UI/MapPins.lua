-- MapPins: drives Blizzard native UserWaypoint/SuperTrack + clean custom
-- WorldMap & Minimap step pins strictly from CommittedHorizon + TravelRouter.

local _, FG = ...
local MapPins = {}

local lastPinnedKey = nil
-- Whether the native point currently named by lastPinnedKey
-- was actually acknowledged by the client (fix pass 39,
-- intake R12). The clear branch may only erase a guide point
-- the guide itself set, never a point the player placed.
local guideWaypointAcked = false
local worldPins = {}
local minimapPin = nil
local spawnDots = {}
local spawnCircle = nil
local partnerWorldPin = nil
local minimapDots = {}
local partnerMinimapPin = nil
local updateWorldSpawnDots
local updatePartnerWorldPin

-- Step kind display labels (fix pass 48, Opus intake
-- addition): the same tokens the Viewer card prints
-- (shortStepAction), so a pin tooltip never shows the raw
-- stepKind enum ("(TurnIn)").
local function stepKindLabel(kind)
  if kind == "Accept" then return "[PICK UP]"
  elseif kind == "TurnIn" then return "[TURN IN]"
  elseif kind == "Kill" then return "[KILL]"
  elseif kind == "Collect" then return "[LOOT]"
  elseif kind == "Interact" then return "[CLICK]"
  elseif kind == "Use" then return "[USE]"
  elseif kind == "Explore" then return "[DISCOVER]"
  elseif kind == "Travel" then return "[TRAVEL]"
  end
  return "[STEP]"
end

-- Frame levels within the HIGH strata (fix pass 37, intake
-- G2): the step pins carry an explicit level and the spawn
-- layer sits strictly below it. The spawn extras are created
-- lazily, after the pins, so without explicit levels the
-- later-created siblings would draw above pin 1.
local STEP_PIN_FRAME_LEVEL = 10
local SPAWN_FRAME_LEVEL = 5

local function setFrameLevel(frame, level)
  if type(frame.SetFrameLevel) == "function" then
    frame:SetFrameLevel(level)
  end
end

-- Pin texture (fix pass 11): every world pin uses the same
-- clean circular QuestBlob texture as pin 1, full texture with
-- no SetTexCoord crop. The fix pass 10 ObjectIcons crops
-- assumed a 4x4 atlas sheet and sliced the icons wrongly; the
-- step number badge carries the pin's identity instead.

-- Vertex colour from the Theme Accent token, with the token's
-- own values as fallback when no theme is loaded (headless
-- harnesses that stub FG without a Theme).
local function accentColor()
  local accent = FG.Theme and FG.Theme.Colors
    and FG.Theme.Colors.Accent
  if accent ~= nil then return accent end
  return { 1.00, 0.82, 0.30, 1.00 }
end

-- Secondary pin colour from the Theme PinBlue token (fix
-- pass 18, F-13), with the token's own values as fallback
-- when no theme is loaded, mirroring accentColor above.
local function pinBlueColor()
  local blue = FG.Theme and FG.Theme.Colors
    and FG.Theme.Colors.PinBlue
  if blue ~= nil then return blue end
  return { 0.35, 0.80, 1.00, 0.85 }
end

-- Badge and tooltip colours from Theme tokens (fix pass 18,
-- F-13), with the same headless fallbacks as accentColor.
local function tokenColor(name, fallback)
  local c = FG.Theme and FG.Theme.Colors and FG.Theme.Colors[name]
  if c ~= nil then return c end
  return fallback
end

-- Persisted toggles (fix pass 35): read the global directly,
-- the way ActionPrompt reads ForeverGuideDB.frames. Absent
-- means on; only an explicit false turns the feature off.
local function showSpawnDotsEnabled()
  return not (type(ForeverGuideDB) == "table"
    and ForeverGuideDB.showSpawnDots == false)
end

local function showPartnerPinEnabled()
  return not (type(ForeverGuideDB) == "table"
    and ForeverGuideDB.showPartnerPin == false)
end

-- The duo partner's live position from the party session, or
-- nil when there is no active duo or no position yet.
-- partnerState is built by PartySync with name, zoneId, x, y;
-- the position fields stay nil until a snapshot or position
-- delta supplies them, and nothing may fabricate them.
local function partnerPosition()
  local init = FG.Init
  local session = init and init.partySession
  if session == nil or session.status == nil
      or session.status == "solo" then
    return nil
  end
  -- Stale partner (fix pass 39, intake R11): PartySync flips
  -- the session to stale at the 60 second timeout and Init
  -- strips the stale partner from planner-facing state, so
  -- the map surfaces apply the same freshness policy and draw
  -- no partner pins from the last known position.
  if session.status == "stale" then
    return nil
  end
  local ps = session.partnerState
  if ps == nil or ps.zoneId == nil or ps.x == nil or ps.y == nil then
    return nil
  end
  return ps
end

-- Resolve a step to its objective's spawn list (fix pass 35,
-- item 3). Returns nil unless the objective is a kill or
-- collect with a target NPC whose shipped beast entry has at
-- least two spawns in the step's zone: a single spawn adds
-- nothing over the objective centroid the pins already draw.
-- FG.Data.pets is nil at runtime for non-Hunter clients (fix
-- pass 19 releases it), so every step of the chain
-- nil-degrades. Collect objectives carry only target_item_id
-- (no dropper NPC is shipped), so in practice only kill
-- objectives resolve. Spawn entries carry zone_id, x, y.
function MapPins.StepSpawns(step)
  if step == nil or step.questId == nil then return nil end
  local data = FG.Data
  local quest = data and data.quests and data.quests[step.questId]
  local obj = nil
  if quest ~= nil and quest.objectives ~= nil
      and step.objectiveIndex ~= nil then
    obj = quest.objectives[step.objectiveIndex]
  end
  if obj == nil then return nil end
  if obj.kind ~= "kill" and obj.kind ~= "collect" then return nil end
  if obj.target_npc_id == nil then return nil end
  local pets = data.pets
  local beast = pets and pets.beasts and pets.beasts[obj.target_npc_id]
  if beast == nil or type(beast.spawns) ~= "table" then return nil end
  local out = {}
  for i = 1, #beast.spawns do
    local sp = beast.spawns[i]
    if sp ~= nil and sp.zone_id == step.zoneId
        and sp.x ~= nil and sp.y ~= nil then
      out[#out + 1] = sp
    end
  end
  if #out < 2 then return nil end
  return out
end

function MapPins.Init()
  -- Pool of up to 5 lightweight overlay pins on WorldMapFrame canvas child.
  if WorldMapFrame ~= nil and WorldMapFrame.ScrollContainer ~= nil then
    local canvasParent = WorldMapFrame.ScrollContainer.Child or WorldMapFrame.ScrollContainer
    for i = 1, 5 do
      local pin = CreateFrame("Frame", nil, canvasParent)
      pin:SetSize(i == 1 and 18 or 13, i == 1 and 18 or 13)
      pin:SetFrameStrata("HIGH")
      setFrameLevel(pin, STEP_PIN_FRAME_LEVEL)
      -- Mouse on (fix pass 10): plain frames default to
      -- mouse-disabled, so the OnEnter/OnLeave tooltips below
      -- could never fire.
      if type(pin.EnableMouse) == "function" then pin:EnableMouse(true) end
      -- Icon on ARTWORK, badge stays on OVERLAY (fix pass
      -- 19, item 12): both were on OVERLAY, so their draw
      -- order was creation-order luck instead of layered.
      local tex = pin:CreateTexture(nil, "ARTWORK")
      tex:SetAllPoints()
      tex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
      if i == 1 then
        local accent = accentColor()
        tex:SetVertexColor(accent[1], accent[2], accent[3],
          accent[4] or 1)
      else
        local blue = pinBlueColor()
        tex:SetVertexColor(blue[1], blue[2], blue[3],
          blue[4] or 1)
      end
      pin.tex = tex
      -- Step-number badge (fix pass 10): the pin's step number
      -- as visible text, not only inside its tooltip. The text
      -- is set in UpdateWorldMapPins alongside the tooltip.
      if type(pin.CreateFontString) == "function" then
        local badge = pin:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
        badge:SetPoint("CENTER", pin, "CENTER", 0, 0)
        if type(badge.SetTextColor) == "function" then
          local white = tokenColor("White", { 1, 1, 1, 1 })
          badge:SetTextColor(white[1], white[2], white[3],
            white[4] or 1)
        end
        pin.badge = badge
      end
      pin:SetScript("OnEnter", function(self)
        if GameTooltip and self.tooltipText then
          local accent = accentColor()
          GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
          GameTooltip:SetText(self.tooltipText,
            accent[1], accent[2], accent[3])
          -- The click hint is a muted body line, not part of
          -- the title string (fix pass 38, Gemini intake
          -- claim 4), following the body-line pattern
          -- Theme.AttachTooltip uses: TextSoft components via
          -- AddLine, under the accent title.
          if type(GameTooltip.AddLine) == "function" then
            local soft = tokenColor("TextSoft", { 0.84, 0.87, 0.93, 1 })
            GameTooltip:AddLine("Left-click: Pin · Right-click: Skip",
              soft[1], soft[2], soft[3])
          end
          GameTooltip:Show()
        end
      end)
      pin:SetScript("OnLeave", function()
        if GameTooltip then GameTooltip:Hide() end
      end)
      -- Clickable pins (fix pass 35, item 2): left click pins
      -- the step's quest, right click skips it, writing the
      -- same state the Viewer rows write through the same Init
      -- entry points. The questId is stored on the pin when
      -- shown and cleared when hidden, so a stale pin is inert.
      -- No new settings toggle: the pins have no visibility
      -- toggle today, and the click is not a new surface.
      pin:SetScript("OnMouseUp", function(self, button)
        if self.questId == nil or FG.Init == nil then return end
        if button == "LeftButton"
            and type(FG.Init.TogglePin) == "function" then
          FG.Init.TogglePin(self.questId)
        elseif button == "RightButton"
            and type(FG.Init.ToggleSkip) == "function" then
          FG.Init.ToggleSkip(self.questId)
        end
      end)
      pin:Hide()
      worldPins[i] = pin
    end
    if type(WorldMapFrame.HookScript) == "function" then
      WorldMapFrame:HookScript("OnShow", function()
        if FG.Init then MapPins.UpdateWorldMapPins(FG.Init.committedHorizon) end
      end)
    end
    if type(hooksecurefunc) == "function" and type(WorldMapFrame.SetMapID) == "function" then
      hooksecurefunc(WorldMapFrame, "SetMapID", function()
        if FG.Init then MapPins.UpdateWorldMapPins(FG.Init.committedHorizon) end
      end)
    end
  end

  if Minimap ~= nil then
    local mp = CreateFrame("Frame", nil, Minimap)
    mp:SetSize(14, 14)
    mp:SetFrameStrata("HIGH")
    -- Mouse off (fix pass 11): the pin has no tooltip or click
    -- behaviour, so an enabled mouse only ate clicks meant for
    -- the Minimap underneath it.
    if type(mp.EnableMouse) == "function" then mp:EnableMouse(false) end
    local tex = mp:CreateTexture(nil, "ARTWORK")
    tex:SetAllPoints()
    tex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
    local accent = accentColor()
    tex:SetVertexColor(accent[1], accent[2], accent[3],
      accent[4] or 1)
    mp:Hide()
    minimapPin = mp
  end
end

-- The fix pass 35 pools are created lazily on first use, not
-- in Init: the numbered world pin pool stays exactly the five
-- frames Init has always made, and the extra frames only
-- exist once a surface actually updates.
local worldExtrasCreated = false
local function ensureWorldExtras()
  if worldExtrasCreated then return end
  if WorldMapFrame == nil or WorldMapFrame.ScrollContainer == nil then
    return
  end
  local canvasParent = WorldMapFrame.ScrollContainer.Child
    or WorldMapFrame.ScrollContainer
  worldExtrasCreated = true
  -- Spawn dot pool (fix pass 35, item 3): small dots for the
  -- current step's spawn points, plus one area circle frame
  -- used instead when the spawns are too many to dot.
  for i = 1, 12 do
    local dot = CreateFrame("Frame", nil, canvasParent)
    dot:SetSize(8, 8)
    dot:SetFrameStrata("HIGH")
    setFrameLevel(dot, SPAWN_FRAME_LEVEL)
    if type(dot.EnableMouse) == "function" then dot:EnableMouse(false) end
    local tex = dot:CreateTexture(nil, "ARTWORK")
    tex:SetAllPoints()
    tex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
    local blue = pinBlueColor()
    tex:SetVertexColor(blue[1], blue[2], blue[3],
      (blue[4] or 1) * 0.55)
    dot:Hide()
    spawnDots[i] = dot
  end
  local circle = CreateFrame("Frame", nil, canvasParent)
  circle:SetFrameStrata("HIGH")
  setFrameLevel(circle, SPAWN_FRAME_LEVEL)
  if type(circle.EnableMouse) == "function" then circle:EnableMouse(false) end
  local ctex = circle:CreateTexture(nil, "ARTWORK")
  ctex:SetAllPoints()
  ctex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
  local cblue = pinBlueColor()
  ctex:SetVertexColor(cblue[1], cblue[2], cblue[3], 0.25)
  circle:Hide()
  spawnCircle = circle
  -- Partner pin (fix pass 35, item 4): one dedicated frame,
  -- green QuestBlob, tooltip naming the partner.
  local pp = CreateFrame("Frame", nil, canvasParent)
  pp:SetSize(12, 12)
  pp:SetFrameStrata("HIGH")
  if type(pp.EnableMouse) == "function" then pp:EnableMouse(true) end
  local ptex = pp:CreateTexture(nil, "ARTWORK")
  ptex:SetAllPoints()
  ptex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
  ptex:SetVertexColor(0.45, 1.0, 0.45, 1.0)
  pp:SetScript("OnEnter", function(self)
    if GameTooltip and self.tooltipText then
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText(self.tooltipText, 0.45, 1.0, 0.45)
      GameTooltip:Show()
    end
  end)
  pp:SetScript("OnLeave", function()
    if GameTooltip then GameTooltip:Hide() end
  end)
  pp:Hide()
  partnerWorldPin = pp
end

local minimapExtrasCreated = false
local function ensureMinimapExtras()
  if minimapExtrasCreated then return end
  if Minimap == nil then return end
  minimapExtrasCreated = true
  -- Minimap spawn dots (fix pass 35, item 3): up to 10 small
  -- dots projected like the centroid pin but never clamped
  -- to the edge; out-of-range spawns simply hide.
  for i = 1, 10 do
    local dot = CreateFrame("Frame", nil, Minimap)
    dot:SetSize(6, 6)
    dot:SetFrameStrata("HIGH")
    if type(dot.EnableMouse) == "function" then dot:EnableMouse(false) end
    local dtex = dot:CreateTexture(nil, "ARTWORK")
    dtex:SetAllPoints()
    dtex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
    local blue = pinBlueColor()
    dtex:SetVertexColor(blue[1], blue[2], blue[3],
      (blue[4] or 1) * 0.55)
    dot:Hide()
    minimapDots[i] = dot
  end
  -- Minimap partner dot (fix pass 35, item 4).
  local pp = CreateFrame("Frame", nil, Minimap)
  pp:SetSize(10, 10)
  pp:SetFrameStrata("HIGH")
  if type(pp.EnableMouse) == "function" then pp:EnableMouse(false) end
  local ptex = pp:CreateTexture(nil, "ARTWORK")
  ptex:SetAllPoints()
  ptex:SetTexture("Interface\\MINIMAP\\TRACKING\\QuestBlob")
  ptex:SetVertexColor(0.45, 1.0, 0.45, 1.0)
  pp:Hide()
  partnerMinimapPin = pp
end

-- The one waypoint construction for the current step
-- (corrective pass 6, DR-R5-05): the active route leg's
-- destination, else the step itself, with the live block pick
-- substituted at the same points the Arrow substitutes it.
-- MapPins.Update consumes it for the native waypoint and the
-- minimap pin, and Init's position poll consumes it for its
-- per-poll minimap rebuild, so every consumer tracks the same
-- resolution. The substitution points: on the final leg of a
-- ground route the pick replaces the leg destination when it
-- is in the leg's zone; with no route leg (the step fallback)
-- the pick replaces the step whole. Transport legs keep their
-- own destination: the pick describes the step's work, not an
-- intermediate leg's endpoint.
function MapPins.CurrentWaypoint(horizon, route)
  local wp = nil
  local leg = nil
  if route ~= nil and route.reachable and route.activeLeg ~= nil then
    leg = route.activeLeg
    wp = {
      zoneId = leg.toZoneId,
      x = leg.toX,
      y = leg.toY,
      label = leg.label,
    }
  elseif horizon ~= nil and (horizon.currentStep or horizon.camp) then
    local s = horizon.currentStep or horizon.camp
    wp = { zoneId = s.zoneId, x = s.x, y = s.y, label = s.targetName }
  end
  if wp ~= nil and horizon ~= nil
      and horizon.currentStep ~= nil
      and FG.Viewer ~= nil
      and type(FG.Viewer.ResolveBlockPick) == "function" then
    local init = FG.Init
    local pick = FG.Viewer.ResolveBlockPick(horizon.currentStep,
      init and init.lastSnapshot)
    if pick ~= nil then
      if leg == nil then
        wp = { zoneId = pick.zoneId, x = pick.x, y = pick.y,
          label = pick.name }
      elseif route.method == "ground"
          and (route.activeLegIndex or 1) >= #(route.legs or {})
          and wp.zoneId == pick.zoneId then
        wp = { zoneId = pick.zoneId, x = pick.x, y = pick.y,
          label = pick.name }
      end
    end
  end
  return wp
end

function MapPins.Update(horizon, route)
  local wp = MapPins.CurrentWaypoint(horizon, route)

  if wp ~= nil and wp.zoneId ~= nil and wp.x ~= nil and wp.y ~= nil then
    local key = string.format("%s:%.2f:%.2f", tostring(wp.zoneId), wp.x, wp.y)
    if key ~= lastPinnedKey then
      -- Acknowledge before caching (fix pass 39, intake R12):
      -- SetNativeWaypoint returns false when the client
      -- rejects the write, and a rejected key cached as pinned
      -- would never retry. Only an acknowledged write becomes
      -- lastPinnedKey; a rejection leaves the key unset, so
      -- the next Update tries the write again.
      local acked = false
      if FG.ApiCompat
          and type(FG.ApiCompat.SetNativeWaypoint) == "function" then
        acked = FG.ApiCompat.SetNativeWaypoint(wp.zoneId, wp.x, wp.y) == true
      end
      if acked then
        lastPinnedKey = key
        guideWaypointAcked = true
      end
    end
  elseif guideWaypointAcked then
    -- Clear only an acknowledged guide point (fix pass 39,
    -- intake R12): when no guide write ever landed, whatever
    -- native point exists is the player's own and stays.
    lastPinnedKey = nil
    guideWaypointAcked = false
    if FG.ApiCompat then
      FG.ApiCompat.ClearNativeWaypoint()
    end
  end

  MapPins.UpdateWorldMapPins(horizon)
  MapPins.UpdateMinimapPin(wp)
end

-- Shared minimap projection (fix pass 35): the world-distance
-- math the centroid pin has always used, factored out so the
-- spawn dots and the partner dot project identically,
-- including rotateMinimap handling. Returns the unclamped
-- pixel offset and the minimap radius, or nil when the target
-- cannot be projected from the player's position.
local function minimapOffset(pos, zoneId, x, y)
  if pos == nil or FG.ApiCompat == nil then return nil end
  local dist, dNorth, dWest = FG.ApiCompat.GetWorldDistanceAndVector(
    pos.zoneId, pos.x, pos.y, zoneId, x, y)
  if dist == nil or dNorth == nil or dWest == nil then return nil end
  local mmRadius = (Minimap.GetWidth and Minimap:GetWidth() or 140) * 0.46
  -- View radius (fix pass 39, intake R10): read live at
  -- projection time through ApiCompat, never cached, so a
  -- zoom change reprojects on the next refresh; Init polls
  -- UpdateMinimapPin on every position poll, which is the
  -- module's update loop. The old hardcoded 150 stays as the
  -- fallback when no radius surface reads.
  local viewYards = 150
  if FG.ApiCompat ~= nil
      and type(FG.ApiCompat.GetMinimapViewRadius) == "function" then
    local radius = FG.ApiCompat.GetMinimapViewRadius()
    if type(radius) == "number" and radius > 0 then
      viewYards = radius
    end
  end
  local px = (-dWest / viewYards) * mmRadius
  local py = (dNorth / viewYards) * mmRadius
  -- rotateMinimap (fix pass 10): when the client rotates the
  -- minimap with the player, the pin offset rotates by the
  -- player's facing around the minimap centre, so the pin
  -- stays over the waypoint on the rotated map. The rotation
  -- preserves the offset length, so clamping is unaffected.
  -- Facing uses the same convention as the Arrow: angle 0 is
  -- north, positive toward west.
  if type(GetCVar) == "function" and GetCVar("rotateMinimap") == "1" then
    local facing = nil
    if FG.ApiCompat and FG.ApiCompat.GetPlayerFacing then
      facing = FG.ApiCompat.GetPlayerFacing()
    elseif type(GetPlayerFacing) == "function" then
      facing = GetPlayerFacing()
    end
    if type(facing) == "number" then
      local cosF, sinF = math.cos(facing), math.sin(facing)
      px, py = px * cosF + py * sinF, -px * sinF + py * cosF
    end
  end
  return px, py, mmRadius
end

local function clampToRadius(px, py, mmRadius)
  local r = math.sqrt(px * px + py * py)
  if r > mmRadius then
    px = px * (mmRadius / r)
    py = py * (mmRadius / r)
  end
  return px, py
end

-- Minimap spawn dots for the current step (fix pass 35, item
-- 3). Unlike the centroid pin, a dot whose unclamped offset
-- exceeds the minimap radius hides instead of clamping to the
-- edge: an edge-clamped spawn dot would claim a direction the
-- spawn is not in. Returns true when at least one dot drew.
local function updateMinimapSpawnDots(pos)
  local drawn = false
  local spawns = nil
  local step = nil
  if showSpawnDotsEnabled() and pos ~= nil then
    local init = FG.Init
    local horizon = init and init.committedHorizon
    step = horizon and horizon.currentStep
    if step ~= nil then spawns = MapPins.StepSpawns(step) end
  end
  for i = 1, #minimapDots do
    local dot = minimapDots[i]
    local sp = spawns and spawns[i]
    local placed = false
    if sp ~= nil and step ~= nil then
      local px, py, mmRadius = minimapOffset(pos, step.zoneId, sp.x, sp.y)
      if px ~= nil then
        local r = math.sqrt(px * px + py * py)
        if r <= mmRadius then
          dot:ClearAllPoints()
          dot:SetPoint("CENTER", Minimap, "CENTER", px, py)
          dot:Show()
          placed = true
          drawn = true
        end
      end
    end
    if not placed then dot:Hide() end
  end
  return drawn
end

-- Minimap partner dot (fix pass 35, item 4): projected like
-- the centroid pin, clamped to the edge, and only when the
-- partner is in the player's own zone.
local function updatePartnerMinimapPin(pos)
  if partnerMinimapPin == nil then return end
  local ps = nil
  if showPartnerPinEnabled() then ps = partnerPosition() end
  if ps == nil or pos == nil or ps.zoneId ~= pos.zoneId then
    partnerMinimapPin:Hide()
    return
  end
  local px, py, mmRadius = minimapOffset(pos, ps.zoneId, ps.x, ps.y)
  if px == nil then
    partnerMinimapPin:Hide()
    return
  end
  px, py = clampToRadius(px, py, mmRadius)
  partnerMinimapPin:ClearAllPoints()
  partnerMinimapPin:SetPoint("CENTER", Minimap, "CENTER", px, py)
  partnerMinimapPin:Show()
end

function MapPins.UpdateMinimapPin(wp)
  if minimapPin == nil or Minimap == nil then return end
  ensureMinimapExtras()
  local init = FG.Init
  local pos = init and init.lastPlayerPos
  local dotsDrawn = updateMinimapSpawnDots(pos)
  updatePartnerMinimapPin(pos)
  if wp == nil or pos == nil or FG.ApiCompat == nil then
    minimapPin:Hide()
    return
  end
  local px, py, mmRadius = minimapOffset(pos, wp.zoneId, wp.x, wp.y)
  if px == nil then
    minimapPin:Hide()
    return
  end
  -- Spawn dots drawn for the current step replace the single
  -- centroid pin (fix pass 35, item 3): both would sit on the
  -- same objective and the dots carry strictly more position.
  if dotsDrawn then
    minimapPin:Hide()
    return
  end
  px, py = clampToRadius(px, py, mmRadius)
  minimapPin:ClearAllPoints()
  minimapPin:SetPoint("CENTER", Minimap, "CENTER", px, py)
  minimapPin:Show()
end

function MapPins.UpdateWorldMapPins(horizon)
  if #worldPins == 0 or WorldMapFrame == nil or not WorldMapFrame:IsShown() then
    return
  end
  ensureWorldExtras()
  local mapId = WorldMapFrame.GetMapID and WorldMapFrame:GetMapID() or nil
  local areaId = (FG.ApiCompat and mapId) and FG.ApiCompat.UiMapToArea(mapId) or nil
  local steps = {}
  if horizon and horizon.currentStep then steps[1] = horizon.currentStep end
  if horizon and horizon.nextSteps then
    for i = 1, math.min(#horizon.nextSteps, 4) do
      steps[#steps + 1] = horizon.nextSteps[i]
    end
  end

  local alsoHereSet = {}
  if horizon and horizon.currentStep and type(horizon.currentStep.alsoHere) == "table" then
    for ai = 1, #horizon.currentStep.alsoHere do
      local entry = horizon.currentStep.alsoHere[ai]
      if entry and entry.questId then
        alsoHereSet[entry.questId] = true
      end
    end
  end

  local canvas = WorldMapFrame.ScrollContainer.Child
  local w = canvas and canvas:GetWidth() or 0
  local h = canvas and canvas:GetHeight() or 0
  local goldCol = accentColor()
  local blueCol = pinBlueColor()
  -- The current step's pin follows the live block pick
  -- (corrective pass 6, DR-R5-05): pin 1 is the one pin with a
  -- live resolution behind it. Pins 2 to 5 are upcoming steps;
  -- no pick exists for them, so they keep their step
  -- coordinates by design.
  local currentPick = nil
  if steps[1] ~= nil and FG.Viewer ~= nil
      and type(FG.Viewer.ResolveBlockPick) == "function" then
    local init = FG.Init
    currentPick = FG.Viewer.ResolveBlockPick(steps[1],
      init and init.lastSnapshot)
  end
  for i = 1, 5 do
    local pin = worldPins[i]
    local s = steps[i]
    local pinX = s ~= nil and s.x or nil
    local pinY = s ~= nil and s.y or nil
    local pinName = s ~= nil and s.targetName or nil
    if i == 1 and currentPick ~= nil
        and currentPick.zoneId == s.zoneId then
      pinX, pinY, pinName = currentPick.x, currentPick.y,
        currentPick.name
    end
    if s ~= nil and areaId ~= nil and s.zoneId == areaId
        and pinX ~= nil and pinY ~= nil and w > 0 and h > 0 then
      pin:ClearAllPoints()
      pin:SetPoint("CENTER", canvas, "TOPLEFT", (pinX / 100) * w, -(pinY / 100) * h)
      local coLocated = (i > 1 and alsoHereSet[s.questId] == true)
      pin.tooltipText = string.format("[%d] %s %s%s", i,
        pinName or "Step", stepKindLabel(s.stepKind),
        coLocated and " [Also here]" or "")
      if pin.tex ~= nil and type(pin.tex.SetVertexColor) == "function" then
        if i == 1 or coLocated then
          pin.tex:SetVertexColor(goldCol[1], goldCol[2], goldCol[3], goldCol[4] or 1)
        else
          pin.tex:SetVertexColor(blueCol[1], blueCol[2], blueCol[3], blueCol[4] or 0.85)
        end
      end
      if pin.badge ~= nil then pin.badge:SetText(tostring(i)) end
      -- Stored for the OnMouseUp click wiring (fix pass 35,
      -- item 2); cleared in the hide branch below.
      pin.questId = s.questId
      pin:Show()
    else
      pin.questId = nil
      pin:Hide()
    end
  end

  updateWorldSpawnDots(steps[1], areaId, canvas, w, h)
  updatePartnerWorldPin(areaId, canvas, w, h)
end

-- World spawn dots and area circle for the current step only
-- (fix pass 35, item 3). Up to 10 spawns draw one dot each;
-- more than that draws a single circle covering the spawn
-- spread instead, since a dozen overlapping dots read as a
-- blob anyway.
updateWorldSpawnDots = function(currentStep, areaId, canvas, w, h)
  for i = 1, #spawnDots do spawnDots[i]:Hide() end
  if spawnCircle ~= nil then spawnCircle:Hide() end
  if #spawnDots == 0 then return end
  if not showSpawnDotsEnabled() then return end
  if currentStep == nil or areaId == nil
      or currentStep.zoneId ~= areaId or w <= 0 or h <= 0 then
    return
  end
  local spawns = MapPins.StepSpawns(currentStep)
  if spawns == nil then return end
  if #spawns <= 10 then
    for i = 1, #spawns do
      local dot = spawnDots[i]
      local sp = spawns[i]
      dot:ClearAllPoints()
      dot:SetPoint("CENTER", canvas, "TOPLEFT",
        (sp.x / 100) * w, -(sp.y / 100) * h)
      dot:Show()
    end
  elseif spawnCircle ~= nil then
    local minX, maxX = math.huge, -math.huge
    local minY, maxY = math.huge, -math.huge
    local sumX, sumY = 0, 0
    for i = 1, #spawns do
      local sp = spawns[i]
      if sp.x < minX then minX = sp.x end
      if sp.x > maxX then maxX = sp.x end
      if sp.y < minY then minY = sp.y end
      if sp.y > maxY then maxY = sp.y end
      sumX = sumX + sp.x
      sumY = sumY + sp.y
    end
    -- Diameter from the max spread in percent units, mapped
    -- to one pixel dimension (fix pass 37, intake G3): the
    -- QuestBlob texture is square, so sizing per axis from the
    -- percent diameter stretched it into an oval on the wider
    -- than tall canvas. Derive the pixel size from the canvas
    -- width axis and use it for both width and height, so the
    -- texture renders square in pixels.
    local diam = math.max(maxX - minX, maxY - minY)
    local pixelDiam = (diam / 100) * w
    spawnCircle:SetSize(pixelDiam, pixelDiam)
    spawnCircle:ClearAllPoints()
    spawnCircle:SetPoint("CENTER", canvas, "TOPLEFT",
      (sumX / #spawns / 100) * w, -(sumY / #spawns / 100) * h)
    spawnCircle:Show()
  end
end

-- World partner pin (fix pass 35, item 4): shown when the
-- displayed area is the partner's zone.
updatePartnerWorldPin = function(areaId, canvas, w, h)
  if partnerWorldPin == nil then return end
  local ps = nil
  if showPartnerPinEnabled() then ps = partnerPosition() end
  if ps == nil or areaId == nil or ps.zoneId ~= areaId
      or w <= 0 or h <= 0 then
    partnerWorldPin:Hide()
    return
  end
  partnerWorldPin:ClearAllPoints()
  partnerWorldPin:SetPoint("CENTER", canvas, "TOPLEFT",
    (ps.x / 100) * w, -(ps.y / 100) * h)
  partnerWorldPin.tooltipText = ps.name or "Partner"
  partnerWorldPin:Show()
end

if type(FG) == "table" then
  FG.MapPins = MapPins
end

return MapPins
