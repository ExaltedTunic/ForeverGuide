-- A build-time order is advice, never a second source of quest state.
-- The cursor is a lower bound on completed work. Only publication saves it.
local _, FG = ...
local Itinerary = {}
FG.Itinerary = Itinerary
local WINDOW = 24

local function sameInn(home, name, inn)
  if not home then return false end
  if home.name and home.name ~= "" then return home.name == name end
  return home.zoneId == inn.zone_id and home.x and home.y
    and math.abs(home.x - inn.x) < 0.6 and math.abs(home.y - inn.y) < 0.6
end

local function target(id, k, q, kindFor)
  local a = {questId=id, objectiveIndex=0, targetName=q.name}
  if k == 0 then
    a.stepKind = "Accept"
    a.zoneId, a.x, a.y = q.giver_zone_id or q.zone_id, q.giver_x, q.giver_y
    a.targetName = q.giver_entity_name or q.giver_npc_name or q.name
    a.targetNpcName, a.targetKind = q.giver_npc_name, q.giver_kind
  elseif k == 9 then
    a.stepKind = "TurnIn"
    a.zoneId, a.x, a.y = q.turnin_zone_id or q.zone_id, q.turnin_x, q.turnin_y
    a.targetName, a.targetNpcName = q.turnin_npc_name or q.name, q.turnin_npc_name
  else
    local o = q.objectives[k]
    a.stepKind, a.objectiveIndex = kindFor(o), k
    a.zoneId, a.x, a.y = o.zone_id or q.zone_id, o.x, o.y
    a.itemId = o.use_item_id or o.target_item_id
    a.targetName, a.targetNpcName = o.notes or q.name, o.target_npc_name
  end
  a.group = q.is_group or nil
  return a
end

-- Match the discovery radius in the journey model, without granting a
-- flight path. The client still has to report the learned node.
function Itinerary.Flight(ctx, tuning, nodes)
  local p, best, distance = ctx.player
  for _, record in ipairs(nodes or {}) do
    local id, n = record.id, record.node
    if not n.faction or n.faction == "" or n.faction == "Both" or n.faction == p.faction then
      for _, req in ipairs(n.requires or {}) do
        local key = tonumber(req) or req
        if not ctx.flightPaths[key] then
          local d = FG.Distance.Yards(p.zoneId, p.x, p.y, n.x, n.y,
            ctx.ctx.zoneDims, tuning)
          if d and d <= (tuning.fpDiscoveryDetourMaxYards or 0)
              and (not best or d < distance or (d == distance and tostring(id) < tostring(best.nodeId))) then
            best = {nodeId=id, flightPathId=key, name=n.name or tostring(id), npcName=n.npc_name,
              zoneId=n.zone_id, x=n.x, y=n.y, yards=math.floor(d + 0.5)}
            distance = d
          end
          break
        end
      end
    end
  end
  return best
end

-- On an existing character or after a rebuild, rejoin only where held
-- work in this zone corroborates the current level. No whole-route scan.
local function rejoin(plan, p, ctx, lifecycle, complete)
  local start = plan.levels and plan.levels[p.level]
  if not start then return end
  local first
  local function match(i)
    local row = plan.rows[i]
    local id, k = row[1], row[2]
    local q, entry = ctx.quests[id], ctx.logMap[id]
    if row[3] ~= p.level or not q or not entry or not ctx.localEligibleSet[id]
        or ctx.completedSet[id] or (ctx.snapshot.skippedStops or {})[id] or k == 0 then return end
    local o, phase = q.objectives[k], lifecycle(q, entry)
    local zone
    if k == 9 and phase == "ready" then
      zone = q.turnin_zone_id or q.zone_id
    elseif o and phase == "mid" and not complete(entry, o, k)
        and (not o.source_quest_id or ctx.completedSet[o.source_quest_id]) then
      zone = o.zone_id or q.zone_id
    end
    if zone == p.zoneId and (not first or i < first) then first = i end
  end
  if plan.work then
    -- Inspect only the objective and turn-in rows for held quests. A
    -- character can be well past the first window on joining at level 48.
    for id in pairs(ctx.logMap) do
      local indices = plan.work[id]
      if indices then
        for _, i in ipairs(indices) do match(i) end
      end
    end
  else
    -- Older local builds have only a level index.
    for i=start, math.min(start+WINDOW-1, #plan.rows) do match(i) end
  end
  return first
end

function Itinerary.Select(ctx, tuning, lifecycle, complete, kindFor)
  local plan, s = FG.RoutePlan, ctx.snapshot
  local p, saved = s.player, s.itinerary
  if not plan or type(saved) ~= "table" or plan.schema ~= 1 or s.partner or ctx.partner
      or next(ctx.pinnedSet) or next(s.runIntent or {}) or next(s.dungeonModes or {}) or s.questLogStatus ~= "trusted"
      or s.completedStatus ~= "trusted"
      or p.faction ~= plan.faction or p.race ~= plan.race or p.class ~= plan.class
      or p.level >= plan.target or not p.zoneId or not p.x or not p.y
      or ctx.dataVersion ~= plan.data or not FG.Data.terrain
      or FG.Data.terrain.version ~= plan.terrain then return end
  local rows, first = plan.rows, 1
  if saved.key == plan.key then
    first = saved.index
    if type(first) ~= "number" or first % 1 ~= 0 or first < 1 or first > #rows then return end
    if rows[first][3] < p.level-1 then first = rejoin(plan, p, ctx, lifecycle, complete) end
  elseif p.level ~= 1 or p.zoneId ~= plan.startZone then
    first = rejoin(plan, p, ctx, lifecycle, complete)
  end
  if not first then return end

  -- After a detour, price locally executable work before sending the player
  -- back. Never flip a valid lead just because they started walking to it.
  local prev = s.committedHorizon
  local replaced = saved.key == plan.key and type(saved.replaced) == "table" and saved.replaced or nil
  local held = prev and prev.itinerary and prev.itinerary.key == plan.key
    and prev.itinerary.index == first and prev.camp
  if held and held.replaces and p.level == held.level and p.xp and p.xp >= held.goal
      and not ctx.logMap[held.replaces] then
    -- Publish this change with the next horizon. Do not write a quest-log
    -- fact or global skip, and always honor a pickup the player made.
    local copy = {}
    for id, value in pairs(replaced or {}) do copy[id] = value end
    copy[held.replaces] = true
    replaced = copy
  end
  local last = prev and prev.itinerary and prev.currentStep
  local displaced = last and prev.itinerary.selected == first
    and (last.zoneId ~= p.zoneId or (FG.Distance.Yards(p.zoneId, last.x, last.y,
      p.x, p.y, ctx.ctx.zoneDims, tuning) or 0) > 450)

  local ready, limit = nil, math.min(#rows, first + WINDOW - 1)
  local stalled, best, bestCost, priced = false, nil, nil, 0
  local localRepair = false
  local function consider(a, index)
    if not a.zoneId or not a.x or not a.y or not a.targetName then return end
    if localRepair and a.zoneId ~= p.zoneId then return end
    local route = FG.TravelRouter.SolveRoute(p, a, s, FG.Data, tuning)
    priced = priced + 1
    if not route or not route.reachable then return end
    local cost = route.totalSeconds
    -- A missing pickup, log pressure or a detour can leave several independent
    -- jobs ready. Price real approaches, with a small bias to preserve order.
    local score = cost + 10 * (index - first)
    if not bestCost or score < bestCost then
      a.travelMethod, a.estimatedSeconds = route.method, cost
      a.penaltySeconds, a.assignee = route.penaltySeconds or 0, p.name or "PlayerOne"
      a.autoAcceptAllowed = false
      a.why = a.stepKind == "Bind" and "Set your hearth here for a later return. Skip to keep your current home."
        or (stalled and "Nearby eligible work while the planned stop is unavailable."
        or "Complete this stop on the planned trip before leaving the area.")
      best, bestCost = {step=a, key=plan.key, index=first, selected=index}, score
    end
    return true
  end

  for i=first,limit do
    local row = rows[i]
    local id, k, level = row[1], row[2], row[3]
    if level > p.level + 1 then break end
    local done, action
    if id == 0 then
      local inn = FG.Data.inns[k]
      -- No catch-up binds. A skipped or obsolete inn isn't an instruction
      -- to assume a new home. The next leg still uses the observed hearth.
      done = not inn or not s.hearthWasRead or saved.skip == i or level < p.level-1
        or sameInn(s.hearthstoneLocation, k, inn)
      if not done and not stalled and not localRepair then
        action = {questId=0, objectiveIndex=0, stepKind="Bind", targetName=k,
          zoneId=inn.zone_id, x=inn.x, y=inn.y}
      end
    else
      local q, entry = ctx.quests[id], ctx.logMap[id]
      if not q or q.excluded_by_hint or q.dungeon_id then return end
      local phase = lifecycle(q, entry)
      local o = k ~= 0 and k ~= 9 and q.objectives[k]
      done = ctx.completedSet[id] or (s.skippedStops or {})[id]
        or (replaced and replaced[id] and not entry)
        or (k == 0 and entry ~= nil)
        or (o and (phase == "ready" or complete(entry, o, k)))
      if not done and level < p.level-1 then return end
      if not done and ctx.localEligibleSet[id] then
        local allowed
        if k == 0 and not entry and #s.questLog < tuning.questLogMaxSlots
            and (q.quest_level or q.level or 1) <= p.level + FG.Eligibility.CombatWindowFor(p.level, false, tuning) then
          ready = ready or FG.Eligibility.PickupReadiness(s, FG.Data, tuning)
          local verdict = ready and ready(id)
          allowed = verdict == "ready"
          -- Unknown requirements remain a manual check at an NPC, just
          -- like the ordinary planner. Items never imply possession.
          if verdict == "unconfirmed" and q.giver_kind == "npc" then
            for _, pending in ipairs(ctx.frontier.unresolved or {}) do
              if pending.questId == id then allowed = true break end
            end
          end
        elseif k == 9 then
          allowed = phase == "ready"
        elseif o and phase == "mid" then
          allowed = not o.source_quest_id or ctx.completedSet[o.source_quest_id]
        end
        if allowed then action = target(id, k, q, kindFor) end
      end
    end
    if done then
      if not stalled then
        if displaced and i == prev.itinerary.selected then localRepair = true end
        first = i + 1
      end
    else
      if action and consider(action, i) and not stalled and not localRepair then break end
      stalled = true
      if priced >= 4 then break end
    end
  end
  if best then
    best.replaced = replaced
    local offer = plan.exchanges and plan.exchanges[first]
    if offer and s.campSeconds and best.selected == first and not localRepair
        and not (replaced and replaced[offer.quest])
        and (not last or prev.itinerary.selected ~= first) then
      best.camp = FG.Camps.Exchange(ctx, tuning, offer, held, complete)
    end
  end
  return best
end
return Itinerary
