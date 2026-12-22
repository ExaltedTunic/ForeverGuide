-- Town-stop services card model (fix pass 17). Pure: builds the
-- card's lines from a State snapshot, the ApiCompat town-stop
-- reads, the shipped data tables, and Tuning. It calls no WoW
-- API, alters no plan, fires no proposal, and touches no sync
-- state; UI/TownStopPanel.lua renders what this returns.
--
-- Show rule: the model exists only when the nearest shipped
-- service point in the player's zone (a utility NPC spawn from
-- Data.utilityNpcs, or a keyed inn point from Data.inns) is
-- within Tuning.townStopRadiusYards AND at least one line is
-- true. The shipped coordinates are parent-zone coordinates, so
-- proximity and containment are evaluated at that grain: the
-- radius is measured in the player's own zone. A true line whose
-- provider sits beyond the radius still names that provider and
-- its distance once the card shows for another service; a line
-- with no provider in the zone says so. Distances use the
-- canonical FG.Distance per-axis conversion against the shipped
-- data.zones.zone_dimensions (the same math Planner and
-- TravelRouter cost with), falling back to the flat
-- Tuning.mapUnitYards scale only where a zone ships no dims.
--
-- Every input fact is optional. A nil or malformed fact silences
-- only its own line; nothing is ever guessed. A snapshot whose
-- position was defaulted by State (defaultsApplied carries
-- "position") is not real proximity and yields no model.

local _, FG = ...

local TownStop = {}
local EMPTY_FLIGHT_SET = {}

local AMMO_CLASSES = { Hunter = true, Warrior = true, Rogue = true }

local function distanceYards(player, x, y, tuning, dims)
  -- FG.Distance is resolved lazily at call time; if it is somehow
  -- absent (load-order armor only), fall back to the flat scale.
  local dist = type(FG) == "table" and FG.Distance or nil
  if dist ~= nil and type(dist.Yards) == "function" then
    return dist.Yards(player.zoneId, player.x, player.y, x, y,
      dims, tuning)
  end
  local dx = player.x - x
  local dy = player.y - y
  return math.sqrt(dx * dx + dy * dy) * (tuning.mapUnitYards or 10)
end

-- A shipped record or point is visible to the player only when
-- its faction is absent, "Neutral", or the player's own.
-- "Hostile" therefore never passes, and an "Unknown" player
-- faction passes only absent/Neutral records: the safe direction.
local function factionPasses(recordFaction, playerFaction)
  if recordFaction == nil then return true end
  if recordFaction == "Neutral" then return true end
  return recordFaction == playerFaction
end

local function zonesDims(data)
  if type(data) == "table" and type(data.zones) == "table" then
    return data.zones.zone_dimensions
  end
  return nil
end

local function roundYards(d)
  return math.floor(d + 0.5)
end

-- Zone indexes (fix pass 31, deep review 4 lens 3 F2):
-- BuildModelUncached used to scan every utility record (about
-- 790 across the four categories, trainers twice) and every inn
-- on every uncached build, and the model cache key carries the
-- exact position, so a moving player paid the full scan on
-- every refresh. The indexes map a zone id to the records (or
-- inn points) that carry a position in that zone, in the source
-- table's own iteration order, so a bucket scan walks exactly
-- the candidates the full scan would have considered for that
-- zone, in the same order, and nearest results are unchanged.
-- Built once per source table and cached on its identity (weak
-- keys, the Eligibility gate-index pattern): a replaced data
-- table rebuilds, a dropped one is collected.
local recordsByZoneCache = setmetatable({}, { __mode = "k" })
local innsByZoneCache = setmetatable({}, { __mode = "k" })

local function recordsByZone(records)
  local cached = recordsByZoneCache[records]
  if cached ~= nil then return cached end
  local byZone = {}
  for _, record in pairs(records) do
    if type(record) == "table" then
      local spawns = record.spawns
      if type(spawns) ~= "table" or #spawns == 0 then
        spawns = { record }
      end
      local seen = {}
      for _, spawn in ipairs(spawns) do
        if type(spawn) == "table"
            and type(spawn.zone_id) == "number"
            and not seen[spawn.zone_id] then
          seen[spawn.zone_id] = true
          local bucket = byZone[spawn.zone_id]
          if bucket == nil then
            bucket = {}
            byZone[spawn.zone_id] = bucket
          end
          bucket[#bucket + 1] = record
        end
      end
    end
  end
  recordsByZoneCache[records] = byZone
  return byZone
end

local function innsByZone(inns)
  local cached = innsByZoneCache[inns]
  if cached ~= nil then return cached end
  local byZone = {}
  for name, point in pairs(inns) do
    if type(point) == "table"
        and type(point.zone_id) == "number" then
      local bucket = byZone[point.zone_id]
      if bucket == nil then
        bucket = {}
        byZone[point.zone_id] = bucket
      end
      bucket[#bucket + 1] = { name = name, point = point }
    end
  end
  innsByZoneCache[inns] = byZone
  return byZone
end

-- Nearest record spawn in the player's zone. Records carry a
-- spawns list and a top-level first-spawn position, the fp12
-- shape; both are considered, spawns first. The scan walks the
-- player's zone bucket of the records index, which holds
-- exactly the records the full scan could match in this zone.
local function nearestRecord(player, records, tuning, filter, dims)
  if type(records) ~= "table" then return nil end
  local bucket = recordsByZone(records)[player.zoneId]
  if bucket == nil then return nil end
  local best, bestDist = nil, nil
  for _, record in ipairs(bucket) do
    if factionPasses(record.faction, player.faction)
        and (filter == nil or filter(record)) then
      local spawns = record.spawns
      if type(spawns) ~= "table" or #spawns == 0 then
        spawns = { record }
      end
      for _, spawn in ipairs(spawns) do
        if type(spawn) == "table"
            and spawn.zone_id == player.zoneId
            and type(spawn.x) == "number"
            and type(spawn.y) == "number" then
          local d = distanceYards(player, spawn.x, spawn.y,
            tuning, dims)
          if bestDist == nil or d < bestDist then
            best, bestDist = record, d
          end
        end
      end
    end
  end
  return best, bestDist
end

local function nearestInn(player, inns, tuning, dims)
  if type(inns) ~= "table" then return nil end
  local bucket = innsByZone(inns)[player.zoneId]
  if bucket == nil then return nil end
  local bestName, bestDist = nil, nil
  for _, entry in ipairs(bucket) do
    local point = entry.point
    if factionPasses(point.faction, player.faction)
        and type(point.x) == "number"
        and type(point.y) == "number" then
      local d = distanceYards(player, point.x, point.y, tuning, dims)
      if bestDist == nil or d < bestDist then
        bestName, bestDist = entry.name, d
      end
    end
  end
  return bestName, bestDist
end

local function providerSuffix(record, dist)
  if record == nil then return nil end
  return string.format("%s, %d yd", tostring(record.name),
    roundYards(dist))
end

-- A committed solo route has an ordered departure for each leg.
-- A legacy point forecast only describes where the work is.
local function orderedForecast(horizon,snapshot)
  return not snapshot.partner and type(horizon)=="table"
    and type(horizon.currentStep)=="table" and horizon.currentStep.stepKind~=nil
end

local function estimateInnSavings(
    innPoint, bindPoint, horizon, snapshot, data, tuning, dims)
  if type(horizon) ~= "table" or type(innPoint) ~= "table"
      or type(bindPoint) ~= "table" then
    return nil
  end
  local ordered = orderedForecast(horizon,snapshot)
  local invalid = false
  local targets,steps = {},{}
  local function pushStep(step)
    if ordered and (type(step)~="table" or not step.stepKind or step.dungeonId
        or step.zoneDrop or not step.zoneId or not step.x or not step.y) then
      invalid = true
    end
    if type(step) == "table" and type(step.zoneId) == "number"
        and type(step.x) == "number" and type(step.y) == "number" then
      steps[#steps+1] = step
      targets[#targets + 1] = {
        zoneId = step.zoneId, x = step.x, y = step.y,
      }
    end
  end
  pushStep(horizon.currentStep)
  if type(horizon.nextSteps) == "table" then
    for i = 1, #horizon.nextSteps do
      pushStep(horizon.nextSteps[i])
      if #targets >= 5 then break end
    end
  end
  if invalid then return 0 end
  if #targets == 0 then return nil end

  local router = type(FG) == "table" and FG.TravelRouter or nil
  local hasRouter = router ~= nil
    and type(router.PriceLeg) == "function"
    and (type(data.travel) == "table"
      or type(data.travelGraph) == "table")
  if ordered then
    if not hasRouter or not router.BindVisitSavings then return 0 end
    return router.BindVisitSavings(snapshot,steps,bindPoint,innPoint,data,tuning)
  end
  local routerData = nil
  local routerSnap = nil
  if hasRouter then
    -- The router view comes from the router's own constructor
    -- (Gemini pass B, G04), the same one Planner and
    -- Eligibility use; this site previously built a third,
    -- divergent view without the manifest or data version.
    if type(router.RouterData) == "function" then
      routerData = router.RouterData(data)
    else
      routerData = {
        travel = data.travel or data.travelGraph,
        zones = data.zones,
        dungeons = data.dungeons,
      }
    end
    -- Shortcuts are disabled in this pricing view (Gemini
    -- pass B round 2, the resource-accounting audit): the
    -- inn comparison prices independent detour alternatives
    -- with no commit consumer, so a shortcut cast spent
    -- inside it could not be accounted. The view drops the
    -- shortcut spells from both seats' spellbooks (riding
    -- skills stay, so the router's ground speed is
    -- unchanged) and drops both seats' cooldown and
    -- usability maps. The comparison is therefore
    -- portal-free and conservative; the Planner prices the
    -- committed route with full accounting.
    local ids = nil
    if type(router.ShortcutSpellIds) == "function" then
      ids = router.ShortcutSpellIds()
    end
    local function stripSpells(spells)
      if type(spells) ~= "table" then return nil end
      if ids == nil then return nil end
      local out = {}
      for k, v in pairs(spells) do out[k] = v end
      for i = 1, #ids do out[ids[i]] = nil end
      return out
    end
    local partnerView = snapshot.partner
    if type(partnerView) == "table" then
      local p = {}
      for k, v in pairs(partnerView) do p[k] = v end
      p.knownSpells = stripSpells(partnerView.knownSpells)
      p.spellCooldownSeconds = nil
      p.spellUsable = nil
      partnerView = p
    end
    routerSnap = {
      player = snapshot.player,
      partner = partnerView,
      flightPaths = snapshot.flightPaths,
      hearthAvailable = false,
      hearthCooldownSeconds = 3600,
      hearthstoneLocation = nil,
      knownSpells = stripSpells(snapshot.knownSpells),
      spellCooldownSeconds = nil,
      spellUsable = nil,
    }
  end

  local speed = (router ~= nil
    and type(router.EffectiveGroundSpeed) == "function")
    and router.EffectiveGroundSpeed(snapshot, tuning)
    or (tuning.groundSpeedYardsPerSecond or 7)
  local factor = tuning.groundFactorOpen or 1.3

  local function priceFrom(src, dst)
    if hasRouter then
      local secs = router.PriceLeg(src, dst, routerSnap, routerData, tuning)
      if type(secs) == "number" then
        return secs
      end
    end
    if src.zoneId == dst.zoneId then
      local d = distanceYards(src, dst.x, dst.y, tuning, dims)
      return d * factor / speed
    end
    return nil
  end

  local totalHere, totalBind, count = 0, 0, 0
  for i = 1, #targets do
    local t = targets[i]
    local hSec = priceFrom(innPoint, t)
    local bSec = priceFrom(bindPoint, t)
    if hSec ~= nil and bSec ~= nil then
      totalHere = totalHere + hSec
      totalBind = totalBind + bSec
      count = count + 1
    elseif hSec ~= nil and bSec == nil then
      -- This inn can reach the step directly (same zone) while the
      -- current bind is in another zone without a routed path.
      totalHere = totalHere + hSec
      totalBind = totalBind + hSec + 300
      count = count + 1
    elseif hSec == nil and bSec ~= nil then
      totalHere = totalHere + bSec + 300
      totalBind = totalBind + bSec
      count = count + 1
    end
  end
  if count == 0 then return nil end
  return (totalBind - totalHere) / count
end

-- Input-keyed model cache (fix pass 18, perf P-6): BuildModel
-- is forced on every publishDerived plus the 1 s tick, so when
-- every input the build reads is unchanged since the last
-- build, the cached model is returned instead of rebuilding.
-- The key covers the reader values, the player zone and
-- position inputs, class, faction, pet facts, the
-- defaulted-position flag, the tuning scalars the build reads,
-- the identity of the shipped data tables, and the identity of
-- the zones-dimensions table (immutable between compiles; a
-- replaced table misses and rebuilds). Cached models are
-- handed out as copies, so a caller mutating a returned model
-- cannot corrupt the cache.
local modelCache = { key = nil, model = nil, hasModel = false }

local function copyModel(model)
  if model == nil then return nil end
  local lines = {}
  for i = 1, #(model.lines or {}) do
    lines[i] = { kind = model.lines[i].kind,
      text = model.lines[i].text }
  end
  return { lines = lines, trueKey = model.trueKey,
    zoneId = model.zoneId }
end

local function modelCacheKey(snapshot, service, data, tuning, horizon)
  local player = snapshot.player or {}
  local pet = snapshot.pet
  local positionDefaulted = false
  if type(snapshot.defaultsApplied) == "table" then
    for _, key in ipairs(snapshot.defaultsApplied) do
      if key == "position" then positionDefaulted = true end
    end
  end
  local durability = type(service.durability) == "table"
    and service.durability.lowestPct or nil
  local ammoApplicable = type(service.ammo) == "table"
    and service.ammo.applicable or nil
  local ammoCount = type(service.ammo) == "table"
    and service.ammo.count or nil
  local hLoc = snapshot.hearthstoneLocation
  -- Transitive travel dependencies (corrective pass 8, P8-01;
  -- DR-R6-01): the model's inn-savings estimate prices through
  -- TravelRouter.PriceLeg, which reads the flight set, both
  -- seats' ground-speed facts, and the router's tuning content.
  -- Those inputs were absent from this key, so a cached model
  -- survived flight discoveries and riding changes the fresh
  -- build prices with. The key now carries the exact flight
  -- membership signature, the duo effective ground speed the
  -- router computes from both seats' facts, the router tuning
  -- fingerprint (P8-06), and the dungeons identity PriceLeg's
  -- generation keys on. Dependencies already captured above
  -- (player level, class, faction, zone and position, hearth
  -- location, this module's own tuning scalars) are not
  -- duplicated.
  local router = type(FG) == "table" and FG.TravelRouter or nil
  local flightSig = nil
  local effSpeed = nil
  local tuningFp = nil
  if router ~= nil then
    if type(router.FlightSetSignature) == "function" then
      -- A snapshot may carry no flightPaths field at all
      -- (older fixtures); for keying that is the empty set.
      flightSig = router.FlightSetSignature(
        snapshot.flightPaths or EMPTY_FLIGHT_SET)
    end
    if type(router.EffectiveGroundSpeed) == "function" then
      effSpeed = router.EffectiveGroundSpeed(snapshot, tuning)
    end
    if type(router.TuningFingerprint) == "function" then
      tuningFp = router.TuningFingerprint(tuning)
    end
  end
  local parts = {
    tostring(player.zoneId), tostring(player.x),
    tostring(player.y), tostring(player.class),
    tostring(player.faction), tostring(snapshot.faction),
    tostring(player.level),
    tostring(snapshot.partner ~= nil),
    tostring(snapshot.partner and snapshot.partner.level),
    tostring(zonesDims(data)),
    tostring(positionDefaulted),
    tostring(pet and pet.hasPet), tostring(pet and pet.family),
    tostring(durability), tostring(ammoApplicable),
    tostring(ammoCount), tostring(service.learnableCount),
    tostring(service.petHappiness),
    tostring(service.bindLocationName),
    tostring(hLoc and hLoc.zoneId),
    tostring(hLoc and hLoc.x), tostring(hLoc and hLoc.y),
    tostring(horizon and horizon.planHash),
    tostring(tuning.townStopRadiusYards),
    tostring(tuning.townStopInnRadiusYards),
    tostring(tuning.townStopRepairThresholdPct),
    tostring(tuning.townStopAmmoThreshold),
    tostring(tuning.townStopPetHappinessMax),
    tostring(tuning.hearthBindMinSavingsSeconds),
    tostring(tuning.mapUnitYards),
    tostring(data), tostring(data.utilityNpcs),
    tostring(data.inns), tostring(data.pets),
    tostring(data.zones),
    tostring(data.travel), tostring(data.travelGraph),
    tostring(data.dungeons),
    tostring(flightSig), tostring(effSpeed), tostring(tuningFp),
  }
  if orderedForecast(horizon,snapshot) then
    parts[#parts+1] = "ordered"
    parts[#parts+1] = tostring(snapshot.hearthWasRead)
    parts[#parts+1] = tostring(data.quests)
    parts[#parts+1] = tostring(snapshot.hearthCooldownSeconds)
    parts[#parts+1] = tostring(snapshot.hearthAvailable)
    parts[#parts+1] = tostring(tuning.hearthCastSeconds)
    parts[#parts+1] = tostring(tuning.hearthSaveThresholdSeconds)
    if router and router.ShortcutSpellIds and snapshot.knownSpells then
      for _,id in ipairs(router.ShortcutSpellIds()) do
        if snapshot.knownSpells[id] then parts[#parts+1] = tostring(id) end
      end
    end
    local function append(step)
      if type(step)~="table" then parts[#parts+1]="?" return end
      parts[#parts+1] = table.concat({tostring(step.questId),tostring(step.pickupUnverified),tostring(step.stepKind),tostring(step.zoneId),
        tostring(step.x),tostring(step.y),tostring(step.dungeonId),tostring(step.zoneDrop)},",")
    end
    append(horizon.currentStep)
    if type(horizon.nextSteps)=="table" then
      for i=1,math.min(4,#horizon.nextSteps) do append(horizon.nextSteps[i]) end
    end
  end
  return table.concat(parts, "|")
end

-- snapshot: a State.Build snapshot. service: the ApiCompat
-- town-stop reads, { durability = { lowestPct } | nil,
-- ammo = { applicable, count } | nil, learnableCount = n | nil,
-- petHappiness = n | nil, bindLocationName = s | nil }.
-- data: FG.Data. tuning: FG.Tuning.
-- horizon: optional committed horizon for smart Hearth-bind advice.
-- Returns { lines = { { kind, text }, ... }, trueKey, zoneId }
-- or nil when the card stays hidden.
function TownStop.BuildModel(snapshot, service, data, tuning, horizon)
  if type(snapshot) == "table" and type(service) == "table"
      and type(data) == "table" and type(tuning) == "table"
      and type(snapshot.player) == "table" then
    local key = modelCacheKey(snapshot, service, data, tuning, horizon)
    if modelCache.key == key then
      if modelCache.hasModel then
        return copyModel(modelCache.model)
      end
      return nil
    end
    local model = TownStop.BuildModelUncached(
      snapshot, service, data, tuning, horizon)
    modelCache.key = key
    modelCache.model = copyModel(model)
    modelCache.hasModel = model ~= nil
    return model
  end
  return TownStop.BuildModelUncached(snapshot, service, data, tuning, horizon)
end

function TownStop.BuildModelUncached(snapshot, service, data, tuning, horizon)
  if type(snapshot) ~= "table" or type(service) ~= "table"
      or type(data) ~= "table" or type(tuning) ~= "table" then
    return nil
  end
  local player = snapshot.player
  if type(player) ~= "table" or type(player.x) ~= "number"
      or type(player.y) ~= "number"
      or type(player.zoneId) ~= "number" or player.zoneId == 0 then
    return nil
  end
  if type(snapshot.defaultsApplied) == "table" then
    for _, key in ipairs(snapshot.defaultsApplied) do
      if key == "position" then return nil end
    end
  end
  local utility = type(data.utilityNpcs) == "table"
    and data.utilityNpcs or {}
  local dims = zonesDims(data)
  local radius = tuning.townStopRadiusYards or 150
  local innRadius = tuning.townStopInnRadiusYards or 50

  -- Proximity gate: nearest service point of any kind.
  local gateDist = nil
  local function consider(dist)
    if dist ~= nil and (gateDist == nil or dist < gateDist) then
      gateDist = dist
    end
  end
  local repairRec, repairDist =
    nearestRecord(player, utility.repair, tuning, nil, dims)
  consider(repairDist)
  local ammoRec, ammoDist =
    nearestRecord(player, utility.ammo_vendors, tuning, nil, dims)
  consider(ammoDist)
  local trainerRec, trainerDist = nearestRecord(
    player, utility.class_trainers, tuning, function(record)
      return record.class == player.class
    end, dims)
  consider(trainerDist)
  local _, anyTrainerDist =
    nearestRecord(player, utility.class_trainers, tuning, nil, dims)
  consider(anyTrainerDist)
  local stableRec, stableDist =
    nearestRecord(player, utility.stable_masters, tuning, nil, dims)
  -- Stable masters serve pet classes only: they feed the
  -- proximity gate only for Hunters.
  if player.class == "Hunter" then consider(stableDist) end
  local innName, innDist = nearestInn(player, data.inns, tuning, dims)
  consider(innDist)
  if gateDist == nil or gateDist > radius then return nil end

  local lines = {}
  local function add(kind, text)
    lines[#lines + 1] = { kind = kind, text = text }
  end

  -- 1. Repair.
  local durability = service.durability
  if type(durability) == "table"
      and type(durability.lowestPct) == "number"
      and durability.lowestPct
        < (tuning.townStopRepairThresholdPct or 35) then
    local pct = math.floor(durability.lowestPct)
    local suffix = providerSuffix(repairRec, repairDist)
    if suffix ~= nil then
      add("repair", string.format(
        "Repair: lowest durability %d%%. Nearest: %s.", pct, suffix))
    else
      add("repair", string.format(
        "Repair: lowest durability %d%%. "
          .. "No repair NPC is listed in this zone.", pct))
    end
  end

  -- 2. Ammo. Ranged-ammo classes only, and only when the
  -- equipped-weapon read says an ammo consumer is equipped.
  local ammo = service.ammo
  if AMMO_CLASSES[player.class] == true
      and type(ammo) == "table" and ammo.applicable == true
      and type(ammo.count) == "number"
      and ammo.count < (tuning.townStopAmmoThreshold or 200) then
    local suffix = providerSuffix(ammoRec, ammoDist)
    if suffix ~= nil then
      add("ammo", string.format(
        "Ammo: %d rounds left. Nearest: %s.", ammo.count, suffix))
    else
      add("ammo", string.format(
        "Ammo: %d rounds left. "
          .. "No ammo vendor is listed in this zone.", ammo.count))
    end
  end

  -- 3. Trainer.
  if type(service.learnableCount) == "number"
      and service.learnableCount > 0 then
    local n = service.learnableCount
    local noun = n == 1 and "spell or new rank" or "spells or new ranks"
    local suffix = providerSuffix(trainerRec, trainerDist)
    if suffix ~= nil then
      add("trainer", string.format(
        "Training: %d %s ready. Nearest %s trainer: %s.",
        n, noun, tostring(player.class), suffix))
    else
      add("trainer", string.format(
        "Training: %d %s ready. No %s trainer is listed in this zone.",
        n, noun, tostring(player.class)))
    end
  end

  -- The stable-master facts feed both the pet line and the
  -- stable line.
  local atStable = stableRec ~= nil and stableDist <= radius

  -- 4. Pet.
  local pet = snapshot.pet
  if player.class == "Hunter" and type(pet) == "table"
      and pet.hasPet == true
      and type(service.petHappiness) == "number"
      and service.petHappiness
        <= (tuning.townStopPetHappinessMax or 1) then
    local family = type(pet.family) == "string" and pet.family or nil
    local text
    if family ~= nil then
      text = string.format("Pet: your %s is unhappy.", family)
    else
      text = "Pet: your pet is unhappy."
    end
    local diet = nil
    if family ~= nil and type(data.pets) == "table"
        and type(data.pets.families) == "table"
        and type(data.pets.families[family]) == "table" then
      diet = data.pets.families[family].diet
    end
    if type(diet) == "table" and #diet > 0 then
      text = text .. string.format(" It eats %s.",
        table.concat(diet, ", "))
    end
    if atStable then
      text = text .. string.format(
        " You are at the stable master: %s, %d yd.",
        tostring(stableRec.name), roundYards(stableDist))
    end
    add("pet", text)
  end

  -- 5. Inn and bind. Only keyed inns ship points, so this line
  -- exists only at a keyed inn; it never invents a name for an
  -- unkeyed one. When a committed horizon is passed (fix pass 57),
  -- recommend rebinding only when this inn saves at least
  -- hearthBindMinSavingsSeconds over the current bind to upcoming
  -- steps; otherwise keep quiet so passing inns do not overwrite
  -- a strong hub bind.
  local innAlreadyBound = false
  if innName ~= nil and innDist <= innRadius
      and type(service.bindLocationName) == "string"
      and service.bindLocationName ~= "" then
    if service.bindLocationName == innName then
      innAlreadyBound = true
      add("inn", string.format(
        "Bind: this inn is %s, and you are already bound here.",
        innName))
    elseif not (horizon and horizon.itinerary) then
      local emittedSmart = false
      if type(horizon) == "table" and type(data.inns) == "table" then
        local rawInn = data.inns[innName]
        local innPoint = nil
        if type(rawInn) == "table" and type(rawInn.zone_id) == "number"
            and type(rawInn.x) == "number" and type(rawInn.y) == "number" then
          innPoint = { zoneId = rawInn.zone_id, x = rawInn.x, y = rawInn.y }
        end
        local bindPoint = nil
        local hLoc = snapshot.hearthstoneLocation
        if type(hLoc) == "table" and type(hLoc.zoneId) == "number"
            and type(hLoc.x) == "number" and type(hLoc.y) == "number" then
          bindPoint = { zoneId = hLoc.zoneId, x = hLoc.x, y = hLoc.y }
        else
          local rawBind = data.inns[service.bindLocationName]
          if type(rawBind) == "table"
              and type(rawBind.zone_id) == "number"
              and type(rawBind.x) == "number"
              and type(rawBind.y) == "number" then
            bindPoint = {
              zoneId = rawBind.zone_id, x = rawBind.x, y = rawBind.y,
            }
          end
        end
        if innPoint ~= nil and bindPoint ~= nil then
          local savings = estimateInnSavings(
            innPoint, bindPoint, horizon, snapshot, data, tuning, dims)
          if savings ~= nil then
            emittedSmart = true
            local minSavings = tuning.hearthBindMinSavingsSeconds or 120
            if savings >= minSavings then
              local mins = math.max(1, math.floor(savings / 60 + 0.5))
              add("inn", string.format(
                "Bind: set Hearthstone at %s (saves ~%dm to upcoming steps).",
                innName, mins))
            end
          end
        end
      end
      if not emittedSmart and not orderedForecast(horizon,snapshot) then
        add("inn", string.format(
          "Bind: you are bound at %s. This inn is %s; "
            .. "talk to the innkeeper to rebind.",
          service.bindLocationName, innName))
      end
    end
  end

  -- 6. Stable. Hunters only: pet services are not a reason to
  -- show the card to any other class.
  if player.class == "Hunter" and atStable then
    add("stable", string.format(
      "Stable master: %s, %d yd. Pet swaps and training happen here.",
      tostring(stableRec.name), roundYards(stableDist)))
  end

  if #lines == 0 then return nil end
  -- The already-bound inn variant is informational only: it
  -- renders when another actionable line opens the card, but it
  -- never opens the card by itself.
  if innAlreadyBound and #lines == 1 then return nil end
  local kinds = {}
  for _, line in ipairs(lines) do
    kinds[#kinds + 1] = line.kind
  end
  return {
    lines = lines,
    trueKey = table.concat(kinds, ","),
    zoneId = player.zoneId,
  }
end

-- The dismissal record persisted by the panel: the true-set and
-- the zone it was dismissed in.
function TownStop.DismissalRecord(model)
  if type(model) ~= "table" then return nil end
  return { key = model.trueKey, zoneId = model.zoneId }
end

-- A dismissal holds only for the exact true-set in the exact
-- zone it was made in; any change re-arms the card.
function TownStop.IsDismissed(model, record)
  if type(model) ~= "table" or type(record) ~= "table" then
    return false
  end
  return record.key == model.trueKey
    and record.zoneId == model.zoneId
end

if type(FG) == "table" then
  FG.TownStop = TownStop
end

return TownStop
