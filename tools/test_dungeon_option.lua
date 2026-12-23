-- Exercise the actual slash handler, quest gating and dungeon quest popover.
local M = dofile("tools/journey_model.lua")
local fg = M.load()
local s = M.newState(fg, {combat="classic",character="NightElfHunter"})
local p = s.player
p.level, p.zoneId, p.x, p.y, p.xp, p.xpMax = 57, 28, 43.45, 83, 0, M.xpToNext(57)
-- Only Scholomance work remains. Expect an optional prompt with camps off.
for id,q in pairs(fg.Data.quests) do
  if q.dungeon_id ~= "dng_2057" then s.skipped[id] = true end
end
local rt = M.newRuntime(fg,s)
-- The solo journey adapter normally suppresses saved dungeon preferences.
fg.ApiCompat.GetDungeonModes = function() return ForeverGuideCharDB.dungeonModes end
rt:current(true)
local snap = fg.Init.lastSnapshot
local function option(key, value)
  local view = {}
  for k,v in pairs(snap) do view[k] = v end
  if key then view[key] = value end
  return fg.Camps.DungeonOption(view, fg.Data, fg.Tuning)
end
local offer = assert(option())
assert(rt.init.committedHorizon.grindAdvice.kind == "quest_drought")
assert(rt.init.committedHorizon.dungeonOption.prompt == offer.prompt)
assert(offer.id == "dng_2057" and offer.questId == 5343)
assert(offer.directions:find("Barov Family Fortune") and offer.prompt:find("/fg dungeon 2057"))
assert(not next(snap.dungeonModes) and not next(ForeverGuideCharDB.dungeonModes))
assert(not option("questLogStatus","degraded") and not option("completedStatus","degraded"))
assert(not option("partner",{}) and not option("pinnedStops",{1234}))
assert(not option("runIntent",{dng_2057=true}) and not option("dungeonModes",{dng_2057="Running"}))
local full = {}
for i=1,20 do full[i] = {questId=i} end
assert(not option("questLog",full))
for _, key in ipairs({"skippedStops","completedQuests"}) do
  local alt = option(key, {[5343]=true})
  assert(not alt or alt.questId ~= 5343)
end

local slash = SlashCmdList.FOREVERGUIDE
slash("dungeon")
slash("dungeon 2017")
assert(not next(ForeverGuideCharDB.dungeonModes))
local function noop() end
local function widget()
  return {SetText=function(w,t) w.text=t end, SetScript=noop,
    Show=function(w) w.visible=true end, Hide=function(w) w.visible=false end,
    IsShown=function(w) return w.visible end}
end
fg.Theme = {SetButtonActive=noop}
local panel = assert(loadfile("Addon/UI/DungeonPanel.lua"))("ForeverGuide",fg)
local pop = widget()
pop.title, pop.moreText, pop.body = widget(), widget(), widget()
local f = widget()
f.popover, f.modeMenu, f.pageLabel, f.rows, f.offset = pop, widget(), widget(), {}, 0
for i=1,8 do
  local row = widget()
  row.nameText, row.subText, row.modeBtn, row.missedBtn = widget(), widget(), widget(), widget()
  row.modeBtn.label, row.missedBtn.label = widget(), widget()
  f.rows[i] = row
end
panel.frame = f
slash("dungeon 2057")
assert(ForeverGuideCharDB.dungeonModes[offer.id] == "Pickup" and not next(ForeverGuideCharDB.runIntent))
assert(f.visible and pop.visible and pop._dungeonId == offer.id)
assert(pop.entries[1].questId == 5343 and pop.entries[1].group == "ready")
assert(pop.body.text:find("Western Plaguelands") and pop.body.text:find("43.5, 83.7",1,true))
assert(not rt.init.committedHorizon.camp and not rt.init.committedHorizon.dungeonOption)
fg.Init.SetDungeonMode(offer.id, "Running")
slash("dungeon 2057")
assert(ForeverGuideCharDB.dungeonModes[offer.id] == "Running")
fg.Init.SetDungeonMode(offer.id, "Off")
assert(not next(ForeverGuideCharDB.dungeonModes) and not next(ForeverGuideCharDB.pinnedStops))
print("Dungeon preview, gated pickup, quest directions and mode checks passed")
