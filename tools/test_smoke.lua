-- Run from the project root with Lua 5.1 after tools/build.py.
-- The solo driver must publish executable actions without a forced replan.
local model = dofile("tools/journey_model.lua")
local fg = model.load()
for _, character in ipairs({"NightElfHunter", "OrcHunter"}) do
  local state = model.newState(fg, {character=character, combat="classic"})
  local runtime = model.newRuntime(fg, state)
  for iteration = 1, 150 do
    if state.player.level >= 5 then break end
    local step, route = runtime:current()
    if not model.teachNearbyFlight(state) then
      assert(step, character .. " stalled at action " .. iteration)
      assert(model.canApply(state, step))
      assert(route and route.reachable and model.applyTravel(state, route),
        "unreachable quest " .. tostring(step.questId))
      state.player.zoneId, state.player.x, state.player.y = step.zoneId, step.x, step.y
      assert(model.applyQuestAction(state, step))
    end
  end
  assert(state.player.level >= 5 and state.completedCount > 0, "starter route stalled")
  print(character, "level", state.player.level, "turn-ins", state.completedCount)
end
