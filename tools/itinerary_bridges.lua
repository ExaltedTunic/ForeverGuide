-- A low-value prerequisite may only earn bridge credit once a sibling
-- requirement is satisfied. Delay its pickup, never advance a reward.
local M = dofile("tools/journey_model.lua")
local json = dofile("tools/dkjson.lua")
local fg = M.load()
local data, E, tuning = fg.Data, fg.Eligibility, fg.Tuning
local file = assert(io.open(arg[1]))
local base = assert(json.decode(file:read("*a")))
file:close()
local s = M.newState(fg, base.observations)
local rows, steps = {}, {}
for _, a in ipairs(base.actions) do
  local k = a.kind == "TurnIn" and 9 or a.objectiveIndex
  a.stepKind = a.kind
  steps[16*a.questId+k] = a
end
for line in io.lines(arg[2]) do
  local id, k = line:match("^(%d+)%s+(%-?%d+)%s*$")
  rows[#rows+1] = {id=assert(tonumber(id)), k=assert(tonumber(k))}
end

local function defer(i, id)
  local q = data.quests[id]
  if (q.xp_known ~= false and (q.xp or 0) > E.EffectiveTrivialXpCap(s.player, data, tuning))
      and s.player.level <= (q.max_useful_level or 60) then return end
  local siblings = {}
  for _, child in ipairs(q.downstream_ids or {}) do
    local nextQ = data.quests[child]
    local groups = nextQ and nextQ.prereq_groups or data.prereqs.prereq_groups[child] or {}
    for _, group in ipairs(groups) do
      local met = false
      for _, parent in ipairs(group) do
        if id == parent or s.completed[parent] then met = true break end
      end
      if not met then
        for _, parent in ipairs(group) do siblings[parent] = true end
      end
    end
  end
  if not next(siblings) then return end
  local f = E.BuildFrontier({
    player=s.player, questLog=s.log, completedQuests=s.completed, flightPaths=s.flightPaths,
    dungeonModes={}, pinnedStops={}, skippedStops=s.skipped, professions=s.professions,
    professionsComplete=true, reputations={}, knownSpells={}, timeSeconds=s.now,
    hearthstoneLocation=s.home, hearthAvailable=true, hearthCooldownSeconds=0,
    questLogStatus="trusted", completedStatus="trusted", version=1, stateVersion=i,
  }, data, tuning)
  for _, b in ipairs(f.blocked) do
    if b.questId == id and b.reason == "low XP joint prerequisite, no bridge credit" then
      for j=i+1,#rows do
        local r = rows[j]
        if r.id == id then return end
        if r.k == 9 and siblings[r.id] then
          local pickup = table.remove(rows, i)
          table.insert(rows, j, pickup)
          return true
        end
      end
    end
  end
end

for i=1,#rows do
  local r = rows[i]
  while r.id ~= 0 and r.k == 0 and defer(i, r.id) do r = rows[i] end
  if r.id ~= 0 then assert(M.applyQuestAction(s, assert(steps[16*r.id+r.k]))) end
  print(r.id.." "..r.k)
end
