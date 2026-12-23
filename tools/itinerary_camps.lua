-- Offline only. Find independent quest trips worth replacing before pickup.
-- Run in a staged build with a compiled, strictly validated level 60 order.
-- stdout is a Lua suffix for that order. --sweep emits simulation rows instead.
local M = dofile("tools/journey_model.lua")
local json = dofile("tools/dkjson.lua")
local fg = M.load()
local plan, tuning = assert(fg.RoutePlan), fg.Tuning
local f = assert(io.open((assert(arg[1], "expected strict campaign report"))))
local base = assert(json.decode(f:read("*a")))
f:close()
assert(plan.target == 60 and base.level == 60 and base.profile == "strict"
  and base.observations.combat == "classic" and not base.observations.campSeconds
  and not base.camps and not base.coverage and not base.stall and #base.recoveries == 0
  and base.dataVersion == plan.data and base.terrain.version == plan.terrain
  and base.itinerary.repairs == 0, "expected matching quest-only itinerary")

local pace = tuning.objectiveSecondsPerKill
local profile = {character=base.observations.character, combat="classic"}
local state = M.newState(fg, profile)
local data, p = fg.Data, state.player
local rows, work, used, offers = {}, {}, {}, {}
local pricing = {player=p, flightPaths={}, hearthAvailable=false, knownSpells={}}
for _, node in pairs(data.travel.nodes) do M.learnFlight(pricing.flightPaths, node, p.faction) end

-- Use an optimistic graph only to shortlist. The replay below learns its
-- own flights, pays for binds and tracks movement and hearth cooldowns.
local function leg(a, b)
  local cost, mode, effect, risk = fg.TravelRouter.PriceLeg(a, b, pricing, data, tuning)
  if cost and not effect then return cost - (risk or 0), mode, risk or 0 end
  return math.huge
end

local function complete(entry, _, k)
  return entry.objectives[k] and entry.objectives[k].finished
end

local function anchors(i, dest)
  local from = rows[i-1]
  for _, c in ipairs(fg.Camps.Targets(data, p.level)) do
    if c.zoneId == from.zoneId and (c.faction == "Both" or c.faction == p.faction) then
      local approach, method, risk = leg(from,c)
      local o = data.quests[c.source].objectives[c.index]
      if approach <= 165 and method == "ground" and risk == 0
          and not fg.Camps.Overlaps(state.held, data.quests, o.target_npc_id, complete) then
        local list = offers[p.level] or {}
        offers[p.level] = list
        list[#list+1] = {at=i, source=c.source, index=c.index, approach=approach,
          xp=fg.Eligibility.SoloKillXp(p.level,c.mob), left=p.xpMax-p.xp,
          detour=approach+leg(c,dest)-leg(from,dest)}
      end
    end
  end
end

local j = 0
for i, row in ipairs(plan.rows) do
  local id, k = row[1], row[2]
  assert(row[3] == p.level)
  local step
  if id == 0 then
    local inn = assert(data.inns[k])
    step = {questId=0, zoneId=inn.zone_id, x=inn.x, y=inn.y, name=k}
  else
    j = j+1
    step = assert(base.actions[j])
    step.stepKind = step.kind
    assert(id == step.questId and k == (step.kind == "TurnIn" and 9 or step.objectiveIndex))
  end
  rows[i] = step
  if i > 1 then anchors(i, step) end
  p.zoneId, p.x, p.y = step.zoneId,step.x,step.y
  if id ~= 0 then
    local q = data.quests[id]
    local groups = q.prereq_groups or data.prereqs.prereq_groups[id] or {}
    for _, group in ipairs(groups) do
      for _, dep in ipairs(group) do used[dep] = true end
    end
    for _, o in ipairs(q.objectives or {}) do
      if o.source_quest_id then used[o.source_quest_id] = true end
    end
    local w = work[id] or {first=i, level=p.level, earn=0, seconds=0, indices={}}
    work[id] = w
    local before, xp, level, cap = state.now, p.xp, p.level, p.xpMax
    assert(M.applyQuestAction(state,step))
    w.earn = w.earn + p.xp - xp + (level < p.level and cap or 0)
    w.seconds = w.seconds + state.now - before
    w.indices[#w.indices+1] = i
  end
end
assert(j == #base.actions and p.level == 60)
local candidates = {}
for id, w in pairs(work) do
  if w.first > 1 and not used[id] and offers[w.level] and w.earn > 0 then
    local cost, start = w.seconds
    for _, i in ipairs(w.indices) do
      p.level = plan.rows[i][3]
      start = start or rows[i-1]
      cost = cost + leg(rows[i-1],rows[i])
      if rows[i+1] and rows[i+1].questId ~= id then
        cost = cost + leg(rows[i],rows[i+1]) - leg(start,rows[i+1])
        start = nil
      end
    end
    local best, value
    for _, a in ipairs(offers[w.level]) do
      local n = math.ceil(w.earn/a.xp)
      local gain = cost - a.detour - pace*n
      if a.at <= w.first and a.source ~= id and n*a.xp < a.left and a.approach+pace*n <= 600
          and gain >= 40 and gain < math.huge and (not value or gain > value) then
        best, value = a, gain
      end
    end
    if best then
      candidates[#candidates+1] = {at=best.at, quest=id, source=best.source, index=best.index,
        approach=math.ceil(best.approach), level=w.level, earn=w.earn}
    end
  end
end
table.sort(candidates, function(a,b) return a.quest < b.quest end)

-- Each replay has the same world, character and fixed destination rows.
-- Cache only the most recent leg for each row. Reuse requires the same
-- origin, level, learned nodes, inn and hearth readiness. A camp is always
-- priced from the current state. The final strict replay has no such cache.
local lastLeg = {}
local function learned(paths)
  local keys = {}
  for id, known in pairs(paths) do
    if known then keys[#keys+1] = type(id)..":"..tostring(id) end
  end
  table.sort(keys)
  return table.concat(keys,",")
end

-- This cheaper replay tests each omission separately. It does not replace
-- the final strict run through the actual publication and eligibility gates.
local function replay(schedule, seconds, limit)
  local s = M.newState(fg,{character=profile.character,combat="classic",campSeconds=seconds})
  local player = s.player
  local snap = {player=player,flightPaths=s.flightPaths,knownSpells={},campSeconds=seconds}
  local ctx = {snapshot=snap,player=player,logMap=s.held,completedSet=s.completed,quests=fg.Data.quests}
  local skipped = {}
  local previousZone, flights
  flights = learned(s.flightPaths)
  s.arrivals, s.changes = 0, 0
  local function route(dest, allowHearth, i)
    snap.hearthstoneLocation = s.home
    snap.hearthCooldownSeconds = math.max(0,s.hearthReadyAt-s.now)
    snap.hearthAvailable = allowHearth and snap.hearthCooldownSeconds == 0
    local prev = i and lastLeg[i]
    if prev and prev.level == player.level and prev.zone == player.zoneId
        and prev.x == player.x and prev.y == player.y and prev.flights == flights
        and prev.inn == s.home.name and prev.ready == snap.hearthAvailable then
      return prev.route
    end
    local r = fg.TravelRouter.SolveRoute(player,dest,snap,fg.Data,tuning)
    if i and r and r.reachable then
      lastLeg[i] = {route=r, level=player.level, zone=player.zoneId, x=player.x, y=player.y,
        flights=flights, inn=s.home.name, ready=snap.hearthAvailable}
    end
    if r and r.reachable then return r end
  end
  for i, a in ipairs(rows) do
    if player.level >= 60 and not skipped[a.questId] then return end
    local bid = schedule[i]
    if bid then
      local paid = s.camps and s.camps.chargedSeconds or 0
      snap.campBudget = math.min(600, (s.now-paid)/19-paid-1, limit-paid)
      local camp = fg.Camps.Exchange(ctx,tuning,bid,nil,complete)
      if camp then
        if not M.applyCamp(s,camp,route(camp,false)) then return end
        skipped[bid.quest] = true
      end
    end
    if not skipped[a.questId] then
      while M.teachNearbyFlight(s) do flights = learned(s.flightPaths) end
      local travel = s.travelSeconds
      if not M.applyTravel(s,route(a,true,i)) then return end
      if a.questId ~= 0 then
        if previousZone and previousZone ~= a.zoneId then
          s.arrivals = s.arrivals + s.travelSeconds - travel
          s.changes = s.changes + 1
        end
        previousZone = a.zoneId
      end
      player.zoneId, player.x, player.y = a.zoneId, a.x, a.y
      if a.questId == 0 then
        s.home = {zoneId=a.zoneId,x=a.x,y=a.y,name=a.name}
        s.now = s.now+5
      elseif not M.applyQuestAction(s,a) then return end
    end
  end
  if player.level == 60 and #s.log == 0 then return s end
end

if arg[2] == "--sweep" then
  assert(plan.exchanges, "stage the validated offers first")
  print("pace/cap","elapsed","travel","turnIns","questFights","transitions",
    "campFights","campTime","finishXp","questChanges","arrivalTime")
  for i=3,#arg do
    local rate, cap = arg[i]:match("^(%d+)/(%d+)$")
    local s = replay(plan.exchanges,assert(tonumber(rate)),assert(tonumber(cap)))
    if not s then
      print(arg[i], "incomplete")
    else
      local camps = s.camps or {}
      print(arg[i],s.now,s.travelSeconds,s.completedCount,s.modeledFights,s.zoneTransitions,
        camps.fights or 0,camps.chargedSeconds or 0,s.player.xp,s.changes,s.arrivals)
    end
    io.stdout:flush()
  end
  return
end

local control = assert(replay({},pace,0))
assert(math.abs(control.now-base.targetSeconds)<0.01, "campaign replay diverged")
local best = {}
for _, bid in ipairs(candidates) do
  bid.gross = math.huge
  local s = replay({[bid.at]=bid},pace,600)
  if s and s.camps and s.completedCount == base.completedQuests-1
      and s.modeledFights <= base.combat.fights and s.travelSeconds < base.travelSeconds
      and (s.riskPenaltySeconds or 0) <= (base.riskPenaltySeconds or 0) then
    local saving = control.now - s.now
    local paid = s.camps.chargedSeconds
    local prev = best[bid.level]
    if saving >= math.max(60,paid/4) and (not prev or saving > prev.saving) then
      bid.gross, bid.saving = math.floor(saving+paid), saving
      best[bid.level] = bid
    end
  end
end

-- A saving in isolation can disappear after earlier trips change hearth
-- timing or the level at a hand-in. Retain only positive marginal savings
-- in the combined order at the fastest allowed pace.
local chosen, prior = {}, control
for level=1,59 do
  local b = best[level]
  if b then
    chosen[b.at] = b
    local s = replay(chosen,pace,math.huge)
    local marginal = s and prior.now - s.now
    local camp = s and s.camps and s.camps.visits[#s.camps.visits]
    if camp and camp.replaces == b.quest and s.completedCount == prior.completedCount-1
        and marginal >= math.max(60,camp.chargedSeconds/4)
        and s.travelSeconds < prior.travelSeconds and s.zoneTransitions <= control.zoneTransitions
        and (s.riskPenaltySeconds or 0) <= (control.riskPenaltySeconds or 0) then
      b.gross = math.min(b.gross,math.floor(marginal+camp.chargedSeconds))
      prior = s
    else
      chosen[b.at], best[level] = nil, nil
    end
  end
end

print("FG.RoutePlan.exchanges = {")
for level=1,59 do
  local b = best[level]
  if b then
    print(string.format("  [%d]={quest=%d,source=%d,index=%d,level=%d,earn=%d,gross=%d,approach=%d},",
      b.at,b.quest,b.source,b.index,b.level,b.earn,b.gross,b.approach))
  end
end
print("}")
