-- Local advice and repair tests. No generated data or external route needed.
local fg = {Data={terrain={version="a"}, inns={Inn={zone_id=1, x=12, y=10}}}}
local function load(name)
  return assert(loadfile("Addon/Core/"..name..".lua"))("ForeverGuide",fg)
end
load("Distance")
local guide = load("Itinerary")
local p = {zoneId=1, x=10, y=10, class="Hunter", race="NightElf", faction="Alliance", level=1}
local s = {player=p, questLogStatus="trusted", completedStatus="trusted", itinerary={},
  questLog={}, hearthWasRead=true, hearthstoneLocation={zoneId=1,x=10,y=10}}
local function quest(x)
  return {name="Work", giver_kind="npc", giver_zone_id=1, giver_x=x, giver_y=10,
    turnin_zone_id=1, turnin_x=20, turnin_y=10, quest_level=2,
    objectives={{kind="kill", zone_id=1,x=14,y=10}}}
end
local ctx={snapshot=s, player=p, dataVersion="data", pinnedSet={}, completedSet={}, logMap={},
  quests={[1]=quest(90),[2]=quest(11),[3]=quest(35)}, localEligibleSet={[1]=true,[2]=true,[3]=true},
  frontier={unresolved={}}, ctx={}, flightPaths={}}
local plan={schema=1, key="k", data="data", terrain="a", target=41, startZone=1,
  faction=p.faction,race=p.race,class=p.class,rows={{1,0,1},{1,1,1},{3,0,1},{2,0,1},{1,9,1}}}
fg.RoutePlan=plan
local calls, verdict, blocked=0, "ready", nil
fg.TravelRouter={SolveRoute=function(from, to, snap)
  assert(from==p and snap==s)
  calls=calls+1
  return {reachable=to.questId~=blocked, totalSeconds=math.abs(from.x-to.x), method="ground"}
end}
fg.Eligibility={CombatWindowFor=function() return 2 end,
  PickupReadiness=function() return function(id) return id==1 and verdict or "ready" end end}
local function nextStop()
  calls=0
  return guide.Select(ctx, {questLogMaxSlots=2},
    function(_,e) return not e and "absent" or e.ready and "ready" or "mid" end,
    function(e) return e and e.done end, function() return "Kill" end)
end
local head=nextStop()
assert(head.step.questId==1 and head.index==1 and calls==1)
assert(not next(s.itinerary), "a speculative plan wrote the cursor")
for _, change in ipairs({{"partner",{}},{"completedStatus","degraded"},{"questLogStatus","degraded"},
    {"runIntent",{1}},{"dungeonModes",{1}}}) do
  local k=change[1]
  local prior=s[k]
  s[k]=change[2]
  assert(not nextStop(),k)
  s[k]=prior
end
ctx.pinnedSet[2]=true
assert(not nextStop())
ctx.pinnedSet[2]=nil
p.race="Orc"
assert(not nextStop())
p.race="NightElf"
fg.Data.terrain.version="b"
assert(not nextStop())
fg.Data.terrain.version="a"
ctx.localEligibleSet[1]=nil
local repair=nextStop()
assert(repair.step.questId==2 and repair.index==1 and repair.selected==4 and calls<=4)
ctx.localEligibleSet[1]=true
blocked=1
assert(nextStop().step.questId==2)
blocked=nil
ctx.quests[1].quest_level=4
assert(nextStop().step.questId==2)
ctx.quests[1].quest_level=2
verdict="unconfirmed"
assert(nextStop().step.questId==2)
ctx.frontier.unresolved={{questId=1}}
assert(nextStop().step.questId==1)
ctx.quests[1].giver_kind="item"
assert(nextStop().step.questId==2)
ctx.quests[1].giver_kind="npc"
verdict="ready"
s.questLog={{},{}}
assert(not nextStop())
s.questLog={}
ctx.logMap[1]={}
assert(nextStop().step.stepKind=="Kill")
ctx.quests[1].objectives[1].source_quest_id=10
assert(nextStop().step.questId==2)
ctx.completedSet[10]=true
assert(nextStop().step.stepKind=="Kill")
ctx.logMap[1].done=true
assert(nextStop().step.questId==3)
s.committedHorizon={currentStep={zoneId=2,x=10,y=10},itinerary={selected=1}}
assert(nextStop().step.questId==2, "detour did not reprice local work")
s.committedHorizon=nil
s.skippedStops={[3]=true,[2]=true}
assert(not nextStop(), "a finished count did not grant turn-in readiness")
ctx.logMap[1].ready=true
assert(nextStop().step.stepKind=="TurnIn")
s.itinerary={key="k",index=5}
assert(nextStop().index==5)
s.itinerary={key="old",index=5}
p.level=2
assert(not nextStop())
plan.levels={[2]=5}
plan.rows[5][3]=2
assert(nextStop().index==5, "held local work could not resume")
p.level=1
plan.rows={{0,"Inn",1},{1,9,1}}
local bind=nextStop().step
assert(bind.stepKind=="Bind" and not bind.autoAcceptAllowed and bind.x==12)
s.itinerary={key="k",index=1,skip=1}
assert(nextStop().step.stepKind=="TurnIn" and s.hearthstoneLocation.x==10)
s.itinerary={}
s.hearthWasRead=false
assert(nextStop().step.stepKind=="TurnIn")
s.hearthWasRead=true
s.hearthstoneLocation.name="Inn"
assert(nextStop().step.stepKind=="TurnIn")
local nodes={{id="A",node={zone_id=1,x=11,y=10,requires={18},faction="Horde"}},
  {id="B",node={zone_id=1,x=12,y=10,requires={27}}}}
assert(guide.Flight(ctx,{fpDiscoveryDetourMaxYards=200},nodes).nodeId=="B")
assert(not ctx.flightPaths[27])
ctx.flightPaths[27]=true
assert(not guide.Flight(ctx,{fpDiscoveryDetourMaxYards=200},nodes))
-- A fresh build can recover held work much later in a long level. No
-- empty-log guess, completed objective, other zone or partner shortcut.
p.level, plan.target = 48, 60
s.itinerary = {key="previous"}
s.skippedStops, ctx.completedSet = {}, {}
plan.rows, plan.levels, plan.work = {}, {[48]=1,[59]=53}, {[1]={51,52}, [2]={53}}
for i=1,50 do plan.rows[i] = {3,0,48} end
plan.rows[51], plan.rows[52], plan.rows[53] = {1,1,48}, {1,9,48}, {2,9,59}
ctx.logMap = {}
assert(not nextStop())
ctx.logMap[1] = {}
assert(not nextStop(), "missing objective prerequisite")
ctx.completedSet[10] = true
assert(nextStop().index==51 and calls==1)
ctx.logMap[1].done = true
assert(not nextStop(), "completed work is no anchor")
ctx.logMap[1].ready = true
assert(nextStop().index==52)
s.partner = {}
assert(not nextStop())
s.partner = nil
p.zoneId = 2
assert(not nextStop())
p.zoneId, p.level = 1, 59
s.itinerary = {key="k",index=51}
ctx.logMap[2] = {ready=true}
assert(nextStop().index==53)
p.level = 60
assert(not nextStop())
print("Itinerary checks passed")
