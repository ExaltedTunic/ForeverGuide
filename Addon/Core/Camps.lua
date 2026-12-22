-- Optional solo alternative to a long low-yield trip. Travel uses the
-- ordinary router. Kill locations come from normal outdoor quest targets.
local _, FG = ...
local Camps = {}
FG.Camps = Camps

-- Index once per world (including the faction and observation view).
local world, levels
local function targets(data, level)
  if world ~= data then
    world, levels = data, {}
    for _, id in ipairs(data.manifest.camp_targets or {}) do
      local q = data.quests[id]
      if q and not q.is_group and not q.dungeon_id and not q.class_id and not q.class_ids
          and not q.excluded_from_planning then
        for index, o in ipairs(q.objectives or {}) do
          if o.kind == "kill" and (o.camp_spawns or 0) >= 5 and o.target_npc_id
              and o.target_npc_name and o.zone_id and o.x and o.y
              and o.mob_min_level and o.mob_max_level then
            for l = o.mob_max_level - 1, o.mob_min_level + 3 do
              levels[l] = levels[l] or {}
              table.insert(levels[l], {source=id, index=index, mob=o.mob_min_level, faction=q.faction,
                zoneId=o.zone_id, x=o.x, y=o.y, targetName=o.target_npc_name})
            end
          end
        end
      end
    end
  end
  return levels[level] or {}
end

-- Favor the competing quest. Include all projected fights even if
-- another objective can share kills. Compare cashing out and continuing.
local function questRate(f, level)
  if not f or not f.quest.xp_known or not f.completion or not f.travel
      or not f.remainingTravel or f.unconfirmed or f.quest.is_group
      or f.quest.class_id or f.quest.dungeon_id then return math.huge end
  local xp = f.xpValue or 0
  for _, o in ipairs(f.quest.objectives or {}) do
    local n = FG.Eligibility.SoloFights(o, o.count or 0, "classic")
    if n then xp = xp + n * FG.Eligibility.SoloKillXp(level, o.mob_max_level) end
  end
  local price = f.travel + f.remainingTravel + f.completion
  if price <= 0 then return math.huge end
  -- Stopping at the first reward is still an option. If the chain
  -- earns credit, pay its discounted time on the same basis.
  return math.max(xp / price, (xp + (f.bridgeValue or 0)) / (price + (f.bridgeTime or 0)))
end

function Camps.Choose(s, data, tuning, facts, steps, excluded, factsSig)
  local p, seconds = s.player, s.campSeconds
  if not seconds or seconds < tuning.objectiveSecondsPerKill or seconds > 600
      or s.partner or s.questLogStatus ~= "trusted" or s.completedStatus ~= "trusted"
      or next(s.pinnedStops or {}) or next(s.runIntent or {}) or p.inInstance
      or not p.level or p.level < 41 or p.level >= 60 or not p.x or not p.y
      or not p.xp or not p.xpMax or p.xp >= p.xpMax then return end
  if not s.questLog or #s.questLog > 0 then return end
  -- Retain the quoted camp while walking or earning XP. A changed
  -- log, level, pin, faction, route capability or pace ends the hold.
  local prev = s.committedHorizon
  local held = prev and factsSig and prev.plannedFactsSig == factsSig and prev.camp
  if held and (held.seconds ~= seconds or held.level ~= p.level) then held = nil end
  local first = steps[1]
  local price = 0
  if not held and first then
    if s.campFallbackOnly or first.stepKind ~= "Accept" or first.protectedWork
        or first.pinOwner or first.circuitQuestId or first.block then return end
    price = questRate(facts[first.questId], p.level)
    if price * seconds * 1.25 >= FG.Eligibility.SoloKillXp(p.level, p.level+1) then return end
  elseif not held then
    local bound = false
    for _, e in ipairs(excluded) do
      if e.reason == "pickup above level bound" then bound = true end
    end
    if not bound and p.level ~= 59 then return end
  end
  local left = p.xpMax - p.xp
  local view = {player=p, flightPaths=s.flightPaths, knownSpells=s.knownSpells,
    hearthAvailable=false}
  local best
  for _, c in ipairs(targets(data, p.level)) do
    local xp = FG.Eligibility.SoloKillXp(p.level, c.mob)
    local count = math.ceil(left / xp)
    local work = count * seconds
    if (c.faction == "Both" or c.faction == p.faction)
        and (not held or held.source == c.source and held.index == c.index)
        and (not best or work <= best.total) and work * price * 1.25 < left then
      local travel, method, effect, risk = FG.TravelRouter.PriceLeg(p, c, view, data, tuning)
      if travel and not effect and (risk or 0) == 0 and (method == "ground" or method == "flight") then
        local total = travel + work
        if total * price * 1.25 < left and (not best or total < best.total
            or total == best.total and (c.source < best.source
              or c.source == best.source and c.index < best.index)) then
          best = {source=c.source, index=c.index, zoneId=c.zoneId, x=c.x, y=c.y,
            targetName=c.targetName, travelMethod=method, total=total, xp=xp,
            fights=count, seconds=seconds, level=p.level, xpNeeded=left}
        end
      end
    end
  end
  -- One poor bid is not evidence of a regional drought. Give
  -- remaining near-level offers their full credit before leaving
  -- questing for a whole level, even when they lost the hub bid.
  if best and first and not held then
    local available = 0
    for _, f in pairs(facts) do
      if f.kind == "Accept" and not f.unconfirmed and f.quest.level
          and f.quest.level >= p.level - 3 and not f.quest.is_group
          and not f.quest.class_id and not f.quest.dungeon_id and f.quest.xp_known then
        local rate = questRate(f, p.level)
        if rate < math.huge and rate * best.total * 1.25 >= left then
          available = available + 1
          if available >= tuning.horizonMaxNextSteps then return end
        end
      end
    end
  end
  return best
end
