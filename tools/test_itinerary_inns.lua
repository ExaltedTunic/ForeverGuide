local Inns = dofile("tools/itinerary_inns.lua")
local data = {inns={
  A={zone_id=22, x=10, y=11, faction="Alliance"},
  B={zone_id=22, x=10, y=11, faction="Both"},
  H={zone_id=12, x=1, y=1, faction="Horde"},
  Invalid={zone_id=1,x=5, faction="Neutral"},
  N={zone_id=2, x=2, y=4, faction="Neutral"},
}}
local a, h = Inns.ordered(data,"Alliance"), Inns.ordered(data,"Horde")
assert(#a == 3 and a[1].name == "A" and a[2].name == "B" and a[3].name == "N")
assert(#h == 3 and h[1].name == "H" and h[2].name == "B" and h[3].name == "N")
print("Neutral binds keep existing indices and exclude opposing inns")
