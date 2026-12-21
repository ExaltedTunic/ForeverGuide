-- TaxiHighlight: on the open taxi map, name the active route's
-- flight destination and pulse the presented node button that
-- matches it (fix pass 20, item 2). Highlighting is the default
-- and stays display only, and the module stays silent whenever
-- the active leg is not a flight, the destination node cannot
-- be resolved, or the taxi UI is not there to annotate.
--
-- Fix pass 36 supersedes the fp20 exclusion ("never takes the
-- flight") for one opt-in case: when the Auto-Take Highlighted
-- Flight setting (ForeverGuideDB.autoTakeFlight) is on, the module takes the resolved destination
-- node through ApiCompat.TakeTaxiNodeByIndex. The setting
-- defaults off, shift-pause suppresses the take, and the
-- highlight display itself is unchanged either way. Fix pass
-- 42 narrows the purchase further: it buys only an exact or
-- unique-zone destination, honors the global automation
-- pause, and stays silent when the Shift reader is missing.

local _, FG = ...
local TaxiHighlight = {}

local mapOpen = false
local pulseElapsed = 0
local overlayButton = nil

-- Vertex and label colour from the Theme Accent token, with
-- the token's own values as fallback when no theme is loaded
-- (headless harnesses that stub FG without a Theme), mirroring
-- the MapPins helper of the same name.
local function accentColor()
  local accent = FG.Theme and FG.Theme.Colors
    and FG.Theme.Colors.Accent
  if accent ~= nil then return accent end
  return { 1.00, 0.82, 0.30, 1.00 }
end

local function hideDisplay()
  if TaxiHighlight.label ~= nil
      and type(TaxiHighlight.label.Hide) == "function" then
    TaxiHighlight.label:Hide()
  end
  if TaxiHighlight.overlay ~= nil
      and type(TaxiHighlight.overlay.Hide) == "function" then
    TaxiHighlight.overlay:Hide()
  end
end

-- The destination travel node for a flight leg: a shipped
-- flight node in the leg's destination zone whose coordinates
-- match the leg's endpoint within 0.5, else the nearest flight
-- node in that zone, else nil (the zone has none).
local function destinationNode(leg)
  local travel = type(FG) == "table" and FG.Data
    and FG.Data.travel or nil
  local nodes = type(travel) == "table" and travel.nodes or nil
  if type(nodes) ~= "table" then return nil end
  if leg.toZoneId == nil then return nil end
  local tx = type(leg.toX) == "number" and leg.toX or nil
  local ty = type(leg.toY) == "number" and leg.toY or nil
  local nearest, nearestDist = nil, nil
  local anyInZone = nil
  for _, node in pairs(nodes) do
    if type(node) == "table" and node.kind == "flight"
        and node.zone_id == leg.toZoneId then
      if anyInZone == nil then anyInZone = node end
      if tx ~= nil and ty ~= nil
          and type(node.x) == "number" and type(node.y) == "number" then
        local dx = node.x - tx
        local dy = node.y - ty
        if math.abs(dx) <= 0.5 and math.abs(dy) <= 0.5 then
          return node
        end
        local dist = dx * dx + dy * dy
        if nearestDist == nil or dist < nearestDist then
          nearest, nearestDist = node, dist
        end
      end
    end
  end
  if nearest ~= nil then return nearest end
  return anyInZone
end

-- The destination node for the AUTO-TAKE path only (fix pass
-- 42, cluster C): a purchase may not ride the display
-- resolver's guesses, so this returns a node only on an exact
-- coordinate match (within 0.5, the display resolver's own
-- tolerance) or when the destination zone holds exactly one
-- flight node. A nearest guess, or an arbitrary node in a
-- multi-node zone when the leg carries no endpoint, returns
-- nil and the auto-take stays silent. The display highlight
-- above keeps its nearest fallback unchanged.
local function autoTakeNode(leg)
  local travel = type(FG) == "table" and FG.Data
    and FG.Data.travel or nil
  local nodes = type(travel) == "table" and travel.nodes or nil
  if type(nodes) ~= "table" then return nil end
  if leg.toZoneId == nil then return nil end
  local tx = type(leg.toX) == "number" and leg.toX or nil
  local ty = type(leg.toY) == "number" and leg.toY or nil
  local sole, count = nil, 0
  for _, node in pairs(nodes) do
    if type(node) == "table" and node.kind == "flight"
        and node.zone_id == leg.toZoneId then
      count = count + 1
      sole = node
      if tx ~= nil and ty ~= nil
          and type(node.x) == "number" and type(node.y) == "number"
          and math.abs(node.x - tx) <= 0.5
          and math.abs(node.y - ty) <= 0.5 then
        return node
      end
    end
  end
  if count == 1 then return sole end
  return nil
end

local function ensureLabel(taxiFrame)
  if TaxiHighlight.label ~= nil then return TaxiHighlight.label end
  local label = nil
  local theme = type(FG) == "table" and FG.Theme or nil
  if theme ~= nil and type(theme.CreateLabel) == "function"
      and type(taxiFrame.CreateFontString) == "function" then
    label = theme.CreateLabel(taxiFrame, 12, accentColor(), "CENTER")
  elseif type(taxiFrame.CreateFontString) == "function" then
    label = taxiFrame:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    if label ~= nil and type(label.SetTextColor) == "function" then
      local accent = accentColor()
      label:SetTextColor(accent[1], accent[2], accent[3],
        accent[4] or 1)
    end
  end
  TaxiHighlight.label = label
  return label
end

local function showLabel(taxiFrame, node)
  if taxiFrame == nil then return end
  local label = ensureLabel(taxiFrame)
  if label == nil then return end
  if type(label.SetText) == "function" then
    label:SetText(string.format("ForeverGuide: Fly to %s",
      tostring(node.name or "")))
  end
  if type(label.SetPoint) == "function" then
    label:SetPoint("BOTTOM", taxiFrame, "BOTTOM", 0, 14)
  end
  if type(label.Show) == "function" then label:Show() end
end

local function showOverlay(button)
  if button == nil or type(button.CreateTexture) ~= "function" then
    return
  end
  -- One overlay texture for the module's lifetime (Gemini
  -- pass C, G13): WoW texture objects are never garbage
  -- collected, so the previous shape, a fresh texture on
  -- every highlighted-button change, orphaned a texture on
  -- the old button each time the destination changed. The
  -- texture is created once, on the first button that needs
  -- it, and reparented to the current button when the
  -- highlight moves (SetParent and ClearAllPoints are the
  -- pinned catalog's SimpleScriptRegion methods; SetAllPoints
  -- re-anchors it over the new button).
  local tex = TaxiHighlight.overlay
  if tex == nil then
    tex = button:CreateTexture(nil, "OVERLAY")
    if tex == nil then return end
    if type(tex.SetTexture) == "function" then
      tex:SetTexture("Interface\\Buttons\\WHITE8x8")
    end
    if type(tex.SetVertexColor) == "function" then
      local accent = accentColor()
      tex:SetVertexColor(accent[1], accent[2], accent[3],
        accent[4] or 1)
    end
    if type(tex.SetBlendMode) == "function" then
      tex:SetBlendMode("ADD")
    end
    TaxiHighlight.overlay = tex
    overlayButton = nil
  end
  if overlayButton ~= button then
    if type(tex.SetParent) == "function" then
      tex:SetParent(button)
    end
    if type(tex.ClearAllPoints) == "function" then
      tex:ClearAllPoints()
    end
    if type(tex.SetAllPoints) == "function" then
      tex:SetAllPoints(button)
    end
    overlayButton = button
  end
  if type(tex.Show) == "function" then
    tex:Show()
  end
end

-- The event frame's visibility follows the taxi map (Gemini
-- pass C, G16): hidden while the map is closed, so the client
-- dispatches no OnUpdate to it outside flight masters, and
-- shown while it is open, where the pulse needs the dispatch.
-- Event delivery is not gated on visibility, so the hidden
-- frame still receives the TAXIMAP_OPENED that shows it.
local function setEventFrameShown(shown)
  local frame = TaxiHighlight.frame
  if frame == nil then return end
  if shown and type(frame.Show) == "function" then
    frame:Show()
  elseif not shown and type(frame.Hide) == "function" then
    frame:Hide()
  end
end

function TaxiHighlight.OnTaxiMapOpened()
  mapOpen = true
  pulseElapsed = 0
  setEventFrameShown(true)
  hideDisplay()
  -- Fix pass 36: the destination node and its taxi index are
  -- resolved unconditionally, before the display gate, because
  -- the opt-in auto-take below needs the index even when the
  -- highlight display is turned off. The label and overlay stay
  -- strictly gated on showTaxiHighlight, exactly as before.
  local init = type(FG) == "table" and FG.Init or nil
  local route = type(init) == "table" and init.activeRoute or nil
  if type(route) ~= "table" then return end
  local leg = route.activeLeg
  if leg == nil and type(route.legs) == "table"
      and route.activeLegIndex ~= nil then
    leg = route.legs[route.activeLegIndex]
  end
  if type(leg) ~= "table" or leg.kind ~= "flight" then return end
  local node = destinationNode(leg)
  if node == nil then return end
  local api = type(FG) == "table" and FG.ApiCompat or nil
  local idx = nil
  if api ~= nil and type(api.GetTaxiNodeIndexForNode) == "function" then
    idx = api.GetTaxiNodeIndexForNode(node)
  end
  local showDisplay = not (type(ForeverGuideDB) == "table"
    and ForeverGuideDB.showTaxiHighlight == false)
  if showDisplay then
    showLabel(_G.TaxiFrame, node)
    if idx ~= nil then
      showOverlay(_G["TaxiButton" .. tostring(idx)])
    end
  end
  -- Opt-in auto-take (fix pass 36): with the setting on and
  -- shift not held, take the resolved flight programmatically.
  -- Fix pass 42, cluster C: the purchase resolves its node
  -- through autoTakeNode (exact match or unique zone node,
  -- never the display guess), honors the global autoDisabled
  -- pause like every sibling automation, and fails closed
  -- when the Shift reader is unavailable, because the action
  -- spends money and an unread pause state is not consent.
  if type(ForeverGuideDB) == "table"
      and ForeverGuideDB.autoTakeFlight == true
      and ForeverGuideDB.autoDisabled ~= true
      and api ~= nil
      and type(api.TakeTaxiNodeByIndex) == "function"
      and type(api.IsShiftPaused) == "function"
      and api.IsShiftPaused() ~= true then
    local takeNode = autoTakeNode(leg)
    local takeIdx = nil
    if takeNode ~= nil
        and type(api.GetTaxiNodeIndexForNode) == "function" then
      -- Fix pass 45 (intake P1.5): the auto-take lookup is
      -- REACHABLE only, so the purchase can never fire on the
      -- CURRENT node under the player or a DISTANT undiscovered
      -- node. The display lookup above keeps the broader match.
      takeIdx = api.GetTaxiNodeIndexForNode(takeNode,
        { reachableOnly = true })
    end
    if takeIdx ~= nil then
      api.TakeTaxiNodeByIndex(takeIdx)
    end
  end
end

function TaxiHighlight.OnTaxiMapClosed()
  mapOpen = false
  pulseElapsed = 0
  hideDisplay()
  setEventFrameShown(false)
end

-- The module's own event frame: Init's dispatcher is not
-- touched. Created at load when the frame factory is there;
-- every handler re-reads the live globals defensively, so a
-- missing taxi UI is a silent no-op.
local function ensureFrame()
  if TaxiHighlight.frame ~= nil then return TaxiHighlight.frame end
  if type(CreateFrame) ~= "function" then return nil end
  local frame = CreateFrame("Frame", "ForeverGuideTaxiHighlightFrame")
  if frame == nil then return nil end
  if type(frame.RegisterEvent) == "function" then
    frame:RegisterEvent("TAXIMAP_OPENED")
    frame:RegisterEvent("TAXIMAP_CLOSED")
  end
  if type(frame.SetScript) == "function" then
    frame:SetScript("OnEvent", function(_, event)
      if event == "TAXIMAP_OPENED" then
        TaxiHighlight.OnTaxiMapOpened()
      elseif event == "TAXIMAP_CLOSED" then
        TaxiHighlight.OnTaxiMapClosed()
      end
    end)
    frame:SetScript("OnUpdate", function(_, elapsed)
      if not mapOpen then return end
      local overlay = TaxiHighlight.overlay
      if overlay == nil then return end
      if type(overlay.IsShown) == "function"
          and not overlay:IsShown() then
        return
      end
      pulseElapsed = pulseElapsed + (elapsed or 0)
      if type(overlay.SetAlpha) == "function" then
        overlay:SetAlpha(0.5 + 0.25 * math.sin(pulseElapsed * 4))
      end
    end)
  end
  -- The map starts closed, so the frame starts hidden (Gemini
  -- pass C, G16); the first TAXIMAP_OPENED shows it again
  -- through OnTaxiMapOpened.
  if type(frame.Hide) == "function" then
    frame:Hide()
  end
  TaxiHighlight.frame = frame
  return frame
end

ensureFrame()

if type(FG) == "table" then
  FG.TaxiHighlight = TaxiHighlight
end

return TaxiHighlight
