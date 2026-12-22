-- Immutable directed distances. No pathfinding or client API calls in a plan.
local _, FG = ...
local Terrain = {}
FG.Terrain = Terrain

-- The builder and position adapter both use hundredths of a zone percent.
local function point(x, y)
  return math.floor(x * 100 + 0.5) * 10001 + math.floor(y * 100 + 0.5)
end

-- Client positions are seldom exactly at the NPC. Within the arrow's
-- arrival radius reuse a measured origin for this exact destination.
-- Never snap the destination or extend a path to a different objective.
local function cell(x, y)
  return math.floor(x/16)*65536 + math.floor(y/16)
end

local function origins(rect, sides)
  local index = {}
  if not rect.x_span or not rect.y_span then return end
  for faction, rows in pairs(sides) do
    local buckets = {}
    index[faction] = buckets
    for key in pairs(rows) do
      local x = math.floor(key/10001)*rect.x_span/10000
      local y = (key%10001)*rect.y_span/10000
      local id = cell(x,y)
      local bucket = buckets[id] or {}
      bucket[#bucket+1] = {key=key,x=x,y=y}
      buckets[id] = bucket
    end
  end
  return index
end

local function nearby(rect, faction, x, y, dest)
  local buckets = rect.origins and rect.origins[faction]
  if not buckets then return end
  local rows = rect.walks[faction]
  local px,py = x*rect.x_span/100,y*rect.y_span/100
  local key, best
  for a=-8,8,16 do
    for b=-8,8,16 do
      local bucket = buckets[cell(px+a,py+b)]
      if bucket then
        for _,p in ipairs(bucket) do
          local d = (p.x-px)^2 + (p.y-py)^2
          if d <= 64 and rows[p.key][dest] and
              (not key or d < best or d == best and p.key < key) then
            best, key = d, p.key
          end
        end
      end
    end
  end
  if key then return rows[key][dest], math.sqrt(best) end
end

function Terrain.Attach(data, payload)
  local dims = data.zones and data.zones.zone_dimensions
  if not dims or not payload or payload.schema ~= 1 then return end
  for zone, rows in pairs(payload.walks) do
    if dims[zone] then
      dims[zone].walks = rows
      dims[zone].origins = origins(dims[zone],rows)
    end
  end
  data.terrain = payload
end

function Terrain.World(zone, x, y)
  local terrain = FG.Data and FG.Data.terrain
  local r = terrain and terrain.maps[zone]
  if r and x and y then
    return { map=r[1], x=r[2] + y*r[3], y=r[4] + x*r[5] }
  end
end

-- The mesh search chooses a walk. Only physical yards, including the
-- water portion at ordinary swimming speed, belong on the travel clock.
-- Never use an inaccessible faction's path or invert a one-way drop.
function Terrain.Seconds(rect, faction, x, y, u, v, speed, straight)
  local rows = rect.walks[faction]
  if not rows then return end
  local row = rows[point(x,y)]
  local dest = point(u,v)
  local cost, extra = row and row[dest], 0
  if not row and straight >= 40 then cost, extra = nearby(rect,faction,x,y,dest) end
  if not cost then return end
  local yards = math.max(straight, math.floor(cost / 1000000) * 0.1 + extra)
  local wet = math.min(yards, (cost % 1000000) * 0.1)
  return (yards - wet) / speed + wet / math.min(speed, 7 * 2 / 3)
end

-- A job lists only the uncompleted steps of one quest, in prerequisite
-- order. For each possible first action compare the cheapest interleaving
-- to the same final reward. The caller has already validated the log and
-- the offer. At most three jobs, each with at most three steps.
function Terrain.BestFirst(start, jobs, price, threshold)
  if #jobs < 2 or #jobs > 3 then return end
  local weight, index, total = {}, {}, 0
  for i, job in ipairs(jobs) do
    if #job < 1 or #job > 3 then return end
    weight[i], index[i] = 4^(i-1), 1
    total = total + #job
  end
  local memo, exit = {}
  local function finish(at, code, count, last)
    if count == total then return exit and exit ~= at and price(at,exit) or 0, at end
    local key = code*4 + last
    local hit = memo[key]
    if hit then return hit[1], hit[2] end
    local best, goal = math.huge
    for i,job in ipairs(jobs) do
      local step = job[index[i]]
      if step then
        local cost = price(at, step)
        if cost < best then
          index[i] = index[i]+1
          local tail, dest = finish(step,code+weight[i],count+1,i)
          index[i] = index[i]-1
          if cost+tail < best then best, goal = cost+tail, dest end
        end
      end
    end
    memo[key] = {best,goal}
    return best, goal
  end
  local function begin(i)
    local first = jobs[i][1]
    index[i] = 2
    local tail, goal = finish(first,weight[i],1,i)
    index[i] = 1
    return price(start,first)+tail, goal
  end
  local base, goal = begin(1)
  if base == math.huge then return end
  -- Re-solve with the same endpoint as the best original trip.
  memo, exit = {}, goal
  local choice, gain
  for i=2,#jobs do
    local cost = begin(i)
    local saving = base-cost
    if saving >= threshold and (not gain or saving > gain) then
      choice, gain = jobs[i][1], saving
    end
  end
  return choice, gain
end

-- Wider logs have too many interleavings for the exact search above.
-- Each digit records how many stops of that quest were consumed. Two
-- paths with equal digits and last quest have identical continuations.
function Terrain.BeamTrip(start, jobs, price, width, forced, exit)
  if not width or width < 1 or width > 16 or #jobs < 2 or #jobs > 6 then return end
  local weight, total = {}, 0
  for i,job in ipairs(jobs) do
    if #job == 0 or #job > 4 then return end
    weight[i], total = 5^(i-1), total+#job
  end
  if total > 16 then return end
  local beam = {{at=start, cost=0, code=0}}
  local function better(a,b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.cost ~= b.cost then return a.cost < b.cost end
    if a.first ~= b.first then return a.first < b.first end
    return a.key < b.key
  end
  for depth=1,total do
    local states, nextBeam = {}, {}
    for _,path in ipairs(beam) do
      for i,job in ipairs(jobs) do
        local point = job[math.floor(path.code/weight[i])%5+1]
        if point and (depth > 1 or not forced or i == forced) then
          local cost = path.cost + price(path.at,point)
          if depth == total and exit then cost = cost + price(point,exit) end
          if cost < math.huge then
            local code = path.code+weight[i]
            local key = code*8+i
            local prev, first = states[key], path.first or i
            if not prev or cost < prev.cost or cost == prev.cost and first < prev.first then
              local node = prev or {}
              if not prev then nextBeam[#nextBeam+1], states[key] = node,node end
              node.cost, node.first, node.code, node.key, node.at = cost,first,code,key,point
            end
          end
        end
      end
    end
    if #nextBeam == 0 then return end
    -- Account for the farthest pending stop before pruning. Ranking
    -- by elapsed time alone can prefer repeated zero-yard hand-ins
    -- while stranding an entire field group on the opposite ridge.
    for _,node in ipairs(nextBeam) do
      local left = 0
      if depth < total then
        for i,job in ipairs(jobs) do
          local stop = job[math.floor(node.code/weight[i])%5+1]
          if stop then
            local cost = price(node.at,stop)
            if cost < math.huge then left = math.max(left,cost) end
          end
        end
      end
      node.rank = node.cost+left
    end
    table.sort(nextBeam,better)
    for i=#nextBeam,width+1,-1 do nextBeam[i]=nil end
    beam = nextBeam
  end
  return beam[1]
end

function Terrain.BeamFirst(start, jobs, price, width, threshold)
  local base = Terrain.BeamTrip(start,jobs,price,width,1)
  if not base then return end
  local best = Terrain.BeamTrip(start,jobs,price,width,nil,base.at)
  if best and best.first ~= 1 and base.cost-best.cost >= threshold and best.cost < base.cost then
    return jobs[best.first][1], base.cost-best.cost
  end
end

-- Compare finishing a visit to leaving for a distant pickup now. Jobs
-- include the pickup, every remaining field stop, work and the reward.
-- Projected quests cannot lead and never enter the player's log here.
function Terrain.Visit(start, player, jobs, onward, price, rate, width, levels, minimum)
  if width < 1 or width > 16 or #jobs > 12 or #jobs < 2 or rate <= 0 then return end
  local horizon = math.min(60,player.level+math.min(3,levels))
  local beam = {{at=start, used=0, time=0, reward=0, level=player.level, xp=player.xp,
                 bar=player.xpMax, order=0}}
  local function better(a,b)
    if a.gain ~= b.gain then return a.gain > b.gain end
    if a.time ~= b.time then return a.time < b.time end
    return a.order < b.order
  end
  local base = price(start,onward)
  if base == math.huge then return end
  local best
  for depth=1,math.min(#jobs,8) do
    local nextBeam = {}
    for _,path in ipairs(beam) do
      for i,job in ipairs(jobs) do
        local bit = 2^(i-1)
        local level = path.level
        if level < 60 and math.floor(path.used/bit)%2 == 0 and level >= job.opens
            and level <= job.closes and (path.first or job.live) then
          local reward, seconds = job.value(level)
          if reward and reward > 0 then
            local time = path.time + price(path.at,job.origin) + job.travel + seconds
            local exit = price(job.last,onward)
            if time < math.huge and exit < math.huge then
              local bar, xp = path.bar, path.xp + reward
              -- Only the first bar is observed. Scale later bars using
              -- a quadratic approximation and recheck on every replan.
              while xp >= bar and level < horizon do
                xp, bar = xp-bar, math.ceil(bar*((level+1)/level)^2)
                level = level+1
              end
              local total = path.reward + reward
              local node = {at=job.last, used=path.used+bit, first=path.first or job.live,
                time=time, reward=total, level=level, xp=xp, bar=bar, order=path.order*16+i,
                gain=total/rate-(time+exit-base), depth=depth}
              if depth >= 2 and node.gain >= minimum and (not best or better(node,best)) then
                best = node
              end
              if level < 60 and xp < bar then nextBeam[#nextBeam+1] = node end
            end
          end
        end
      end
    end
    if #nextBeam == 0 then break end
    table.sort(nextBeam,better)
    for i=#nextBeam,width+1,-1 do nextBeam[i]=nil end
    beam = nextBeam
  end
  return best
end

-- Co-located hand-ins generate many equivalent permutations. Use
-- the shared reward as the exit once, leaving the beam for actual
-- work. Both choices pay to reach that exit after the field stops.
function Terrain.SharedReturn(start, jobs, price, width, threshold)
  if #jobs<3 or #jobs>6 or #jobs[1]~=1 then return end
  local home,fields=jobs[1][1],{}
  for _,job in ipairs(jobs) do
    local last=job[#job]
    if not last or last.zoneId~=home.zoneId or last.x~=home.x or last.y~=home.y then return end
    if #job>1 then
      local field={}
      for i=1,#job-1 do field[i]=job[i] end
      fields[#fields+1]=field
    end
  end
  local approach=price(start,home)
  if #fields<2 or approach==math.huge then return end
  local leave=Terrain.BeamTrip(home,fields,price,width,nil,home)
  local stay=Terrain.BeamTrip(start,fields,price,width,nil,home)
  if leave and stay then
    local gain=approach+leave.cost-stay.cost
    if gain>=threshold and gain>0 then return fields[stay.first][1],gain end
  end
end

-- A partial mesh has much better coverage on trips we have taken before.
-- Comparing those walks against unmeasured distant alternatives creates
-- spurious departures. Use a common prior for the frontier and hub bids.
-- Price the short list of complete local trips and published transport
-- choices on the full directed graph.
local priorWorld, priorForecast
function Terrain.Forecast(data)
  if not data or not data.terrain or data.terrainWorld then return data end
  if data == priorWorld then return priorForecast end
  local view = {}
  for k,v in pairs(data) do view[k] = v end
  view.terrainWorld = data
  local zones = {}
  for k,v in pairs(data.zones) do zones[k]=v end
  zones.zone_dimensions = {}
  for z,r in pairs(data.zones.zone_dimensions) do
    zones.zone_dimensions[z] = {x_span=r.x_span, y_span=r.y_span}
  end
  view.zones = zones
  priorWorld, priorForecast = data, view
  return view
end
