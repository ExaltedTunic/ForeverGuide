-- Offline build step. Emit only known character labels, validated
-- numeric identifiers and numbers, never raw user-supplied Lua.
local model = dofile("tools/journey_model.lua")
local json = dofile("tools/dkjson.lua")
local file = assert(io.open(arg[1], "r"))
local raw = file:read("*a")
file:close()
local v, rest, err = json.decode(raw, 1, json.null)
assert(not err and type(v) == "table" and raw:sub(rest):match("^%s*$"), "invalid profile")
local state = model.newState(model.load(), v)
local p = state.player
local count = 0
local lines = { "Tuning.soloObservations = {", ("  class = %q, race = %q,"):format(p.class, p.race) }
for _, field in ipairs({"killXp", "dropXp", "objectiveSeconds", "starterSeconds"}) do
  local ids = {}
  for key in pairs(v[field] or {}) do ids[#ids+1] = key end
  table.sort(ids)
  if #ids > 0 then
    lines[#lines+1] = "  " .. field .. " = {"
    for _, key in ipairs(ids) do
      lines[#lines+1] = ("    [%q] = %.17g,"):format(key, v[field][key])
      count = count + 1
    end
    lines[#lines+1] = "  },"
  end
end
assert(count > 0, "profile contains no measured costs or rewards")
lines[#lines+1] = "}"
print(table.concat(lines, "\n"))
