-- A real turn-in while the guide offers a separate, optional XP target.
local M = dofile("tools/journey_model.lua")
local function fixture()
  local fg = M.load()
  local s = M.newState(fg, {character="NightElfHunter",combat="classic",campSeconds=30})
  local p = s.player
  local mob = fg.Data.quests[5092].objectives[1]
  p.level, p.xpMax, p.xp = 50, M.xpToNext(50), 30000
  p.zoneId, p.x, p.y = mob.zone_id, mob.x, mob.y
  assert(M.applyQuestAction(s, {questId=5092,stepKind="Accept",objectiveIndex=0}))
  local entry = s.held[5092]
  for _,o in ipairs(entry.objectives) do o.finished, o.have = true, o.need end
  entry.readyToTurnIn = true
  fg.Data.terrain = fg.Data.terrain or {version="fixture"}
  fg.RoutePlan = {schema=1,key="exchange",target=60,startZone=141,
    race=p.race,class=p.class,faction=p.faction,data=fg.Data.manifest.data_version,
    terrain=fg.Data.terrain.version,rows={{5092,9,50},{3841,0,50},{5021,0,50}},
    exchanges={[1]={quest=3841,source=5092,index=1,level=50,earn=1050,gross=270,approach=0}}}
  local rt = M.newRuntime(fg,s)
  ForeverGuideCharDB.itinerary = {key="exchange",index=1}
  rt.init.campClock = {last=0,credit=0,visit=0}
  s.now = 11400
  local step, route = rt:current(true)
  local h = rt.init.committedHorizon
  assert(not step and route and h.camp and h.camp.replaces == 3841)
  assert(h.camp.fights == 4 and h.camp.goal == 31050 and #s.log == 1)
  assert(not ForeverGuideCharDB.itinerary.replaced)
  return fg, s, rt, route
end
local fg, s, rt, route = fixture()
local deadline = rt.init.campUntil
s.player.xp = 31049
s.now = s.now + 90
rt.init.Recompute(false)
local remaining = rt.init.committedHorizon.camp
assert(remaining and remaining.goal == 31050 and remaining.xpNeeded == 1)
assert(rt.init.campUntil == deadline and not ForeverGuideCharDB.itinerary.replaced)
-- One XP crosses the goal inside the same XP bucket. No simulated quest
-- credit, quest abandonment, persistent skip or false objective updates.
s.player.xp = 31050
rt.init.Recompute(false)
assert(not rt.init.committedHorizon.camp and ForeverGuideCharDB.itinerary.replaced[3841])
assert(not s.completed[3841] and not ForeverGuideCharDB.skippedStops[3841])
local turn = rt.init.committedHorizon.currentStep
assert(turn.questId == 5092 and M.applyQuestAction(s,turn))
local nextStep = rt:current(true)
assert(nextStep.questId == 5021)
fg, s, rt = fixture()
s.now = rt.init.campUntil
rt.init.Recompute(true)
assert(not rt.init.committedHorizon.camp and not ForeverGuideCharDB.itinerary.replaced)
fg, s, rt = fixture()
s.player.xp = 30400
SlashCmdList.FOREVERGUIDE("camps off")
assert(not rt.init.committedHorizon.camp and not ForeverGuideCharDB.itinerary.replaced)
assert(rt.init.committedHorizon.currentStep.questId == 5092)
fg, s, rt = fixture()
s.held[5092].readyToTurnIn = false
s.held[5092].objectives[1].finished = false
s.held[5092].objectives[1].have = 0
rt.init.Recompute(true)
assert(not rt.init.committedHorizon.camp and not ForeverGuideCharDB.itinerary.replaced)
print("Paid camp, XP threshold, interruption, overlap and itinerary checks passed")
