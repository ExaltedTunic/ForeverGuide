-- PetGuide: hunter pet suggestions for the player.
-- Pure Lua, no WoW API calls, no file or os access, no randomness.
-- The suggestions are proposals in the Proposal.lua sense: they
-- are offered, they can be dismissed, and they never alter the
-- committed plan. This module only reads the snapshot, the
-- committed horizon, the pets data, and the tuning table; it
-- writes nothing back into any of them. Every suggestion carries
-- a stated basis: a suggestion without one is a defect, so the
-- builders below refuse to emit a row whose basis is empty.
-- All distances are same-zone only, in yards: the canonical
-- FG.Distance per-axis conversion against the shipped
-- data.zones.zone_dimensions (the same math the planner costs
-- with), falling back to the flat tuning.mapUnitYards scale
-- only where a zone ships no dims.

local _, FG = ...
local PetGuide = {}

local function tuningValue(tuning, key, fallback)
  if type(tuning) == "table" and type(tuning[key]) == "number" then
    return tuning[key]
  end
  return fallback
end

local function sortedKeys(t)
  local keys = {}
  if type(t) == "table" then
    for k in pairs(t) do keys[#keys + 1] = k end
  end
  table.sort(keys, function(a, b)
    if type(a) == "number" and type(b) == "number" then
      return a < b
    end
    return tostring(a) < tostring(b)
  end)
  return keys
end

-- Signed percent text for a modifier value (1.08 reads "+8%").
local function pctText(value)
  if type(value) ~= "number" then return "0%" end
  local p = (value - 1) * 100
  local r
  if p >= 0 then r = math.floor(p + 0.5) else r = math.ceil(p - 0.5) end
  if r == 0 then return "0%" end
  return string.format("%+d%%", r)
end

-- Signed percent text for a difference between two modifiers
-- (a candidate 1.10 against a current 1.00 reads "+10%").
local function pctDiffText(candidate, current)
  if type(candidate) ~= "number" or type(current) ~= "number" then
    return "0%"
  end
  local p = (candidate - current) * 100
  local r
  if p >= 0 then r = math.floor(p + 0.5) else r = math.ceil(p - 0.5) end
  if r == 0 then return "0%" end
  return string.format("%+d%%", r)
end

local function yardsBetween(zoneA, xA, yA, zoneB, xB, yB, dims,
    tuning)
  if zoneA == nil or zoneB == nil or zoneA ~= zoneB then return nil end
  if type(xA) ~= "number" or type(yA) ~= "number"
      or type(xB) ~= "number" or type(yB) ~= "number" then
    return nil
  end
  -- FG.Distance is resolved lazily at call time; if it is somehow
  -- absent (load-order armor only), fall back to the flat scale.
  local dist = type(FG) == "table" and FG.Distance or nil
  if dist ~= nil and type(dist.Yards) == "function" then
    return dist.Yards(zoneA, xA, yA, xB, yB, dims, tuning)
  end
  local dx = xA - xB
  local dy = yA - yB
  return math.sqrt(dx * dx + dy * dy)
    * tuningValue(tuning, "mapUnitYards", 10)
end

local function zonesDims(data)
  if type(data) == "table" and type(data.zones) == "table" then
    return data.zones.zone_dimensions
  end
  return nil
end

-- Route points: the player position plus the horizon steps that
-- carry a position. The committed plan is read here only for
-- these coordinates; it is never written.
local function routePoints(snapshot, horizon)
  local points = {}
  local player = snapshot and snapshot.player
  if player ~= nil and player.zoneId ~= nil
      and type(player.x) == "number" and type(player.y) == "number" then
    points[#points + 1] = { zoneId = player.zoneId, x = player.x,
      y = player.y }
  end
  if type(horizon) == "table" then
    local steps = {}
    if horizon.currentStep ~= nil then
      steps[#steps + 1] = horizon.currentStep
    end
    for i = 1, #(horizon.nextSteps or {}) do
      steps[#steps + 1] = horizon.nextSteps[i]
    end
    for i = 1, #steps do
      local step = steps[i]
      if type(step) == "table" and step.zoneId ~= nil
          and type(step.x) == "number" and type(step.y) == "number" then
        points[#points + 1] = { zoneId = step.zoneId, x = step.x,
          y = step.y }
      end
    end
  end
  return points
end

-- The beast spawn nearest to any route point, and its distance
-- in yards. Nil when no spawn shares a zone with any route point.
local function nearestSpawnToRoute(beast, points, dims, tuning)
  local bestSpawn, bestDist = nil, nil
  for i = 1, #(beast.spawns or {}) do
    local spawn = beast.spawns[i]
    if type(spawn) == "table" then
      for j = 1, #points do
        local d = yardsBetween(spawn.zone_id, spawn.x, spawn.y,
          points[j].zoneId, points[j].x, points[j].y, dims, tuning)
        if d ~= nil and (bestDist == nil or d < bestDist) then
          bestSpawn, bestDist = spawn, d
        end
      end
    end
  end
  return bestSpawn, bestDist
end

-- The beast spawn in the given zone nearest to a point there.
local function nearestSpawnToPoint(beast, zoneId, x, y, dims, tuning)
  local bestSpawn, bestDist = nil, nil
  for i = 1, #(beast.spawns or {}) do
    local spawn = beast.spawns[i]
    if type(spawn) == "table" and spawn.zone_id == zoneId then
      local d = yardsBetween(spawn.zone_id, spawn.x, spawn.y,
        zoneId, x, y, dims, tuning)
      if d ~= nil and (bestDist == nil or d < bestDist) then
        bestSpawn, bestDist = spawn, d
      end
    end
  end
  return bestSpawn, bestDist
end

local function familyOf(pets, beast)
  if type(beast) ~= "table" or type(beast.family) ~= "string" then
    return nil
  end
  local fam = pets.families and pets.families[beast.family]
  if type(fam) ~= "table" then return nil end
  return fam
end

-- STARTER: the player has no pet yet. Candidates are beasts with
-- a spawn in the player's zone at or below the player's level.
-- The pick favours a tank: health and armor above neutral count
-- for it, damage above neutral counts against it, because a
-- first pet's job is staying alive while the hunter learns.
local function buildStarter(snapshot, pets, tuning, dims)
  local player = snapshot.player
  local best = nil
  for _, id in ipairs(sortedKeys(pets.beasts)) do
    local beast = pets.beasts[id]
    local fam = familyOf(pets, beast)
    if fam ~= nil and type(beast.min_level) == "number"
        and beast.min_level <= player.level then
      local spawn, dist = nearestSpawnToPoint(beast, player.zoneId,
        player.x, player.y, dims, tuning)
      if spawn ~= nil then
        local score = ((fam.health or 1) - 1)
          + ((fam.armor or 1) - 1) - ((fam.damage or 1) - 1)
        local dietSize = #(fam.diet or {})
        if best == nil or score > best.score
            or (score == best.score and dietSize > best.dietSize)
            or (score == best.score and dietSize == best.dietSize
              and dist < best.dist)
            or (score == best.score and dietSize == best.dietSize
              and dist == best.dist and id < best.id) then
          best = {
            id = id, beast = beast, fam = fam, spawn = spawn,
            score = score, dietSize = dietSize, dist = dist,
          }
        end
      end
    end
  end
  if best == nil then return nil end
  local basis = string.format(
    "%s family: %s health, %s armor, %s damage; eats %d food "
      .. "types, so feeding it is easy.",
    best.beast.family, pctText(best.fam.health),
    pctText(best.fam.armor), pctText(best.fam.damage),
    best.dietSize)
  return {
    kind = "starter",
    key = "starter:" .. tostring(best.id),
    title = string.format("Tame a %s (%s) to start",
      tostring(best.beast.name), best.beast.family),
    basis = basis,
    beastId = best.id,
    zoneId = best.spawn.zone_id, x = best.spawn.x, y = best.spawn.y,
  }
end

-- Family score for the new-main comparison: damage leads, health
-- counts at half weight, armor at quarter weight. A family whose
-- signature skill is usable at the pet's level earns the tuning
-- bonus, but only while the current family's signature is not
-- usable: the bonus prices giving up a signature the current pet
-- cannot yet use for one the new pet can.
local function signatureUsable(pets, family, petLevel)
  if type(family) ~= "table" or type(family.signature) ~= "string" then
    return false
  end
  local skill = pets.skills and pets.skills[family.signature]
  if type(skill) ~= "table" or type(skill.ranks) ~= "table" then
    return false
  end
  local rank1 = skill.ranks[1]
  return type(rank1) == "table"
    and type(rank1.pet_level) == "number"
    and rank1.pet_level <= petLevel
end

local function familyScore(pets, family, currentFamily, petLevel,
    tuning)
  local score = (family.damage or 1)
    + 0.5 * ((family.health or 1) - 1)
    + 0.25 * ((family.armor or 1) - 1)
  if signatureUsable(pets, family, petLevel)
      and not signatureUsable(pets, currentFamily, petLevel) then
    score = score + tuningValue(tuning, "petSignatureBonus", 0.02)
  end
  return score
end

-- NEW MAIN: the current pet's family against every different
-- family with a tameable beast near the route. A candidate
-- qualifies on score delta alone, or on a clear attack speed
-- win at any non-negative delta.
local function buildNewMain(snapshot, pets, tuning, points, dims)
  local pet = snapshot.pet
  local player = snapshot.player
  local currentFamily = pets.families[pet.family]
  local currentScore = familyScore(pets, currentFamily,
    currentFamily, pet.level, tuning)
  local budget = tuningValue(tuning, "petDetourBudgetYards", 600)
  local minDelta = tuningValue(tuning, "petNewMainMinDelta", 0.03)
  local speedDelta = tuningValue(tuning, "petSpeedDeltaSeconds", 0.2)
  local best = nil
  for _, id in ipairs(sortedKeys(pets.beasts)) do
    local beast = pets.beasts[id]
    local fam = familyOf(pets, beast)
    if fam ~= nil and beast.family ~= pet.family
        and type(beast.min_level) == "number"
        and beast.min_level <= player.level then
      local spawn, dist = nearestSpawnToRoute(beast, points,
        dims, tuning)
      if spawn ~= nil and dist <= budget then
        local delta = familyScore(pets, fam, currentFamily,
          pet.level, tuning) - currentScore
        local speedWin = type(beast.attack_speed) == "number"
          and type(pet.attackSpeed) == "number"
          and beast.attack_speed <= pet.attackSpeed - speedDelta
        local byScore = delta >= minDelta
        local bySpeed = speedWin and delta >= 0
        if byScore or bySpeed then
          if best == nil or delta > best.delta
              or (delta == best.delta and dist < best.dist)
              or (delta == best.delta and dist == best.dist
                and id < best.id) then
            best = {
              id = id, beast = beast, fam = fam, spawn = spawn,
              delta = delta, dist = dist, bySpeed = bySpeed
                and not byScore,
              score = currentScore + delta,
            }
          end
        end
      end
    end
  end
  if best == nil then return nil end
  local basis = string.format(
    "%s scores %.2f against your %s at %.2f: %s damage, %s "
      .. "health, %s armor.",
    best.beast.family, best.score, pet.family, currentScore,
    pctDiffText(best.fam.damage, currentFamily.damage),
    pctDiffText(best.fam.health, currentFamily.health),
    pctDiffText(best.fam.armor, currentFamily.armor))
  if best.bySpeed then
    basis = basis .. string.format(
      " Its %.1fs attack speed beats your pet's %.1fs.",
      best.beast.attack_speed, pet.attackSpeed)
  end
  return {
    kind = "newmain",
    key = "newmain:" .. tostring(best.id),
    title = string.format("Make %s (%s) your new main pet",
      tostring(best.beast.name), best.beast.family),
    basis = basis,
    beastId = best.id,
    zoneId = best.spawn.zone_id, x = best.spawn.x, y = best.spawn.y,
  }
end

local function familyLearns(pets, skillName, family)
  local skill = pets.skills and pets.skills[skillName]
  if type(skill) ~= "table" then return nil end
  for i = 1, #(skill.learnable_families or {}) do
    if skill.learnable_families[i] == family then return skill end
  end
  return nil
end

-- The stable master in the teacher's zone nearest the teacher
-- spawn, from the shipped utility NPC table. Returns the record
-- and the distance in yards, or nil when the zone has none.
local function nearestStableMaster(data, zoneId, x, y, dims, tuning, faction)
  local masters = data and data.utilityNpcs
    and data.utilityNpcs.stable_masters
  if type(masters) ~= "table" then return nil end
  local best, bestDist = nil, nil
  for _, id in ipairs(sortedKeys(masters)) do
    local master = masters[id]
    if type(master) == "table"
        and (faction == nil or master.faction == nil
          or master.faction == "Both" or master.faction == "Neutral"
          or master.faction == faction) then
      local spawns = master.spawns
      if type(spawns) ~= "table" or #spawns == 0 then
        spawns = { { zone_id = master.zone_id, x = master.x,
          y = master.y } }
      end
      for i = 1, #spawns do
        local spawn = spawns[i]
        if type(spawn) == "table" and spawn.zone_id == zoneId then
          local d = yardsBetween(spawn.zone_id, spawn.x, spawn.y,
            zoneId, x, y, dims, tuning)
          if d ~= nil and (bestDist == nil or d < bestDist) then
            best, bestDist = master, d
          end
        end
      end
    end
  end
  return best, bestDist
end

-- SKILL STOP: a wild teacher for the next rank of a skill the
-- current pet's family can learn. Per skill only the highest
-- qualifying rank counts; across skills the nearest teacher
-- wins. Learning a wild skill means taming the teacher with an
-- empty active slot, so the basis always carries the stable
-- step first.
local function buildSkillStop(snapshot, data, pets, tuning, points,
    dims)
  local pet = snapshot.pet
  local player = snapshot.player
  if type(pet.level) ~= "number" or type(player.level) ~= "number" then
    return nil
  end
  local budget = tuningValue(tuning, "petDetourBudgetYards", 600)
  local best = nil
  for _, skillName in ipairs(sortedKeys(pets.skills)) do
    local skill = familyLearns(pets, skillName, pet.family)
    if skill ~= nil then
      local known = pet.skills and pet.skills[skillName]
      if known ~= "unknown" then
        local knownRank = type(known) == "number" and known or 0
        local chosenRank, chosenRecord = nil, nil
        for _, rank in ipairs(sortedKeys(skill.ranks)) do
          local record = skill.ranks[rank]
          if type(rank) == "number" and rank > knownRank
              and type(record) == "table"
              and type(record.pet_level) == "number"
              and record.pet_level <= pet.level
              and #(record.teachers or {}) > 0 then
            chosenRank, chosenRecord = rank, record
          end
        end
        if chosenRank ~= nil then
          local teacherIds = {}
          for i = 1, #chosenRecord.teachers do
            teacherIds[#teacherIds + 1] = chosenRecord.teachers[i]
          end
          table.sort(teacherIds)
          for i = 1, #teacherIds do
            local beast = pets.beasts
              and pets.beasts[teacherIds[i]]
            if type(beast) == "table"
                and type(beast.min_level) == "number"
                and beast.min_level <= player.level then
              local spawn, dist = nearestSpawnToRoute(beast,
                points, dims, tuning)
              if spawn ~= nil and dist <= budget then
                if best == nil or dist < best.dist
                    or (dist == best.dist
                      and chosenRank > best.rank)
                    or (dist == best.dist
                      and chosenRank == best.rank
                      and skillName < best.skillName) then
                  best = {
                    skillName = skillName, rank = chosenRank,
                    record = chosenRecord, id = teacherIds[i],
                    beast = beast, spawn = spawn, dist = dist,
                  }
                end
              end
            end
          end
        end
      end
    end
  end
  if best == nil then return nil end
  local basis = string.format(
    "Needs pet level %d and %d training points; %d yd off your "
      .. "route.",
    best.record.pet_level, best.record.tp_cost or 0,
    math.floor(best.dist + 0.5))
  local master, masterDist = nearestStableMaster(data,
    best.spawn.zone_id, best.spawn.x, best.spawn.y, dims, tuning,
    player.faction or snapshot.faction)
  if master ~= nil and type(master.name) == "string" then
    basis = basis .. string.format(
      " Stable your pet at %s first, %d yd from the %s.",
      master.name, math.floor(masterDist + 0.5),
      tostring(best.beast.name))
  else
    basis = basis .. " Stable your current pet first."
  end
  return {
    kind = "skill",
    key = string.format("skill:%s:%d:%s", best.skillName,
      best.rank, tostring(best.id)),
    title = string.format("Tame %s: learn %s %d",
      tostring(best.beast.name), best.skillName, best.rank),
    basis = basis,
    beastId = best.id,
    zoneId = best.spawn.zone_id, x = best.spawn.x, y = best.spawn.y,
  }
end

-- BuildSuggestions(snapshot, horizon, data, tuning, dismissed)
-- returns the suggestion list for this recompute: a starter pick
-- alone when the player has no pet, otherwise the skill stop
-- first and the new main second, capped at 3. Silence is the
-- default: anything unreadable or absent yields an empty list,
-- never a guess.
function PetGuide.BuildSuggestions(snapshot, horizon, data, tuning,
    dismissed)
  if type(data) ~= "table" or type(data.pets) ~= "table" then
    return {}
  end
  if type(snapshot) ~= "table" or type(snapshot.player) ~= "table" then
    return {}
  end
  if snapshot.player.class ~= "Hunter" then return {} end
  local pet = snapshot.pet
  if type(pet) ~= "table" or pet.complete ~= true then return {} end
  local pets = data.pets
  if type(pets.beasts) ~= "table" or type(pets.families) ~= "table" then
    return {}
  end
  local dims = zonesDims(data)
  local dismissedSet = type(dismissed) == "table" and dismissed or {}

  if pet.hasPet ~= true then
    if type(snapshot.player.level) == "number"
        and snapshot.player.level
          >= tuningValue(tuning, "petTamingMinLevel", 10) then
      local starter = buildStarter(snapshot, pets, tuning, dims)
      if starter ~= nil and not dismissedSet[starter.key] then
        return { starter }
      end
    end
    return {}
  end

  local points = routePoints(snapshot, horizon)
  local out = {}
  if type(pet.family) == "string" then
    local skill = buildSkillStop(snapshot, data, pets, tuning,
      points, dims)
    if skill ~= nil and not dismissedSet[skill.key] then
      out[#out + 1] = skill
    end
  end
  if type(pet.family) == "string"
      and type(pets.families[pet.family]) == "table" then
    local newMain = buildNewMain(snapshot, pets, tuning, points,
      dims)
    if newMain ~= nil and not dismissedSet[newMain.key] then
      out[#out + 1] = newMain
    end
  end
  while #out > 3 do out[#out] = nil end
  return out
end

if type(FG) == "table" then
  FG.PetGuide = PetGuide
end

return PetGuide
