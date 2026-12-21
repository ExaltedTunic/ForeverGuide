-- The arrow follows only the current walk. Nav callbacks never publish a quest,
-- advance a transport leg or alter the immutable prices used by a running plan.
local _, FG = ...
local Navigation = {}
FG.Navigation = Navigation
local active, unavailable

function Navigation.Clear()
  local old = active
  active = nil
  if old and old.job and old.engine.Cancel then pcall(old.engine.Cancel, old.job) end
end

local function engine()
  if not ForeverGuide_NavEngine and not unavailable then
    local load = C_AddOns and C_AddOns.LoadAddOn or LoadAddOn
    if load then pcall(load, "ForeverGuide_Nav") end
    unavailable = not ForeverGuide_NavEngine
  end
  return ForeverGuide_NavEngine
end

local function distance(a,b)
  local dz = a.z and b.z and a.z-b.z or 0
  return math.sqrt((a.x-b.x)^2 + (a.y-b.y)^2 + dz^2)
end

local function player(pos)
  local p = FG.Terrain.World(pos.zoneId, pos.x, pos.y)
  local safe = FG.ApiCompat and FG.ApiCompat.SafeSecretValue
  if p and UnitPosition and safe then
    local ok, x, y, z, map = pcall(UnitPosition, "player")
    if ok then
      x, y, z, map = safe(x), safe(y), safe(z), safe(map)
      if map and map ~= p.map then return end
      if type(x) == "number" and type(y) == "number" then
        if distance(p, {x=x,y=y}) > 25 then return end
        p.x, p.y, p.z = x, y, type(z) == "number" and z or nil
      end
    end
  end
  return p
end

local function request(path, p, dest, faction, now)
  Navigation.Clear()
  local state = {engine=path, from=p, dest=dest, side=faction, started=now}
  active = state
  local function done(points, _, result)
    if active ~= state then return end
    state.done, state.job = true, nil
    if not points or #points < 2 or distance(points[1], p) > 12
        or distance(points[#points], dest) > 12 then return end
    local remaining = { [#points]=0 }
    for i=#points-1,1,-1 do
      remaining[i] = remaining[i+1] + distance(points[i],points[i+1])
    end
    -- Polestar reports yards on its search path before simplifying bends
    -- for the arrow. Keep the full estimate and follow the displayed line.
    state.scale = result and result.yards and remaining[1] > 0 and result.yards / remaining[1] or 1
    state.points, state.remaining, state.index = points, remaining, 2
  end
  local ok, job = pcall(path.Find, p.map, p, dest, done, {profile=faction, style="fastest"})
  if not ok then state.done = true
  elseif not state.done then state.job = job end
end

-- Distance to a segment in world space. Only match the current stretch of
-- trail so walking under a bridge cannot select the return trip overhead.
local function deviation(p,a,b)
  local dx,dy = b.x-a.x,b.y-a.y
  local dz = p.z and a.z and b.z and b.z-a.z or 0
  local x,y,z = p.x-a.x,p.y-a.y,p.z and a.z and p.z-a.z or 0
  local t = (x*dx+y*dy+z*dz) / math.max(0.0001,dx*dx+dy*dy+dz*dz)
  t = math.max(0,math.min(1,t))
  return math.sqrt((x-t*dx)^2 + (y-t*dy)^2 + (z-t*dz)^2)
end

function Navigation.Aim(pos, target, side, now)
  if not target or not target.walk or not pos or not FG.Data or not FG.Data.terrain
      or (side ~= "Alliance" and side ~= "Horde")
      or (IsInInstance and IsInInstance()) or (UnitOnTaxi and UnitOnTaxi("player")) then
    Navigation.Clear()
    return
  end
  if InCombatLockdown and InCombatLockdown() then return end
  local p = player(pos)
  local dest = FG.Terrain.World(target.zoneId, target.x, target.y)
  if not p or not dest or p.map ~= dest.map or distance(p,dest) <= 8 then
    Navigation.Clear()
    return
  end
  local path = engine()
  if not path or not path.Available(p.map) then Navigation.Clear() return end
  local s = active
  if not s or s.side ~= side or s.dest.map ~= dest.map or distance(dest,s.dest) > 0.1 then
    request(path,p,dest,side,now)
    s = active
  end
  if not s.points then
    if s.done and now-s.started > 5 and distance(s.from,p) > 15 then Navigation.Clear() end
    return
  end
  local i, pts = s.index, s.points
  while i < #pts do
    local gap = distance(pts[i],p)
    if gap >= 4 then
      local ahead = deviation(p,pts[i],pts[i+1])
      if ahead >= 2.5 or gap >= 12 and deviation(p,pts[i-1],pts[i]) <= ahead then break end
    end
    i = i + 1
  end
  s.index = i
  if deviation(p,pts[i-1],pts[i]) > 18 then
    if now-s.started > 1 then Navigation.Clear() end
    return
  end
  local nextPoint = pts[i]
  local yards = (distance(p,nextPoint) + s.remaining[i]) * s.scale
  return math.max(distance(p,dest), yards), nextPoint.x-p.x, nextPoint.y-p.y
end
