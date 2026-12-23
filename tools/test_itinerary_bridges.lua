-- Small synthetic joint prerequisite. Test the builder without live game data.
local function reorder(rows, bothBlocked)
  local result, completed, actions, input = {}, {}, {}, {}
  for i, pair in ipairs(rows) do
    local id, k = pair[1], pair[2]
    input[i] = id.." "..k
    actions[i] = {questId=id, objectiveIndex=k, kind=k==9 and "TurnIn" or "Step"}
  end
  local quests = {
    [1]={xp=70,downstream_ids={3}},
    [2]={xp=bothBlocked and 70 or 600,downstream_ids={3}},
    [3]={xp=500,prereq_groups={{1},{2}}}, [4]={xp=500},
  }
  local eligibility = {
    EffectiveTrivialXpCap=function() return 100 end,
    BuildFrontier=function()
      local blocked = {}
      for id=1,2 do
        if not completed[3-id] then
          table.insert(blocked,{questId=id,reason="low XP joint prerequisite, no bridge credit"})
        end
      end
      return {blocked=blocked}
    end
  }
  local model = {
    load=function() return {Data={quests=quests},Eligibility=eligibility} end,
    newState=function() return {player={level=10},completed=completed} end,
    applyQuestAction=function(_,a)
      if a.kind=="TurnIn" then completed[a.questId]=true end
      return true
    end,
  }
  local i = 0
  local env = {
    arg={"seed","order"},
    dofile=function(name)
      if name=="tools/journey_model.lua" then return model end
      return {decode=function() return {actions=actions} end}
    end,
    io={open=function() return {read=function() return "" end,close=function() end} end,
        lines=function() return function() i=i+1 return input[i] end end},
    print=function(row) result[#result+1]=row end,
  }
  local build = assert(loadfile("tools/itinerary_bridges.lua"))
  setfenv(build,setmetatable(env,{__index=_G}))
  build()
  return table.concat(result,",")
end
assert(reorder({{2,0},{1,0},{4,1},{1,1},{1,9},{2,9},{3,0}})
  =="2 0,4 1,2 9,1 0,1 1,1 9,3 0")
assert(reorder({{2,0},{1,0},{2,9},{1,1},{1,9}})
  =="2 0,2 9,1 0,1 1,1 9")
assert(reorder({{2,0},{2,9},{1,0},{1,1},{1,9}})
  =="2 0,2 9,1 0,1 1,1 9")
assert(reorder({{1,0},{1,9},{2,0},{2,9}},true)=="1 0,1 9,2 0,2 9")
print("Joint prerequisite pickup, objective, reward and cycle checks passed")
