local M = dofile("tools/journey_model.lua")
local fg = M.load()
local project = fg.Eligibility.ForFaction
local raw = fg.Data
local a = project(raw, "Alliance")
local q = a.quests[8151]
local friendly = {[4205]=1657, [5116]=1537, [5516]=1519}
assert(friendly[q.giver_npc_id] == q.giver_zone_id and q.giver_zone_id ~= 1638,
       "Alliance Hunter assigned an opposing class trainer")
assert(q.turnin_npc_id == 8405 and q.turnin_zone_id == 16)
assert(q.objectives[1].zone_id == 16 and q.has_giver_coords)
local h = project(a, "Horde")
assert(h.quests[8151].giver_npc_id == 3039)
assert(project(h, "Alliance").quests[8151].giver_npc_id == q.giver_npc_id)
assert(raw.quests[8151].giver_npc_id == 3039)

local old = {faction="Both", zone_id=1, giver_npc_id=1, giver_zone_id=1,
  turnin_npc_id=3, turnin_zone_id=2, turnin_x=10, turnin_y=13,
  objectives={{kind="talk",zone_id=2,x=10,y=13}},
  faction_stops={Horde={turnin={npc_id=4,name="Trainer",zone_id=5,x=50,y=60}},
    Alliance={giver={unplaced=true}}}}
local data = {manifest={faction_stops={1}}, quests={[1]=old}}
local other = project(data,"Horde").quests[1]
assert(other.turnin_npc_id==4 and other.objectives[1].zone_id==5 and other.giver_npc_id==1)
assert(old.objectives[1].zone_id==2 and old.turnin_npc_id==3)
local unknown = project(data,"Alliance").quests[1]
assert(unknown.source_unavailable and not unknown.giver_npc_id and not unknown.giver_x)
print("Independent faction pickups and rewards passed")
