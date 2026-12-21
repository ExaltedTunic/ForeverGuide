-- AdapterStub: fixture backed stand in for ApiCompat.lua.
-- Implements the eight ApiCompat signatures from plan Section 1.3 and the
-- adapter contract, over an already built snapshot Lua table supplied to
-- the constructor. Takes Lua tables in and returns Lua tables. It never
-- parses JSON (JSON loading is the harness job) and never calls a WoW API.
-- Send methods record to an in memory outbox and return true; nothing is
-- ever sent. This is a development time stand in, not a live adapter.

local AdapterStub = {}

local methods = {}

-- Failure injection for the State failure-contract traces: a fixture
-- snapshot names methods in adapterFailures, and those methods return
-- nil plus an error string, exactly like a failed live read.
local function failed(self, method)
  local failures = self.snapshot and self.snapshot.adapterFailures
  return failures ~= nil and failures[method] == true
end

-- Trust contract (yoyo trust boundary, deep review
-- 2026-11-28): the stub models a healthy, readable client
-- surface, so its reads carry a trusted verdict, and each
-- read is a distinct observation with its own generation,
-- exactly as the live adapter stamps them. The counters are
-- module level because the harness builds a fresh stub per
-- fixture while the surface it models is one client.
local logReadGeneration = 0
local completedReadGeneration = 0

function methods:GetQuestLogReadMeta()
  return { status = "trusted", generation = logReadGeneration }
end

function methods:GetCompletedHistoryMeta()
  return { source = "fixture", partial = false,
    status = "trusted", generation = completedReadGeneration }
end

function methods:GetCompletedQuestIds()
  if self.snapshot == nil then
    return nil, "no snapshot"
  end
  if failed(self, "GetCompletedQuestIds") then
    return nil, "GetCompletedQuestIds unavailable"
  end
  completedReadGeneration = completedReadGeneration + 1
  local out = {}
  local completed = self.snapshot.completedQuests or {}
  for k, v in pairs(completed) do out[k] = v end
  return out
end

function methods:GetQuestLogSnapshot()
  if self.snapshot == nil then
    return nil, "no snapshot"
  end
  if failed(self, "GetQuestLogSnapshot") then
    return nil, "GetQuestLogSnapshot unavailable"
  end
  logReadGeneration = logReadGeneration + 1
  local entries = {}
  local log = self.snapshot.questLog or {}
  for i = 1, #log do
    local entry = log[i]
    local objectives = {}
    if entry.objectives then
      for j = 1, #entry.objectives do
        local objective = entry.objectives[j]
        objectives[#objectives + 1] = {
          text = objective.text,
          have = objective.have or 0,
          need = objective.need or 0,
        }
      end
    end
    entries[#entries + 1] = {
      questId = entry.questId,
      title = "Quest " .. tostring(entry.questId),
      objectives = objectives,
      readyToTurnIn = entry.readyToTurnIn or false,
    }
  end
  table.sort(entries, function(a, b) return a.questId < b.questId end)
  return entries
end

function methods:GetPlayerState()
  if self.snapshot == nil then
    return nil, "no snapshot"
  end
  if failed(self, "GetPlayerState") then
    return nil, "GetPlayerState unavailable"
  end
  local player = self.snapshot.player
  if player == nil then
    return nil, "no player state"
  end
  local flightPaths = {}
  local paths = self.snapshot.flightPaths or {}
  for k, v in pairs(paths) do flightPaths[k] = v end
  local hearthLocation = nil
  if self.snapshot.hearthstoneLocation ~= nil then
    hearthLocation = {
      zoneId = self.snapshot.hearthstoneLocation.zoneId,
      x = self.snapshot.hearthstoneLocation.x,
      y = self.snapshot.hearthstoneLocation.y,
    }
  end
  return {
    level = player.level,
    class = player.class,
    faction = player.faction,
    race = player.race,
    zoneId = player.zoneId,
    x = player.x,
    y = player.y,
    hearthAvailable = self.snapshot.hearthAvailable,
    hearthCooldownSeconds = self.snapshot.hearthCooldownSeconds,
    hearthstoneLocation = hearthLocation,
    flightPaths = flightPaths,
  }
end

-- Milestone 1 is solo only, so party state is always nil.
function methods:GetPartyState()
  if failed(self, "GetPartyState") then
    return nil, "GetPartyState unavailable"
  end
  return nil
end

function methods:SendPartyMessage(payloadString)
  if type(payloadString) ~= "string" then return false end
  self.sentMessages[#self.sentMessages + 1] = {
    channel = "PARTY",
    payload = payloadString,
  }
  return true
end

function methods:SendWhisperMessage(partnerName, payloadString)
  if type(partnerName) ~= "string" then return false end
  if type(payloadString) ~= "string" then return false end
  self.sentMessages[#self.sentMessages + 1] = {
    channel = "WHISPER",
    target = partnerName,
    payload = payloadString,
  }
  return true
end

function methods:IsInCombatLockdown()
  return false
end

function methods:GetTimeSeconds()
  if self.snapshot == nil then return 0 end
  if failed(self, "GetTimeSeconds") then
    return nil, "GetTimeSeconds unavailable"
  end
  return self.snapshot.timeSeconds or 0
end

-- Server clock for cross-client measurements (D10): the
-- fixture snapshot carries it as serverTimeSeconds; absent
-- means the surface is unavailable and State records nil.
function methods:GetServerTimeSeconds()
  if self.snapshot == nil then return nil end
  if failed(self, "GetServerTimeSeconds") then
    return nil, "GetServerTimeSeconds unavailable"
  end
  return self.snapshot.serverTimeSeconds
end

-- Stub only accessors. The live adapter will source these facts from
-- SavedVariables and UI state; the fixture snapshot carries them here.
function methods:GetDungeonModes()
  if self.snapshot == nil then return {} end
  if failed(self, "GetDungeonModes") then
    return nil, "GetDungeonModes unavailable"
  end
  local out = {}
  local modes = self.snapshot.dungeonModes or {}
  for k, v in pairs(modes) do out[k] = v end
  return out
end

function methods:GetRunIntent()
  if self.snapshot == nil then return {} end
  if failed(self, "GetRunIntent") then
    return nil, "GetRunIntent unavailable"
  end
  local out = {}
  local intent = self.snapshot.runIntent or {}
  for k, v in pairs(intent) do out[k] = v end
  return out
end

function methods:GetPinnedStops()
  if self.snapshot == nil then return {} end
  if failed(self, "GetPinnedStops") then
    return nil, "GetPinnedStops unavailable"
  end
  local out = {}
  local pinned = self.snapshot.pinnedStops or {}
  for i = 1, #pinned do out[i] = pinned[i] end
  return out
end

function methods:GetSkippedStops()
  if self.snapshot == nil then return {} end
  if failed(self, "GetSkippedStops") then
    return nil, "GetSkippedStops unavailable"
  end
  local out = {}
  local skipped = self.snapshot.skippedStops or {}
  for k, v in pairs(skipped) do out[k] = v end
  return out
end

function methods:GetDataVersions()
  if self.snapshot == nil then return nil, nil end
  if failed(self, "GetDataVersions") then
    return nil, "GetDataVersions unavailable"
  end
  return self.snapshot.dataVersion, self.snapshot.tuningVersion
end

-- New(snapshotTable) builds the stub. The snapshot table is read, never
-- written. Titles in the quest log read "Quest <id>" because fixture
-- snapshots carry no titles.
function AdapterStub.New(snapshot)
  if snapshot == nil then
    return nil, "snapshot required"
  end
  local adapter = {
    snapshot = snapshot,
    sentMessages = {},
  }
  setmetatable(adapter, { __index = methods })
  return adapter
end

return AdapterStub
