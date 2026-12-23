-- Standalone solo guidance, with the same adapter and publisher as a journey.
local M = dofile("tools/journey_model.lua")
local fg = M.load()
local s = M.newState(fg, {combat="classic",campSeconds=60})
local p = s.player
p.level, p.xpMax = 59, M.xpToNext(59)
p.xp, p.zoneId, p.x, p.y = p.xpMax - 720, 1377, 42, 35
for id in pairs(fg.Data.quests) do s.skipped[id] = true end
local clock = {}
local budget = fg.Camps.Budget
assert(budget(clock, 100, false)==0)
assert(budget(clock, 2000, false)==100)
assert(budget(clock, 2050, true)==50)
assert(budget(clock, 2100, true)==0)
assert(budget(clock, 2100, false)==0)
assert(budget(clock, 21100, false)==500)
assert(budget(clock, 21100, false, 59)==600)
assert(budget(clock, 21700, true, 59)==0)
assert(budget(clock, 21700, false, 59)==0)
assert(budget(clock, 21800, false, 59)==0)
assert(budget(clock, 0, false)==0)
local rt = M.newRuntime(fg, s)
rt:current()
assert(not rt.init.committedHorizon.camp)
local played = 19 * 600
s.now = played
local step, route = rt:current(true)
local camp = rt.init.committedHorizon.camp
assert(not step and camp and route and route.reachable and route.totalSeconds > 0)
assert(rt.init.committedHorizon.grindAdvice.kind == "camp")
assert(not s.camps and s.now == played and p.xp == p.xpMax - 720)
local q = fg.Data.quests[camp.source]
assert(not q.is_group and not q.dungeon_id and not q.class_id)
assert(q.faction == "Both" or q.faction == p.faction)
assert(q.objectives[camp.index].camp_spawns >= 5)
local snap = rt.init.lastSnapshot
local function choose(key, change)
  local copy = {}
  for k,v in pairs(snap) do copy[k] = v end
  copy[key] = change
  return fg.Camps.Choose(copy, fg.Data, fg.Tuning, {}, {}, {})
end
assert(not choose("campBudget",camp.total-1))
assert(choose("campBudget",camp.total))
assert(not choose("campSeconds",nil) and not choose("partner",{}))
assert(not choose("questLogStatus","degraded") and not choose("completedStatus","degraded"))
assert(not choose("pinnedStops",{1}) and not choose("questLog",{{questId=1}}))
assert(not choose("runIntent",{[1]=true}))
assert(not choose("dungeonModes",{dng_2057="Pickup"}))
local first = {questId=1,stepKind="Accept"}
local f = {quest={xp_known=true,level=59},xpValue=200,travel=1000,remainingTravel=200,completion=30}
local function offer(facts)
  return fg.Camps.Choose(snap,fg.Data,fg.Tuning,facts,{first},{})
end
assert(offer({f}))
f.bridgeValue = 10000
assert(not offer({f}))
-- The follow-up's XP only pays once its own travel is covered.
f.bridgeTime = 6000
assert(offer({f}))
-- A poor follow-up cannot spoil a profitable standalone reward.
f.xpValue = 10000
assert(not offer({f}))
f.xpValue, f.bridgeTime, f.bridgeValue = 200, nil, 0
first.stepKind = "TurnIn"
assert(not offer({f}))
first.stepKind = "Accept"
local many = {f}
for i=1,fg.Tuning.horizonMaxNextSteps do
  many[i+1] = {kind="Accept",quest=f.quest,xpValue=3000,travel=10,remainingTravel=20,completion=30}
end
assert(not offer(many))
fg.ApiCompat.GetGroupMemberCount = function() return 2 end
rt:current()
assert(not rt.init.committedHorizon.camp and not rt.init.activeRoute)
fg.ApiCompat.GetGroupMemberCount = function() return 0 end
step, route = rt:current()
assert(rt.init.committedHorizon.camp)
-- Changing group membership, pace and the session switch must also
-- work between XP updates.
SlashCmdList.FOREVERGUIDE("camps off")
assert(not rt.init.campSeconds and not rt.init.committedHorizon.camp and not rt.init.activeRoute)
SlashCmdList.FOREVERGUIDE("camps 2")
assert(not rt.init.campSeconds)
SlashCmdList.FOREVERGUIDE("camps 60")
step, route = rt:current()
assert(rt.init.campSeconds == 60 and rt.init.committedHorizon.camp.source == camp.source)
local old = p.xp
p.xp = old + 1
assert(not M.applyCamp(s, camp, route) and s.now == played)
p.xp = old
assert(not M.applyCamp(s, camp, nil) and s.now == played)
s.now=1
assert(not M.applyCamp(s,camp,route))
s.now=played
assert(M.applyCamp(s, camp, route))
assert(p.level == 60 and p.xp < camp.xp and #s.actions == 0 and s.completedCount == 0)
assert(s.camps.chargedSeconds == route.totalSeconds + camp.fights * camp.seconds)
assert(20 * s.camps.chargedSeconds <= s.now)
assert(s.camps.xp == camp.xp*camp.fights and s.camps.seconds == 60*camp.fights)
assert(s.now == played+s.travelSeconds+s.camps.seconds and s.milestoneSeconds[60] == s.now)
assert(not M.applyCamp(s, camp, route))
rt:current()
assert(not rt.init.committedHorizon.camp)
print("Solo camp, group, route and XP checks passed")
