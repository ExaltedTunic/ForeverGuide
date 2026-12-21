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
