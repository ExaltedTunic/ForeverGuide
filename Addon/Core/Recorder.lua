-- Recorder: rolling diagnostics buffer and Capture state observer.
-- Pure Lua, no WoW API calls. Logs state transitions & exports JSON.

local _, FG = ...
local Recorder = {}

local function getCapture()
  if type(FG) == "table" and FG.Capture ~= nil then
    return FG.Capture
  end
  return _G.Capture
end

local function getAutomation()
  if type(FG) == "table" and FG.Automation ~= nil then
    return FG.Automation
  end
  return _G.Automation
end

function Recorder.New(maxEvents)
  return {
    enabled = true,
    maxEvents = maxEvents or 200,
    events = {},
    prevSnapshot = nil,
  }
end

function Recorder.Log(rec, tag, message, timestamp)
  if rec == nil or not rec.enabled then return end
  rec.events[#rec.events + 1] = {
    t = timestamp or 0,
    tag = tostring(tag or "info"),
    msg = tostring(message or ""),
  }
  while #rec.events > rec.maxEvents do
    table.remove(rec.events, 1)
  end
end

--- Observe snapshot diffs to auto-log level jumps, objective progress,
--- unknown quests (not in Data.quests), and zone transitions into Capture.
function Recorder.Observe(rec, captureStore, snapshot, data)
  if rec == nil or captureStore == nil or snapshot == nil then return end
  local Cap = getCapture()
  local prev = rec.prevSnapshot
  local now = snapshot.timeSeconds or 0
  local player = snapshot.player or {}
  local quests = (data and data.quests) or {}

  -- Session restamp (fix pass 18, capture F8): a session that
  -- started at ADDON_LOADED with an unknown character takes its
  -- real identity from the first snapshot observed here.
  if Cap ~= nil and type(Cap.RestampSession) == "function" then
    Cap.RestampSession(captureStore, player.name, player.level)
  end

  -- Unknown quest detection (Plan Section 4 / A8): flag in Capture + log.
  local log = snapshot.questLog or {}
  local prevLog = {}
  if prev ~= nil and prev.questLog ~= nil then
    for i = 1, #prev.questLog do
      prevLog[prev.questLog[i].questId] = prev.questLog[i]
    end
  end
  for i = 1, #log do
    local entry = log[i]
    if quests[entry.questId] == nil and Cap ~= nil then
      Cap.RecordUnknownQuest(captureStore, entry.questId, entry.title,
        player.zoneId, player.x, player.y, now)
      -- A8 discrepancy record (plan 5.2 A8): the planner expected a
      -- quest the data knows; the game log holds one it does not.
      -- The facts key rides along (fix pass 18, capture F5), the
      -- same plumbing the QUEST_DETAIL path uses, so a snapshot
      -- path discrepancy can become an A8 hold instead of being
      -- skipped for a nil key.
      if Cap.RecordDiscrepancy ~= nil then
        local Auto = getAutomation()
        local factsKey = nil
        if Auto ~= nil and type(Auto.FactsKey) == "function" then
          factsKey = Auto.FactsKey(snapshot)
        end
        Cap.RecordDiscrepancy(captureStore, entry.questId,
          "known_quest", "unknown_quest_in_log", now, factsKey)
      end
      Recorder.Log(rec, "unknown_quest",
        "Unknown quest in log: " .. tostring(entry.questId)
        .. " (" .. tostring(entry.title) .. ")", now)
    end
    local old = prevLog[entry.questId]
    if Cap ~= nil then
      if old == nil then
        Cap.StartObjective(captureStore, entry.questId, 1, "quest", now)
      elseif entry.readyToTurnIn and not old.readyToTurnIn then
        Cap.CompleteObjective(captureStore, entry.questId, 1, now)
      end
    end
  end

  if prev ~= nil and prev.player ~= nil then
    if player.level ~= nil and prev.player.level ~= nil
        and player.level > prev.player.level and Cap ~= nil then
      Cap.RecordLevelJump(captureStore, prev.player.level, player.level, now)
      Recorder.Log(rec, "level",
        "Level " .. tostring(prev.player.level) .. " -> "
        .. tostring(player.level), now)
    end
  end

  rec.prevSnapshot = snapshot
end

local function jsonEscape(s)
  return tostring(s)
    :gsub("\\", "\\\\")
    :gsub('"', '\\"')
    :gsub("\n", "\\n")
    :gsub("\r", "\\r")
    :gsub("\t", "\\t")
end

local function encodeJsonValue(v)
  local tv = type(v)
  if v == nil then return "null" end
  if tv == "boolean" then return v and "true" or "false" end
  if tv == "number" then return tostring(v) end
  if tv == "string" then return '"' .. jsonEscape(v) .. '"' end
  if tv == "table" then
    local isArray = true
    local n = 0
    local count = 0
    for k in pairs(v) do
      if type(k) ~= "number" or k < 1 or math.floor(k) ~= k then
        isArray = false
        break
      end
      count = count + 1
      if k > n then n = k end
    end
    if isArray and count == n then
      local parts = {}
      for i = 1, n do parts[i] = encodeJsonValue(v[i]) end
      return "[" .. table.concat(parts, ",") .. "]"
    end
    local keys = {}
    for k in pairs(v) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    local parts = {}
    for i = 1, #keys do
      local k = keys[i]
      parts[#parts + 1] = '"' .. jsonEscape(k) .. '":'
        .. encodeJsonValue(v[k])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  return "null"
end

function Recorder.ExportJson(captureStore, recorder)
  local payload = {
    capture = captureStore or {},
    events = (recorder and recorder.events) or {},
  }
  return encodeJsonValue(payload)
end

if type(FG) == "table" then
  FG.Recorder = Recorder
end

return Recorder
