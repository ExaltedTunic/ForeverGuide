-- Local-only comparison of a reference order through 41 or 60 with two or
-- more strict runs. Read anonymous action data. Never execute a guide.
local M = dofile("tools/journey_model.lua")
local metrics = dofile("tools/journey_metrics.lua")
local json = dofile("tools/dkjson.lua")
local function read(path)
  local f = assert(io.open(path))
  local data = assert(json.decode(f:read("*a")))
  f:close()
  return data
end
local target = 41
if arg[1] == "--target" then
  table.remove(arg, 1)
  target = tonumber(table.remove(arg, 1))
  assert(target == 41 or target == 60, "comparison target must be 41 or 60")
end
assert(#arg >= 3, "usage: compare_trips.lua [--target 41|60] reference.json control.json candidate.json [more runs]")
local fg, work = M.load(), M.load()
local reports, options = {read(arg[1])}
assert(reports[1].actions and #reports[1].actions > 0, "missing reference actions")
local function apply(state,a)
  state.player.zoneId, state.player.x, state.player.y = a.zoneId, a.x, a.y
  a.stepKind = a.kind
  assert(M.applyQuestAction(state,a), "invalid quest progress on " .. tostring(a.questId))
end
for i = 2, #arg do
  local report = read(arg[i])
  assert(report.schema == 1 and report.profile == "strict" and not report.stall
    and (target == 41 or (not report.camps and not report.coverage))
    and report.targetSeconds and report.level >= target and #report.recoveries == 0
    and report.dataVersion == fg.Data.manifest.data_version, "use matching successful strict runs")
  options = options or report.observations
  assert(metrics.sameInputs(report.observations,options), "different character inputs")
  local state = M.newState(work,options)
  for _,a in ipairs(report.actions) do
    apply(state,a)
    if state.player.level >= target then break end
  end
  assert(state.player.level == target, "expected an uninterrupted quest run through "..target)
  reports[i] = {actions=state.actions}
end
local common = metrics.commonWork(reports)
local count = 0
for _ in pairs(common) do count=count+1 end
assert(count>0,"no complete quests in common")
local character = M.character(options)
local snap = {player={level=40,class=character.class,faction=character.faction},
              flightPaths={}, hearthAvailable=false,hearthCooldownSeconds=0}
for _,node in pairs(fg.Data.travel.nodes) do M.learnFlight(snap.flightPaths,node,character.faction) end
local result = {target=target, pricingLevel=40, quests=count, data=fg.Data.manifest.data_version,
                terrain=fg.Data.terrain and fg.Data.terrain.version, orders={}}
for i,report in ipairs(reports) do
  local state = M.newState(work,options)
  local from = state.home
  local row = {within=0,cross=0,changes=0,actions=0,byZone={}}
  local zones = {}
  local previous = 0
  row.filteredChanges, row.filteredCross = 0, 0
  for index,a in ipairs(report.actions) do
    if common[a.questId] then
      local time, _, fx, risk = fg.TravelRouter.PriceLeg(from,a,snap,fg.Data,fg.Tuning)
      assert(time and not fx,"unpriced leg or unmodeled shortcut")
      local slot = from.zoneId == a.zoneId and "within" or "cross"
      -- A crossing belongs to its destination once, including the first
      -- leg from home. Keep only aggregates, never the reference steps.
      local zone = zones[a.zoneId]
      if not zone then
        zone = {zoneId=a.zoneId, name=fg.Data.zones.area_names[a.zoneId],
                within=0,cross=0,changes=0,actions=0,work=0}
        zones[a.zoneId] = zone
        row.byZone[#row.byZone+1] = zone
      end
      local elapsed = time - (risk or 0)
      row[slot], zone[slot] = row[slot]+elapsed, zone[slot]+elapsed
      local position = a.sourcePosition or index
      if slot == "cross" and position > previous+1 then
        row.filteredChanges = row.filteredChanges + 1
        row.filteredCross = row.filteredCross + elapsed
      end
      previous = position
      if slot == "cross" then
        row.changes, zone.changes = row.changes+1, zone.changes+1
      end
      row.actions, zone.actions = row.actions+1, zone.actions+1
      local before = state.now
      apply(state,a)
      zone.work = zone.work + (state.now-before)
      from = a
    end
  end
  assert(state.completedCount==count and #state.log==0, "incomplete work")
  row.work = state.now
  row.total = row.work + row.within + row.cross
  table.sort(row.byZone,function(a,b) return a.zoneId < b.zoneId end)
  for _,zone in ipairs(row.byZone) do
    zone.total = zone.within + zone.cross + zone.work
  end
  result.orders[i] = row
end
print(json.encode(result,{indent=true}))
