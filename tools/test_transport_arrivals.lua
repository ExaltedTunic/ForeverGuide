-- A long approach from a far dock must not bypass overland risk.
local fg = {}
for _, file in ipairs({"Data/Tuning","Core/Terrain","Core/TravelRouter"}) do
  assert(loadfile("Addon/"..file..".lua"))("ForeverGuide",fg)
end
local router, tuning = fg.TravelRouter, fg.Tuning
local function point(zone, x) return {zoneId=zone, x=x, y=50} end
local function node(zone, x, kind)
  return {zone_id=zone,x=x,y=50,kind=kind,name=kind,requires={}}
end
local function link(a,b,kind,cost)
  return {from_node_id=a,to_node_id=b,kind=kind,cost_seconds=cost,requires={}}
end
local function world(kind, border)
  local zone = {x_span=4000,y_span=4000}
  local graph = {
    nodes={start=node(1,10,kind), landing=node(2,10,kind)},
    edges={link("start","landing",kind,180)},
  }
  if border then
    graph.nodes.road=node(1,10,"zone_border")
    graph.nodes.endRoad=node(2,90,"zone_border")
    table.insert(graph.edges,link("road","endRoad","zone_border",30))
  end
  return {travel=graph,zones={zone_dimensions={[1]=zone,[2]=zone,[3]=zone},
    zone_min_levels={[2]=35}}}
end

local start, finish = point(1,10), point(2,90)
local s={player={level=20,class="Hunter",faction="Alliance"},flightPaths={}}
local risk=tuning.lethalZonePenaltySeconds + (35-20-tuning.lethalZoneLevelMargin)
  * tuning.lethalZoneExtraSecondsPerLevel
local function check(data, from, to, method, penalty)
  router.ClearPriceCache()
  local route=router.SolveRoute(from,to,s,data,tuning)
  assert(route.reachable and route.method==method,route.method)
  local total, cost=0,0
  for _,leg in ipairs(route.legs) do
    total=total+leg.seconds
    cost=cost+(leg.penaltySeconds or 0)
  end
  assert(cost==penalty and route.penaltySeconds==penalty)
  assert(math.abs(total-route.totalSeconds)<1e-5)
  for i=1,2 do
    if method=="hearth" then
      local seconds, _, hazard=router.PriceHearthLeg(to,s,data,tuning)
      assert(hazard==penalty and math.abs(seconds-total)<1e-5)
    else
      local seconds, how, _, hazard=router.PriceLeg(from,to,s,data,tuning)
      assert(how==method and hazard==penalty and math.abs(seconds-total)<1e-5)
    end
  end
  return total-penalty
end
for _,kind in ipairs({"boat","zeppelin","flight","portal"}) do
  local ferry=world(kind,false)
  local clock=check(ferry,start,finish,kind,risk)
  check(ferry,start,point(2,11),kind,0)
  check(ferry,point(2,10),finish,"ground",0)
  s.player.level=29
  assert(math.abs(check(ferry,start,finish,kind,0)-clock)<1e-5)
  s.partner={level=20,class="Hunter"}
  check(ferry,start,finish,kind,risk)
  s.partner=nil
  s.player.level=20
  -- The same risk applies once on the direct border. The distant
  -- landing would have appeared cheaper with a free final approach.
  assert(check(world(kind,true),start,finish,"ground",risk)==30)
end
local dock=world("boat",false)
s.hearthstoneLocation=start
s.hearthAvailable,s.hearthCooldownSeconds=true,0
for _,enabled in ipairs({true,false}) do
  router.SetHearthSegmentEnabled(enabled)
  check(dock,point(3,10),finish,"hearth",risk)
end
router.SetHearthSegmentEnabled(true)
print("Transport arrivals, border risk, duo level, hearth paths and elapsed prices passed")
