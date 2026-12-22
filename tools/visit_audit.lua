-- Opt-in instrumentation for strict journeys. Keep evidence from the
-- departure snapshot before applying travel, rewards or combat progress.
local Audit = {}
local Inputs = dofile("tools/journey_inputs.lua")

local function ordinary(q)
  return q and not (q.dungeon_id or q.is_group or q.class_ids or q.class_id
    or q.exclusive_group_id or q.timed or q.time_limit or q.giver_kind == "item")
end

function Audit.record(state, init, step, route, rows, canApply)
  local p, fg = state.player, state.fg
  local t, data = fg.Tuning, fg.Data
  local dims = data.zones.zone_dimensions
  local rect = dims[p.zoneId]
  local row = {level=p.level, zone=p.zoneId, x=p.x, y=p.y, slots=#state.log,
    unlocks=state.flightUnlocks, camps=state.camps and #state.camps.visits or 0,
    offers={}, near={}, ready={}, held={}, ordinary=ordinary(data.quests[step.questId]),
    walk=route.method=="ground" and (route.penaltySeconds or 0)==0 and step.zoneId==p.zoneId,
    dx=rect and rect.x_span, dy=rect and rect.y_span}
  for _,entry in ipairs(state.log) do
    row.held[#row.held+1]=entry.questId
    if entry.readyToTurnIn then row.ready[#row.ready+1]=entry.questId end
  end
  local snap = init.lastSnapshot
  if snap.questLogStatus=="trusted" then
    -- The frontier may include noncombat offers above Planner's
    -- unpinned pickup cap. Apply the same cap before indexing them.
    local limit = p.level + fg.Eligibility.CombatWindowFor(p.level,false,t)
    local check
    for _,id in ipairs(init.lastFrontier.eligible) do
      local q = data.quests[id]
      if ordinary(q) and q.giver_kind=="npc" and not state.held[id]
          and (q.quest_level or q.level or 1) <= limit
          and (q.giver_zone_id or q.zone_id)==p.zoneId and q.giver_x and q.giver_y
          and canApply(state,{questId=id,stepKind="Accept"}) then
        check = check or fg.Eligibility.PickupReadiness(snap,data,t)
        if check(id)=="ready" then
          row.offers[#row.offers+1]=id
          local yards = fg.Distance.Yards(p.zoneId,p.x,p.y,q.giver_x,q.giver_y,dims,t)
          if yards and yards <= t.townSweepRadiusYards then row.near[#row.near+1]=id end
        end
      end
    end
  end
  rows[#rows+1]=row
end

-- Alternative walks between stops of a fixed-level visit. Never borrow
-- a later flight unlock, spell cooldown or hearth for an alternative.
function Audit.finish(state, rows)
  local fg, t = state.fg, state.fg.Tuning
  assert(#rows==#state.actions)
  local width = 10
  for i,row in ipairs(rows) do
    if row.walk then
      local player = {faction=state.player.faction, class=state.player.class, level=row.level}
      local view = {player=player,flightPaths={},hearthAvailable=false,
        knownSpells=Inputs.riding({player=player,observations=state.observations})}
      local function cost(a,b)
        local seconds,mode,fx,risk = fg.TravelRouter.PriceLeg(a,b,view,fg.Data,t)
        if seconds and mode=="ground" and not fx and (risk or 0)==0 then
          return math.floor(seconds*1000+0.5)
        end
        return -1
      end
      local origin = {zoneId=row.zone,x=row.x,y=row.y}
      row.edges={}
      for j=math.max(1,i-width),math.min(#rows,i+width) do
        local b=state.actions[j]
        if b.zoneId==row.zone and rows[j].level==row.level then
          row.edges[tostring(j)]=cost(origin,b)
        end
      end
    end
  end
  return {rows=rows, width=width, capacity=t.questLogMaxSlots, reserve=t.questLogTightSlots,
    radius=t.townSweepRadiusYards}
end

return Audit
