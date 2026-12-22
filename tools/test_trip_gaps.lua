-- Reduced solo journeys using real quest data, the live driver and Classic combat.
-- Negative IDs mark ready quests. Other hubs keep the regular frontier active.
local M = dofile("tools/journey_model.lua")
local fg = M.load()
local passed, failed = 0, 0
local function check(ok, name)
  if ok then passed = passed + 1 else failed = failed + 1 print("FAIL", name) end
end
local function setup(level, xp, zone, x, y, held, offers, done, partial)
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
  for id, index in pairs(partial or {}) do
    local o = s.held[id].objectives[index]
    o.have, o.finished = o.need, true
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

-- Two rewards in Auberdine cannot justify leaving the nearby collection behind.
local a, snaps, s, seconds = play(1,12,652,148,50.84,25.63,{1002,-2118,985,-4762},{4811,1141,3524},{4761,984,1001})
check(a[1].questId == 1002 and a[1].stepKind == "Collect" and a[1].circuitQuestId == 4762,
  "close the local loop before leaving Cliffspring")
plain(snaps[1], function(x) x.hearthWasRead = false end, "no trip estimate without a hearth reading")
plain(snaps[1], function(x) x.player.xp = x.player.xpMax - 1 end, "respect a level from the reward")

a, snaps = play(1,17,17682,148,36.1,44.93,{1138},{4740,947,2139,4763,986,729,982,965,97914,4723},{985})
check(a[1].questId == 4740 and a[1].circuitQuestId == 1138, "take the board hunt on the same beach trip")
plain(snaps[1], function(_, t) t.questLogMaxSlots = 9 end, "leave room for other pickups")

-- Just after the level opens a new hub, the two deliveries can fall outside
-- the selected cluster. The second has a gated reply beside the first.
a, snaps = play(2,28,16,11,10.58,60.59,{},{293,98190,98191,98209,631,632,88756,40,60,62},{292,98189})
check(a[1].questId == 293 and a[1].circuitQuestId == 98190 and a[2].questId == 98190,
  "leave Menethil with both Stormwind letters")
check(a[1].stepKind == "Accept" and a[2].stepKind == "Accept", "only offer real pickups")
plain(snaps[1], function(x) x.skippedStops[98191] = true end, "ignore a skipped reply")
plain(snaps[1], function(_, t) t.tripPickupLimit = 1 end, "cap the number of priced offers")
plain(snaps[1], function(_, t) t.crossZoneBatches.Alliance.Hunter = "held" end, "honor the selected profile")
plain(snaps[1], function(x)
  local p = copy(x.player)
  p.name, p.questLog, p.completedQuests = "Other", {}, copy(x.completedQuests)
  p.flightPaths, p.hearthAvailable = copy(x.flightPaths), false
  p.pinnedStops, p.skippedStops, p.dungeonModes = {}, copy(x.skippedStops), {}
  x.partner = p
end, "leave partner routing alone")

a, snaps, s, seconds = play(5,28,22694,10,33.42,76.35,{-134,-181},{160,230,337,67,96137,96138})
check(a[1].questId == 134 and a[1].circuitQuestId == 181, "secure the unlock before the other reward")
check(a[2].questId == 160 and a[2].stepKind == "Accept" and a[5].questId == 181,
  "unlock the delivery before taking it to Darkshire")
check(#s.log == 0 and s.completed[160] and s.completed[134] and s.completed[181] and seconds < 400,
  "finish all three rewards in one crossing of Duskwood")
plain(snaps[1], function(x) x.skippedStops[160] = true end, "ignore a skipped branch")

a, snaps = play(1,36,18220,405,66.66,10.93,{1459,1454,1382,1385},{261,5501,5821,94841},{1458})
check(a[1].questId == 261 and a[1].circuitQuestId == 1382, "carry the hunt between two distant deliveries")
plain(snaps[1], function(x) table.remove(x.questLog, 4) end, "one destination cannot justify this trip")
plain(snaps[1], function(_, t) t.tripPickupLimit = 0 end, "respect the hunt search limit")

-- The ready reward already earns its maximum age credit. Charge that
-- credit against the net saving, including the return to this camp.
a, snaps = play(1,36,42356,405,36.22,79.25,{-1459,1455,261,6161,-5821,-1369,1370},{5943,6132,6134},{1458,1384},{[6161]=1})
local function aged(x)
  for _, entry in ipairs(x.questLog) do
    if entry.questId == 1459 then entry.readySince = x.timeSeconds - 2400 end
  end
end
local pick = replan(snaps[1], aged)
check(pick.questId == 261 and pick.stepKind == "Kill" and pick.circuitQuestId == 1459
  and pick.circuitSaving >= 60 and pick.circuitSaving < 70, "finish the hunt on the way to the collection")
plain(snaps[1], function(x,t) aged(x) t.turnInStalenessCapSeconds = 700 end, "respect higher age credit")

a, snaps = play(1,37,19261,405,51.61,84.32,{-1466},{5943,5501,79229,6132,1373},{1459})
check(a[1].questId == 5943 and a[1].circuitQuestId == 1466, "include the caravan before returning north")
plain(snaps[1], function(x) x.timeSeconds = nil end, "no return comparison with an unknown clock")

a, snaps, s, seconds = play(5,38,63921,16591,65.41,74,{95975,95121,-95118},{94857,94923,94999,95983,96063,96081},{95957},{[95121]=1})
check(a[1].questId == 95121 and a[1].objectiveIndex == 2 and a[1].circuitQuestId == 95118,
  "finish the remaining field objective first")
check(a[2].questId == 95975 and a[2].stepKind == "Collect", "finish the other field job")
check(a[3].questId == 95975 and a[3].stepKind == "TurnIn" and a[3].circuitQuestId == 95121,
  "collect the near reward before the two in town")
check(#s.log == 0 and s.completed[95121] and s.completed[95118] and s.completed[95975]
  and seconds < 760, "complete the Riverglades trip in one return")
-- Three final objectives, two reward camps. Handing in the first
-- collection immediately sends the player back over the same path.
a, snaps, s, seconds = play(5,27,15895,11,49.8,18.26,{98245,98246,98072},{})
check(a[1].questId == 98246 and a[2].questId == 98245 and a[3].questId == 98072,
  "complete the Wetlands field circuit before retrieving the rewards")
check(s.completed[98245] and s.completed[98246] and s.held[98072].readyToTurnIn and seconds < 900,
  "reach the same Wetlands reward camp with all three collections finished")

a, snaps, s, seconds = play(6,31,14051,405,54.86,26.13,{186,-97284,1439},{1440})
check(a[1].questId == 1439 and a[2].stepKind == "TurnIn" and a[3].questId == 1440,
  "finish the Desolace collection at the current camp before leaving")
check(s.completed[1439] and s.completed[1440] and s.completed[97284] and seconds < 250,
  "combine the two Desolace deliveries")

a, snaps, s, seconds = play(11,39,43816,33,34.4,62.52,{-606,600,209},{95384,607})
check(a[1].questId == 600 and a[2].questId == 209 and a[5].questId == 606,
  "clear both field jobs before returning to Booty Bay")
check(#s.log == 0 and s.completed[607] and s.completed[95384] and seconds < 2650,
  "finish all five Stranglethorn rewards in one return")

-- The letter starts at our feet. Taking it on the way back forces
-- a second visit to this camp after the local job is done.
a, snaps, s, seconds = play(6,29,27807,267,51.89,58.68,{},{98059,563},{562,555,98071})
check(a[1].questId == 563 and a[2].questId == 98059 and a[4].stepKind == "TurnIn",
  "carry the Hillsbrad letter through the local loop")
check(s.completed[563] and s.completed[98059] and seconds < 630,
  "deliver the letter after finishing the local job")

-- Finish the short follow-up first, then share kills with a collection
-- already in the log. Leave the delivery in the log until it is on route.
a, snaps, s, seconds = play(17,38,56492,16591,74.17,17.18,{-95988,95059},
  {95957,95975,95121,95118,95983,96063},{94928})
check(a[1].questId == 95988 and a[4].questId == 95957 and a[4].stepKind == "TurnIn",
  "clear the Riverglades hand-ins before the long delivery")
check(a[6].questId == 95121 and a[7].questId == 95118 and a[7].stepKind == "Accept",
  "pick up the matching kill objective while passing its giver")
-- A measured approach can put the shared field before the delivery.
-- Allow only that specific insertion, with a priced saving and immediate resumption.
local delivery = a[8].questId == 95059 and 8 or 9
check(delivery == 8 or (a[8].questId == 95118 and a[8].stepKind == "Kill"
    and a[8].objectiveIndex == 2 and a[8].circuitQuestId == 95059
    and (a[8].circuitSaving or 0) >= fg.Tuning.outingFieldMinSavingsSeconds),
  "only a priced shared kill can advance ahead of the delivery")
check(a[delivery].questId == 95059 and a[delivery].stepKind == "Interact"
    and a[delivery+1].questId == 95059 and a[delivery+1].stepKind == "TurnIn",
  "complete the Riverglades delivery on this pass")
check(#s.log == 0 and s.completed[95059] and s.completed[95118] and s.completed[95121]
  and s.completed[95975] and seconds < 1700, "finish the Riverglades circuit with all six rewards")
-- One of the collection targets matches the held kill quest,
-- but the two other collections would send us across Duskwood.
a = play(1,22,1200,10,73.54,46.82,{174,163,164,165,96139,56},{101})
check(a[1].questId == 96139 and a[1].stepKind == "Collect",
  "a scattered collection cannot use the shared-target detour allowance")
-- A pickup 88 seconds ahead is on the way to the same recipient.
a, snaps, s, seconds = play(4,24,19326,11,63.43,48.8,{-98072},{469})
check(a[1].questId == 469 and a[1].stepKind == "Accept" and s.completed[469]
  and s.completed[98072] and seconds < 410, "take the Wetlands letter on the reward trip")
check(replan(snaps[1], function(x) x.player.xp=x.player.xpMax-1 end).questId == 98072,
  "do not move a level-earning reward behind the letter")
-- A similar pickup with an additional field stop cannot ride the
-- same delivery exception, even if the field is close to the inn.
local letter = fg.Data.quests[469]
local original = letter.objectives[1]
letter.objectives[1] = copy(original)
letter.objectives[1].x, letter.objectives[1].y, letter.objectives[1].kind = 10, 54, "explore"
local extra = replan(snaps[1], function() end)
letter.objectives[1] = original
check(extra.questId == 98072 and extra.stepKind == "TurnIn", "reject a separate field stop")

a, snaps = play(1,32,52217,33,27,77.13,{198,201,605,189},{575})
check(a[1].questId == 575 and a[1].stepKind == "Accept",
  "pick up the fifth job before flying north from Booty Bay")
check(replan(snaps[1], function(_,t) t.outingRegionMinSavingsSeconds=10000 end).questId ~= 575,
  "keep the protected departure if a second crossing is cheap")
-- Both rewards are in Moonglade. Flying out before the Silithus
-- collection forces a second trip across Kalimdor.
a, snaps, s, seconds = play(4,58,59127,1377,81.87,18.93,{5527,6844},{},{1126,1125,1124,6762})
check(a[1].questId == 5527 and a[1].stepKind == "Collect" and a[1].circuitQuestId == 6844
  and a[1].circuitSaving >= 300, "collect the reliquary on the first Silithus pass")
check(a[2].zoneId == 493 and a[3].zoneId == 493 and a[4].zoneId == 493
  and s.completed[5527] and s.completed[6844] and #s.log == 0, "one trip home for both rewards")
check(replan(snaps[1], function(x) x.pinnedStops = {6844} end).questId == 6844,
  "a pinned delivery outranks the collection")
check(replan(snaps[1], function(x) x.player.xp = x.player.xpMax-1 end).questId == 6844,
  "do not postpone a delivery that earns the next level")
check(replan(snaps[1], function(x) x.hearthWasRead = false end).questId == 6844,
  "require a known hearth state before comparing the two trips")
check(replan(snaps[1], function(_, t) t.outingRegionMinSavingsSeconds = 10000 end).questId == 6844,
  "respect the minimum saving for a shared return")

-- A short flight to Wetlands used to interrupt a two-objective hunt.
a, snaps, s, seconds = play(5,27,34663,267,51.19,66.45,{536,98459},{631})
check(a[1].questId == 536 and a[1].circuitQuestId == 98459 and a[2].questId == 536
  and a[3].questId == 536 and a[3].stepKind == "TurnIn", "finish both Hillsbrad objectives before flying")
check(a[4].zoneId == 11 and a[5].zoneId == 11 and #s.log == 0 and s.completed[98459],
  "deliver in Wetlands without a flight back")
check(replan(snaps[1], function(_, t) t.outingFieldMinSavingsSeconds = 10000 end).questId == 98459,
  "keep the original order if the local saving is too small")

-- Dry Times starts and ends in Lakeshire, but its intervening stops
-- require a risky detour without flights. Isolate the first greedy pick.
a, snaps = play(1,16,10209,44,23.4,45.5,{},{116,92,129,3741},{125})
local function noFlights(x, t)
  x.flightPaths, x.hearthAvailable, x.hearthCooldownSeconds = {}, false, 690
  t.horizonMaxNextSteps = 0
end
check(replan(snaps[1], noFlights).questId == 129, "include danger between pickup and reward")
local pinned = replan(snaps[1], function(x,t) noFlights(x,t) x.pinnedStops = {116} end)
check(pinned.questId == 116 and pinned.penaltySeconds > 0, "leave the risky pickup available to pin")
-- These Dustwallow pickups share a hub. One leads to Theramore. The
-- other goes across the sea for an item and returns to the giver.
local _, driver = setup(41,31368,15,41.01,75.73,{},
  {1252,1258,1259,1260,1448,212,1691,1707,1135,1175,1453,1396,710,595,605,600,209},
  {1204,1282,1302})
driver:current()
local function boardPick(limit)
  return replan(driver.init.lastSnapshot, function(x,t)
    x.committedHorizon = {currentStep={questId=1252, stepKind="Accept"}}
    if limit then t.carryMinLegSeconds = limit end
  end)
end
check(boardPick().questId == 1252, "finish the local message before the overseas return trip")
check(boardPick(10000).questId == 1258, "keep the ordinary priority below the departure threshold")

-- Preserve the competing Loch Modan bid in this reduced frontier. The
-- full journey has more eligible offers and uses the shipped multiplier.
local red, redDriver = setup(17,13554,44,21.39,45.35,{},
  {418,257,297,298,385,436,86758,1138,4740,947,2139,433,353,399,5713},
  {985,2138,4762,129,40,60,62,65,85,90,94,106,118,120,123,136,161,179,182})
red.flightPaths = {[3841]=true,[523]=true,[931]=true,[2409]=true}
redDriver:current()
local function depart(change)
  return replan(redDriver.init.lastSnapshot, function(x,t)
    t.sameContinentBonusFraction = 0.4
    if change then change(x,t) end
  end)
end
local hub = depart()
check(hub.questId == 1138 and hub.travelMethod == "hearth" and hub.circuitQuestId == 418
  and hub.circuitSaving >= 600, "reach the compact Darkshore hub before the long portal trip")
check(depart(function(x) x.player.xp = 11651 end).questId == 418,
  "require enough quest rewards for the next level")
check(depart(function(_,t) t.tripPickupLimit = 3 end).questId == 418,
  "respect the bound on the number of rewards")
check(depart(function(x) x.hearthAvailable, x.hearthCooldownSeconds = false, 30 end).travelMethod ~= "hearth",
  "never spend a cooling stone")
check(depart(function(x) x.pinnedStops = {418} end).questId == 418, "keep the pinned portal trip")

local beach = {1002,4725,4727,4728,4722,5713,1176,1104,120,132,385,257,298,86758,353,399}
a, snaps = play(1,12,2097,148,50.84,25.63,{-4762,1002},beach,{1001,4681,4761})
check(a[1].questId == 1002 and a[1].circuitQuestId == 4762, "collect near the waiting Buzzbox")
plain(snaps[1], function(x) x.player.xp = x.player.xpMax-1 end, "keep an immediate level")
a, snaps = play(1,12,5660,148,51.29,24.57,{-4762},beach,{1001,1002,4681,4761})
check(a[1].questId == 4727 and a[1].circuitQuestId == 4762, "take the turtle delivery back to town")
plain(snaps[1], function(x) x.questLog[1].readySince = x.timeSeconds-2400 end,
  "charge the full credit for an overdue reward")
a, snaps = play(1,12,10423,148,37.09,62.18,{4722},beach,{1001,1002,4681,4761,4762,4727})
check(a[1].questId == 4728 and a[1].circuitQuestId == 4722, "combine deliveries to the same recipient")
a = play(1,22,17795,11,44.31,24.7,{-470},
  {469,295,299,288,276,294,86614,436,269,98190,98189},{306,463})
check(a[1].questId == 470 and a[1].stepKind == "TurnIn",
  "leave Daily Delivery at the Wetlands quest hub for the regular pickup pass")

local late, lateDriver = setup(57,50000,616,16,52,{},
  {96077,8284,8282,8318,8304,8306,8464,8465,6024,211,5242,5903,5527,969,621,5281,
   92101,2743,4283,8279,8285,8323,8287,96676},{8278,94832,96550,96529,5165})
for _,node in pairs(fg.Data.travel.nodes) do M.learnFlight(late.flightPaths,node,"Alliance") end
local letter = lateDriver:current()
check(letter.questId == 96077 and letter.circuitQuestId == 8284 and letter.travelMethod == "ground",
  "pick up the nearby letter before choosing the hearth destination")
plain(lateDriver.init.lastSnapshot, function(x) x.hearthWasRead = false end,
  "require a confirmed hearth reading on the late departure")
plain(lateDriver.init.lastSnapshot, function(_,t) t.outingRegionMinSavingsSeconds = 10000 end,
  "require a material advantage for the complete itinerary")
-- A synthetic uphill walk on the real four-job Teldrassil frontier.
-- All other walks use ordinary estimates, independent of local map inputs.
fg = M.load()
fg.Terrain.Attach(fg.Data,{schema=1,maps={},walks={
  [141]={Alliance={[5205*10001+5636]={[4516*10001+4264]=22000*1000000}}}
}})
local start,driver=setup(5,900,141,52.05,56.36,{932,488,87288,487},
  {475,490,918,919,928,997,2159,2459,2541,3519,99046,99047,99053},
  {456,458,459,3117,97979,4495,916,457,97977,917,920,921,96606,96634,2438},{[488]=2})
local hill = driver:current()
local hillSnap = driver.init.lastSnapshot
check(hill.questId==487 and hill.stepKind=="Kill" and hill.circuitQuestId==488
  and (hill.circuitSaving or 0)>100, "advance held work before the uphill walk")
check(#driver.init.committedHorizon.nextSteps==0 and not start.held[487].readyToTurnIn,
  "replan after the field objective")
check(replan(hillSnap,function(_,t) t.visitBeamSavings=900 end).questId==488,
  "retain the original order below the threshold")
check(replan(hillSnap,function(x) x.pinnedStops={488} end).questId==488,
  "a pin beats the wider search")
plain(hillSnap,function(x) x.questLogStatus="degraded" end,"a degraded log cannot start a beam trip")
-- These small directed distances are synthetic. They replace both
-- zones' tables so different local navigation caches give the same test.
local function installTerrain(approach)
  fg=M.load()
  fg.Terrain.Attach(fg.Data,{schema=1,maps={},walks={
    [11]={Alliance={}},[33]={Alliance={}}
  }})
  local function walk(origin,x,y,seconds)
    local code=function(a,b)return math.floor(a*100+.5)*10001+math.floor(b*100+.5) end
    local r=fg.Data.zones.zone_dimensions[11].walks.Alliance
    local i=code(origin[1],origin[2])
    r[i]=r[i] or {}
    r[i][code(x,y)]=math.floor(seconds*91)*1000000
  end
  walk({38.91,52.34},65.39,71.01,250)
  walk({38.91,52.34},56.37,40.4,approach)
  walk({56.37,40.4},65.39,71.01,102)
  walk({65.39,71.01},59.53,72.67,28)
  walk({65.39,71.01},60.33,73.77,24)
end
installTerrain(115)
local localSteps, localSnaps=play(3,21,18715,11,38.91,52.34,{-279,484,306},
  {276,463,470,98282,98197},{305})
check(localSteps[1].questId==276 and localSteps[1].stepKind=="Accept"
    and localSteps[1].circuitQuestId==484 and localSteps[2].questId==484
    and localSteps[3].questId==276,"visit the giver before visiting the shared field")
check(replan(localSnaps[1],function(x) x.pinnedStops={484} end).questId==484,
  "a pin overrides the new pickup")
-- Terrain data and the router cache are immutable for a session.
installTerrain(320)
local costly=play(1,21,18715,11,38.91,52.34,{-279,484,306},
  {276,463,470,98282,98197},{305})
check(costly[1].questId==484,"a costly approach cannot get a free pickup")
local letterSteps=play(1,34,17889,33,38.04,3.01,{-189,-213,-577,-578,330},
  {210,331,188,97420,601,627},{185,186,187,328,329,616})
check(letterSteps[1].questId==330 and letterSteps[1].stepKind=="Interact"
    and (letterSteps[1].circuitSaving or 0)>300,"finish a local hand-off before the distant return")
local visitState, visitDriver=setup(34,21029,33,37.74,3.3,{-189,-213,-577,-578,210},
  {188,97420,601,627},{185,186,187,328,329,330,331,616})
local firstVisit=visitDriver:current()
local visit=visitDriver.init.committedHorizon.returnVisit
check(visit and visit.a==188 and visit.b==97420 and firstVisit.questId==188,
  "price both loops and the original hand-in")
check(not visitState.held[188] and not visitState.held[97420] and
  #visitDriver.init.committedHorizon.nextSteps==0,"a forecast cannot award either pickup")
local visitSnap=visitDriver.init.lastSnapshot
check(replan(visitSnap,function(x) x.pinnedStops={210} end).questId==210,
  "preserve the pinned delivery")
plain(visitSnap,function(x) x.player.xp=x.player.xpMax-1 end,"keep the level-earning reward")
plain(visitSnap,function(x) x.questLogStatus="degraded" end,"verify the log before delaying the return")
plain(visitSnap,function(x) x.hearthWasRead=false end,"require an observed hearth for both orders")

-- One synthetic ridge makes the nearest hand-in the expensive approach.
-- The other directions fall back to ordinary ground estimates.
fg=M.load()
fg.Terrain.Attach(fg.Data,{schema=1,maps={},walks={
  [141]={Alliance={}},[148]={Alliance={}},
  [405]={Alliance={[2824*10001+667]={[3888*10001+2716]=16500*1000000}}}
}})
local function tree(held,x)
  local state,runtime=setup(7,1056,141,x,36.81,held,{99047,490,928,2159,99053},{99046})
  state.home={zoneId=141,x=58.69,y=44.27}
  local step=runtime:current()
  return step,runtime.init.lastSnapshot,runtime.init.committedHorizon
end
local message,homeSnap,homePlan=tree({-489,-487,483},37.55)
check(message.questId==99047 and message.stepKind=="Accept" and message.circuitQuestId==489,
  "collect the message beside the player before using the stone")
check(#homePlan.nextSteps==0, "do not spend the stone before a confirmed pickup")
plain(homeSnap,function(x) x.hearthWasRead=false end,"do not assume the stone was read")
plain(homeSnap,function(_,t) t.questLogMaxSlots=10 end,"skip the extra message near capacity")
check(tree({-489,483},37.54).questId==489,"one waiting reward cannot justify the message")
check(tree({-489,-487,483},37.94).questId==489,"a distant giver cannot interrupt protected work")

local coast,coastSnaps=play(2,10,3689,148,40.3,59.73,{-958,-1001},{955,98025},{953,954})
check(coast[1].questId==958 and coast[1].circuitQuestId==1001 and coast[2].questId==1001,
  "avoid doubling back between rewards and the next giver")
plain(coastSnaps[1],function(x) x.player.xp=x.player.xpMax-1500 end,
  "the reward pair cannot look through a level change")
local coastFields=play(5,11,246,148,44.17,36.29,{-956},{957,984,2118,985,2138,4761},{955})
check(coastFields[2].questId==957 and coastFields[3].circuitQuestId==957
    and coastFields[3].stepKind=="Accept" and coastFields[4].stepKind=="Accept"
    and coastFields[5].questId==957 and coastFields[5].stepKind=="Interact",
  "load both village jobs before starting the long round trip")

local camp=play(2,31,6360,405,66.2,9.63,{},{97284,1438,5741,5561,1439,1440},{1458,1437,1465,1459})
check(camp[1].questId==97284 and camp[1].circuitQuestId==1438 and camp[2].questId==1438,
  "keep a field trip and its nearby delivery ahead of the far giver")
local ridge,ridgeSnaps=play(2,36,64396,405,28.24,6.67,{-6027,-1456},{6132,6134,5501,5943},{5741})
check(ridge[1].questId==1456 and ridge[1].circuitQuestId==6027 and ridge[2].questId==6027,
  "charge each directed approach through the onward pickup")
check(replan(ridgeSnaps[1],function(x) x.pinnedStops={6027} end).questId==6027,
  "an explicit pin takes precedence over an exit estimate")
plain(ridgeSnaps[1],function(x) x.questLogStatus="degraded" end, "require a reliable reward pair")
plain(ridgeSnaps[1],function(_,t) t.outingFieldMinSavingsSeconds=200 end,
  "small savings cannot overturn the ordinary reward order")
local shortLoop=play(1,30,35800,405,66.74,10.87,{},{97284,1438,5741,5561,1439,1440,1458},{1437,1465,1453})
check(shortLoop[1].circuitQuestId~=1438,"a closer round trip can bring us back before departure")
local function parked(skipChild)
  local state,runtime=setup(31,12700,405,54.86,26.13,{-97284,1439,186},{1440,5561,97329},{1438,1437,1458,1453,185})
  if skipChild then state.skipped[1440]=true end
  runtime.init.committedHorizon={tripSchedule={{questId=186,region="returnHunt",zoneId=33,
    departure=1453,visit=97329,visitLevel=32,expiry=33,level=30,x=27.8,y=9.6,saving=139,started=state.now-1000}}}
  local step=runtime:current()
  return step,runtime.init.committedHorizon
end
local gather,heldPlan=parked(false)
check(gather.questId==1439 and gather.stepKind=="Collect" and gather.circuitQuestId==97284
    and heldPlan.tripSchedule and heldPlan.tripSchedule[1].questId==186 and #heldPlan.nextSteps==0,
  "finish the local chain without releasing a reserved hunt in another zone")
check(parked(true).circuitQuestId~=97284,"a skipped child cannot promise the return")

-- Synthetic terrain tables keep the fixtures independent of the
-- optional navigation pack.
fg=M.load()
fg.Terrain.Attach(fg.Data,{schema=1,maps={},walks={
  [11]={Alliance={}},[33]={Alliance={}},
  [16591]={Alliance={}}
}})
local hunt,huntSnaps=play(1,22,16329,11,44.31,24.7,{-470,-98282},{294,469},{277})
check(hunt[1].questId==294 and hunt[1].stepKind=="Accept" and hunt[1].circuitSaving>=30,
  "take the hunt on approach to the two ready rewards")
plain(huntSnaps[1],function(x) x.questLogStatus="degraded" end,"do not count uncertain rewards")
plain(huntSnaps[1],function(x) x.player.xp=x.player.xpMax-3000 end,"stop the forecast before a level")
check(replan(huntSnaps[1],function(x) x.questLog[1].readySince=x.timeSeconds-2400 end).questId~=294,
  "old rewards retain their return credit")

local coastTrip,coastLog=play(7,27,10618,11,38.81,52.39,{},
  {87491,98245,98246,469,472,98072,464,98208,288,98293},{471,299,484})
check(coastTrip[1].questId==98245 and coastTrip[1].circuitQuestId==87491
    and coastTrip[2].questId==98246 and coastTrip[3].questId==469,
  "collect both jobs before riding past the giver")
check(coastTrip[4].questId==87491 and coastTrip[4].circuitQuestId==469
    and coastTrip[6].stepKind=="TurnIn" and coastTrip[7].questId==98246
    and coastTrip[7].circuitQuestId==469,"finish the short hand-off and visit the northern field first")
plain(coastLog[1],function(_,t) t.questLogMaxSlots=8 end,"reserve room for later pickups")
plain(coastLog[1],function(x) x.hearthWasRead=false end,"no assumed hearth state for the shared approach")

local river,riverLog=play(4,37,48035,16591,41.18,62.92,{-94614,94842},{94931,94678,95147},{94963})
check(river[1].questId==94931 and river[2].questId==94678 and river[2].circuitQuestId==94842,
  "load the faction's hunt before leaving for the isolated field")
check(river[3].questId==94842 and river[3].circuitQuestId==94678 and river[4].questId==94842,
  "combine the collections before cashing in at their shared hub")
local opposite=fg.Data.quests[94532]
local faction=opposite.faction
opposite.faction="Alliance"
check(replan(riverLog[2],function()end).questId~=94678,
  "do not advance a mutually exclusive same-faction choice")
opposite.faction=faction

local fieldRoute,fieldLog=play(4,38,65034,16591,68.15,48.57,{-95988,95121,95118},
  {95957,95975,95254},{95961,96067})
check(fieldRoute[1].questId==95988 and fieldRoute[2].questId==95957,
  "unlock the shared field trip at the nearby reward before departure")
local depart=replan(fieldLog[1],function(x) x.skippedStops[95975]=true end)
check(depart.questId==95121 and depart.circuitQuestId==95988,
  "leave for the field if the conversation cannot unlock its collection")

local flight,flightLog=play(4,40,49584,33,27.17,77.01,{},
  {574,207,97047,97048,192,196,623,97332,602,627,93443,670},{203,204,604,617,191,195,601})
check(flight[1].questId==574 and flight[1].circuitQuestId==97047 and flight[2].questId==207
    and flight[3].stepKind=="Kill" and flight[4].questId==97047,"collect the hunts before their shared flight destination")
check(replan(flightLog[1],function(x) x.pinnedStops={97047} end).questId==97047,
  "a pin overrides the flight comparison")

-- A remote message wins the shorter search. A collection that unlocks
-- the next field nearby changes the first action when the chain is legal.
fg=M.load()
fg.Terrain.Attach(fg.Data,{schema=1,maps={},walks={
  [33]={Alliance={
    [2482*10001+2303]={[2295*10001+1202]=9100*1000000,[2335*10001+4824]=24500*1000000},
    [2295*10001+1202]={[2470*10001+893]=3800*1000000}
  }}
}})
local kur,kurDriver=setup(40,56010,33,24.82,23.03,{97048,207,192,196},{205},
  {97047,203,204,574,191,195},{[207]=1})
local second=kur.held[207].objectives[2]
second.have,second.finished=second.need,true
local collect=kurDriver:current()
check(collect.questId==207 and collect.stepKind=="Collect","finish the active collection before a distant delivery")
local interrupted=replan(kurDriver.init.lastSnapshot,function(x) x.skippedStops[205]=true end)
check(interrupted.questId==97048 and interrupted.circuitQuestId==207,
  "do not reserve a field trip for a skipped follow-up")

print("Trip gaps", passed, failed)
assert(failed == 0)
