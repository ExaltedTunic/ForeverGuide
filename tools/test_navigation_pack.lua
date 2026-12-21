-- Run against an extracted local navigation build and the matching Polestar checkout.
local base = assert(arg[1], "pass the directory containing ForeverGuide_Nav")
local upstream = assert(arg[2], "pass the Polestar v0.5.1 source directory")
stub, Enum = {}, {CompressionMethod={}}
dofile(upstream.."/tests/lua/stub_encoding.lua")
debugprofilestop = function() return os.clock()*1000 end
function geterrorhandler() return function(e) error(e) end end
local loaded = {}
C_AddOns = {LoadAddOn=function(name)
  assert(name:match("^ForeverGuide_Nav"))
  if loaded[name] then return true end
  local ns, root = {}, base.."/"..name.."/"
  for file in io.lines(root..name..".toc") do
    if file:sub(1,1) ~= "#" and #file > 0 then
      assert(loadfile(root..file:gsub("\\","/")))(name, ns)
    end
  end
  loaded[name]=true
  return true
end}
local fg = dofile("tools/journey_model.lua").load()
assert(loadfile("Addon/Core/Navigation.lua"))("ForeverGuide",fg)
C_AddOns.LoadAddOn("ForeverGuide_Nav")
local path = assert(ForeverGuide_NavEngine)
assert(not Polestar_NavEngine and not PolestarPathData)
local frames = {}
path.after=function(fn) frames[#frames+1]=fn end
path.budget=math.huge
local function check(zone,x,y,u,v,part)
  local p, dest = {zoneId=zone,x=x,y=y}, {zoneId=zone,x=u,y=v,walk=true}
  assert(not fg.Navigation.Aim(p,dest,"Alliance",0))
  local n=0
  while #frames>0 do
    n=n+1
    assert(n<100000)
    table.remove(frames,1)()
  end
  local yards, north, west = fg.Navigation.Aim(p,dest,"Alliance",1)
  assert(loaded[part] and yards and north and west, "No walk on "..part)
  print(zone,yards,north,west)
  return yards
end
local outward = check(11,38.18,50.89,33.26,51.51,"ForeverGuide_Nav_EK")
assert(outward>680 and outward<700 and not loaded.ForeverGuide_Nav_Kalimdor)
local back = check(11,33.26,51.51,38.18,50.89,"ForeverGuide_Nav_EK")
assert(back>700 and back<715)
check(141,58.69,44.27,63.35,42.14,"ForeverGuide_Nav_Kalimdor")
print("Navigation pack OK")
