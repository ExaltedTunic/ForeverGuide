-- Input to the offline C++ search. Export only the control journey's
-- quests and the corresponding faction's movement graph.
local M=dofile('tools/journey_model.lua')
local J=dofile('tools/dkjson.lua')
local fg=M.load()
local base=assert(J.decode(assert(io.open(arg[1])):read('*a')))
local s=M.newState(fg,base.observations)
local d,t=fg.Data,fg.Tuning
local function ok(n) return n.faction==nil or n.faction=="" or n.faction=="Both" or n.faction==s.player.faction end
local function sorted(x)
 local ids={} for k in pairs(x) do ids[#ids+1]=k end table.sort(ids) return ids
end
local function out(k,r)
 print(k,#r)
 for _,v in ipairs(r) do print(unpack(v)) end
end
local fastLevel = s.player.class == 'Druid' and 30 or 20
local fast = fg.TravelRouter.EffectiveGroundSpeed({player={level=fastLevel,class=s.player.class}}, t)
print('SPEED',t.groundSpeedYardsPerSecond,fast,fastLevel,t.groundFactorOpen)
local nodes,num={},{}
for _,key in ipairs(sorted(d.travel.nodes)) do
 local n=d.travel.nodes[key]
 if ok(n) then
  num[key]=#nodes
  nodes[#nodes+1]={#nodes,n.zone_id,n.x,n.y,n.kind,(n.kind=='flight' and #n.requires>0) and 1 or 0}
 end
end
out('NODES',nodes)
local edges={}
local function published(e)
 local c=e.cost_seconds or (e.kind=='flight' and t.flightBaseSeconds or assert(false,e.kind))
 if e.kind=='boat' or e.kind=='zeppelin' then
  for _,r in ipairs(d.travel.edges) do
   if r.kind==e.kind and r.to_node_id==e.from_node_id and r.from_node_id==e.to_node_id then
    return c+(c+r.cost_seconds)/2
   end
  end
  return c*2
 end
 return c
end
for _,e in ipairs(d.travel.edges) do
 local a,b=num[e.from_node_id],num[e.to_node_id]
 if a and b and ok(e) then
  edges[#edges+1]={a,b,published(e),e.kind=='flight' and 1 or 2}
 end
end
out('EDGES',edges)
local zones={}
for _,z in ipairs(sorted(d.zones.zone_dimensions)) do
 local r=d.zones.zone_dimensions[z]
 if r.x_span and r.y_span then zones[#zones+1]={z,r.x_span,r.y_span} end
end
out('ZONES',zones)
local inns={}
for _,i in pairs(d.inns) do if ok(i) and i.x and i.y then inns[#inns+1]={i.zone_id,i.x,i.y} end end
table.sort(inns,function(a,b) if a[1]~=b[1] then return a[1]<b[1] end if a[2]~=b[2] then return a[2]<b[2] end return a[3]<b[3] end)
out('INNS',inns)
print('HOME',s.home.zoneId,s.home.x,s.home.y)
local picked,route={},{ }
for i,a in ipairs(base.actions) do
 if a.kind=='Accept' then picked[a.questId]=i end
 route[i]={a.questId,a.kind=='TurnIn' and 9 or a.objectiveIndex or 0}
end
local ids=sorted(picked)
print('QUESTS',#ids)
for _,id in ipairs(ids) do
 local q=assert(d.quests[id])
 local l=q.level or q.quest_level or 1
 local ql=q.quest_level or l
 print(id,l,ql,q.min_level or 1,q.required_max_level or -1,q.xp_known~=false and q.xp or 0,0,q.max_useful_level or l+6,q.turnin_seconds or t.turninSeconds,
 q.giver_zone_id or q.zone_id,assert(q.giver_x),assert(q.giver_y),q.turnin_zone_id or q.zone_id,assert(q.turnin_x),assert(q.turnin_y),
 (q.exclusive_group_id and tonumber(tostring(q.exclusive_group_id):match("%d+$")) or -1),q.parent_quest or -1,q.disabled_by_quest or -1,q.available_until_completed or -1,q.available_starting_with or -1)
 assert(#q.objectives<9)
 print(#q.objectives)
 for j,o in ipairs(q.objectives) do
  local time=o.kind=='kill' and t.objectiveSecondsPerKill or o.kind=='collect' and t.objectiveSecondsPerCollect or t.objectiveSecondsPerOther
  local n=fg.Eligibility.SoloFights(o,o.count,'classic') or 0
  assert((o.mob_max_level or 0)<70)
  print(o.zone_id or q.zone_id,assert(o.x),assert(o.y),n,math.min(t.objectiveSecondsCap,o.count*time),o.mob_min_level or 0,o.mob_max_level or 0,o.target_npc_id or -1,o.target_item_id or -1,o.source_quest_id or -1)
 end
 local groups=q.prereq_groups or d.prereqs.prereq_groups[id] or {}
 print(#groups)
 for _,g in ipairs(groups) do print(#g,unpack(g)) end
end
print('XPTABLE')
for l=1,59 do print(M.xpToNext(l)) end
local walks={}
for _,z in ipairs(sorted(d.terrain.walks)) do
 local points=d.terrain.walks[z][s.player.faction] or {}
 for _,a in ipairs(sorted(points)) do
  for _,b in ipairs(sorted(points[a])) do walks[#walks+1]={z,a,b,points[a][b]} end
 end
end
out('WALKS',walks)
out('ROUTE',route)
