-- Offline journey adapter. Production State and Init own snapshots, horizon
-- commitment, Hysteresis, and the published travel route.
local Model = {}
local Inputs = dofile("tools/journey_inputs.lua")
local combat
-- Benchmark profile. Level 1 uses the repository fixture. Levels 22,
-- 37 and 38 use the Forever probe anchors in the Pass 0 notes.
-- Intervening levels scale the headless benchmark curve between those
-- anchors. The final two levels extend the last observed increment.
-- Entries 1 to 40 are that benchmark comparison curve, not the
-- canonical Classic table: verified against CMaNGOS Classic-DB
-- player_xp_for_level in the harness extension pass (Dec 10, 2026),
-- only the anchors at 1, 22, 37 and 38 agree with the canonical
-- values and the other 36 differ, so the historical entries stay
-- untouched and the difference is recorded, not smoothed over.
-- Entries 41 to 59 (harness extension pass, Dec 10, 2026) are the
-- Classic 1.12 curve from the same CMaNGOS Classic-DB table,
-- appended so the journey can run past 41. They are assumed to
-- hold for Forever and are provisional pending in-game
-- confirmation. Note the seam: entry 40 stays the benchmark
-- curve's 90200 (canonical 90700), and entry 41 is the canonical
-- 95800, so the 40 to 41 increment is 5600, not the canonical
-- 5100.
local XP_TO_NEXT = {
  400, 1000, 1500, 2300, 3100, 4000, 5100, 6200, 7400, 8600,
  9900, 11100, 12500, 14000, 15400, 17000, 18600, 20200, 21900, 23700,
  25500, 27300, 29300, 31400, 33500, 35600, 37700, 39900, 42900, 46100,
  49700, 53500, 57800, 62100, 66700, 71400, 76100, 80800, 85500, 90200,
  95800, 101000, 106300, 111800, 117500, 123200, 129100, 135100, 141200,
  147500, 153900, 160400, 167100, 173900, 180800, 187900, 195000, 202300,
  209800,
}
function Model.xpToNext(level)
  return XP_TO_NEXT[level]
end

local HEARTH_COOLDOWN = 3600

function Model.load()
  local fg = {}
  local files = {
    "Data/Tuning", "Core/Distance", "Core/Regions", "Core/State", "Core/TravelRouter",
    "Core/Eligibility", "Core/Camps", "Core/Itinerary", "Core/Planner", "Core/Hysteresis",
    "Data/Live/Manifest", "Data/Live/Zones", "Core/Terrain", "Data/Live/Terrain", "Data/Live/Prereqs",
    "Data/Live/BridgeChains", "Data/Live/Dungeons", "Data/Live/TravelGraph",
    "Data/Live/Inns", "Data/Live/ItemSources",
  }
  for i = 1, 7 do files[#files + 1] = "Data/Live/Quests_" .. i end
  for _, name in ipairs(files) do
    assert(loadfile("Addon/" .. name .. ".lua"))("ForeverGuide", fg)
  end
  -- Older, locally generated worlds predate the optional advice file.
  local advice, err = loadfile("Addon/Data/Live/Itinerary.lua")
  if advice then advice("ForeverGuide", fg)
  elseif not string.find(err, "cannot open", 1, true) then error(err) end
  fg.journeyBase = fg.Data
  return fg
end

-- Optional recorded observations. Never infer a profession, drop time
-- or kill reward from the quest reward. An absent map means unknown.
local characters = {
  NightElfHunter = { race = "NightElf", class = "Hunter", faction = "Alliance", start = 456 },
  NightElfDruid = { race = "NightElf", class = "Druid", faction = "Alliance", start = 456 },
  OrcHunter = { race = "Orc", class = "Hunter", faction = "Horde", start = 4641 },
}

function Model.character(options)
  local name = options and options.character
  if name == nil then name = "NightElfHunter" end
  return assert(characters[name], "unsupported journey character")
end

local function validate(fg, options)
  for key, map in pairs(options) do
    if key == "campSeconds" then
      assert(options.combat == "classic" and type(map) == "number"
        and map >= fg.Tuning.objectiveSecondsPerKill and map <= 600, "expected seconds per kill")
    elseif key == "legacyCampControl" then
      assert(options.campSeconds == 60 and map == true, "expected historical 60-second control")
    elseif key == "campFallbackOnly" then
      assert(options.campSeconds and type(map) == "boolean", "expected camp comparison mode")
    elseif key == "combat" then
      assert(map == "classic" or map == "kills" or map == "single", "unknown combat model")
    elseif key ~= "character" and key ~= "ridingLevel" and key ~= "epicRidingLevel"
        and key ~= "inventory" and key ~= "dropPct" and key ~= "alternateSources"
        and key ~= "rideSeconds" then
      assert(key == "professions" or key == "starterSeconds" or key == "killXp"
        or key == "dropXp" or key == "reputations" or key == "objectiveSeconds",
        "unknown journey observation: " .. tostring(key))
      assert(type(map) == "table", "expected observation map")
      for id, value in pairs(map) do
        assert(type(value) == "number" and math.abs(value) < math.huge
          and (key == "reputations" or value >= 0),
          "invalid observation value")
        if key == "killXp" or key == "dropXp" or key == "objectiveSeconds" then
          local q, i, level = tostring(id):match("^([1-9]%d*):([1-9]%d*):([1-9]%d*)$")
          local quest = q and fg.Data.quests[tonumber(q)]
          local objective = quest and (quest.objectives or {})[tonumber(i)]
          assert(objective and tonumber(level) < 60, "expected quest:index:level")
          if key == "dropXp" then
            assert(objective.kind == "collect" and objective.verb ~= "buy"
              and objective.target_npc_id and not objective.source_quest_id
              and value == math.floor(value), "expected NPC collection and integer XP")
          elseif key == "killXp" then
            assert(objective.kind == "kill" and value == math.floor(value), "expected kill and integer XP")
          else
            assert(value > 0, "expected positive measured duration")
          end
        else
          assert(type(id) == "string" and id:match("^[1-9]%d*$"), "expected positive ID key")
          if key == "starterSeconds" then
            local quest = fg.Data.quests[tonumber(id)]
            assert(quest and quest.giver_kind == "item", "expected an item starter quest")
          else
            assert(value == math.floor(value), "expected integer rank or reputation")
          end
        end
      end
    end
  end
end

function Model.newState(fg, options)
  -- A fresh benchmark character has no trained professions or acquired
  -- starters. Keep these assumptions in the report and off the caller's table.
  local profile = {}
  for k, v in pairs(options or {}) do profile[k] = v end
  if profile.professions == nil then profile.professions = {} end
  if profile.starterSeconds == nil then profile.starterSeconds = {} end
  options = profile
  validate(fg, options)
  local character = Model.character(options)
  local inventory = Inputs.inventory(options)
  fg.Data = Inputs.world(fg.journeyBase or fg.Data, options)
  if fg.Eligibility and fg.Eligibility.ForFaction then
    fg.Data = fg.Eligibility.ForFaction(fg.Data, character.faction)
  end
  local start = assert(fg.Data.quests[character.start])
  local professions, skipped, reputations = {}, {}, {}
  for id, standing in pairs(options and options.reputations or {}) do
    reputations[tonumber(id)] = standing
  end
  for id, rank in pairs(options.professions) do professions[tonumber(id)] = rank end
  for id, quest in pairs(fg.Data.quests) do
    if quest.giver_kind == "item" and options.starterSeconds[tostring(id)] == nil then
      skipped[id] = true
    end
  end
  local home = { zoneId = start.giver_zone_id, x = start.giver_x, y = start.giver_y }
  local homeRegion = fg.Regions ~= nil
    and fg.Regions.RegionOf(home.zoneId, fg.Data) or nil
  return {
    modeledFights = 0, sharedFights = 0, modeledDropXp = 0, modeledKillXp = 0,
    observations = options, inventory = inventory, professions = professions, skipped = skipped,
    reputations = reputations, observedDropXp = 0, observedKillXp = 0, acquisitionSeconds = 0,
    fg = fg, now = 0, log = {}, held = {}, completed = {}, flightPaths = {},
    player = {
      name = "Journey", race = character.race, class = character.class, faction = character.faction,
      level = 1, xp = 0, xpMax = XP_TO_NEXT[1],
      zoneId = home.zoneId, x = home.x, y = home.y,
    },
    home = home, hearthReadyAt = 0, hearthUses = 0,
    zoneTransitions = 0, visitsWithoutWork = 0, visitHasWork = false,
    visited = { [home.zoneId] = true }, travelSeconds = 0, flightLegs = 0,
    -- Regional mirror of the visit bookkeeping (corrective
    -- pass 9, V3): the same events read at region
    -- granularity through the production Regions module,
    -- so the report can carry the raw-zone and regional
    -- revisit series side by side. Regionless legs touch
    -- no regional state.
    regionVisited = homeRegion ~= nil
      and { [homeRegion] = true } or {},
    regionVisitHasWork = false,
    regionalVisitsWithoutWork = 0, regionTransitions = 0,
    wasRegionRevisit = false, currentRegion = homeRegion,
    milestoneSeconds = { [1] = 0 }, actions = {}, completedCount = 0,
    logSamples = 0, usefulLogTotal = 0, logTotal = 0, logPeak = 0,
    saturatedSamples = 0, flightUnlocks = 0, recoveries = {},
  }
end

function Model.resolveAction(state, viewer, snapshot, step, route)
  if step == nil or route == nil or route.method ~= "ground"
      or state.player.zoneId ~= step.zoneId then return step, route end
  local pick = viewer.ResolveBlockPick(step, snapshot)
  if pick == nil or pick.zoneId ~= step.zoneId then return step, route end
  for _, member in ipairs(step.block.members) do
    local quest = state.fg.Data.quests[member.questId]
    local objective = quest and (quest.objectives or {})[member.objectiveIndex]
    local target = member.targetNpcName or (objective and objective.target_npc_name)
    if target == pick.name and member.x == pick.x and member.y == pick.y
        and (member.zoneId or step.zoneId) == pick.zoneId
        and Model.canApply(state, member) then
      if member.questId == step.questId
          and member.objectiveIndex == step.objectiveIndex then return step, route end
      local action = {
        questId = member.questId, stepKind = member.stepKind,
        objectiveIndex = member.objectiveIndex,
        zoneId = pick.zoneId, x = pick.x, y = pick.y,
      }
      -- The live arrow overrides the final ground waypoint. Reprice the
      -- replacement with the router and the same unavailable hearth.
      local fg = state.fg
      local groundRoute = fg.TravelRouter.SolveRoute(snapshot.player, action,
        { player = snapshot.player, flightPaths = snapshot.flightPaths, knownSpells = snapshot.knownSpells,
          hearthAvailable = false }, fg.Data, fg.Tuning)
      return action, groundRoute
    end
  end
  return step, route
end

function Model.newRuntime(fg, state)
  local v = state.observations
  if v and (v.objectiveSeconds or v.killXp or v.dropXp or next(v.starterSeconds or {})) then
    fg.Tuning.soloObservations = {
      race = state.player.race, class = state.player.class,
      killXp = v.killXp, dropXp = v.dropXp, objectiveSeconds = v.objectiveSeconds, starterSeconds = v.starterSeconds,
    }
  else
    fg.Tuning.soloObservations = nil
  end
  -- The frame, saved variables and sensor reads are the only mocks. All
  -- execution is inside the CLI's Lua process, separate from the client.
  local event
  _G.CreateFrame = function()
    return {
      RegisterEvent = function() end,
      SetScript = function(_, kind, fn)
        if kind == "OnEvent" then event = fn end
      end,
    }
  end
  local timers = {}
  _G.C_Timer = { After = function(_, fn) timers[#timers + 1] = fn end }
  _G.SlashCmdList, _G.ForeverGuideDB, _G.ForeverGuideCharDB = {}, {}, {}
  fg.ApiCompat = {
    GetPlayerState = function()
      local player = {}
      for key, value in pairs(state.player) do player[key] = value end
      player.hearthstoneLocation = state.home
      player.flightPaths = state.flightPaths
      player.hearthCooldownSeconds = math.max(0, state.hearthReadyAt - state.now)
      player.hearthAvailable = player.hearthCooldownSeconds == 0
      return player
    end,
    GetKnownSpells = function() return Inputs.riding(state), false end,
    GetCarriedItems = function() return state.inventory end,
    GetLivePlayerPosition = function() return state.player end,
    GetCompletedQuestIds = function() return state.completed end,
    GetQuestLogSnapshot = function() return state.log end,
    GetDataVersions = function() return fg.Data.manifest.data_version, fg.Tuning.version end,
    GetTimeSeconds = function() return state.now end,
    GetPartnerState = function() return nil end,
    GetGroupMemberCount = function() return 0 end,
    IsInDungeonInstance = function() return false end,
    SetPartnerState = function() end,
    GetDungeonModes = function() return {} end,
    GetRunIntent = function() return {} end,
    GetPinnedStops = function() return {} end,
    GetSkippedStops = function() return state.skipped or {} end,
    GetReputationStandings = function() return state.reputations end,
    GetProfessionLevels = function()
      return state.professions or {}, state.observations ~= nil
        and state.observations.professions ~= nil
    end,
    RegisterAddonPrefix = function() end,
  }
  local viewer = assert(loadfile("Addon/UI/Viewer.lua"))("ForeverGuide", fg)
  fg.Viewer = nil
  assert(loadfile("Addon/Core/Init.lua"))("ForeverGuide", fg)
  event(nil, "ADDON_LOADED", "ForeverGuide")
  -- Reproduce the older camp-assisted control used to seed a fresh
  -- campaign. Never apply that rule to a normal paced or release run.
  if fg.Camps then
    fg.liveCampBudget = fg.liveCampBudget or fg.Camps.Budget
    fg.Camps.Budget = v and v.legacyCampControl and function() return math.huge end
      or fg.liveCampBudget
  end
  fg.Init.campSeconds = v and v.campSeconds
  fg.Init.campFallbackOnly = v and v.campFallbackOnly
  event(nil, "PLAYER_ENTERING_WORLD", true, false)
  event(nil, "QUEST_LOG_UPDATE")

  local runtime = { init = fg.Init }
  function runtime:current(force)
    self.init.PollPosition()
    if #timers > 0 and not force then
      while #timers > 0 do table.remove(timers, 1)() end
    else
      self.init.Recompute(force == true)
    end
    assert(self.init.runtimeErrorCount == 0, self.init.lastRuntimeError)
    local horizon = self.init.committedHorizon
    return Model.resolveAction(state, viewer, self.init.lastSnapshot,
      horizon and horizon.currentStep, self.init.activeRoute)
  end
  return runtime
end

function Model.learnFlight(paths, node, faction)
  if node.kind ~= "flight" or (node.faction and node.faction ~= ""
      and node.faction ~= "Both" and node.faction ~= faction) then return 0 end
  local added = 0
  for _, id in ipairs(node.requires or {}) do
    if not paths[id] then
      paths[id] = true
      added = added + 1
    end
  end
  return added
end

function Model.teachNearbyFlight(state)
  local fg, player = state.fg, state.player
  local radius = fg.Tuning.fpDiscoveryDetourMaxYards
  local best, bestId, nearest
  for id, node in pairs(fg.Data.travel.nodes) do
    if node.kind == "flight" and node.zone_id == player.zoneId
        and (node.faction == nil or node.faction == "" or node.faction == "Both"
          or node.faction == player.faction) then
      local missing = false
      for _, req in ipairs(node.requires or {}) do
        if not state.flightPaths[req] then missing = true break end
      end
      if missing then
        local yards = fg.Distance.Yards(player.zoneId, player.x, player.y,
          node.x, node.y, fg.Data.zones.zone_dimensions, fg.Tuning)
        if yards and yards <= radius and (nearest == nil or yards < nearest
            or (yards == nearest and tostring(id) < tostring(bestId))) then
          best, bestId, nearest = node, id, yards
        end
      end
    end
  end
  if best == nil then return false end
  local destination = { zoneId = best.zone_id, x = best.x, y = best.y }
  local route = fg.TravelRouter.SolveRoute(player, destination,
    { player = player, flightPaths = state.flightPaths, knownSpells = Inputs.riding(state), hearthAvailable = false },
    fg.Data, fg.Tuning)
  if not Model.applyTravel(state, route) then return false end
  player.x, player.y = best.x, best.y
  state.flightUnlocks = state.flightUnlocks
    + Model.learnFlight(state.flightPaths, best, player.faction)
  return true
end

local function visit(state, zone)
  if zone == nil or zone == state.player.zoneId then return end
  if state.visited[state.player.zoneId] and not state.visitHasWork
      and state.wasRevisit then
    state.visitsWithoutWork = state.visitsWithoutWork + 1
  end
  state.wasRevisit = state.visited[zone] == true
  state.visited[zone], state.visitHasWork = true, false
  state.zoneTransitions = state.zoneTransitions + 1
  -- Regional mirror: the same transition read at region
  -- granularity. A regionless destination (or a
  -- regionless current position) touches no regional
  -- state, and movement within one region is not a
  -- regional transition at all.
  local regions = state.fg.Regions
  if regions ~= nil then
    local region = regions.RegionOf(zone, state.fg.Data)
    if region ~= nil and region ~= state.currentRegion then
      if state.currentRegion ~= nil
          and state.regionVisited[state.currentRegion]
          and not state.regionVisitHasWork
          and state.wasRegionRevisit then
        state.regionalVisitsWithoutWork =
          state.regionalVisitsWithoutWork + 1
      end
      state.wasRegionRevisit = state.regionVisited[region] == true
      state.regionVisited[region] = true
      state.regionVisitHasWork = false
      state.regionTransitions = state.regionTransitions + 1
      state.currentRegion = region
    end
  end
  state.player.zoneId = zone
end

-- Charge the identical physical walk to both policies, including the walk
-- after a hearth cast. The control can see actual elapsed time and cooldowns
-- but never sees the mesh when choosing an itinerary.
local function clockDelta(state, leg)
  local meter = state.terrainMeter
  if not meter or (leg.kind ~= "ground" and leg.kind ~= "hearth") then return 0 end
  local fg, z, x, y = state.fg, leg.fromZoneId, leg.fromX, leg.fromY
  local cast = 0
  if leg.kind == "hearth" then
    z,x,y = state.home.zoneId,state.home.x,state.home.y
    cast = fg.Tuning.hearthCastSeconds or 10
  end
  if not x or not y or not leg.toX or not leg.toY or z ~= leg.toZoneId then return 0 end
  local dims = fg.Data.zones.zone_dimensions
  local d = fg.Distance.Yards(z,x,y,leg.toX,leg.toY,dims,fg.Tuning)
  if not d or d < 10 then return 0 end
  meter.walks = meter.walks + 1
  local rows = fg.Data.terrain.walks[z]
  if not rows then return 0 end
  local speed = fg.TravelRouter.EffectiveGroundSpeed({
    player=state.player, knownSpells=Inputs.riding(state)
  }, fg.Tuning)
  local seconds = fg.Terrain.Seconds({walks=rows,origins=dims[z].origins,
    x_span=dims[z].x_span,y_span=dims[z].y_span},state.player.faction,x,y,leg.toX,leg.toY,speed,d)
  if not seconds then return 0 end
  meter.hits = meter.hits + 1
  local delta = seconds + cast - (leg.seconds - (leg.penaltySeconds or 0))
  meter.adjustment = meter.adjustment + delta
  return delta
end

function Model.applyTravel(state, route)
  if route == nil or not route.reachable or route.totalSeconds == nil then return false end
  local elapsed, castAt, adjustment = 0, nil, 0
  for _, leg in ipairs(route.legs or {}) do
    local delta = clockDelta(state,leg)
    adjustment = adjustment + delta
    local duration = math.max(0, (leg.seconds or 0) - (leg.penaltySeconds or 0) + delta)
    if leg.kind == "hearth" then
      if castAt or state.hearthReadyAt > state.now + elapsed
          or state.home == nil then return false end
      -- Direct hearth legs may include the walk from the inn.
      castAt = elapsed + math.min(duration, state.fg.Tuning.hearthCastSeconds or 10)
    end
    elapsed = elapsed + duration
  end
  if castAt then
    state.hearthReadyAt = state.now + castAt + HEARTH_COOLDOWN
    state.hearthUses = state.hearthUses + 1
  end
  for _, leg in ipairs(route.legs or {}) do
    visit(state, leg.toZoneId)
    if leg.kind == "flight" then state.flightLegs = state.flightLegs + 1 end
  end
  -- A risk surcharge affects ranking, never the clock or cooldowns.
  local risk = route.penaltySeconds or 0
  local seconds = math.max(0, route.totalSeconds - risk + adjustment)
  state.riskPenaltySeconds = (state.riskPenaltySeconds or 0) + risk
  state.now = state.now + seconds
  state.travelSeconds = state.travelSeconds + seconds
  return true
end

function Model.canApply(state, step)
  if step == nil then return false, "empty committed horizon" end
  if step.zoneId and (not step.x or not step.y) then
    return false, "manual destination has no simulated position"
  end
  if step.stepKind == "Bind" then
    local inn = state.fg.Data.inns[step.targetName]
    if not inn or step.zoneId ~= inn.zone_id or step.x ~= inn.x or step.y ~= inn.y then
      return false, "unknown inn"
    end
    return true
  end
  local quest = state.fg.Data.quests[step.questId]
  if quest == nil then return false, "unknown quest" end
  local entry = state.held[step.questId]
  if step.stepKind == "Accept" then
    if quest.giver_kind == "item" and not (state.observations and state.observations.starterSeconds
        and state.observations.starterSeconds[tostring(step.questId)] ~= nil) then
      return false, "item starter unconfirmed"
    end
    if state.skipped and state.skipped[step.questId] then return false, "pickup skipped" end
    local skill = quest.required_skill
    if skill and skill.skill_id and (state.professions[skill.skill_id] or 0) < (skill.value or 0) then
      return false, "profession requirement not met"
    end
    if entry or state.completed[step.questId] then return false, "pickup already done" end
    if #state.log >= state.fg.Tuning.questLogMaxSlots then return false, "log full" end
    return true
  end
  if step.stepKind == "TurnIn" then
    if not entry or not entry.readyToTurnIn then return false, "turn-in unavailable" end
    return true
  end
  local objective = entry and entry.objectives[step.objectiveIndex]
  if not objective or objective.finished then return false, "objective already done or unavailable" end
  return true
end

local function award(state, xp)
  local player = state.player
  player.xp = player.xp + xp
  while player.xpMax and player.xp >= player.xpMax do
    player.xp = player.xp - player.xpMax
    player.level = player.level + 1
    player.xpMax = XP_TO_NEXT[player.level]
    state.milestoneSeconds[player.level] = state.now
  end
end

-- Sensitivity run only. No mobs, rewards, movement or quest completion
-- are inferred. Charge the user-supplied rate for precisely one XP gap.
function Model.coverExhaustion(state, event, rate)
  local p = state.player
  if type(rate) ~= "number" or not (rate > 0 and rate < math.huge)
      or event.reason ~= "empty committed horizon" or event.level ~= p.level
      or event.questId or #state.log ~= 0 or event.logSize ~= 0 or not p.xpMax
      or p.level >= 60 or p.xp >= p.xpMax then return false end
  local xp = p.xpMax - p.xp
  local seconds = xp * 3600 / rate
  if seconds == math.huge or state.now + seconds <= state.now then return false end
  local c = state.coverage or { xpPerHour = rate, gaps = {}, xp = 0, seconds = 0 }
  if c.xpPerHour ~= rate then return false end
  state.coverage = c
  c.gaps[#c.gaps + 1] = { level = p.level, xp = xp, seconds = seconds,
    zoneId = p.zoneId, at = state.now, exclusions = event.exclusions }
  c.xp, c.seconds = c.xp + xp, c.seconds + seconds
  state.now = state.now + seconds
  award(state, xp)
  return true
end

-- A camp is a separate, paid activity. No log objective, item or quest
-- completion is inferred. Stop on the first kill that earns the level.
function Model.applyCamp(state, camp, route)
  local p = state.player
  if not camp or not state.observations or state.observations.campSeconds ~= camp.seconds
      or camp.level ~= p.level or not p.xpMax or camp.xpNeeded <= 0
      or (not camp.replaces and (#state.log > 0 or p.xpMax - p.xp ~= camp.xpNeeded))
      or (camp.replaces and (camp.goal ~= p.xp + camp.xpNeeded or state.held[camp.replaces]
        or state.completed[camp.replaces] or p.xp + camp.xp * camp.fights >= p.xpMax))
      or camp.xp <= 0 or camp.fights ~= math.ceil(camp.xpNeeded / camp.xp)
      or not route or (route.method ~= "ground" and route.method ~= "flight")
      or (route.penaltySeconds or 0) > 0 then return false end
  local paid = camp.fights * camp.seconds + route.totalSeconds
  local spent = state.camps and state.camps.chargedSeconds or 0
  local levelTime = 0
  for _, prev in ipairs(state.camps and state.camps.visits or {}) do
    if prev.level == p.level then levelTime = levelTime + prev.chargedSeconds end
  end
  if not state.observations.legacyCampControl
      and (paid + levelTime > 600 or 20 * (spent + paid) > state.now + paid + 1e-6) then return false end
  local q = state.fg.Data.quests[camp.source]
  local o = q and q.objectives[camp.index]
  if not o or not o.camp_spawns or o.zone_id ~= camp.zoneId or o.x ~= camp.x or o.y ~= camp.y
      or camp.xp ~= state.fg.Eligibility.SoloKillXp(p.level,o.mob_min_level)
      or not Model.applyTravel(state, route) then return false end
  p.zoneId, p.x, p.y = camp.zoneId, camp.x, camp.y
  local log = state.camps or {fights=0, xp=0, seconds=0, visits={}}
  state.camps = log
  camp.chargedSeconds = paid
  log.chargedSeconds = spent + paid
  log.visits[#log.visits+1] = camp
  log.fights = log.fights + camp.fights
  log.xp = log.xp + camp.xp * camp.fights
  log.seconds = log.seconds + camp.fights * camp.seconds
  state.now = state.now + camp.fights * camp.seconds
  state.visitHasWork, state.regionVisitHasWork = true, true
  award(state, camp.xp * camp.fights)
  return true
end

function Model.applyQuestAction(state, step)
  if not Model.canApply(state, step) then return false end
  local id, kind = step.questId, step.stepKind
  local quest, tuning = state.fg.Data.quests[id], state.fg.Tuning
  local entry = state.held[id]
  if kind == "Accept" then
    local times = state.observations and state.observations.starterSeconds
    if times and quest.giver_kind == "item" then
      local cost = times[tostring(id)]
      state.now = state.now + cost
      state.acquisitionSeconds = state.acquisitionSeconds + cost
    end
    entry = { questId = id, objectives = {}, readyToTurnIn = true }
    for i, objective in ipairs(quest.objectives or {}) do
      local have = Inputs.reserve(state.inventory, objective)
      local done = have > 0 and have == objective.count
      entry.objectives[i] = { need = objective.count, have = have, finished = done }
      if not done then entry.readyToTurnIn = false end
    end
    state.held[id] = entry
    state.log[#state.log + 1] = entry
  elseif kind == "TurnIn" then
    for i, held in ipairs(state.log) do
      if held == entry then table.remove(state.log, i) break end
    end
    state.held[id], state.completed[id] = nil, true
    state.completedCount = state.completedCount + 1
    state.now = state.now + (quest.turnin_seconds or tuning.turninSeconds)
    local player = state.player
    if quest.xp and quest.xp_known ~= false then
      award(state, state.fg.Eligibility.DecayXp(quest.xp,
        quest.level or quest.quest_level, player.level))
    end
  else
    local objective = quest.objectives[step.objectiveIndex]
    local progress = entry.objectives[step.objectiveIndex]
    local rate = tuning.objectiveSecondsPerOther
    if objective.kind == "kill" then rate = tuning.objectiveSecondsPerKill end
    if objective.kind == "collect" then rate = tuning.objectiveSecondsPerCollect end
    local key = table.concat({id, step.objectiveIndex, state.player.level}, ":")
    local costs = state.observations and state.observations.objectiveSeconds
    local seconds = math.min(tuning.objectiveSecondsCap, (progress.need - progress.have) * rate)
    if costs and costs[key] and progress.need and progress.need > 0 then
      seconds = costs[key] * (progress.need - progress.have) / progress.need
    end
    local v = state.observations
    local rewards = v and (objective.kind == "kill" and v.killXp
      or objective.kind == "collect" and v.dropXp)
    local observed = rewards and rewards[key] or nil
    local modeled, duration
    if v and v.combat then
      if not combat then combat = dofile("tools/journey_combat.lua") end
      modeled, duration = combat.apply(state, objective, progress,
        costs and costs[key] and seconds, observed, award)
    end
    if not modeled then
      state.now = state.now + (duration or seconds)
      if observed then
        local xp = math.floor(observed * (progress.need - progress.have) / math.max(1, progress.need))
        award(state, xp)
        local field = objective.kind == "kill" and "observedKillXp" or "observedDropXp"
        state[field] = state[field] + xp
      end
    end
    progress.finished, progress.have = true, progress.need
    entry.readyToTurnIn = true
    for _, item in ipairs(entry.objectives) do
      if not item.finished then entry.readyToTurnIn = false break end
    end
  end
  state.visitHasWork = true
  state.regionVisitHasWork = true
  state.actions[#state.actions + 1] = {
    questId = id, kind = kind, objectiveIndex = step.objectiveIndex or 0,
    zoneId = step.zoneId, x = step.x, y = step.y,
  }
  return true
end

return Model
