-- SoundCues: opt-in sound feedback for guide events (fix pass
-- 36, cluster B). Pure wiring: this module owns no frames and
-- no policy. Callers name an event (kind plus a signature that
-- identifies the specific occurrence, such as the quest it
-- belongs to); when the soundCues setting is on, the cue is
-- forwarded to ApiCompat.PlayCue, deduped so the same
-- kind+signature pair never fires twice within 5 seconds (a
-- recompute storm re-deriving the same fact must not machine
-- gun the player's speakers).

local _, FG = ...
local SoundCues = {}

local DEDUPE_SECONDS = 5

-- File-local last-fired table: key kind .. "\n" .. signature
-- -> the GetTimeSeconds reading at the last fire. A nil value
-- records a fire whose clock was unreadable; the next call
-- treats it as a new occurrence (see Play).
local lastFired = {}

local function nowSeconds()
  local api = type(FG) == "table" and FG.ApiCompat or nil
  if api == nil or type(api.GetTimeSeconds) ~= "function" then
    return nil
  end
  local now = api.GetTimeSeconds()
  if type(now) ~= "number" then return nil end
  return now
end

function SoundCues.Play(kind, signature)
  if type(ForeverGuideDB) ~= "table"
      or ForeverGuideDB.soundCues ~= true then
    return
  end
  if type(kind) ~= "string" then return end
  local key = kind .. "\n" .. tostring(signature)
  local now = nowSeconds()
  local last = lastFired[key]
  if now ~= nil and type(last) == "number"
      and (now - last) < DEDUPE_SECONDS then
    return
  end
  -- Record before playing: an unreadable clock still records
  -- (as nil), so the record exists; the next call with an
  -- unreadable or moved-on clock treats it as new.
  lastFired[key] = now
  local api = type(FG) == "table" and FG.ApiCompat or nil
  if api ~= nil and type(api.PlayCue) == "function" then
    api.PlayCue(kind)
  end
end

if type(FG) == "table" then
  FG.SoundCues = SoundCues
end

return SoundCues
