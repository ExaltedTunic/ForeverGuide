-- Saved orders identify inns by a negative index. Append neutral inns so
-- adding them cannot silently change the meaning of an existing order.
local Inns = {}

function Inns.allowed(inn, faction)
  local f = inn.faction
  return inn.zone_id and inn.x and inn.y and
    (not f or f == "" or f == "Both" or f == "Neutral" or f == faction)
end

function Inns.ordered(data, faction)
  local list = {}
  for name,n in pairs(data.inns) do
    if Inns.allowed(n, faction) then
      list[#list+1] = {name=name, zone=n.zone_id, x=n.x, y=n.y, neutral=n.faction=="Neutral"}
    end
  end
  table.sort(list, function(a,b)
    if a.neutral ~= b.neutral then return b.neutral end
    if a.zone ~= b.zone then return a.zone < b.zone end
    if a.x ~= b.x then return a.x < b.x end
    if a.y ~= b.y then return a.y < b.y end
    return a.name < b.name
  end)
  return list
end

return Inns
