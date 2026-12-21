-- Small deterministic checks, independent of the installed navigation build.
local fg = {Data={zones={zone_dimensions={[11]={x_span=1000,y_span=1000}}}}}
for _,file in ipairs({"Data/Tuning","Core/Terrain","Core/TravelRouter","Core/Navigation"}) do
  assert(loadfile("Addon/"..file..".lua"))("ForeverGuide",fg)
end
local t, router, data, mesh = fg.Tuning, fg.TravelRouter, fg.Data, fg.Terrain
local a, b = {zoneId=11,x=10,y=10}, {zoneId=11,x=20,y=10}
local function id(p) return p.x*100*10001 + p.y*100 end
local rows = {[id(a)]={[id(b)]=3500*1000000},[id(b)]={[id(a)]=1100*1000000}}
mesh.Attach(data, {schema=1, maps={[11]={0,1000,-10,2000,-10}},walks={[11]={Alliance=rows}}})
data.travel = {nodes={},edges={}}
t.hearthSaveThresholdSeconds = 20
local s = {player={faction="Alliance",class="Hunter",level=10},flightPaths={}}
local function near(x,y) assert(math.abs(x-y)<0.00001, tostring(x).." ~= "..tostring(y)) end
local function check(from,to,cost)
  local sec = router.PriceLeg(from,to,s,data,t)
  near(sec,cost)
  local r = router.SolveRoute(from,to,s,data,t)
  assert(r.reachable)
  near(r.totalSeconds,cost)
end
check(a,b,350/7)
check(b,a,110/7)
check(a,{zoneId=11,x=30,y=10},260/7)
s.player.faction="Horde"
check(a,b,130/7)
s.player.faction="Alliance"
s.player.level=20
check(a,b,350/9.1)
s.partner={level=10,class="Hunter"}
check(a,b,350/7)
s.partner=nil
s.player.level=10
local wet={[id(a)]={[id(b)]=1500*1000000+500}}
near(mesh.Seconds({walks={Alliance=wet}},"Alliance",10,10,20,10,14,100),100/14+50/(7*2/3))
-- A blocked walking route makes an unlocked flight worthwhile. The reverse
-- flight would lose to a downhill walk. A locked taxi must stay locked.
local graph = {nodes={},edges={}}
for key,p in pairs({west=a,east=b}) do
  graph.nodes[key]={zone_id=11,x=p.x,y=p.y,kind="flight",name=key,requires={9}}
end
for _,pair in ipairs({{"west","east"},{"east","west"}}) do
  table.insert(graph.edges,{from_node_id=pair[1],to_node_id=pair[2],kind="flight",
    cost_seconds=25,requires={9}})
end
data.travel=graph
check(a,b,350/7)
s.flightPaths[9]=true
check(a,b,25)
check(b,a,110/7)
s.flightPaths={}
s.hearthAvailable,s.hearthCooldownSeconds,s.hearthstoneLocation=true,0,b
local route=router.SolveRoute(a,b,s,data,t)
assert(route.method=="hearth")
s.hearthCooldownSeconds=90
assert(router.SolveRoute(a,b,s,data,t).method=="ground")
-- A superficially closer pickup can be on the wrong side of a ridge.
local function price(i,j)
  local d={p={a=100,b=105},a={b=90,r=15},b={a=30,r=35},r={a=110,b=120,r=0}}
  return i==j and 0 or d[i][j]
end
local job,gain=mesh.BestFirst("p",{{"a","r"},{"b","r"}},price,10)
assert(job=="b" and gain==75)
assert(not mesh.BestFirst("p",{{"a","r"},{"b","r"}},price,100))
assert(not mesh.BestFirst("p",{{"a"},{"b"},{"c"},{"d"}},price,0))

local pending, cancelled = {}, 0
ForeverGuide_NavEngine={
  Available=function(map) return map==0 end,
  Find=function(map,p,dest,cb,opts)
    assert(opts.profile=="Alliance" and opts.style=="fastest")
    pending[#pending+1]=function()
      cb({p,{x=950,y=1900},dest},100,{yards=220})
    end
    return {}
  end,
  Cancel=function() cancelled=cancelled+1 end
}
local nav=fg.Navigation
b.walk=true
local other={zoneId=11,x=25,y=10,walk=true}
assert(not nav.Aim(a,b,"Alliance",1))
assert(not nav.Aim(a,other,"Alliance",2) and cancelled==1)
pending[1]()
assert(not nav.Aim(a,other,"Alliance",3))
pending[2]()
local distance,north,west=nav.Aim(a,other,"Alliance",4)
near(distance,220)
assert(north==50 and west==0)
local _,nextNorth,nextWest=nav.Aim({zoneId=11,x=10,y=5},other,"Alliance",5)
assert(nextNorth<0 and nextWest<0)
assert(not nav.Aim(a,{zoneId=11,x=30,y=10},"Alliance",6))
InCombatLockdown=function()return true end
assert(not nav.Aim(a,b,"Alliance",7) and #pending==2)
print("Directed prices, transport, trip ordering and stale paths passed")

-- The endpoint is exact. A short approach to a cached origin costs time,
-- while a different destination, floor-agnostic long offset or side cannot borrow it.
local real = data.zones.zone_dimensions[11]
near(mesh.Seconds(real,"Alliance",10.5,10,20,10,7,95),355/7)
assert(not mesh.Seconds(real,"Alliance",11,10,20,10,7,90))
assert(not mesh.Seconds(real,"Alliance",10.5,10,20.1,10,7,95))
local forecast=mesh.Forecast(data)
assert(forecast ~= data and not forecast.zones.zone_dimensions[11].walks)
assert(mesh.Forecast(data)==forecast and forecast.terrainWorld==data)
assert(data.zones.zone_dimensions[11].walks)
-- Both graph searches must respect distinct prices on an intermediate walk.
local network={nodes={},edges={}}
for i,p in ipairs({{1,10},{11,10},{11,20},{2,20}}) do
  network.nodes[tostring(i)]={zone_id=p[1],x=p[2],y=10,kind="border",name=tostring(i)}
end
for _,pair in ipairs({{"1","2"},{"2","1"},{"3","4"},{"4","3"}}) do
  table.insert(network.edges,{from_node_id=pair[1],to_node_id=pair[2],kind="zone_border",cost_seconds=30})
end
data.travel=network
s.hearthAvailable=false
local east,westEnd={zoneId=1,x=10,y=10},{zoneId=2,x=20,y=10}
check(east,westEnd,60+350/7)
check(westEnd,east,60+110/7)
print("Nearby starts, stable forecasts and directional transfers passed")
