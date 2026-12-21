-- Read the compiled addon data, so quest and transport locations match the client.
local side = assert(arg[1])
local function point(group, z, x, y)
  if z and x and y and x >= 0 and x <= 100 and y >= 0 and y <= 100 then
    print(group, z, math.floor(x*100+.5), math.floor(y*100+.5))
  end
end
local function usable(record)
  return not record.faction or record.faction == side or record.faction == "Both"
end
for _, list in ipairs({dofile("Addon/Data/Live/TravelGraph.lua").nodes,
                        dofile("Addon/Data/Live/Inns.lua")}) do
  for _, node in pairs(list) do
    if usable(node) then point("node", node.zone_id, node.x, node.y) end
  end
end
for i = 1, 7 do
  local quests = dofile("Addon/Data/Live/Quests_" .. i .. ".lua")
  for id, q in pairs(quests) do
    if usable(q) and not q.dungeon_id and not q.excluded_from_planning then
      point(id, q.giver_zone_id or q.zone_id, q.giver_x, q.giver_y)
      for _, o in ipairs(q.objectives or {}) do
        point(id, o.zone_id or q.zone_id, o.x, o.y)
      end
      point(id, q.turnin_zone_id or q.zone_id, q.turnin_x, q.turnin_y)
    end
  end
end
