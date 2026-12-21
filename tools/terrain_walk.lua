-- Offline Polestar worker. Paths are resolved and checked by terrain.py.
-- Read one directed walk per line, with positions in UnitPosition yards.
local encoding, files, queries, output = unpack(arg)
debugprofilestop = function() return os.clock() * 1000 end
local failure
function geterrorhandler() return function(msg) failure = tostring(msg) end end
stub, Enum = {}, { CompressionMethod = {} }
assert(loadfile(encoding))()
-- Optional system lua-zlib accelerates the same zlib data. The upstream
-- test decoder remains sufficient for a stock Lua 5.1 installation.
local present, zlib = pcall(require, "zlib")
if present and type(zlib.inflate) == "function" then
  C_EncodingUtil.DecompressString = function(s) return (zlib.inflate()(s)) end
end
local ns = {}
for file in io.lines(files) do
  assert(loadfile(file))("Polestar_Nav", ns)
end
local path = assert(Polestar_NavEngine)
local frames = {}
path.after = function(fn) frames[#frames + 1] = fn end
path.budget = math.huge
path.cacheKB, path.graphKB, path.graphRestKB = 128 * 1024, 65536, 65536
local out = assert(io.open(output, "w"))
for line in io.lines(queries) do
  local id, side, map, x, y, u, v = line:match("^(%S+) (%a+) (%d+) (%S+) (%S+) (%S+) (%S+)$")
  map = assert(tonumber(map))
  local a = { map=map, x=assert(tonumber(x)), y=assert(tonumber(y)) }
  local b = { map=map, x=assert(tonumber(u)), y=assert(tonumber(v)) }
  local done, points, yards, reason
  failure = nil
  path.Find(map, a, b, function(p, cost, job)
    done, points, yards, reason = true, p, job and job.yards, cost
  end, { profile=side, style="fastest" })
  local n = 0
  while #frames > 0 do
    n = n + 1
    assert(n < 100000, "navigation frame limit")
    table.remove(frames, 1)()
  end
  assert(not failure, failure)
  assert(done, "missing path result")
  local function near(p, goal)
    return p and (p.x-goal.x)^2 + (p.y-goal.y)^2 <= 12^2
  end
  if points and yards and near(points[1], a) and near(points[#points], b) then
    out:write(string.format("%s %.3f %.3f\n", id, yards, points.wet or 0))
  else
    out:write(id, " - ", points and "endpoint" or tostring(reason), "\n")
  end
  out:flush()
end
out:close()
