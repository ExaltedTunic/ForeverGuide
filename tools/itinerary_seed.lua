-- Build a pool of solo quests that can pay for reaching 60. This pass
-- simulates log state and earned XP only. Its clock is never a benchmark.
local M = dofile("tools/journey_model.lua")
local json = dofile("tools/dkjson.lua")
local fg = M.load()
local data, E, tuning = fg.Data, fg.Eligibility, fg.Tuning
local file = assert(io.open(arg[1]))
local base = assert(json.decode(file:read("*a")))
file:close()
assert(base.profile == "strict" and base.level == 60 and base.targetLevel == 60)
assert(base.dataVersion == data.manifest.data_version and base.terrain.version == data.terrain.version)
local profile = {character=base.observations.character, combat="classic"}
local s = M.newState(fg, profile)
local p = s.player
local start, batch, span = assert(tonumber(arg[2])), assert(tonumber(arg[3])), assert(tonumber(arg[4]))
local levels, included, exclusive, reachable = {}, {}, {}, {}
for _, a in ipairs(base.actions) do
  -- Merely picking up an unfinished quest is no evidence that the control
  -- already paid for a long farm.
  if a.kind == "TurnIn" then included[a.questId] = true end
end

local function apply(step)
  levels[#levels+1] = p.level
  assert(M.applyQuestAction(s, step), "invalid seed action on "..step.questId)
end

-- Retain a legal start and finish its open chains before growing the pool.
for _, a in ipairs(base.actions) do
  if p.level >= start then break end
  a.stepKind = a.kind
  p.zoneId, p.x, p.y = a.zoneId, a.x, a.y
  apply(a)
end

local function frontier()
  return assert(E.BuildFrontier({
    player=p, questLog=s.log, completedQuests=s.completed, flightPaths=s.flightPaths,
    dungeonModes={}, pinnedStops={}, skippedStops=s.skipped, professions=s.professions,
    professionsComplete=true, reputations={}, knownSpells={}, timeSeconds=s.now,
    hearthstoneLocation=s.home, hearthAvailable=true, hearthCooldownSeconds=0,
    questLogStatus="trusted", completedStatus="trusted", version=1, stateVersion=#levels+1,
  }, data, tuning))
end

-- Screen disconnected zones cheaply. Final replay prices every actual leg.
local function connected(zone, x, y)
  if not x or not y or not zone then return false end
  if reachable[zone] == nil then
    local dest = {zoneId=zone, x=x, y=y}
    local snapshot = {player=p, flightPaths={}, knownSpells={}, hearthAvailable=false}
    local out = fg.TravelRouter.SolveRoute(s.home, dest, snapshot, data, tuning)
    local back = fg.TravelRouter.SolveRoute(dest, s.home, snapshot, data, tuning)
    reachable[zone] = out and out.reachable and back and back.reachable or false
  end
  return reachable[zone]
end

-- Consume work before its reward or combat XP fades. Do not fill a gap
-- with a new long farm, hand-ins of assumed inventory, or a group quest.
local function priority(id)
  local q = data.quests[id]
  if not q or q.dungeon_id or q.is_group or q.excluded_by_hint or q.giver_kind == "item"
      or q.bag_delivery or q.sort_id == -284 or q.sort_id == -21
      or q.name:match("^A Donation of ") then return end
  local level = q.level or q.quest_level or 1
  if level < p.level-span or (q.quest_level or level) > p.level + E.CombatWindowFor(p.level, false, tuning)
      or not connected(q.giver_zone_id or q.zone_id, q.giver_x, q.giver_y)
      or not connected(q.turnin_zone_id or q.zone_id, q.turnin_x, q.turnin_y) then return end
  local fights, deadline = 0, level
  for _, o in ipairs(q.objectives) do
    if not connected(o.zone_id or q.zone_id, o.x, o.y)
        or (o.source_quest_id and not s.completed[o.source_quest_id]) then return end
    local count = E.SoloFights(o, o.count, "classic")
    if count then
      fights = fights + count
      deadline = math.min(deadline, (o.mob_min_level + o.mob_max_level) / 2 - 2)
    end
  end
  if fights > 60 and not included[id] then return end
  if fights > 0 or q.xp == nil or (q.xp_known ~= false and q.xp > 0)
      or #(q.downstream_ids or {}) > 0 then return deadline end
end

local kinds = {kill="Kill", collect="Collect", use="Use", explore="Explore"}
local function finish(id)
  local q = data.quests[id]
  if not s.held[id] then
    apply({questId=id, stepKind="Accept", zoneId=q.giver_zone_id or q.zone_id, x=q.giver_x, y=q.giver_y})
  end
  for i, o in ipairs(q.objectives) do
    if not s.held[id].objectives[i].finished then
      apply({questId=id, stepKind=kinds[o.kind] or "Interact", objectiveIndex=i,
        zoneId=o.zone_id or q.zone_id, x=o.x, y=o.y})
      if p.level >= 60 then return end
    end
  end
  apply({questId=id, stepKind="TurnIn", zoneId=q.turnin_zone_id or q.zone_id, x=q.turnin_x, y=q.turnin_y})
end

while s.log[1] do finish(s.log[1].questId) end
while p.level < 60 do
  local choices = {}
  for _, id in ipairs(frontier().eligible) do
    local rank = priority(id)
    if rank then choices[#choices+1] = {id=id, rank=rank} end
  end
  table.sort(choices, function(a,b)
    if a.rank == b.rank then return a.id < b.id end
    return a.rank < b.rank
  end)
  local before, level = #levels, p.level
  for i=1, math.min(batch, #choices) do
    local id = choices[i].id
    local q = data.quests[id]
    if not exclusive[q.exclusive_group_id] and not s.completed[q.disabled_by_quest]
        and not s.completed[q.available_until_completed] and not s.completed[id] then
      finish(id)
      if q.exclusive_group_id then exclusive[q.exclusive_group_id] = true end
    end
    if p.level ~= level then break end
  end
  if #levels == before then
    io.stderr:write(string.format("Solo seed stopped at %d (%d/%d XP)\n", p.level, p.xp, p.xpMax))
    os.exit(3)
  end
end
print(json.encode({seed=true, targetLevel=60, observations=profile,
  dataVersion=base.dataVersion, terrain={version=base.terrain.version, control=false},
  combat={fights=s.modeledFights}, actions=s.actions, levels=levels}))
