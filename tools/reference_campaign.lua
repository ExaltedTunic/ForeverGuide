-- Price the whole parsed solo stream independently of the tested quest set.
-- Inferred work and the price of any XP shortfall are separate diagnostics.
local M = dofile("tools/journey_model.lua")
local json = dofile("tools/dkjson.lua")
local function read(path)
  local f = assert(io.open(path))
  local value = assert(json.decode(f:read("*a")))
  f:close()
  return value
end
local Inns = dofile("tools/itinerary_inns.lua")
local fg = M.load()
local stream = read(arg[1])
local profile = {character="NightElfHunter",combat="classic",starterSeconds={}}
local coverage = {itemStarts=0, groupQuests=0, dungeonQuests=0, unknownRewards=0,
  explicit=0, inferred=0, extraCommands=0, missingLocations=0}
-- Same solo profile as the production run. Remove a whole unavailable
-- quest, never just its objective. Do not award a blocked turn-in.
local function restricted(list, single, wanted)
  if not list then return single and single ~= wanted end
  for _,id in ipairs(list) do if id == wanted then return false end end
  return true
end

local function prerequisites(q,id)
  return q.prereq_groups or fg.Data.prereqs.prereq_groups[id] or {}
end

local function solo(source)
  local result, accepted, completed, reasons = {}, {}, {}, {}
  local function blocked(id)
    local q = fg.Data.quests[id]
    if not q then return "unknown" end
    if (q.faction and q.faction ~= "Both" and q.faction ~= "Alliance")
        or restricted(q.class_ids,q.class_id,3) or restricted(q.race_ids,q.race_id,4) then
      return "character"
    end
    if q.required_skill then return "profession" end
    if q.dungeon_id then return "dungeon" end
    if q.is_group then return "group" end
    if q.excluded_from_planning then return "excluded" end
    if not q.giver_x or not q.giver_y or not q.turnin_x or not q.turnin_y then return "location" end
    for _,o in ipairs(q.objectives) do
      if not o.x or not o.y then return "location" end
    end
    for _, group in ipairs(prerequisites(q,id)) do
      local ok = false
      for _,dep in ipairs(group) do if completed[dep] then ok=true break end end
      if not ok then return "prerequisite" end
    end
  end
  for _, a in ipairs(source) do
    if a.k == 0 then
      local reason = blocked(a.q)
      if reason then reasons[reason] = (reasons[reason] or 0)+1 else accepted[a.q] = true end
    end
    if not a.q or accepted[a.q] then
      result[#result+1] = a
      if a.k == -1 then completed[a.q] = true end
    end
  end
  return result, reasons
end
if arg[2] == "--filter" then
  local eligible, excluded = solo(stream)
  local ids = {}
  for _,a in ipairs(eligible) do
    if a.k == 0 then ids[#ids+1] = a.q end
  end
  print(json.encode({ids=ids,excluded=excluded}))
  return
end
local checked, excluded = solo(stream)
assert(not next(excluded) and #checked == #stream, "invalid solo schedule")
local specified = {}
for _,a in ipairs(stream) do
  if a.q then
    local q = assert(fg.Data.quests[a.q], "quest absent from data")
    if a.k == 0 then
      specified[a.q] = {}
      if q.giver_kind == "item" then
        -- No observed item acquisition times. Charge one normal fight,
        -- without awarding another kill, and report every such assumption.
        profile.starterSeconds[tostring(a.q)] = fg.Tuning.objectiveSecondsPerKill
        coverage.itemStarts = coverage.itemStarts + 1
      end
      if q.is_group then coverage.groupQuests = coverage.groupQuests + 1 end
      if q.dungeon_id then coverage.dungeonQuests = coverage.dungeonQuests + 1 end
      if not q.xp_known then coverage.unknownRewards = coverage.unknownRewards + 1 end
    elseif a.k > 0 then
      specified[a.q][a.k] = true
    end
  end
end

local work = {}
local function add(id, k, inferred)
  local q = fg.Data.quests[id]
  local a = {questId=id, objectiveIndex=math.max(0,k)}
  if k == 0 then
    a.stepKind = "Accept"
    a.zoneId,a.x,a.y = q.giver_zone_id or q.zone_id,q.giver_x,q.giver_y
  elseif k == -1 then
    a.stepKind = "TurnIn"
    a.zoneId,a.x,a.y = q.turnin_zone_id or q.zone_id,q.turnin_x,q.turnin_y
  else
    local o = q.objectives[k]
    if not o then coverage.extraCommands = coverage.extraCommands+1 return end
    a.zoneId,a.x,a.y = o.zone_id or q.zone_id,o.x,o.y
    a.stepKind = o.kind == "kill" and "Kill" or o.kind == "collect" and "Collect" or "Interact"
    if inferred then coverage.inferred = coverage.inferred+1 else coverage.explicit = coverage.explicit+1 end
  end
  if not a.x or not a.y or not a.zoneId then coverage.missingLocations = coverage.missingLocations+1 end
  work[#work+1] = a
end
for _,a in ipairs(stream) do
  if a.q then
    if a.k == -1 then
      -- The guide often has no separate command for a talk or delivery.
      -- Keep the compiler's time and destination before paying the reward.
      for k in ipairs(fg.Data.quests[a.q].objectives) do
        if not specified[a.q][k] then add(a.q,k,true) end
      end
    end
    add(a.q,a.k,false)
  else
    work[#work+1] = a
  end
end

local thresholds = {[1]=0}
for level=1,59 do thresholds[level+1] = thresholds[level] + M.xpToNext(level) end
local function xpGoal(a)
  local level = a.level
  local offset = tonumber(a.offset) or 0
  if a.offset:sub(1,1) == "." then offset = math.ceil(offset * M.xpToNext(level)) end
  return math.min(thresholds[60],thresholds[level]+offset)
end

-- Decode map/continent, world Y, world X. Bind and flight commands
-- require a real compatible node close to the indicated position.
local function service(a, p)
  local d = fg.Data
  local zone,x,y = p.zoneId,p.x,p.y
  if type(a.point) == "table" then
    local v = a.point
    zone = d.zones.uimap_to_area[v[1]]
    local rect = d.terrain and d.terrain.maps and d.terrain.maps[zone]
    if not rect or rect[1] ~= v[2] then return end
    x,y = (v[3]-rect[4])/rect[5],(v[4]-rect[2])/rect[3]
  end
  local bind = a.kind == "home"
  local best, distance
  for name,n in pairs(bind and d.inns or d.travel.nodes) do
    local available = bind and Inns.allowed(n,p.faction) or not bind and n.kind == "flight"
        and (not n.faction or n.faction == "" or n.faction == p.faction or n.faction == "Both")
    if available and n.zone_id == zone and n.x and n.y then
      local yards = fg.Distance.Yards(zone,x,y,n.x,n.y,d.zones.zone_dimensions,fg.Tuning)
      if yards and yards <= 200 and (not best or yards < distance
          or yards == distance and tostring(name) < tostring(best.name)) then
        best,distance = {name=name,node=n,zoneId=zone,x=n.x,y=n.y},yards
      end
    end
  end
  return best
end

-- The capped diagnostic pays only mandatory pickup levels. The separate
-- sensitivity runs can also price the parsed XP directives. No XP or time
-- is transferred between runs. A gap is never a free level.
local function replay(rate, capped, goals)
  local s = M.newState(fg,profile)
  local p = s.player
  local result = {extraFights=0,extraXp=0,extraSeconds=0,peakLog=0,
    byReason={},unmetLevel=0,binds=0,missedServices=0,changes=0}
  local function xp() return thresholds[p.level]+p.xp end
  local function topUp(goal,reason)
    if not rate then return true end
    while xp() < goal and p.level < 60 do
      if capped and 20*(result.extraSeconds+rate) >= s.now+rate then
        result.stopped = reason
        result.shortfall = goal-xp()
        return false
      end
      local gain = fg.Eligibility.SoloKillXp(p.level,p.level)
      assert(gain > 0)
      p.xp, s.now = p.xp+gain, s.now+rate
      result.byReason[reason] = (result.byReason[reason] or 0)+1
      result.extraFights = result.extraFights+1
      result.extraXp = result.extraXp+gain
      result.extraSeconds = result.extraSeconds+rate
      if p.xp >= p.xpMax then
        p.xp, p.level = p.xp-p.xpMax, p.level+1
        p.xpMax = M.xpToNext(p.level)
        s.milestoneSeconds[p.level] = s.now
      end
    end
    return true
  end
  local function move(dest)
    if not dest.zoneId or not dest.x or not dest.y then return false end
    local cd = math.max(0,s.hearthReadyAt-s.now)
    local snap = {player=p,flightPaths=s.flightPaths,knownSpells={},hearthstoneLocation=s.home,
      hearthCooldownSeconds=cd,hearthAvailable=cd==0}
    local route = fg.TravelRouter.SolveRoute(p,dest,snap,fg.Data,fg.Tuning)
    if not route or not route.reachable or not M.applyTravel(s,route) then return false end
    p.zoneId,p.x,p.y = dest.zoneId,dest.x,dest.y
    return true
  end
  local previous
  for _,a in ipairs(work) do
    if p.level >= 60 then break end
    if a.kind == "xp" then
      if goals then topUp(xpGoal(a),"goal") end
    elseif a.kind then
      local stop = service(a,p)
      if not stop or not move(stop) then
        result.missedServices = result.missedServices+1
      elseif a.kind == "home" then
        s.home = {zoneId=p.zoneId,x=p.x,y=p.y,name=stop.name}
        result.binds = result.binds+1
        s.now = s.now+5
      else
        s.flightUnlocks = s.flightUnlocks + M.learnFlight(s.flightPaths,stop.node,p.faction)
      end
    else
      if a.stepKind == "Accept" then
        local q = fg.Data.quests[a.questId]
        if q.min_level and q.min_level > p.level then
          result.unmetLevel = result.unmetLevel+1
          if not topUp(assert(thresholds[q.min_level]),"pickup") then break end
        end
        for _,group in ipairs(prerequisites(q,a.questId)) do
          local ok = false
          for _,id in ipairs(group) do if s.completed[id] then ok=true break end end
          assert(ok, "missing prerequisite after scheduling")
        end
      end
      if p.level >= 60 then break end
      while M.teachNearbyFlight(s) do end
      if move(a) then
        if previous and previous ~= a.zoneId then result.changes = result.changes+1 end
        previous = a.zoneId
      else
        error("unroutable reference action")
      end
      local ok, reason = M.canApply(s,a)
      assert(ok, reason)
      assert(M.applyQuestAction(s,a))
      result.peakLog = math.max(result.peakLog,#s.log)
    end
  end
  result.levelBeforeFinish, result.xpTo60 = p.level, math.max(0,thresholds[60]-xp())
  result.streamSeconds = s.now
  if not result.stopped then topUp(thresholds[60],"finish") end
  result.seconds,result.level,result.milestones = s.milestoneSeconds[60] or s.now,p.level,{}
  for level,seconds in pairs(s.milestoneSeconds) do result.milestones[tostring(level)] = seconds end
  result.extraShare = result.extraSeconds / math.max(1,result.seconds)
  result.withinCap = p.level == 60 and result.extraShare < 0.05 and (rate ~= nil or result.unmetLevel == 0)
  result.turnIns,result.questFights,result.travelSeconds = s.completedCount,s.modeledFights,s.travelSeconds
  result.flights,result.hearths,result.transitions = s.flightLegs,s.hearthUses,s.zoneTransitions
  result.killXp,result.dropXp,result.itemSeconds = s.modeledKillXp,s.modeledDropXp,s.acquisitionSeconds
  result.turnInXp = xp()-result.killXp-result.dropXp-result.extraXp
  return result
end
-- diagnostic allows under-level pickups only to quantify the raw XP hole.
-- It never serves as the time comparison.
local result = {coverage=coverage, diagnostic=replay(nil), capped={}, scenario={}, foreverguide={},
  minimumLevelsOnly=replay(20,false,false), requiredXp=thresholds[60],
  data=fg.Data.manifest.data_version, terrain=fg.Data.terrain.version, tuning=fg.Tuning.version}
-- 15 s is a sensitivity point for incidental XP earned while travelling.
-- It is never an allowed camp setting in the addon.
for _,pace in ipairs({15,20,30,60}) do
  local key = tostring(pace)
  if pace >= 20 then result.capped[key] = replay(pace,true,false) end
  result.scenario[key] = replay(pace,false,true)
end
for i=2,#arg do
  local r = read(arg[i])
  assert(r.profile == "strict" and not r.stall and r.level == 60 and r.targetLevel == 60
    and r.targetSeconds and not r.coverage and #r.recoveries == 0 and r.observations.combat == "classic"
    and r.observations.character == profile.character and r.dataVersion == result.data
    and r.tuningVersion == result.tuning and r.terrain.version == result.terrain
    and not r.terrain.control and r.itinerary.repairs == 0 and r.peakLog <= 20,
    "unmatched strict campaign")
  for k,v in pairs(r.observations) do
    assert(k == "character" or k == "combat" or k == "campSeconds"
      or (k == "professions" or k == "starterSeconds") and not next(v), "custom observations")
  end
  local charged = 0
  if r.camps then
    local pace = r.observations.campSeconds
    assert(pace and pace >= 20 and pace <= 600 and #r.camps.visits > 0, "invalid camp price")
    for _,v in ipairs(r.camps.visits) do
      assert(v.seconds == pace and v.fights > 0 and v.chargedSeconds >= pace*v.fights, "unpaid camp")
      charged = charged + v.chargedSeconds
    end
    assert(math.abs(charged-r.camps.chargedSeconds)<0.001 and charged*20<r.targetSeconds, "invalid camp budget")
  end
  local rows = {seconds=r.targetSeconds,turnIns=r.completedQuests,travelSeconds=r.travelSeconds,
    changes=r.questZoneChanges,pace=r.observations.campSeconds, campSeconds=charged, sensitivity={}}
  for key,reference in pairs(result.scenario) do
    local cap = result.capped[key]
    local delta = r.targetSeconds-reference.seconds
    local comparison = {seconds=delta,percent=100*delta/reference.seconds}
    if cap then
      local level = tostring(cap.level)
      comparison.cappedLevel = cap.level
      comparison.deltaAtCappedLevel = r.milestones[level]-cap.milestones[level]
    end
    rows.sensitivity[key] = comparison
  end
  -- Hold the 20 s path fixed. Changes to hearth timing can move the
  -- actual crossover, so report this as a marginal price only.
  local central = result.scenario["20"]
  if central.extraFights > 0 then
    rows.breakEvenSeconds = (r.targetSeconds-central.seconds+central.extraSeconds)/central.extraFights
  end
  result.foreverguide[#result.foreverguide+1] = rows
end
print(json.encode(result))
