-- Exercise recorded observations against the public build, including
-- a second run in the same Lua process with all overrides removed.
local M = dofile("tools/journey_model.lua")
local fg = M.load()
local original = fg.Data
local ride = "boat_auberdine>boat_menethil"
local function cost(data)
  for _, edge in ipairs(data.travel.edges) do
    if edge.from_node_id .. ">" .. edge.to_node_id == ride then return edge.cost_seconds end
  end
end
local baseline = assert(cost(original))
local function accept(state, id)
  assert(M.applyQuestAction(state, {questId=id, stepKind="Accept"}))
  return state.held[id]
end
local options = {
  combat="classic", ridingLevel=40, epicRidingLevel=60, inventory={["782"]=3, ["752"]=12},
  dropPct={["11:1"]=50}, alternateSources={["22:1"]=2}, rideSeconds={[ride]=77},
}
local s = M.newState(fg, options)
local point = original.itemSources[723].drop_points[2]
local alternate = fg.Data.quests[22].objectives[1]
assert(alternate.x == point.x and alternate.y == point.y and alternate.zone_id == point.zone_id)
assert(not alternate.target_npc_id and not alternate.drop_pct)
assert(cost(fg.Data) == 77 and cost(original) == baseline)
local rt = M.newRuntime(fg, s)
local function speed(level)
  s.player.level, s.player.xpMax = level, M.xpToNext(level)
  return fg.TravelRouter.EffectiveGroundSpeed({
    player=s.player, knownSpells=fg.ApiCompat.GetKnownSpells()}, fg.Tuning)
end
local foot, normal, fast = speed(39), speed(40), speed(60)
assert(fast > normal and normal > foot)
speed(8)
local full = accept(s,18)
assert(full.readyToTurnIn and not s.inventory[752] and s.now == 0 and s.player.xp == 0)
local partial = accept(s,11)
assert(options.inventory["782"] == 3 and not s.inventory[782] and not partial.readyToTurnIn)
assert(partial.objectives[1].have == 3)
assert(M.applyQuestAction(s,{questId=11,stepKind="Collect",objectiveIndex=1}))
assert(s.modeledFights == 10 and s.now == 10 * fg.Tuning.objectiveSecondsPerKill)
local clean = M.newState(fg,{combat="classic"})
assert(cost(fg.Data) == baseline and fg.Data.quests[11].objectives[1].drop_pct == 40)
assert(accept(clean,11).objectives[1].have == 0)
assert(fg.Data.quests[22].objectives[1].zone_id == original.quests[22].objectives[1].zone_id)
for _, bad in ipairs({
    {campSeconds=60}, {combat="classic",campSeconds=0}, {combat="classic",campSeconds=601},
    {campFallbackOnly=true}, {starterSeconds=false}, {professions=false},
    {ridingLevel=0}, {ridingLevel=40, epicRidingLevel=30}, {inventory={["1"]=0.5}},
    {dropPct={["11:1"]=101}}, {dropPct={["11:1"]=0}}, {alternateSources={["22:1"]=20000}},
    {rideSeconds={missing=20}}, {rideSeconds={[ride]=0}}, {alternateSources={["33:1"]=1},dropPct={["33:1"]=50}},
  }) do assert(not pcall(M.newState,fg,bad), "invalid observation accepted") end
local fresh = M.newState(fg)
M.newRuntime(fg, fresh)
local _, complete = fg.ApiCompat.GetProfessionLevels()
assert(complete and not fg.Tuning.soloObservations)
assert(not options.professions and not options.starterSeconds)
local item = assert(next(fresh.skipped))
local fishing = {questId=6607, stepKind="Accept"}
local offer = {questId=item, stepKind="Accept"}
assert(not M.canApply(fresh, fishing) and not M.applyQuestAction(fresh, offer))
fresh.skipped[item] = nil
assert(not M.canApply(fresh, offer))
local skill = fg.Data.quests[6607].required_skill
local supplied = M.newState(fg, {professions={[tostring(skill.skill_id)]=skill.value},
  starterSeconds={[tostring(item)]=37}})
assert(M.canApply(supplied, fishing) and M.applyQuestAction(supplied, offer))
assert(supplied.acquisitionSeconds == 37 and supplied.now == 37)
assert(not M.applyQuestAction(supplied, offer) and supplied.now == 37)
assert(not M.canApply(M.newState(fg, {}), offer))
print("Journey observation checks passed")
