-- Reduced solo journeys using real quest data, the live driver and Classic combat.
-- Negative IDs mark ready quests. Other hubs keep the regular frontier active.
local M = dofile("tools/journey_model.lua")
local fg = M.load()
local passed, failed = 0, 0
local function check(ok, name)
  if ok then passed = passed + 1 else failed = failed + 1 print("FAIL", name) end
end
local function setup(level, xp, zone, x, y, held, offers, done)
  -- The reduced candidate set includes Cooking 50 and already-owned
  -- item starters. Declare those facts explicitly for this fixture.
  local starters = {["123"]=0, ["136"]=0, ["522"]=0, ["551"]=0, ["1100"]=0, ["7810"]=0}
  for _, id in ipairs(offers) do
    if fg.Data.quests[id].giver_kind == "item" then starters[tostring(id)] = 0 end
  end
  local s = M.newState(fg, {character="NightElfHunter",combat="classic",
    professions={["185"]=50}, starterSeconds=starters})
  local p = s.player
  local keep = {}
  for _, id in ipairs({40,60,62,65,69,85,90,94,106,118,120,123,129,136,161,179,182,505,
      510,511,522,551,634,935,1100,1104,1105,1110,1135,1175,1176,1282,7810}) do
    keep[id] = true
  end
  for _, id in ipairs({352,523,931,1571,1572,1573,2409,2432,2835,2859,3838,3841,4267,4321,4407,6706,16227}) do
    s.flightPaths[id] = true
  end
  for _, id in ipairs(offers) do keep[id] = true end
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

local function play(n, ...)
  local s, rt = setup(...)
  local start = s.now
  local steps, snaps = {}, {}
  for i = 1, n do
    local a, route = rt:current()
    assert(a, "missing step " .. i)
    steps[i], snaps[i] = a, rt.init.lastSnapshot
    advance(s, a, route)
  end
  return steps, snaps, s, s.now - start
end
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

local function plain(snapshot, change, name)
  check(not replan(snapshot, change).circuitSaving, name)
end

-- Unlock the interaction at the southern site before leaving Bashal'Aran.
local a, snaps, s, seconds = play(6,11,3168,148,44.17,36.29,{98025,958,1002,956},{957,2118,984,2178,3524,1141},{955,983,1001,954})
check(a[1].questId == 956 and a[1].circuitQuestId == 958, "unlock before departure")
check(a[2].questId == 956 and a[3].questId == 957 and a[3].stepKind == "Accept", "earn the pickup first")
check(a[6].questId == 957 and a[6].stepKind == "Interact" and seconds < 800, "one trip south")
plain(snaps[1], function(x) x.skippedStops[957] = true end, "a skipped follow-up cannot justify a trip")
plain(snaps[1], function(x) x.hearthWasRead = false end, "unknown hearth")
plain(snaps[1], function(x) x.questLogStatus = "degraded" end, "untrusted log")
plain(snaps[1], function(_, t) t.outingFieldMinSavingsSeconds = 1000 end, "require net savings")

-- Both fungi are in the field. Return to the two rewards together.
a, snaps, s, seconds = play(5,18,5023,148,51.48,38.26,{947,965,-2139,986},{948,729,982,4763,966,1003,4727,98028},{4740,1138,4730,985})
check(a[1].questId == 947 and a[1].circuitQuestId == 2139, "keep the two objectives ahead of the return")
check(a[2].questId == 947 and a[2].objectiveIndex ~= a[1].objectiveIndex, "both objectives completed")
check(a[3].questId == 2139 and a[3].circuitQuestId == 965, "save the letter for the next outing")
check(a[4].questId == 947 and a[5].questId == 948 and s.player.xp == 7623, "finish at the chain giver")
check(replan(snaps[1], function(x) x.pinnedStops = {2139} end).questId == 2139, "respect pins")
plain(snaps[1], function(x) x.player.xp = x.player.xpMax - 1 end, "keep level-up reward")

-- The approach to Menethil is under five minutes. The avoided trip is longer.
a, snaps, s, seconds = play(3,22,18767,11,50.03,58.81,{294,470,-98282},{276,469,463,98190})
check(a[1].questId == 470 and a[1].circuitQuestId == 98282
    and (a[1].circuitSaving or 0) >= fg.Tuning.outingRegionMinSavingsSeconds, "test net savings")
check(s.completed[470] and s.completed[98282] and seconds < 550, "both rewards in Menethil")
plain(snaps[1], function(x) x.questLog[3].readySince = x.timeSeconds - 2000 end, "honor a stale reward")

-- The intervening hub has two collections for one NPC.
a, snaps, s, seconds = play(4,27,15864,11,63.43,48.8,{98245,98246,-98072},{98293,288,464,98208,98240,98190})
check(a[1].questId == 98245 and a[1].circuitQuestId == 98072, "visit the nearer field before port")
check(a[2].questId == 98246 and a[2].circuitQuestId == 98245, "avoid two trips to the same giver")
check(s.completed[98245] and s.completed[98246] and s.held[98072], "complete both inland jobs")
plain(snaps[1], function(x) x.questLog[2].isFailed = true end, "require two valid jobs")
plain(snaps[1], function(x) x.timeSeconds = nil end, "uncertain time")

-- Finish the northern chain and bring Krazek's Cookery to Booty Bay.
a, snaps, s, seconds = play(20,34,29731,33,41.42,20.72,{-213,188,-577,-601},{328,329,330,331,210,635,97420,627},{200,215,575,578,187,198,605,189,201,616})
check(a[1].questId == 188 and (a[1].circuitSaving or 0) >= 300, "finish Tiger Mastery")
check(a[3].questId == 328 and a[3].stepKind == "Accept", "collect the local chain")
check(a[7].questId == 329 and a[10].questId == 330 and a[13].questId == 331, "follow the chain")
check(a[15].questId == 210 and a[15].stepKind == "Accept", "take the southbound delivery")
check(s.player.xp == 47218 and s.player.level == 34 and #s.log == 0 and s.completedCount == 9,
  "identical rewards at the end")
check(seconds < 1050, "avoid an extra round trip")
plain(snaps[1], function(x) x.skippedStops[210] = true end, "a skipped delivery cannot justify the loop")
plain(snaps[1], function(_, t) t.tripPickupLimit = 0 end, "respect the search bound")
plain(snaps[1], function(_, t) t.questLogMaxSlots = 12 end, "protect free slots")
plain(snaps[1], function(_, t) t.crossZoneBatches.Alliance.Hunter = "held" end, "respect profile")
plain(snaps[1], function(x)
  local p = copy(x.player)
  p.name, p.questLog, p.completedQuests = "Other", {}, copy(x.completedQuests)
  p.flightPaths, p.hearthAvailable = copy(x.flightPaths), false
  p.pinnedStops, p.skippedStops, p.dungeonModes = {}, copy(x.skippedStops), {}
  x.partner = p
end, "leave partner routing alone")
print("Local returns", passed, failed)
assert(failed == 0)
