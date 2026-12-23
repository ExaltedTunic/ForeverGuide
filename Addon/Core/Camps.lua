-- Optional solo alternative to a long low-yield trip. Travel uses the
-- ordinary router. Kill locations come from normal outdoor quest targets.
local _, FG = ...
local Camps = {}
FG.Camps = Camps

-- One second of camp time requires 19 seconds away from camps.
-- Count the approach and downtime too. The clock belongs to this
-- session, including time before opting in. Toggling cannot refill it.
function Camps.Budget(clock, now, active, level)
  if type(now) ~= "number" then return 0 end
  if not clock.last or now < clock.last then
    clock.last, clock.credit, clock.visit = now, 0, 0
  end
  local elapsed = now - clock.last
  clock.last = now
  if active then
    clock.credit = clock.credit - elapsed
    clock.visit = clock.visit + elapsed
  else
    clock.credit = clock.credit + elapsed / 19
  end
  -- Replanning, toggling or walking away cannot refresh this level allowance.
  if clock.level ~= level then clock.level, clock.visit = level, 0 end
  -- Keep one second in reserve so even spending the full quote stays below 5%.
  return math.max(0, math.min(clock.credit - 1, 600 - clock.visit))
end

-- Index once per world (including the faction and observation view).
local world, levels
function Camps.Targets(data, level)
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
  local budget = s.campBudget or 0
  if not seconds or budget < seconds or seconds < tuning.objectiveSecondsPerKill or seconds > 600
      or s.partner or s.questLogStatus ~= "trusted" or s.completedStatus ~= "trusted"
      or next(s.pinnedStops or {}) or next(s.runIntent or {}) or next(s.dungeonModes or {}) or p.inInstance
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
  for _, c in ipairs(Camps.Targets(data, p.level)) do
    local xp = FG.Eligibility.SoloKillXp(p.level, c.mob)
    local count = math.ceil(left / xp)
    local work = count * seconds
    if (c.faction == "Both" or c.faction == p.faction)
        and (not held or held.source == c.source and held.index == c.index)
        and work <= budget and (not best or work <= best.total) and work * price * 1.25 < left then
      local travel, method, effect, risk = FG.TravelRouter.PriceLeg(p, c, view, data, tuning)
      if travel and not effect and (risk or 0) == 0 and (method == "ground" or method == "flight") then
        local total = travel + work
        if total <= budget and total * price * 1.25 < left and (not best or total < best.total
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
  -- questing for a camp, even when they lost the hub bid.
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

function Camps.Overlaps(entries, quests, npc, complete)
  -- An unfinished kill or drop objective already pays for these fights.
  for id, entry in pairs(entries) do
    local active = quests[id]
    if not active then return true end
    for k, other in ipairs(active.objectives or {}) do
      if other.target_npc_id == npc and not complete(entry, other, k) then return true end
    end
  end
  return false
end

-- These trips were replayed offline against this exact itinerary. Earn the
-- replacement XP *before* omitting a pickup. A partial camp leaves it intact.
function Camps.Exchange(ctx, tuning, offer, held, complete)
  local s, p = ctx.snapshot, ctx.player
  local seconds = s.campSeconds
  if not seconds or seconds < tuning.objectiveSecondsPerKill or seconds > 600
      or s.campFallbackOnly or not s.campBudget or p.level ~= offer.level
      or not p.xp or not p.xpMax or p.inInstance or s.partner
      or ctx.logMap[offer.quest] or ctx.completedSet[offer.quest]
      or (s.skippedStops or {})[offer.quest] then return end
  local data = FG.Data
  local q = data.quests[offer.source]
  local o = q and q.objectives[offer.index]
  if not o or o.kind ~= "kill" or q.is_group or q.dungeon_id or not o.target_npc_id
      or (o.camp_spawns or 0) < 5 or o.zone_id ~= p.zoneId or not o.x or not o.y
      or not o.mob_min_level or not o.mob_max_level or o.mob_max_level > p.level + 1
      or o.mob_min_level < p.level - 3 or q.faction ~= "Both" and q.faction ~= p.faction then return end
  if Camps.Overlaps(ctx.logMap, ctx.quests, o.target_npc_id, complete) then return end
  local goal = held and held.goal or p.xp + offer.earn
  local needed = goal - p.xp
  local xp = FG.Eligibility.SoloKillXp(p.level, o.mob_min_level)
  if needed <= 0 or xp <= 0 then return end
  local fights = math.ceil(needed / xp)
  if p.xp + fights * xp >= p.xpMax or fights * seconds > s.campBudget then return end
  local loc = {zoneId=o.zone_id,x=o.x,y=o.y}
  local cost, mode, effect, risk = FG.TravelRouter.PriceLeg(p, loc,
    {player=p, flightPaths=s.flightPaths, knownSpells=s.knownSpells, hearthAvailable=false}, data, tuning)
  if not cost or mode ~= "ground" or effect or (risk or 0) > 0
      or (not held and cost > offer.approach + 15) then return end
  local total = cost + fights * seconds
  if total > s.campBudget or offer.gross < total + math.max(60, total * 0.25) then return end
  -- Waiting on respawns must not extend the opportunity on every replan.
  local deadline = held and held.deadline
  if not deadline and s.timeSeconds then
    deadline = s.timeSeconds + math.min(s.campBudget, offer.gross - 60, offer.gross * 0.8)
  end
  if deadline and s.timeSeconds >= deadline then return end
  return {source=offer.source, index=offer.index, replaces=offer.quest, goal=goal, deadline=deadline,
    level=p.level, zoneId=loc.zoneId, x=loc.x, y=loc.y, targetName=o.target_npc_name,
    travelMethod=mode, total=total, xp=xp, xpNeeded=needed, fights=fights, seconds=seconds}
end

-- Activity data also includes raids, battlegrounds and the tram. Offer
-- only known group dungeons. This is a choice, never a forecast of XP.
local groupDungeons = {
  [209]=true, [491]=true, [717]=true, [718]=true, [719]=true, [721]=true,
  [722]=true, [796]=true, [1176]=true, [1337]=true, [1477]=true, [1581]=true,
  [1584]=true, [2017]=true, [2057]=true, [2100]=true, [2437]=true,
  [2557]=true, [16732]=true,
}

function Camps.DungeonOption(s, data, tuning)
  local p = s and s.player
  if not p or not p.level or p.level >= 60 or not p.x or not p.y or not p.zoneId
      or p.inInstance or s.partner or s.questLogStatus ~= "trusted"
      or s.completedStatus ~= "trusted" or not s.questLog
      or #s.questLog >= (tuning.questLogMaxSlots or 20)
      or next(s.pinnedStops or {}) or next(s.dungeonModes or {}) then return end
  for _, active in pairs(s.runIntent or {}) do if active then return end end
  local best
  for id, d in pairs(data.dungeons and data.dungeons.dungeons or {}) do
    if groupDungeons[d.area_id] and d.activity_kind ~= "other" and d.name
        and d.min_level and p.level >= d.min_level and d.recommended_level
        and math.abs(p.level - d.recommended_level) <= 4 and d.entrances and d.entrances[1] then
      -- Test only the proposed change. Never mutate saved choices during preview.
      local view = {}
      for k,v in pairs(s) do view[k] = v end
      view.dungeonModes, view.hearthAvailable = {[id]="Pickup"}, false
      local ready = FG.Eligibility.PickupReadiness(view, data, tuning, true)
      for _, qid in ipairs(d.quest_ids or {}) do
        local q = data.quests[qid]
        if q and q.dungeon_id == id and q.giver_kind == "npc" and q.giver_x and q.giver_y
            and q.giver_zone_id and q.giver_zone_id ~= d.area_id
            and q.name and ready(qid) == "ready" then
          local loc = {zoneId=q.giver_zone_id, x=q.giver_x, y=q.giver_y}
          local cost, _, effect, risk = FG.TravelRouter.PriceLeg(p, loc, view, data, tuning)
          if cost and not effect and (risk or 0) == 0 and (not best or cost <= best.total) then
            local route = FG.TravelRouter.DungeonEntranceRoute(loc, d, view, data, tuning, true)
            if route and not route.effects and (route.penaltySeconds or 0) == 0 then
              local total = cost + route.totalSeconds
              if not best or total < best.total or total == best.total and qid < best.questId then
                local zone = data.zones.area_names[loc.zoneId] or tostring(loc.zoneId)
                best = {id=id, area=d.area_id, questId=qid, total=total,
                  prompt=string.format("Or run %s with a group. /fg dungeon %d enables Quests Only.", d.name, d.area_id),
                  directions=string.format("Pick up %s in %s (%.1f, %.1f).", q.name, zone, loc.x, loc.y)}
              end
            end
          end
        end
      end
    end
  end
  return best
end
