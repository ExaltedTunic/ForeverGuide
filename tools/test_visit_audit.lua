local audit = dofile("tools/visit_audit.lua")
local function npc(level)
  return {giver_kind="npc",giver_zone_id=1,giver_x=1,giver_y=1,quest_level=level}
end
local fg = {
  Data={quests={npc(4),npc(5),npc(4),npc(4)},zones={zone_dimensions={}}},
  Tuning={townSweepRadiusYards=280},
  Eligibility={
    CombatWindowFor=function(level) assert(level==2) return 2 end,
    PickupReadiness=function() return function(id)
      return id==3 and "unconfirmed" or "ready"
    end end,
  },
  Distance={Yards=function() return 12 end},
}
local state={fg=fg, log={},held={},player={level=2,zoneId=1,x=0,y=0}}
local init={lastSnapshot={questLogStatus="trusted"},lastFrontier={eligible={1,2,3,4}}}
local function record()
  local rows={}
  audit.record(state,init,{zoneId=1,questId=1},{method="ground"},rows,
    function(_,step) return step.questId~=4 end)
  return rows[1]
end
local r=record()
assert(#r.near==1 and r.near[1]==1 and #r.offers==1)
init.lastSnapshot.questLogStatus="degraded"
assert(#record().near==0)
print("Audit excludes over-level, unconfirmed, unexecutable and untrusted pickups")
