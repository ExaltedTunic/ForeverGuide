local Model = dofile("tools/journey_model.lua")
local Metrics = dofile("tools/journey_metrics.lua")
local json = dofile("tools/dkjson.lua")

local teachNearbyFlight = Model.teachNearbyFlight

local function atStall(state, runtime, step, why)
  local horizon = runtime.init.committedHorizon or {}
  local reasons = {}
  for _, entry in ipairs(horizon.excluded or {}) do
    local reason = entry.reason or "unknown"
    reasons[reason] = (reasons[reason] or 0) + 1
  end
  return {
    explanation = horizon.why, exclusions = reasons,
    xp = state.player.xp, xpMax = state.player.xpMax,
    reason = why, level = state.player.level, seconds = state.now,
    zoneId = state.player.zoneId, questId = step and step.questId,
    kind = step and step.stepKind, objectiveIndex = step and step.objectiveIndex,
    candidate = runtime.init.lastCandidateLeadQuestId,
    candidateKind = runtime.init.lastCandidateLeadStepKind,
    eligible = #(runtime.init.lastFrontier.eligible or {}), logSize = #state.log,
  }
end

local function run(fg, profile, target, observations, rate)
  assert(not (rate and observations and observations.campSeconds),
    "coverage and camp runs cannot be combined")
  local audit, rows
  if arg[1] == "--audit-journey" then
    assert(profile == "strict", "audit requires a strict run")
    audit, rows = dofile("tools/visit_audit.lua"), {}
  end
  local state = Model.newState(fg, observations)
  if rate then state.coverage = { xpPerHour = rate, gaps = {}, xp = 0, seconds = 0 } end
  local control = arg[1] == "--terrain-control"
  if control then
    assert(fg.Data.terrain, "the control needs a terrain build")
    for _, rect in pairs(fg.Data.zones.zone_dimensions) do rect.walks = nil end
  end
  if fg.Data.terrain then
    state.terrainMeter = {version=fg.Data.terrain.version, control=control, walks=0, hits=0, adjustment=0}
  end
  local runtime = Model.newRuntime(fg, state)
  local stall
  for iteration = 1, 6500 do
    if state.player.level >= target then break end
    if iteration % 250 == 0 then
      io.stderr:write(string.format("journey action %d, level %d, %d turn-ins\n",
        iteration, state.player.level, state.completedCount))
    end
    local step, route = runtime:current()
    local camp = runtime.init.committedHorizon and runtime.init.committedHorizon.camp
    if camp then
      if not Model.applyCamp(state, camp, route) then
        stall = atStall(state, runtime, step, "camp route could not execute")
        break
      end
    elseif not teachNearbyFlight(state) then
      local ok, why = Model.canApply(state, step)
      if ok and (route == nil or not route.reachable) then
        ok, why = false, route and route.reason or "no published travel route"
      end
      if not ok and profile == "recover" then
        local event = atStall(state, runtime, step, why)
        step, route = runtime:current(true)
        ok = Model.canApply(state, step) and route ~= nil and route.reachable
        if ok then state.recoveries[#state.recoveries + 1] = event end
      end
      if ok and audit and step.stepKind ~= "Bind" then audit.record(state, runtime.init, step, route, rows, Model.canApply) end
      if ok then ok = Model.applyTravel(state, route) end
      if not ok then
        local event = atStall(state, runtime, step, why or "published travel could not execute")
        if not rate or step or not Model.coverExhaustion(state, event, rate) then
          stall = event
          break
        end
      else
        state.player.zoneId, state.player.x, state.player.y = step.zoneId, step.x, step.y
        local cursor = runtime.init.committedHorizon.itinerary
        if cursor then
          state.itinerary = state.itinerary or {actions=0, binds={}, repairs=0}
          local seen = state.itinerary
          if cursor.index ~= cursor.selected then seen.repairs = seen.repairs + 1 end
          if step.stepKind ~= "Bind" then seen.actions = seen.actions + 1 end
        end
        if step.stepKind == "Bind" then
          local binds = state.itinerary.binds
          binds[#binds+1] = {name=step.targetName, index=#state.actions, seconds=5}
          state.home = {name=step.targetName, zoneId=step.zoneId, x=step.x, y=step.y}
          state.now = state.now + 5
        else
          assert(Model.applyQuestAction(state, step))
          Metrics.sample(state)
        end
      end
    end
  end
  if state.player.level < target and stall == nil then
    stall = atStall(state, runtime, nil, "action bound reached")
  end
  local report = Metrics.summarize(state, profile, target, stall)
  report.terrain = state.terrainMeter
  report.itinerary = state.itinerary
  if audit and not stall then report.audit = audit.finish(state, rows) end
  return report
end

local function read(path)
  local file = assert(io.open(path, "r"))
  local result, _, err = json.decode(file:read("*a"))
  file:close()
  return assert(result, err)
end

local function write(path, report)
  local file = assert(io.open(path, "w"))
  assert(file:write(json.encode(report), "\n"))
  assert(file:close())
end

local fg = Model.load()
-- A fresh CLI process owns each trial. Never write the addon's tuning file.
local trial
if arg[1] == "--trial" then
  assert(arg[3]=="strict" and arg[6] and not arg[7], "trial needs strict observations and settings")
  trial = read(arg[6])
  arg[6] = nil
  local ranges = {visitBeamWidth={1,16,true}, visitBeamSavings={1,900},
    zoneVisitSavings={0,3600}, visitBatchBonusFraction={0,3},
    liveZoneStayBonusFraction={0,2}, outingFieldMinSavingsSeconds={10,600}}
  for name,value in pairs(trial) do
    local range = ranges[name]
    assert(range and type(value)=="number" and value>=range[1] and value<=range[2]
      and (not range[3] or value==math.floor(value)), "invalid trial parameter "..name)
    fg.Tuning[name] = value
  end
end
if arg[1] == "--compare" then
  assert(arg[2] and arg[3] and not arg[4],
    "usage: sim_progression.lua --compare first.json second.json")
  print(json.encode(Metrics.compare(read(arg[2]), read(arg[3]), fg), { indent = true }))
else
  local path, profile, target = arg[2], arg[3] or "strict", tonumber(arg[4] or "41")
  local rate = profile == "coverage" and tonumber(arg[5]) or nil
  local index = rate and 6 or 5
  assert(path and (profile == "strict" or profile == "recover"
    or (rate and rate > 0 and rate < math.huge))
    and target and target == math.floor(target) and target >= 2 and target <= 60
    and not arg[index+1], "usage: sim_progression.lua --journey report.json [strict|recover|coverage] [2..60] [XP/hour for coverage only] [observations.json]")
  local report = run(fg, profile, target, arg[index] and read(arg[index]), rate)
  report.trial = trial
  write(path, report)
  print(string.format("%s journey: level %d, %d turn-ins, %.2f travel s, %d recoveries",
    profile, report.level, report.completedQuests, report.travelSeconds, #report.recoveries))
  if report.targetSeconds then
    print(string.format("Reached %d in %.2f s, %d quest-zone changes",
      target, report.targetSeconds, report.questZoneChanges))
  end
  if report.camps then
    print(string.format("Camp model: %d visits, %d fights, %d XP, %.2f s plus routed travel",
      #report.camps.visits, report.camps.fights, report.camps.xp, report.camps.seconds))
  end
  if report.coverage then
    print(string.format("Assumed %g XP/h, %d gaps, %d extra XP charged at %.2f s",
      rate, #report.coverage.gaps, report.coverage.xp, report.coverage.seconds))
  end
  if report.stall then
    print("STALL " .. json.encode(report.stall))
    os.exit(2)
  end
end
