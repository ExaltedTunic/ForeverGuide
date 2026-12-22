-- Compile only complete permutations of a locally simulated solo journey.
-- The second gate runs the actual addon on the compiled result.
local M = dofile("tools/journey_model.lua")
local json = dofile("tools/dkjson.lua")
local fg = M.load()
local file = assert(io.open(arg[1]))
local base = assert(json.decode(file:read("*a")))
file:close()
local profile = base.observations
assert((base.profile == "strict" or (base.seed and base.targetLevel == 60)) and not base.stall and not base.coverage and not base.camps)
assert(profile.combat == "classic" and base.terrain and not base.terrain.control)
assert(base.terrain.version == fg.Data.terrain.version and base.dataVersion == fg.Data.manifest.data_version)
local state = M.newState(fg, profile)
local p = state.player
local inns = {}
for name, n in pairs(fg.Data.inns) do
  if n.x and n.y and (not n.faction or n.faction == "" or n.faction == "Both" or n.faction == p.faction) then
    inns[#inns+1] = {name=name, zone=n.zone_id, x=n.x, y=n.y}
  end
end
table.sort(inns, function(a,b)
  if a.zone ~= b.zone then return a.zone < b.zone end
  if a.x ~= b.x then return a.x < b.x end
  if a.y ~= b.y then return a.y < b.y end
  return a.name < b.name
end)
local pending = {}
for _, a in ipairs(base.actions) do
  local k = a.kind == "TurnIn" and 9 or a.objectiveIndex
  assert(k >= 0 and k <= 9 and (k ~= 9 or a.kind == "TurnIn"))
  local key = 16 * a.questId + k
  assert(not pending[key], "duplicate in control")
  pending[key] = {questId=a.questId, stepKind=a.kind, objectiveIndex=a.objectiveIndex,
    zoneId=a.zoneId, x=a.x, y=a.y}
end
print("-- Generated locally. Progress and routes are always read from the client.")
print("local _, FG = ...")
print(string.format('FG.RoutePlan = {schema=1, key=%q, data=%q, terrain=%q,', arg[3], base.dataVersion, base.terrain.version))
print(string.format('  race=%q, class=%q, faction=%q, startZone=%d, target=%d, rows={',
  p.race, p.class, p.faction, p.zoneId, base.targetLevel))
for line in io.lines(arg[2]) do
  local id, k = line:match("^(%d+)%s+(%-?%d+)%s*$")
  id, k = assert(tonumber(id)), assert(tonumber(k))
  assert(p.level < base.targetLevel, "target reached before route ends")
  if id == 0 then
    print(string.format('  {0,%q,%d},', assert(inns[-k]).name, p.level))
  else
    assert(k >= 0 and k <= 9)
    local key = id*16 + k
    local step = assert(pending[key], "new or repeated action")
    print(string.format('  {%d,%d,%d},', id, k, p.level))
    assert(M.applyQuestAction(state,step), "illegal action "..line)
    pending[key] = nil
  end
end
assert(not next(pending) and p.level == base.targetLevel, "incomplete route")
assert(state.modeledFights <= base.combat.fights, "more quest combat")
print("}, levels={}, work={}}")
print("for index, row in ipairs(FG.RoutePlan.rows) do")
print("  local level = row[3]")
print("  FG.RoutePlan.levels[level] = FG.RoutePlan.levels[level] or index")
print("  if row[1] ~= 0 and row[2] ~= 0 then")
print("    local work = FG.RoutePlan.work[row[1]] or {}")
print("    work[#work+1] = index")
print("    FG.RoutePlan.work[row[1]] = work")
print("  end")
print("end")
