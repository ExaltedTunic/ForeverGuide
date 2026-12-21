-- Theme: ForeverGuide's design tokens and widget constructors.
--
-- Design pass 2 (DESIGNCHANGES): every surface is drawn in
-- EllesmereUI's own grammar, so the guide sits inside the
-- owner's interface instead of on top of it. Flat surfaces in
-- one warm near-black tint at a few lightnesses, 1px hairline
-- borders, warm white text in three tiers, and one accent. No
-- sheens, glows, coloured fills, or coloured side bars.
--
-- The values are EllesmereUI's: its panel colour (#120F0C), its
-- white-alpha borders, its Forever accent (#DCA77F soft bronze),
-- and its quest tracker's focus colour (#DE40FF) for pins, the
-- one thing the guide marks the way the tracker marks a focused
-- quest. When EllesmereUI is loaded and the Match EllesmereUI
-- setting is on (the default), the live accent and the global
-- font and outline are read from EllesmereUI itself, so the
-- player's own theme carries into the guide. Without it the
-- defaults below already match EllesmereUI's Forever look.

local _, FG = ...
local Theme = {}

Theme.FALLBACK_FONT = "Fonts\\FRIZQT__.TTF"

-- Type scale. Nothing the player reads drops below Meta.
Theme.FontSize = {
  Meta = 11,    -- secondary facts: counts, timings, captions
  Body = 12,    -- rows, controls, explanatory copy
  Heading = 13, -- panel and section titles
  Title = 15,   -- the current step's action line
}

local DEFAULT_ACCENT = { 0.863, 0.655, 0.498 } -- #DCA77F
local PIN = { 0.871, 0.251, 1.000 }            -- #DE40FF
local PANEL = { 0.069, 0.058, 0.047 }          -- #120F0C
local WHITE = { 1, 1, 1 }

-- Linear blend from base toward c by t (0 = base, 1 = c).
local function mix(c, base, t)
  return {
    base[1] + (c[1] - base[1]) * t,
    base[2] + (c[2] - base[2]) * t,
    base[3] + (c[3] - base[3]) * t,
  }
end

local function rgba(c, a)
  return { c[1], c[2], c[3], a }
end

local function setInPlace(t, c, a)
  t[1], t[2], t[3] = c[1], c[2], c[3]
  if a ~= nil then t[4] = a end
end

Theme.Colors = {
  -- Surfaces: one warm tint at several lightnesses.
  BgDark       = { 0.069, 0.058, 0.047, 0.94 }, -- panel
  BgHeader     = { 0.050, 0.042, 0.034, 0.97 }, -- header and footer bands
  BgCard       = { 0.098, 0.088, 0.079, 0.96 }, -- raised section, control rest
  BgRowAlt     = { 0.083, 0.072, 0.062, 0.94 }, -- alternate list row
  BgHover      = { 0.142, 0.130, 0.118, 0.98 }, -- control hover
  BgRowHover   = { 0.122, 0.111, 0.100, 0.96 }, -- list row hover
  BgWell       = { 0.030, 0.023, 0.018, 0.92 }, -- recessed track: progress, XP

  -- Borders: white hairlines at EllesmereUI's alphas, black for
  -- the outer edge of a floating frame.
  BorderPanel  = { 0.000, 0.000, 0.000, 1.00 },
  Border       = { 1.000, 1.000, 1.000, 0.10 },
  BorderSubtle = { 1.000, 1.000, 1.000, 0.06 },
  BorderStrong = { 1.000, 1.000, 1.000, 0.22 }, -- control outline
  BorderHover  = { 1.000, 1.000, 1.000, 0.38 },
  BorderNone   = { 0.000, 0.000, 0.000, 0.00 },

  -- Accent family (rewritten in place by applyAccent below).
  Accent       = { 0, 0, 0, 1 },
  AccentLabel  = { 0, 0, 0, 1 },
  AccentBg     = { 0, 0, 0, 0.96 },
  AccentHover  = { 0, 0, 0, 0.98 },
  BorderAccent = { 0, 0, 0, 0.60 },
  BorderCard   = { 0, 0, 0, 0.45 },
  Highlight    = { 0, 0, 0, 0.18 },
  XpBarGold    = { 0, 0, 0, 0.85 },

  -- Pins: EllesmereUI's tracker focus colour. The key keeps its
  -- historical name; it is no longer orange.
  PinOrange    = rgba(PIN, 1.00),
  BorderPin    = rgba(PIN, 0.70),
  PinLabel     = rgba(mix(WHITE, PIN, 0.45), 1.00),
  PinBg        = rgba(mix(PIN, PANEL, 0.16), 0.96),
  PinHover     = rgba(mix(PIN, PANEL, 0.24), 0.98),
  PinBlue      = { 0.420, 0.760, 0.980, 0.90 }, -- partner position on maps

  -- Text tiers: warm white, as EllesmereUI's white-alpha text
  -- reads over its panel, lifted a step for glance reading.
  TextMain     = { 0.925, 0.918, 0.906, 1.00 },
  TextNeutral  = { 0.870, 0.862, 0.850, 1.00 },
  TextSoft     = { 0.800, 0.788, 0.770, 1.00 },
  TextMuted    = { 0.670, 0.658, 0.642, 1.00 },
  TextSlate    = { 0.560, 0.548, 0.532, 1.00 },
  White        = { 1.000, 1.000, 1.000, 1.00 },

  -- Status.
  Green        = { 0.420, 0.800, 0.460, 1.00 },
  GreenBg      = rgba(mix({ 0.420, 0.800, 0.460 }, PANEL, 0.16), 0.96),
  Red          = { 0.902, 0.376, 0.353, 1.00 },
  RedBg        = rgba(mix({ 0.902, 0.376, 0.353 }, PANEL, 0.20), 0.96),
  RedLabel     = { 1.000, 0.620, 0.580, 1.00 }, -- label on RedBg, 7:1
  Blue         = { 0.600, 0.740, 0.900, 1.00 },
  XpBarRested  = { 0.420, 0.620, 0.960, 0.90 },

  -- Classic quest difficulty colours: game semantics, the same
  -- set EllesmereUI uses for level text on this client.
  DiffGray     = { 0.580, 0.600, 0.640, 1.00 },
  DiffGreen    = { 0.320, 0.860, 0.420, 1.00 },
  DiffYellow   = { 0.980, 0.860, 0.280, 1.00 },
  DiffOrange   = { 1.000, 0.560, 0.200, 1.00 },
  DiffRed      = { 0.960, 0.340, 0.340, 1.00 },
}

-- Aliases share the accent table, so an accent change reaches
-- them too. Step kinds no longer carry their own hues: the step
-- icon says what kind a step is, and colour is kept for the
-- accent, pins, and status.
do
  local C = Theme.Colors
  C.Gold = C.Accent
  C.StepTurnIn = C.Accent
  C.StepAccept = C.Accent
  C.StepKill = C.Accent
  C.StepCollect = C.Accent
  C.StepUse = C.Accent
  C.StepInteract = C.Accent
  C.StepTravel = C.Accent
end

-- Widgets that may carry accent colors (design pass 2). WoW
-- widgets take numeric colors, not references to these tables, so
-- an accent change (EllesmereUI resolves a saved accent at
-- PLAYER_LOGIN, after this addon has drawn its frames, and the
-- player can change it live) is pushed out by RepaintAccent. Weak
-- keys: a released widget is never kept alive by the registry.
local trackedLabels = setmetatable({}, { __mode = "k" })
local trackedBackdrops = setmetatable({}, { __mode = "k" })
local trackedTextures = setmetatable({}, { __mode = "k" })
local trackedRules = setmetatable({}, { __mode = "k" })

-- The accent tables are mutated in place, never replaced, so this
-- identity set stays valid for the session.
local ACCENT_FAMILY = nil
local function accentFamily()
  if ACCENT_FAMILY == nil then
    local C = Theme.Colors
    ACCENT_FAMILY = {
      [C.Accent] = true, [C.AccentLabel] = true, [C.AccentBg] = true,
      [C.AccentHover] = true, [C.BorderAccent] = true, [C.BorderCard] = true,
      [C.Highlight] = true, [C.XpBarGold] = true,
    }
  end
  return ACCENT_FAMILY
end

-- Record a label drawn in an accent color, so RepaintAccent can
-- follow an accent change. Labels never drawn in the accent are
-- not recorded, so a neutral label is never repainted even when a
-- custom accent happens to equal a neutral tone.
function Theme.TrackAccentLabel(fs, color)
  if fs == nil or color == nil then return end
  local C = Theme.Colors
  -- The role is recorded, not inferred from RGB later: with a
  -- white accent, Accent and AccentLabel are the same color.
  if color == C.AccentLabel then
    fs._fgAccentRole = "AccentLabel"
  elseif color == C.Accent then
    fs._fgAccentRole = "Accent"
  else
    return
  end
  trackedLabels[fs] = true
end

local function sameColor(r, g, b, c)
  return type(r) == "number" and type(g) == "number" and type(b) == "number"
    and math.abs(r - c[1]) < 0.01 and math.abs(g - c[2]) < 0.01
    and math.abs(b - c[3]) < 0.01
end

-- Record a texture painted with a Theme color table (accent rules,
-- the checkbox fill, row progress tints) so RepaintAccent can redo it.
function Theme.TrackTexture(tex, color, alpha)
  if tex == nil then return end
  tex._fgColor = color
  tex._fgAlpha = alpha
  trackedTextures[tex] = true
end

-- Repaint everything drawn from the accent family. A recorded
-- label is repainted only while it still shows the previous accent
-- value, so a label a caller has since recolored (a paused button,
-- a corpse-run arrow title) keeps its own color.
local function repaintAccent(old)
  local family = accentFamily()
  local C = Theme.Colors
  for frame in pairs(trackedBackdrops) do
    if family[frame._fgBg] or family[frame._fgBd] then
      pcall(Theme.ApplyBackdrop, frame, frame._fgBg, frame._fgBd, frame._fgIgnore)
    end
  end
  for tex in pairs(trackedTextures) do
    local c = tex._fgColor
    if family[c] and type(tex.SetColorTexture) == "function" then
      pcall(tex.SetColorTexture, tex, c[1], c[2], c[3], tex._fgAlpha or c[4] or 1)
    end
  end
  for fs in pairs(trackedLabels) do
    local role = fs._fgAccentRole
    if role ~= nil and type(fs.GetTextColor) == "function" then
      local r, g, b, a = fs:GetTextColor()
      if sameColor(r, g, b, old[role]) then
        local c = C[role]
        fs:SetTextColor(c[1], c[2], c[3], a or 1)
      end
    end
  end
end

function Theme.RepaintAccent(old)
  local api = FG and FG.ApiCompat
  if api ~= nil and type(api.RunOutOfCombat) == "function" then
    -- Backdrops of secure buttons are repainted too, so the pass
    -- waits for combat to end like every other layout write.
    api.RunOutOfCombat("theme_accent_repaint", function() repaintAccent(old) end)
  else
    repaintAccent(old)
  end
end

local function applyAccent(r, g, b)
  local C = Theme.Colors
  local acc = { r, g, b }
  setInPlace(C.Accent, acc, 1)
  setInPlace(C.AccentLabel, mix(WHITE, acc, 0.35), 1)
  setInPlace(C.AccentBg, mix(acc, PANEL, 0.20))
  setInPlace(C.AccentHover, mix(acc, PANEL, 0.28))
  setInPlace(C.BorderAccent, acc)
  setInPlace(C.BorderCard, acc)
  setInPlace(C.Highlight, acc)
  setInPlace(C.XpBarGold, acc)
end

-- EllesmereUI, when it is loaded, its saved variables exist,
-- and the player has not turned matching off. Its saved
-- variables are checked first because its font helpers create
-- that table on first call when it is missing.
local function ellesmere()
  if type(ForeverGuideDB) == "table" and ForeverGuideDB.matchEllesmere == false then
    return nil
  end
  local eui = rawget(_G, "EllesmereUI")
  if type(eui) ~= "table" or type(rawget(_G, "EllesmereUIDB")) ~= "table" then
    return nil
  end
  return eui
end

function Theme.EllesmereLoaded()
  local eui = rawget(_G, "EllesmereUI")
  return type(eui) == "table" and type(rawget(_G, "EllesmereUIDB")) == "table"
end

-- Bring the accent in line with EllesmereUI's live accent, or
-- with the default when it is absent or matching is off.
-- Returns true when the accent changed. Cheap enough to call on
-- every Viewer refresh: EllesmereUI recolours its accent table in
-- place when the player picks a new one.
function Theme.SyncExternalStyle()
  local r, g, b = DEFAULT_ACCENT[1], DEFAULT_ACCENT[2], DEFAULT_ACCENT[3]
  local eui = ellesmere()
  local eg = eui and eui.ELLESMERE_GREEN
  if type(eg) == "table" and type(eg.r) == "number"
      and type(eg.g) == "number" and type(eg.b) == "number" then
    r, g, b = eg.r, eg.g, eg.b
  end
  local acc = Theme.Colors.Accent
  if Theme._accentSynced and acc[1] == r and acc[2] == g and acc[3] == b then
    return false
  end
  local first = not Theme._accentSynced
  local old = {
    Accent = { acc[1], acc[2], acc[3] },
    AccentLabel = { Theme.Colors.AccentLabel[1], Theme.Colors.AccentLabel[2],
      Theme.Colors.AccentLabel[3] },
  }
  Theme._accentSynced = true
  applyAccent(r, g, b)
  if not first then Theme.RepaintAccent(old) end
  return true
end

-- EllesmereUI's font getters create its saved font settings when
-- they are missing, so they are only called once EllesmereUI has
-- created them itself; until then the local fallback stands.
local function ellesmereFonts()
  local eui = ellesmere()
  if eui == nil then return nil end
  local db = rawget(_G, "EllesmereUIDB")
  if type(db) ~= "table" or type(db.fonts) ~= "table" then return nil end
  return eui
end

-- The font every label uses: EllesmereUI's global font when
-- matching, else the client's FRIZQT face.
function Theme.FontPath()
  local eui = ellesmereFonts()
  if eui ~= nil and type(eui.GetFontPath) == "function" then
    local ok, path = pcall(eui.GetFontPath)
    if ok and type(path) == "string" and path ~= "" then return path end
  end
  return Theme.FALLBACK_FONT
end

-- EllesmereUI's global outline flag when matching ("" means its
-- shadow mode, which the GameFontHighlight template supplies).
function Theme.FontFlags()
  local eui = ellesmereFonts()
  if eui ~= nil and type(eui.GetFontOutlineFlag) == "function" then
    local ok, flags = pcall(eui.GetFontOutlineFlag)
    if ok and type(flags) == "string" then return flags end
  end
  return ""
end

-- Set a FontString's face and size, falling back to FRIZQT when
-- the external font fails to load.
function Theme.SetLabelFont(fs, size, fontFlags)
  if fs == nil or type(fs.SetFont) ~= "function" then return end
  local px = size or Theme.FontSize.Body
  local flags = fontFlags or Theme.FontFlags()
  local path = Theme.FontPath()
  local ok, applied = pcall(fs.SetFont, fs, path, px, flags)
  if not ok or applied == false then
    ok, applied = pcall(fs.SetFont, fs, Theme.FALLBACK_FONT, px, flags)
    if not ok or applied == false then
      fs:SetFont(Theme.FALLBACK_FONT, px, "")
    end
  end
end

-- The size, in a frame's own units, of one physical screen pixel,
-- so 1px rules stay one pixel at any UI scale and resolution (the
-- way EllesmereUI snaps its dividers). 1 when the client gives no
-- screen size (headless harnesses).
function Theme.PixelSize(frame)
  local gps = rawget(_G, "GetPhysicalScreenSize")
  if type(gps) ~= "function" or frame == nil
      or type(frame.GetEffectiveScale) ~= "function" then
    return 1
  end
  local _, ph = gps()
  local es = frame:GetEffectiveScale()
  if type(ph) ~= "number" or ph <= 0 or type(es) ~= "number" or es <= 0 then
    return 1
  end
  return 768 / ph / es
end

-- Re-snap a rule texture's thickness to one physical pixel.
function Theme.SnapRule(tex, frame)
  if tex == nil or type(tex.SetHeight) ~= "function" then return end
  tex:SetHeight(Theme.PixelSize(frame))
end

-- Snap a rule now and record it, so ResnapRules can redo every
-- rule after a UI scale change (the Viewer calls it on refresh).
function Theme.TrackRule(tex, frame)
  if tex == nil then return end
  Theme.SnapRule(tex, frame)
  trackedRules[tex] = frame
end

function Theme.ResnapRules()
  for tex, frame in pairs(trackedRules) do
    Theme.SnapRule(tex, frame)
  end
end

Theme.SyncExternalStyle()

Theme.StepIcons = {
  TurnIn   = "Interface\\GossipFrame\\ActiveQuestIcon",
  Accept   = "Interface\\GossipFrame\\AvailableQuestIcon",
  Kill     = "Interface\\Icons\\INV_Sword_04",
  Collect  = "Interface\\Icons\\INV_Misc_Bag_08",
  Use      = "Interface\\Icons\\INV_Potion_51",
  Interact = "Interface\\GossipFrame\\GossipGossipIcon",
  Talk     = "Interface\\GossipFrame\\GossipGossipIcon",
  Explore  = "Interface\\Icons\\INV_Misc_Map_01",
  Travel   = "Interface\\Icons\\Ability_Tracking",
  Hearth   = "Interface\\Icons\\INV_Misc_Rune_01",
  Target   = "Interface\\Icons\\Ability_Hunter_SniperShot",
}

function Theme.StepStyle(stepKind, travelForm, legKind)
  if travelForm or stepKind == "Travel" then
    local icon = (legKind == "hearth") and Theme.StepIcons.Hearth or Theme.StepIcons.Travel
    return Theme.Colors.StepTravel, icon
  end
  if stepKind == "TurnIn" then
    return Theme.Colors.StepTurnIn, Theme.StepIcons.TurnIn
  elseif stepKind == "Accept" then
    return Theme.Colors.StepAccept, Theme.StepIcons.Accept
  elseif stepKind == "Kill" then
    return Theme.Colors.StepKill, Theme.StepIcons.Kill
  elseif stepKind == "Collect" then
    return Theme.Colors.StepCollect, Theme.StepIcons.Collect
  elseif stepKind == "Use" then
    return Theme.Colors.StepUse, Theme.StepIcons.Use
  elseif stepKind == "Explore" then
    return Theme.Colors.StepInteract, Theme.StepIcons.Explore
  end
  return Theme.Colors.StepInteract, Theme.StepIcons.Interact
end

function Theme.CropIcon(tex, inset)
  if tex == nil or type(tex.SetTexCoord) ~= "function" then return end
  local pad = inset or 0.08
  tex:SetTexCoord(pad, 1 - pad, pad, 1 - pad)
end

Theme.Backdrop = {
  bgFile = "Interface\\Buttons\\WHITE8x8",
  edgeFile = "Interface\\Buttons\\WHITE8x8",
  tile = false,
  edgeSize = 1,
  insets = { left = 1, right = 1, top = 1, bottom = 1 },
}

function Theme.GetBgOpacityScale()
  if type(ForeverGuideDB) == "table" and type(ForeverGuideDB.bgAlpha) == "number" then
    local a = ForeverGuideDB.bgAlpha
    if a < 0.80 then a = 0.80 end
    if a > 1.0 then a = 1.0 end
    return a
  end
  return 0.90
end

-- A 1px horizontal accent rule along a frame's top edge. It
-- replaces the 3px coloured side bar of earlier passes: a thick
-- coloured edge reads as decoration, a hairline reads as the
-- EllesmereUI section divider it is borrowed from. The width
-- argument is kept for callers and ignored.
function Theme.AttachAccentBar(frame, _width)
  if frame == nil or type(frame.CreateTexture) ~= "function" then return nil end
  local bar = frame:CreateTexture(nil, "ARTWORK", nil, 2)
  if bar == nil then return nil end
  Theme.TrackRule(bar, frame)
  if type(bar.SetPoint) == "function" then
    bar:SetPoint("TOPLEFT", frame, "TOPLEFT", 1, -1)
    bar:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -1, -1)
  end
  if type(bar.SetColorTexture) == "function" then
    local g = Theme.Colors.Accent
    bar:SetColorTexture(g[1], g[2], g[3], 0.80)
  end
  Theme.TrackTexture(bar, Theme.Colors.Accent, 0.80)
  frame._fgAccentBar = bar
  return bar
end

function Theme.SetAccentBarColor(bar, color, alpha)
  if bar == nil or color == nil then return end
  bar._fgColor = color
  bar._fgAlpha = alpha
  if type(bar.SetColorTexture) == "function" then
    bar:SetColorTexture(color[1], color[2], color[3], alpha or color[4] or 0.92)
  elseif type(bar.SetVertexColor) == "function" then
    bar:SetVertexColor(color[1], color[2], color[3], alpha or color[4] or 0.92)
  end
end

-- A 1px rule texture across a frame, for dividers inside panels.
-- edge is "TOP" or "BOTTOM"; inset trims both ends.
function Theme.CreateRule(frame, edge, inset, color, alpha)
  if frame == nil or type(frame.CreateTexture) ~= "function" then return nil end
  local rule = frame:CreateTexture(nil, "ARTWORK", nil, 1)
  if rule == nil then return nil end
  local pad = inset or 0
  Theme.TrackRule(rule, frame)
  if type(rule.SetPoint) == "function" then
    local side = (edge == "TOP") and "TOP" or "BOTTOM"
    rule:SetPoint(side .. "LEFT", frame, side .. "LEFT", pad, 0)
    rule:SetPoint(side .. "RIGHT", frame, side .. "RIGHT", -pad, 0)
  end
  if type(rule.SetColorTexture) == "function" then
    local c = color or Theme.Colors.BorderSubtle
    rule:SetColorTexture(c[1], c[2], c[3], alpha or c[4] or 0.06)
  end
  return rule
end

function Theme.ApplyBackdrop(frame, bgColor, borderColor, ignoreOpacity, _flat)
  if frame == nil or type(frame.SetBackdrop) ~= "function" then return end
  frame:SetBackdrop(Theme.Backdrop)
  local bg = bgColor or Theme.Colors.BgDark
  local bd = borderColor or Theme.Colors.Border
  local alpha = bg[4] or 0.92
  if not ignoreOpacity then
    alpha = math.min(1.0, alpha * (Theme.GetBgOpacityScale() / 0.90))
  end
  frame:SetBackdropColor(bg[1], bg[2], bg[3], alpha)
  frame:SetBackdropBorderColor(bd[1], bd[2], bd[3], bd[4] or 0.85)
  frame._fgBg = bg
  frame._fgBd = bd
  frame._fgIgnore = ignoreOpacity
  trackedBackdrops[frame] = true
end

-- Classic WoW quest difficulty color from quest level vs player level.
function Theme.DifficultyColor(questLevel, playerLevel)
  if type(questLevel) ~= "number" or type(playerLevel) ~= "number" then
    return Theme.Colors.TextMuted
  end
  local diff = questLevel - playerLevel
  if diff >= 5 then return Theme.Colors.DiffRed
  elseif diff >= 3 then return Theme.Colors.DiffOrange
  elseif diff >= -2 then return Theme.Colors.DiffYellow
  elseif diff >= -6 then return Theme.Colors.DiffGreen
  else return Theme.Colors.DiffGray end
end

function Theme.CreateLabel(parent, size, color, justify, fontFlags)
  local fs = parent:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  local flags = fontFlags or Theme.FontFlags()
  Theme.SetLabelFont(fs, size or Theme.FontSize.Body, flags)
  -- A drop shadow under unoutlined text only, as EllesmereUI's
  -- shadow mode draws it; an outlined face carries no shadow.
  local outlined = type(flags) == "string" and string.find(flags, "OUTLINE", 1, true) ~= nil
  if type(fs.SetShadowOffset) == "function" then
    if outlined then fs:SetShadowOffset(0, 0) else fs:SetShadowOffset(1, -1) end
  end
  if type(fs.SetShadowColor) == "function" then
    fs:SetShadowColor(0, 0, 0, 0.90)
  end
  local c = color or Theme.Colors.TextMain
  fs:SetTextColor(c[1], c[2], c[3], c[4] or 1)
  if justify then fs:SetJustifyH(justify) end
  Theme.TrackAccentLabel(fs, c)
  return fs
end

-- Display label: the same face as every other label, kept as its
-- own constructor for titles. EllesmereUI sets a whole interface
-- in one family; hierarchy comes from size and tone.
function Theme.CreateDisplayLabel(parent, size, color, justify)
  return Theme.CreateLabel(parent, size or Theme.FontSize.Heading, color, justify)
end

-- EllesmereUI button: a quiet surface with a white hairline that
-- brightens on hover. Accent and pin states are applied by
-- SetButtonActive and SetPinActive below.
function Theme.CreateButton(parent, width, height, text, bgColor)
  local btn = CreateFrame("Button", nil, parent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  btn:SetSize(width, height)
  btn._baseBg = bgColor or Theme.Colors.BgCard
  btn._baseBd = Theme.Colors.BorderStrong
  Theme.ApplyBackdrop(btn, btn._baseBg, btn._baseBd, true)
  btn.label = Theme.CreateLabel(btn, Theme.FontSize.Body, Theme.Colors.TextSoft, "CENTER")
  btn.label:SetAllPoints(btn)
  if type(btn.label.SetWordWrap) == "function" then
    btn.label:SetWordWrap(false)
  end
  btn.label:SetText(text or "")
  btn:SetScript("OnEnter", function(self)
    if self._fgActive then
      Theme.ApplyBackdrop(self,
        self._fgActiveHoverBg or Theme.Colors.AccentHover,
        self._baseBd or Theme.Colors.BorderAccent, true)
    else
      Theme.ApplyBackdrop(self, Theme.Colors.BgHover, Theme.Colors.BorderHover, true)
    end
  end)
  btn:SetScript("OnLeave", function(self)
    Theme.ApplyBackdrop(self, self._baseBg or bgColor or Theme.Colors.BgCard,
      self._baseBd or Theme.Colors.BorderStrong, true)
  end)
  return btn
end

-- A protected action keeps its geometry and attributes during lockdown.
-- Only update its label region here; the secure state driver gates clicks.
function Theme.SetActionPaused(button, paused, pausedText, normalColor)
  if paused then
    if button._fgReadyLabel == nil then button._fgReadyLabel = button.label:GetText() end
    button.label:SetText(pausedText)
    button.label:SetTextColor(unpack(Theme.Colors.TextMuted))
  elseif button._fgReadyLabel ~= nil then
    button.label:SetText(button._fgReadyLabel)
    button.label:SetTextColor(unpack(normalColor))
    button._fgReadyLabel = nil
  end
end

-- Arm/confirm guard for destructive buttons (fix pass 59,
-- Opus-commissioned safety scope): a destructive action takes
-- two clicks on the same control. The first click arms the
-- button (its label swaps to the caller-provided confirm text)
-- and returns false; a second click with the same key inside
-- CONFIRM_WINDOW_SECONDS disarms and returns true, and only
-- then may the caller run the action. Any other outcome (a
-- different key, an expired window) re-arms instead of
-- confirming, so the guarded action is unreachable from a
-- single click and an abandoned arm can never fire later.
-- State lives on the button itself; DisarmConfirm restores
-- the resting label and is the caller's tool for the
-- click-elsewhere, close, and refresh paths.
Theme.CONFIRM_WINDOW_SECONDS = 5

local function confirmNowSeconds()
  if FG.ApiCompat and type(FG.ApiCompat.GetTimeSeconds) == "function" then
    return FG.ApiCompat.GetTimeSeconds()
  end
  return 0
end

function Theme.DisarmConfirm(btn)
  if btn == nil then return end
  if btn._fgArmSavedLabel ~= nil and btn.label ~= nil
      and type(btn.label.SetText) == "function" then
    btn.label:SetText(btn._fgArmSavedLabel)
  end
  btn._fgArmKey = nil
  btn._fgArmExpiresAt = nil
  btn._fgArmSavedLabel = nil
end

function Theme.IsConfirmArmed(btn, key)
  if btn == nil or btn._fgArmKey == nil then return false end
  if key ~= nil and btn._fgArmKey ~= key then return false end
  return confirmNowSeconds() <= (btn._fgArmExpiresAt or 0)
end

function Theme.ConfirmClick(btn, key, confirmLabel)
  if btn == nil then return false end
  local now = confirmNowSeconds()
  if btn._fgArmKey ~= nil and btn._fgArmKey == key
      and now <= (btn._fgArmExpiresAt or 0) then
    Theme.DisarmConfirm(btn)
    return true
  end
  btn._fgArmKey = key
  btn._fgArmExpiresAt = now + Theme.CONFIRM_WINDOW_SECONDS
  if btn.label ~= nil and type(btn.label.SetText) == "function" then
    if btn._fgArmSavedLabel == nil
        and type(btn.label.GetText) == "function" then
      btn._fgArmSavedLabel = btn.label:GetText()
    end
    if confirmLabel ~= nil then
      btn.label:SetText(confirmLabel)
    end
  end
  return false
end

-- Attach a GameTooltip explanation to a control, following the
-- MinimapButton pattern (fix pass 8, design review M4). The addon's
-- own vocabulary (Pin, Clean, Intent, the dungeon modes, Auto) is
-- taught in place by these tooltips instead of being left as
-- private knowledge. Existing OnEnter/OnLeave scripts (the button
-- backdrop hover) are preserved and run first.
function Theme.AttachTooltip(frame, title, body)
  if frame == nil or type(frame.SetScript) ~= "function" then return end
  -- Install exactly once per frame (fix pass 19, item 9): the
  -- old code wrapped the current handlers on EVERY call, and
  -- callers that re-attach on a key change (the Viewer pet
  -- rows) accumulated chains of stale closures, so one hover
  -- fired every stale body in turn. The title/body now live
  -- on the frame and repeat calls update only those fields;
  -- the single installed handler reads them at hover time.
  -- The pre-existing handlers are captured at first install
  -- only, so CreateButton's backdrop hover still runs first,
  -- exactly once per hover.
  frame._fgTipTitle = title
  frame._fgTipBody = body
  if frame._fgTipInstalled then return end
  frame._fgTipInstalled = true
  local prevEnter = nil
  local prevLeave = nil
  if type(frame.GetScript) == "function" then
    prevEnter = frame:GetScript("OnEnter")
    prevLeave = frame:GetScript("OnLeave")
  end
  frame:SetScript("OnEnter", function(self)
    if prevEnter then prevEnter(self) end
    if GameTooltip then
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      GameTooltip:SetText(self._fgTipTitle or "", 1, 1, 1)
      local tipBody = self._fgTipBody
      if tipBody ~= nil and tipBody ~= "" then
        local c = Theme.Colors.TextSoft
        GameTooltip:AddLine(tipBody, c[1], c[2], c[3], true)
      end
      GameTooltip:Show()
    end
  end)
  frame:SetScript("OnLeave", function(self)
    if prevLeave then prevLeave(self) end
    if GameTooltip then GameTooltip:Hide() end
  end)
end

-- Ellipsize a FontString's current text to a pixel width
-- (fix pass 18): wrap-off FontStrings draw their full text
-- through and past their frame edges, so any single-line
-- label set into a fixed band must be capped to that band.
-- The text is trimmed to the longest prefix that fits when
-- re-measured with GetStringWidth, with a "..." suffix so a
-- cut label always reads as cut. No-op when the text already
-- fits, and no-op when the measurement API is absent (a stub
-- FontString in a headless harness), so callers never have to
-- guard the call themselves.
function Theme.Ellipsize(fontString, maxWidthPx)
  if fontString == nil then return end
  if type(fontString.GetStringWidth) ~= "function"
      or type(fontString.GetText) ~= "function"
      or type(fontString.SetText) ~= "function" then
    return
  end
  if type(maxWidthPx) ~= "number" or maxWidthPx <= 0 then return end
  local text = fontString:GetText()
  if type(text) ~= "string" or text == "" then return end
  local width = fontString:GetStringWidth()
  if type(width) ~= "number" or width <= maxWidthPx then return end
  -- Binary search for the longest fitting prefix (fix pass
  -- 19, item 10): the old loop trimmed one character per
  -- SetText + GetStringWidth iteration (about 45 sets for a
  -- long label, on a 0.2s Compass tick). The result is the
  -- same prefix the linear trim returned: string width is
  -- monotonic in prefix length for real fonts (and for the
  -- test stub), so "prefix of length N plus ..." fitting is
  -- a monotone predicate and binary search is exact. The
  -- search space matches the old loop, which only ever
  -- tested proper prefixes: lengths 0..#text-1. When no
  -- prefix fits (even "..." alone is too wide) the old
  -- fallback stands.
  local lo, hi = 0, #text - 1
  local best = nil
  local lastSet = nil
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local candidate = string.sub(text, 1, mid) .. "..."
    fontString:SetText(candidate)
    lastSet = candidate
    local w = fontString:GetStringWidth()
    if type(w) == "number" and w <= maxWidthPx then
      best = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  if best == nil then
    fontString:SetText("...")
    return
  end
  local result = string.sub(text, 1, best) .. "..."
  if lastSet ~= result then
    fontString:SetText(result)
  end
end


-- Selected state: an accent-tinted surface with an accent
-- hairline and a light accent label, the way EllesmereUI draws an
-- enabled toggle. Labels keep at least 4.5:1 against the fill.
local function applyActiveState(btn, active, fillColor, borderColor, hoverColor, labelColor)
  if btn == nil then return end
  btn._fgActive = active and true or false
  btn._fgActiveHoverBg = active and hoverColor or nil
  if active then
    btn._baseBg = fillColor
    btn._baseBd = borderColor
    Theme.ApplyBackdrop(btn, fillColor, borderColor, true)
    local c = labelColor or Theme.Colors.AccentLabel
    btn.label:SetTextColor(c[1], c[2], c[3], c[4] or 1)
    Theme.TrackAccentLabel(btn.label, c)
  else
    btn._baseBg = Theme.Colors.BgCard
    btn._baseBd = Theme.Colors.BorderStrong
    Theme.ApplyBackdrop(btn, Theme.Colors.BgCard, Theme.Colors.BorderStrong, true)
    local c = Theme.Colors.TextSoft
    btn.label:SetTextColor(c[1], c[2], c[3], c[4] or 1)
    -- Back to neutral: no longer an accent label for RepaintAccent.
    btn.label._fgAccentRole = nil
  end
end

function Theme.SetButtonActive(btn, active)
  applyActiveState(btn, active, Theme.Colors.AccentBg,
    Theme.Colors.BorderAccent, Theme.Colors.AccentHover, Theme.Colors.AccentLabel)
end

function Theme.SetPinActive(btn, active)
  applyActiveState(btn, active, Theme.Colors.PinBg,
    Theme.Colors.BorderPin, Theme.Colors.PinHover, Theme.Colors.PinLabel)
end

-- Section header: accent title over a white hairline, the
-- EllesmereUI quest tracker's header treatment.
function Theme.CreateSectionHeader(parent, width, titleText)
  local wrap = CreateFrame("Frame", nil, parent)
  wrap:SetSize(width, 22)
  wrap.label = Theme.CreateDisplayLabel(wrap, Theme.FontSize.Body, Theme.Colors.Accent, "LEFT")
  wrap.label:SetPoint("TOPLEFT", wrap, "TOPLEFT", 0, 0)
  wrap.label:SetText(titleText or "")
  local rule = wrap:CreateTexture(nil, "ARTWORK")
  Theme.TrackRule(rule, wrap)
  if type(rule.SetPoint) == "function" then
    rule:SetPoint("BOTTOMLEFT", wrap, "BOTTOMLEFT", 0, 2)
    rule:SetPoint("BOTTOMRIGHT", wrap, "BOTTOMRIGHT", 0, 2)
  end
  if type(rule.SetColorTexture) == "function" then
    local b = Theme.Colors.Border
    rule:SetColorTexture(b[1], b[2], b[3], b[4])
  end
  wrap.rule = rule
  return wrap
end

-- Checkbox: EllesmereUI's box (a recessed square with a hairline)
-- with an accent fill when checked. The whole row is the target.
function Theme.CreateCheckbox(parent, width, labelText, onToggle)
  local row = CreateFrame("Button", nil, parent)
  row:SetSize(width, 24)
  local box = CreateFrame("Frame", nil, row, BackdropTemplateMixin and "BackdropTemplate" or nil)
  box:SetSize(16, 16)
  box:SetPoint("LEFT", row, "LEFT", 0, 0)
  Theme.ApplyBackdrop(box, Theme.Colors.BgWell, Theme.Colors.BorderStrong, true)
  local fill = box:CreateTexture(nil, "ARTWORK")
  if type(fill.SetPoint) == "function" then
    fill:SetPoint("TOPLEFT", box, "TOPLEFT", 4, -4)
    fill:SetPoint("BOTTOMRIGHT", box, "BOTTOMRIGHT", -4, 4)
  end
  if type(fill.SetColorTexture) == "function" then
    local g = Theme.Colors.Accent
    fill:SetColorTexture(g[1], g[2], g[3], 1)
  end
  if type(fill.Hide) == "function" then fill:Hide() end
  Theme.TrackTexture(fill, Theme.Colors.Accent, 1)
  row.box = box
  row.fill = fill
  row.label = Theme.CreateLabel(row, Theme.FontSize.Body, Theme.Colors.TextMain, "LEFT")
  row.label:SetPoint("LEFT", box, "RIGHT", 8, 0)
  row.label:SetPoint("RIGHT", row, "RIGHT", 0, 0)
  row.label:SetText(labelText or "")
  row._checked = false

  function row:SetChecked(val)
    self._checked = val == true
    if self._checked then
      if type(self.fill.Show) == "function" then self.fill:Show() end
      if type(self.fill.SetColorTexture) == "function" then
        local g = Theme.Colors.Accent
        self.fill:SetColorTexture(g[1], g[2], g[3], 1)
      end
      Theme.ApplyBackdrop(self.box, Theme.Colors.BgWell, Theme.Colors.BorderAccent, true)
    else
      if type(self.fill.Hide) == "function" then self.fill:Hide() end
      Theme.ApplyBackdrop(self.box, Theme.Colors.BgWell, Theme.Colors.BorderStrong, true)
    end
  end
  function row:GetChecked()
    return self._checked == true
  end

  row:SetScript("OnEnter", function(self)
    Theme.ApplyBackdrop(self.box, Theme.Colors.BgWell,
      self._checked and Theme.Colors.BorderAccent or Theme.Colors.BorderHover, true)
  end)
  row:SetScript("OnLeave", function(self)
    self:SetChecked(self._checked)
  end)
  row:SetScript("OnClick", function(self)
    self:SetChecked(not self._checked)
    if type(onToggle) == "function" then
      onToggle(self._checked, self)
    end
  end)
  return row
end

-- Stepper row: label on the left, - value + on the right, with
-- 24px buttons (works identically in live WoW and headless Lua
-- test harnesses).
function Theme.CreateStepperRow(parent, width, labelText, minVal, maxVal, step, formatFn, onChange)
  local row = CreateFrame("Frame", nil, parent)
  row:SetSize(width, 24)
  row.label = Theme.CreateLabel(row, Theme.FontSize.Body, Theme.Colors.TextMain, "LEFT")
  row.label:SetPoint("LEFT", row, "LEFT", 0, 0)
  row.label:SetText(labelText or "")

  local plusBtn = Theme.CreateButton(row, 24, 24, "+")
  plusBtn:SetPoint("RIGHT", row, "RIGHT", 0, 0)
  local valText = Theme.CreateLabel(row, Theme.FontSize.Body, Theme.Colors.Accent, "CENTER")
  valText:SetWidth(46)
  valText:SetPoint("RIGHT", plusBtn, "LEFT", -4, 0)
  local minusBtn = Theme.CreateButton(row, 24, 24, "-")
  minusBtn:SetPoint("RIGHT", valText, "LEFT", -4, 0)

  row.minusBtn = minusBtn
  row.plusBtn = plusBtn
  row.valText = valText
  row._value = minVal

  local function clampRound(v)
    local steps = math.floor(((v - minVal) / step) + 0.5)
    local out = minVal + steps * step
    if out < minVal then out = minVal end
    if out > maxVal then out = maxVal end
    return math.floor(out * 1000 + 0.5) / 1000
  end

  function row:SetValue(v)
    self._value = clampRound(v)
    if type(formatFn) == "function" then
      self.valText:SetText(formatFn(self._value))
    else
      self.valText:SetText(tostring(self._value))
    end
  end
  function row:GetValue()
    return self._value
  end

  minusBtn:SetScript("OnClick", function()
    local nv = clampRound(row._value - step)
    if nv ~= row._value then
      row:SetValue(nv)
      if type(onChange) == "function" then onChange(nv, row) end
    end
  end)
  plusBtn:SetScript("OnClick", function()
    local nv = clampRound(row._value + step)
    if nv ~= row._value then
      row:SetValue(nv)
      if type(onChange) == "function" then onChange(nv, row) end
    end
  end)

  row:SetValue(minVal)
  return row
end

if type(FG) == "table" then
  FG.Theme = Theme
end

return Theme
