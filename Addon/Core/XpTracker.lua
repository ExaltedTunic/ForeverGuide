-- Session XP tracker (fix pass 20, item 5): accumulates the
-- XP gained since the session baseline and reports the pace
-- as XP per hour plus an ETA to the next level at that pace.
-- The readout is session pace only: it is computed from the
-- samples this module took, and says nothing about any other
-- influence on XP gain, which the tracker cannot observe.
--
-- The module owns its own event frame and samples on
-- PLAYER_ENTERING_WORLD, PLAYER_XP_UPDATE, and
-- PLAYER_LEVEL_UP. The baseline is the FIRST successful
-- sample: the login read on PLAYER_ENTERING_WORLD, or the
-- first XP event when that read failed. A sample whose level
-- is below the previous sample's level is a different
-- character or a reset, and re-baselines instead of counting.

local _, FG = ...

local XpTracker = {}
XpTracker.baseline = nil
XpTracker.gained = 0
XpTracker.last = nil

local function sample()
  local api = FG.ApiCompat
  if api == nil or type(api.GetTimeSeconds) ~= "function"
      or type(api.GetXpState) ~= "function" then
    return
  end
  local ok, state = pcall(api.GetXpState)
  if not ok or type(state) ~= "table" then return end
  local now = api.GetTimeSeconds()
  if type(now) ~= "number" then return end
  local s = {
    time = now, level = state.level,
    xp = state.xp, xpMax = state.xpMax,
  }
  if XpTracker.baseline == nil or XpTracker.last == nil then
    XpTracker.baseline = s
    XpTracker.gained = 0
    XpTracker.last = s
    return
  end
  local l = XpTracker.last
  if s.level < l.level then
    XpTracker.baseline = s
    XpTracker.gained = 0
  elseif s.level == l.level then
    local d = s.xp - l.xp
    if d > 0 then XpTracker.gained = XpTracker.gained + d end
  else
    -- Level crossing: the rest of the old bar plus the XP
    -- already in the new one. XP events fire per gain and
    -- level-up fires per level, so samples are dense; a jump
    -- of more than one level between samples undercounts the
    -- skipped bars. That approximation is accepted.
    XpTracker.gained = XpTracker.gained
      + (l.xpMax - l.xp) + s.xp
  end
  XpTracker.last = s
end

if type(CreateFrame) == "function" then
  local frame = CreateFrame("Frame")
  frame:RegisterEvent("PLAYER_ENTERING_WORLD")
  frame:RegisterEvent("PLAYER_XP_UPDATE")
  frame:RegisterEvent("PLAYER_LEVEL_UP")
  frame:SetScript("OnEvent", function() sample() end)
  XpTracker.frame = frame
end

--- Session pace readout, or nil when there is nothing honest
--- to show: no baseline yet, under two minutes elapsed, or no
--- XP gained. etaSeconds is nil at the level cap (the last
--- sample's xpMax is 0) or when the bar already reads full.
function XpTracker.GetReadout(now)
  local baseline = XpTracker.baseline
  local last = XpTracker.last
  if baseline == nil or last == nil then return nil end
  if now == nil then
    local api = FG.ApiCompat
    if api == nil or type(api.GetTimeSeconds) ~= "function" then
      return nil
    end
    now = api.GetTimeSeconds()
  end
  if type(now) ~= "number" then return nil end
  local elapsed = now - baseline.time
  if elapsed < 120 then return nil end
  local gained = XpTracker.gained or 0
  if gained <= 0 then return nil end
  local rate = gained / elapsed
  local etaSeconds = nil
  if type(last.xpMax) == "number" and last.xpMax > 0
      and last.xp < last.xpMax then
    etaSeconds = (last.xpMax - last.xp) / rate
  end
  return {
    xpPerHour = rate * 3600,
    etaSeconds = etaSeconds,
    gained = gained,
    elapsed = elapsed,
  }
end

if type(FG) == "table" then
  FG.XpTracker = XpTracker
end

return XpTracker
