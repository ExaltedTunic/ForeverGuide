-- Solo, unrested, normal mobs at 1x. See docs/fix-combat-scheduling.md
-- for the Classic approximation, source priority and exclusions.
local C = {}
local floor, min, max = math.floor, math.min, math.max

-- Only contemporaneous objectives can share fights. Keep credits on the
-- private journey log, copied by the regional replayer with that log.
local function share(s, o, progress, fights)
  if fights == 0 then return end
  for _, entry in ipairs(s.log) do
    local q = s.fg.Data.quests[entry.questId]
    for i, other in ipairs(q.objectives) do
      local target = entry.objectives[i]
      if target ~= progress and not target.finished and o.target_npc_id == other.target_npc_id
          and (not o.target_item_id or o.target_item_id ~= other.target_item_id) then
        local need = s.fg.Eligibility.SoloFights(other, target.need-target.have, s.observations.combat)
        if need then target.sharedFights = min(need,(target.sharedFights or 0)+fights) end
      end
    end
  end
end

function C.apply(s,o,progress,measuredTime,observed,award)
  local fights = s.fg.Eligibility.SoloFights(o,progress.need-progress.have,s.observations.combat)
  if not fights then return false end
  local count = max(0,fights-(progress.sharedFights or 0))
  share(s,o,progress,count)
  s.sharedFights = s.sharedFights+fights-count
  local seconds = measuredTime or count*s.fg.Tuning.objectiveSecondsPerKill
  if observed ~= nil then
    -- The caller applies the measured total, including a recorded zero.
    return false, seconds
  end
  local field = o.kind=="kill" and "modeledKillXp" or "modeledDropXp"
  local start = s.now
  for i=1,count do
    -- Spread encounters evenly across the source's level range. Reprice
    -- the very next fight after a ding. No random seed or free extra kills.
    local mob = o.mob_min_level+floor((i-0.5)*(1+o.mob_max_level-o.mob_min_level)/count)
    local xp = s.fg.Eligibility.SoloKillXp(s.player.level,mob)
    s.now = start+seconds*i/count
    award(s,xp)
    s[field] = s[field]+xp
  end
  s.now = start+seconds
  s.modeledFights = s.modeledFights+count
  return true
end

return C
