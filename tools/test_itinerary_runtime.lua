-- Exercise actual publication and slash commands with a short generated-world fixture.
local M = dofile("tools/journey_model.lua")
local function fixture()
  local fg=M.load()
  local state=M.newState(fg,{character="NightElfHunter",combat="classic"})
  local p=state.player
  local data=fg.Data
  data.terrain=data.terrain or {version="fixture"}
  data.inns.TestInn={faction=p.faction,zone_id=p.zoneId,x=p.x+1,y=p.y}
  fg.RoutePlan={schema=1,key="session",target=5,startZone=p.zoneId,
    race=p.race,class=p.class,faction=p.faction,data=data.manifest.data_version,
    terrain=data.terrain.version,rows={{0,"TestInn",1},{456,0,1},{456,2,1}}}
  local runtime=M.newRuntime(fg,state)
  return runtime,state
end
local runtime,state=fixture()
local step,route=runtime:current()
assert(step.stepKind=="Bind" and route.reachable and not step.autoAcceptAllowed)
local original=state.home
assert(ForeverGuideCharDB.itinerary.index==1)
SlashCmdList.FOREVERGUIDE("itinerary skip")
step=runtime:current()
assert(step.stepKind=="Accept" and step.questId==456)
assert(state.home==original and not ForeverGuideCharDB.skippedStops[0])
assert(ForeverGuideCharDB.itinerary.index==2)
assert(M.applyQuestAction(state,step))
step=runtime:current()
assert(step.objectiveIndex==2 and step.questId==456)
local index=ForeverGuideCharDB.itinerary.index
SlashCmdList.FOREVERGUIDE("itinerary off")
assert(not runtime.init.committedHorizon.itinerary)
assert(ForeverGuideCharDB.itinerary.index==index)
SlashCmdList.FOREVERGUIDE("itinerary on")
assert(runtime.init.committedHorizon.itinerary.index==index)

runtime,state=fixture()
step=runtime:current()
assert(step.stepKind=="Bind")
state.home={name="TestInn",zoneId=step.zoneId,x=step.x,y=step.y}
step=runtime:current()
assert(step.stepKind=="Accept" and ForeverGuideCharDB.itinerary.index==2)
assert(not ForeverGuideCharDB.itinerary.skip)
print("Live itinerary publication, confirmation, skip and disable passed")
