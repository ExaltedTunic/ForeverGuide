-- Real quests and driver, with competing hubs reduced to the relevant offers.
local M = dofile("tools/journey_model.lua")
local fg = M.load()
local passed, failed = 0, 0
local function check(ok, name)
  if ok then passed = passed + 1 else failed = failed + 1 print("FAIL", name) end
end
local function setup(level, xp, zone, x, y, held, done)
  -- The reduced candidate set includes Cooking 50 and already-owned
  -- item starters. Declare those facts explicitly for this fixture.
  local starters = {["123"]=0, ["136"]=0, ["522"]=0, ["551"]=0, ["1100"]=0, ["7810"]=0}
  local s = M.newState(fg, {character="NightElfHunter",combat="classic",
    professions={["185"]=50}, starterSeconds=starters})
  local p = s.player
  local keep = {}
  for _, id in ipairs({40,60,62,65,69,85,90,94,106,118,120,123,129,136,161,179,182,188,198,505,
      510,511,522,551,575,576,577,587,601,634,935,1100,1104,1105,1110,1135,1175,1176,1282,7810}) do
    keep[id] = true
  end
  for _, id in ipairs({352,523,931,1571,1572,1573,2409,2432,2835,2859,3838,3841,4267,4321,4407,6706,16227}) do
    s.flightPaths[id] = true
  end
  for _, id in ipairs(done or {}) do s.completed[id] = true end
  for _, id in ipairs(held) do
    local q = math.abs(id)
    keep[q] = true
    assert(M.applyQuestAction(s, {questId=q,stepKind="Accept"}))
    if id < 0 then
      local entry = s.held[q]
      for _, o in ipairs(entry.objectives) do o.have, o.finished = o.need, true end
      entry.readyToTurnIn = true
    end
  end
  for id in pairs(fg.Data.quests) do if not keep[id] then s.skipped[id] = true end end
  s.now = 130142
  p.level, p.xp, p.xpMax, p.zoneId, p.x, p.y = level, xp, M.xpToNext(level), zone, x, y
  return s, M.newRuntime(fg, s)
end
local function advance(s, a, route)
  assert(M.canApply(s, a) and M.applyTravel(s, route))
  s.player.zoneId, s.player.x, s.player.y = a.zoneId, a.x, a.y
  assert(M.applyQuestAction(s, a))
end

-- Booty Bay. Both plans can finish the same ten quests. The parent
-- left before 575 and later returned to town between 213 and 577.
local s, rt = setup(34,1686,33,27.23,76.87,{213,189,201,605,578},{616,187})
local started = s.now
local a, route = rt:current()
local offer = rt.init.lastSnapshot
check(a.questId == 575 and a.stepKind == "Accept", "take the extra field job at the port")
check(a.circuitSaving and a.circuitSaving >= fg.Tuning.outingFieldMinSavingsSeconds,
  "explain the pickup with travel savings")
check(#rt.init.committedHorizon.nextSteps == 0 and not s.held[575], "await actual pickup")
local step = {}
for i = 1, 25 do
  if i > 1 then a, route = rt:current() end
  assert(a)
  step[a.questId .. a.stepKind] = i
  advance(s, a, route)
end
check(step["605Collect"] < step["189TurnIn"], "avoid an early return for Bloodscalp Ears")
check(step["577Collect"] < step["213TurnIn"], "finish the second circuit before the flight back")
check(step["575TurnIn"] < step["577Accept"] and step["578TurnIn"] < step["601Accept"],
  "keep both unlocks in order")
check(#s.log == 0 and s.completedCount == 10 and s.player.level == 34 and s.player.xp == 39878,
  "same rewards and XP")
check(s.now - started < 4500, "finish the two circuits in under 4500 modeled seconds")

-- Once in the field, the five-step reorder used to put a distant
-- hand-in ahead of a closer objective even with the local block active.
s, rt = setup(34,5609,33,29.82,19.10,{213,-189,201,605,-578,198},{616,187})
a = rt:current()
local field = rt.init.lastSnapshot
check(a.questId == 201 and a.stepKind == "Explore", "protect the field work through ordering")
check(a.circuitQuestId and a.circuitSaving and a.circuitSaving >= fg.Tuning.outingRegionMinSavingsSeconds,
  "identify the distant hand-in and the saving")

-- Two different drops from the same pirates. Finishing one does not
-- establish that the other item dropped.
s, rt = setup(39,33129,33,32.34,71.67,{606,600,209,587,-576})
a = rt:current()
local shore = rt.init.lastSnapshot
check(a.questId == 587 and a.stepKind == "Collect" and a.circuitQuestId == 576, "finish the other drop here")
check(not s.held[587].readyToTurnIn and s.held[576].readyToTurnIn, "do not invent shared progress")

local function copy(t)
  if type(t) ~= "table" then return t end
  local out = {}
  for k, v in pairs(t) do out[k] = copy(v) end
  return out
end
local function replan(snapshot, change)
  local x, t = copy(snapshot), copy(fg.Tuning)
  change(x, t)
  local frontier = assert(fg.Eligibility.BuildFrontier(x, fg.Data, t))
  local h = assert(fg.Planner.Plan(x, frontier, fg.Data, t))
  return h.currentStep or {}
end
local function noSweep(snapshot, change, label)
  check(not replan(snapshot, change).circuitSaving, label)
end
noSweep(offer, function(x) x.skippedStops[575] = true end, "never add a skipped pickup")
noSweep(offer, function(_, t)
  t.questLogMaxSlots = #offer.questLog + t.tripFreeSlots + t.questLogTightSlots
end, "keep room for unplanned chains")
noSweep(offer, function(_, t) t.tripPickupLimit = 0 end, "respect the offer bound")
noSweep(offer, function(_, t) t.outingFieldMinSavingsSeconds = math.huge end, "require pickup savings")
noSweep(offer, function(x) x.hearthWasRead = false end, "uncertain hearth at departure")
noSweep(field, function(x) x.questLogStatus = "degraded" end, "uncertain log in field")
noSweep(field, function(x) x.timeSeconds = nil end, "unknown age")
noSweep(field, function(_, t) t.outingRegionMinSavingsSeconds = math.huge end, "require long return savings")
noSweep(field, function(_, t) t.crossZoneBatches.Alliance.Hunter = "held" end, "held-only policy")
noSweep(field, function(x)
  local p = copy(x.player)
  p.name, p.questLog, p.completedQuests = "Other", {}, copy(x.completedQuests)
  p.flightPaths, p.hearthAvailable = copy(x.flightPaths), false
  p.pinnedStops, p.skippedStops, p.dungeonModes = {}, copy(x.skippedStops), {}
  x.partner = p
end, "do not change a partner's route")
check(replan(field, function(x) x.pinnedStops = {189} end).questId == 189, "pin wins")
check(replan(shore, function(x) x.player.xp = x.player.xpMax - 1 end).questId == 576,
  "keep a level-up turn-in")
local function entry(x, id)
  for _, e in ipairs(x.questLog) do if e.questId == id then return e end end
  error("missing quest " .. id)
end
noSweep(shore, function(x) entry(x, 576).readySince = x.timeSeconds - 2000 end, "honor the age credit")
noSweep(shore, function(x) entry(x, 587).isFailed = true end, "failed job")
noSweep(shore, function(x)
  entry(x, 587).readyToTurnIn = true
  entry(x, 587).objectives[1].finished = true
end, "release immediately on completion")
print("Field sweep", passed, failed)
assert(failed == 0)
