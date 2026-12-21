-- Optional solo travel advice. This module never inserts a leg into
-- the planner or changes a target. Quotes use a fresh client release
-- point (or the ghost's actual position), never a nearest-GY guess.
local _, FG = ...
local DeathSkip = {}
FG.DeathSkip = DeathSkip

-- Policy allowances, not measured Forever death or sickness timers.
local DEFAULT_RESERVE, MIN_RESERVE = 75, 60
local MIN_GAIN, HEALER_YARDS = 45, 40
local REPEAT_GUARD = 900

local function finite(v)
  return type(v)=="number" and v==v and math.abs(v)<math.huge
end
local function point(p,z)
  return p and p.zoneId==z and finite(p.x) and finite(p.y)
    and p.x>0 and p.x<100 and p.y>0 and p.y<100
end

-- Limit the comparison to a safe boundary between jobs. An
-- unfinished objective may involve a follower, escort or item that
-- would be lost. The live reader independently excludes timers.
local function boundary(s,h,r)
  if not s or not s.player or not h or not h.currentStep or not r then
    return nil,"Waiting for an active route."
  end
  if s.partner or h.duoPlanned or next(s.pinnedStops or {}) then
    return nil,"Only available on an unpinned solo route."
  end
  local step=h.currentStep
  if step.block and step.block.members and #step.block.members>1 then
    return nil,"Finish the current block first."
  end
  local q=FG.Data.quests[step.questId]
  if not q or q.dungeon_id or q.is_group or step.pickupUnverified or step.dungeonId
      or s.questLogStatus~="trusted" or type(s.questLog)~="table" then
    return nil,"Needs a confirmed outdoor quest and a readable log."
  end
  local ready=false
  for _,e in ipairs(s.questLog) do
    local held=FG.Data.quests[e.questId]
    if not held or held.dungeon_id or held.is_group or e.isFailed or e.readyToTurnIn~=true then
      return nil,"Finish active work first."
    end
    if e.questId==step.questId then ready=true end
  end
  if not ((step.stepKind=="TurnIn" and ready) or (step.stepKind=="Accept" and #s.questLog==0)) then
    return nil,"Only for a ready turn-in or an empty-log pickup."
  end
  local leg=r.legs and r.legs[1]
  if step.travelMethod~="ground" or r.reachable~=true or r.method~="ground"
      or not leg or #r.legs~=1 or leg.kind~="ground" or (r.penaltySeconds or 0)~=0
      or not finite(r.totalSeconds) or r.totalSeconds<0 or leg.fromZoneId~=step.zoneId
      or leg.toZoneId~=step.zoneId or leg.toX~=step.x or leg.toY~=step.y then
    return nil,"Keep the current travel route."
  end
  return step
end

local function findHealer(release, faction, yards)
  local records=FG.Data.utilityNpcs and FG.Data.utilityNpcs.spirit_healers
  local healer
  for _,npc in pairs(records or {}) do
    if npc.faction=="Neutral" or npc.faction==faction then
      for _,spawn in ipairs(npc.spawns) do
        if spawn.zone_id==release.zoneId and yards(release,spawn)<=HEALER_YARDS then
          if healer then return nil end
          healer=spawn
        end
      end
    end
  end
  return healer
end

-- Both alternatives end at exactly the same committed action.
-- Bound ordinary travel by a direct run with no terrain overhead,
-- and by waiting for a stone if it cools soon enough. Charge the
-- healer approach and exit at the normal outdoor route factor.
function DeathSkip.Compare(s,h,r,c,reserve,now,extended)
  local step,why=boundary(s,h,r)
  if not step then return nil,why end
  if not c or (c.phase~="alive" and c.phase~="dead" and c.phase~="ghost")
      or not finite(c.level) or c.level~=s.player.level or c.level<1 or c.level%1~=0
      or c.level>(extended==true and 59 or 9)
      or not finite(reserve) or reserve<MIN_RESERVE then
    return nil,"Requires a matching level and a recovery allowance."
  end
  -- Explicit extended mode only. This is a policy allowance for
  -- sickness on top of the configured recovery cost, not a client
  -- timer. No bonus is assumed for characters who already died.
  if c.level>10 then reserve=reserve+60*math.min(10,c.level-10) end
  local z=step.zoneId
  local dims=FG.Data.zones and FG.Data.zones.zone_dimensions
  local span=dims and dims[z]
  if not span or not finite(span.x_span) or span.x_span<=0
      or not finite(span.y_span) or span.y_span<=0 or s.player.zoneId~=z
      or not point(c.origin,z) or not point(c.release,z) or not point(step,z) then
    return nil,"Need a release and destination on the same measured map."
  end
  local t=FG.Tuning
  local function yards(a,b)
    return FG.Distance.Yards(z,a.x,a.y,b.x,b.y,dims,t)
  end
  local healer=findHealer(c.release,s.player.faction,yards)
  if not healer then return nil,"No single friendly Spirit Healer at the release point." end
  local speed=FG.TravelRouter.EffectiveGroundSpeed(s,t)
  local run=yards(c.origin,step)/speed
  local walk=run*t.groundFactorOpen
  local normal=run
  -- In ghost form the published route may already start at the
  -- healer. Price reclaiming at the corpse with zero corpse-run time.
  if c.phase~="ghost" then normal=math.min(normal,r.totalSeconds) end
  local cd,home=s.hearthCooldownSeconds,s.hearthstoneLocation
  if not s.hearthWasRead or not home or not finite(cd) or cd<0 then
    return nil,"Hearth location or cooldown unknown."
  end
  -- A manual check can be long after the last replan. Give
  -- the stone every second since that snapshot.
  if now then
    if not finite(s.timeSeconds) or not finite(now) or now<s.timeSeconds then
      return nil,"Hearth cooldown clock unknown."
    end
    cd=math.max(0,cd-(now-s.timeSeconds))
  end
  if cd+t.hearthCastSeconds<normal then
    local tail
    if home.zoneId==z and point(home,z) then
      tail=yards(home,step)/speed
    elseif home.zoneId and home.zoneId~=z and point(home,home.zoneId) then
      local view={player=s.player,flightPaths=s.flightPaths,knownSpells=s.knownSpells,hearthAvailable=false}
      tail=FG.TravelRouter.PriceLeg(home,step,view,FG.Data,t)
    end
    if not finite(tail) then return nil,"Can't price a possible hearth." end
    normal=math.min(normal,cd+t.hearthCastSeconds+tail)
  end
  local via=reserve+(yards(c.release,healer)+yards(healer,step))*t.groundFactorOpen/speed
  if not finite(normal) or not finite(via) or normal-via<MIN_GAIN then
    return nil,"Walking or a hearth is competitive after recovery costs."
  end
  return {phase=c.phase,x=healer.x,y=healer.y,walk=walk,ordinary=normal,
    reserve=reserve,via=via,saving=math.floor(normal-via),questId=step.questId}
end

-- Session only. A single optional chat tip leaves both the card and
-- the corpse arrow usable. It never automates a death or a release.
local enabled,reserve,lastTip,lastDeath,extended=false,DEFAULT_RESERVE
local function clock()
  local ok,now=pcall(function()
    local t=FG.ApiCompat.GetTimeSeconds()
    if finite(t) and t>0 then return t end
  end)
  if ok then return now end
end
local function check(init,say,manual,diagnose)
  local snap,plan,route=init.lastSnapshot,init.committedHorizon,init.activeRoute
  if (init.partySession and init.partySession.status~="solo")
      or (snap and snap.partner) or (plan and plan.duoPlanned) then
    if manual then say("Only available on a solo route.") end
    return
  end
  local level=snap and snap.player and snap.player.level
  if not manual and (not finite(level) or level<1 or level>(extended and 59 or 9)) then return end
  local step,why=boundary(snap,plan,route)
  if not step and not diagnose then
    if manual then say(why) end
    return
  end
  local key=step and (step.questId.."/"..step.stepKind)
  if not manual and key==lastTip then return end
  local ctx,reason=FG.ApiCompat.GetDeathSkipContext(extended)
  if not ctx then if manual then say(reason) end;return end
  if diagnose then
    local status=ctx.phase=="ghost" and "Ghost and corpse locations available."
      or "Release preview available."
    if not step then say(status.." "..why);return end
    local emit=say
    say=function(line) emit(status.." "..line) end
  end
  local now=clock()
  if not now then
    if manual then say("Hearth cooldown clock unknown.") end
    return
  end
  if lastDeath and ctx.phase=="alive" and now-lastDeath<REPEAT_GUARD then
    if manual then say("Waiting after a recent death.") end
    return
  end
  local offer,decline=DeathSkip.Compare(snap,plan,route,ctx,reserve,now,extended)
  if not offer then if manual then say(decline) end;return end
  lastTip=key
  local hint=ctx.phase=="ghost" and "Optional Spirit Healer" or
    "Optional death skip. If you release here, use the Spirit Healer"
  say(string.format("%s at %.1f, %.1f for %s. Estimate %ds saved with %ds for recovery. Check durability, buffs and sickness. Never use with permadeath.",
    hint,offer.x,offer.y,FG.Data.quests[step.questId].name,offer.saving,offer.reserve))
end

function DeathSkip.NoteDeath()
  lastDeath=clock() or math.huge
end

function DeathSkip.OnPublished(init,say)
  if enabled then check(init,say,false) end
end

function DeathSkip.Command(arg,init,say)
  arg=string.lower(arg or "")
  if arg=="off" then
    enabled,lastTip,extended=false,nil,false
    say("Death skip tips off.")
  elseif arg=="check" then
    check(init,say,true,true)
  elseif arg=="on" or arg:match("^on %d+$") or arg=="extended" or arg:match("^extended %d+$") then
    local seconds=tonumber(arg:match("%d+")) or DEFAULT_RESERVE
    if seconds<MIN_RESERVE or seconds>600 then
      say("Choose 60 to 600 seconds for death, release, repairs and recovery.")
      return
    end
    enabled,reserve,lastTip=true,seconds,nil
    extended=arg:match("^extended")~=nil
    local band=extended and "Solo levels 1 to 59. Extra sickness allowance after level 10 is estimated."
      or "Solo levels 1 to 9."
    say("Death skip tips on until reload. "..band.." Never use with permadeath rules. /fg deathskip off to stop.")
    check(init,say,true)
  else
    say("Death skip tips "..(enabled and "on" or "off")..". /fg deathskip on [seconds], extended [seconds], check or off.")
  end
end
return DeathSkip
