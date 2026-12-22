-- 1-60 Live Progression & Routing Quality Simulator (Fix Pass 57).
-- Exercises the full live compiled dataset across starter zones,
-- mid-game hubs, custom Forever zones (Riverglades), and Duo seats,
-- asserting safety bounds (never > +3 unpinned), micro-hub coherence,
-- town sweep batching, class milestone priority, exit breadcrumb
-- deferral, and Duo symmetry.

-- The default run covers fixed checkpoints. Use --journey for single-action
-- progression through the production snapshot, commit and travel stack.
if arg and (arg[1] == "--journey" or arg[1] == "--audit-journey" or arg[1] == "--compare" or arg[1] == "--terrain-control") then
  return dofile("tools/journey_runner.lua")
end

local FG = {}
local CORE_FILES = {
  "Addon/Data/Tuning.lua",
  "Addon/Core/Distance.lua",
  "Addon/Core/TravelRouter.lua",
  "Addon/Core/Eligibility.lua",
  "Addon/Core/Planner.lua",
  "Addon/Data/Live/Manifest.lua",
  "Addon/Data/Live/Zones.lua",
  "Addon/Core/Terrain.lua",
  "Addon/Data/Live/Terrain.lua",
  "Addon/Data/Live/Prereqs.lua",
  "Addon/Data/Live/BridgeChains.lua",
  "Addon/Data/Live/Dungeons.lua",
  "Addon/Data/Live/TravelGraph.lua",
  "Addon/Data/Live/Inns.lua",
}
for _, f in ipairs(CORE_FILES) do
  assert(loadfile(f))("ForeverGuide", FG)
end
for i = 1, 7 do
  assert(loadfile("Addon/Data/Live/Quests_" .. i .. ".lua"))("ForeverGuide", FG)
end

local Data = FG.Data
local Tuning = FG.Tuning
local Eligibility = FG.Eligibility
local Planner = FG.Planner

local failures = 0
local checks = 0
local function check(name, cond, detail)
  checks = checks + 1
  if not cond then
    failures = failures + 1
    io.write(string.format("FAIL %s: %s\n", name, tostring(detail or "")))
  end
end

local function makeSnap(opts)
  return {
    version = 1,
    stateVersion = opts.stateVersion or 1,
    dataVersion = Data.manifest.data_version,
    tuningVersion = Tuning.version,
    player = {
      name = opts.name or "PlayerOne",
      level = opts.level,
      class = opts.class or "Warlock",
      race = opts.race or "Human",
      faction = opts.faction or "Alliance",
      zoneId = opts.zoneId,
      x = opts.x,
      y = opts.y,
      xp = opts.xp,
      xpMax = opts.xpMax,
      restedXp = opts.restedXp,
    },
    completedQuests = opts.completed or {},
    questLog = opts.log or {},
    flightPaths = opts.flightPaths or {},
    dungeonModes = opts.dungeonModes or {},
    runIntent = opts.runIntent or {},
    knownSpells = opts.knownSpells or {},
    knownSpellsComplete = opts.knownSpellsComplete or false,
    hearthAvailable = opts.hearthAvailable ~= false,
    hearthCooldownSeconds = opts.hearthCooldownSeconds or 0,
    hearthstoneLocation = opts.hearthstoneLocation,
    partner = opts.partner,
  }
end

local function allSteps(h)
  local out = {}
  if h.currentStep then out[1] = h.currentStep end
  for _, s in ipairs(h.nextSteps or {}) do out[#out + 1] = s end
  return out
end

local function hasStep(steps, qid)
  for _, s in ipairs(steps) do
    if s.questId == qid then return true end
  end
  return false
end

local function planAndAudit(label, snap)
  Eligibility.ClearBridgeCache()
  local fr, ferr = Eligibility.BuildFrontier(snap, Data, Tuning)
  check(label .. ":frontier", fr ~= nil, ferr)
  local h, perr = Planner.Plan(snap, fr, Data, Tuning)
  check(label .. ":plan", h ~= nil, perr)
  if not h then return nil, {} end
  local steps = allSteps(h)
  local effLvl = snap.player.level
  if snap.partner and snap.partner.level then
    effLvl = math.min(effLvl, snap.partner.level)
  end
  local cap = Eligibility.CombatWindowFor(effLvl, snap.partner ~= nil, Tuning)
  check(label .. ":cap_le_3", cap <= 3, "cap=" .. tostring(cap))
  local logSet = {}
  for _, e in ipairs(snap.questLog or {}) do logSet[e.questId] = true end
  for i, s in ipairs(steps) do
    local q = Data.quests[s.questId]
    check(label .. ":valid_quest_" .. i, q ~= nil, s.questId)
    if q and not logSet[s.questId] then
      local ql = q.quest_level or q.level or 1
      check(label .. ":safety_cap_" .. s.questId,
        ql <= effLvl + cap,
        string.format("q=%d (%s) lvl=%d > eff=%d+%d",
          s.questId, tostring(q.name), ql, effLvl, cap))
    end
  end
  io.write(string.format("[%s] (%d steps)\n", label, #steps))
  for i, s in ipairs(steps) do
    local q = Data.quests[s.questId] or {}
    io.write(string.format("  %d. [%d] %s (%s, q=%d, c=%s, %s, %.0fs)\n",
      i, q.quest_level or q.level or 0, q.name or "?", s.stepKind,
      s.questId, tostring(s.cluster), tostring(s.travelMethod),
      s.estimatedSeconds or 0))
  end
  return h, steps
end

-- 1. PlayerOne's Northshire Warlock progression (Lv 1 -> Lv 2 -> Lv 3)
do
  local _, s1 = planAndAudit("Northshire Lv1 Warlock (fresh)", makeSnap({
    level = 1, class = "Warlock", race = "Human", faction = "Alliance",
    zoneId = 12, x = 48.2, y = 42.9, xp = 0, xpMax = 400,
    hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
  }))
  check("northshire_lv1_no_stolen_tome", not hasStep(s1, 1598))
  check("northshire_lv1_no_rest_relax", not hasStep(s1, 2158))
  check("northshire_lv1_no_dwarven_outfitters", not hasStep(s1, 179))
  check("northshire_lv1_starts_abbey", #s1 >= 1 and s1[1].zoneId == 12)

  local _, s1b = planAndAudit("Northshire Lv1 Warlock (post Threat Within)", makeSnap({
    level = 1, class = "Warlock", race = "Human", faction = "Alliance",
    zoneId = 12, x = 48.9, y = 41.6, xp = 40, xpMax = 400,
    completed = { [783] = true },
    hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
  }))
  check("northshire_lv1b_kobolds_and_wolves",
    hasStep(s1b, 7) and hasStep(s1b, 33))
  check("northshire_lv1b_no_stolen_tome", not hasStep(s1b, 1598))

  local _, s2 = planAndAudit("Northshire Lv2 Warlock (Vineyards clump)", makeSnap({
    level = 2, class = "Warlock", race = "Human", faction = "Alliance",
    zoneId = 12, x = 48.9, y = 41.6, xp = 100, xpMax = 900,
    completed = { [783] = true, [7] = true, [5261] = true, [33] = true, [15] = true },
    hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
  }))
  check("northshire_lv2_vineyards_clumped",
    hasStep(s2, 18) and hasStep(s2, 1598))

  local _, s3 = planAndAudit("Northshire Lv3 Warlock (Exit to Goldshire)", makeSnap({
    level = 3, class = "Warlock", race = "Human", faction = "Alliance",
    zoneId = 12, x = 48.9, y = 41.6, xp = 200, xpMax = 1400,
    completed = {
      [783] = true, [7] = true, [5261] = true, [33] = true, [15] = true,
      [3105] = true, [1598] = true, [18] = true, [6] = true,
      [3903] = true, [3904] = true, [3905] = true, [21] = true,
    },
    hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
  }))
  check("northshire_lv3_exit_breadcrumbs",
    hasStep(s3, 54) or hasStep(s3, 2158))
end

-- 2. Orc Shaman Valley of Trials (Lv 1 -> Lv 3)
do
  local _, sv1 = planAndAudit("Valley of Trials Lv1 Orc Shaman", makeSnap({
    level = 1, class = "Shaman", race = "Orc", faction = "Horde",
    zoneId = 14, x = 43.3, y = 68.5, xp = 0, xpMax = 400,
    hearthstoneLocation = { zoneId = 14, x = 42.9, y = 69.1 },
  }))
  check("vot_lv1_stays_durotar", #sv1 >= 1 and sv1[1].zoneId == 14)
  check("vot_lv1_no_peons_burden_early", not hasStep(sv1, 2161))
end

-- 3. Night Elf Hunter Shadowglen (Lv 1) & Dolanaar (Lv 10)
do
  local snap = makeSnap({
    level = 1, class = "Hunter", race = "NightElf", faction = "Alliance",
    zoneId = 141, x = 58.7, y = 44.2, xp = 0, xpMax = 400,
    hearthstoneLocation = { zoneId = 141, x = 58.7, y = 44.2 },
  })
  local _, sne1 = planAndAudit("Shadowglen Lv1 Night Elf Hunter", snap)
  check("shadowglen_lv1_stays_teldrassil", #sne1 >= 1 and sne1[1].zoneId == 141)
  snap.player.level = 10
  local frontier = assert(Eligibility.BuildFrontier(snap, Data, Tuning))
  local canTame = false
  for _, questId in ipairs(frontier.eligible) do
    if questId == 6063 then canTame = true break end
  end
  check("night_elf_hunter_reaches_6063_frontier", canTame)
end

-- 4. Mid/Late Game Hubs (Westfall Lv 12, Redridge Lv 20, Riverglades Lv 38, Tanaris Lv 45, WPL Lv 55)
do
  local hubs = {
    { label = "Westfall Lv12 Human Warlock", level = 12, zoneId = 40, x = 56.3, y = 47.6 },
    { label = "Redridge Lv20 Human Warlock", level = 20, zoneId = 44, x = 29.5, y = 45.8 },
    { label = "Riverglades Lv38 Human Warlock", level = 38, zoneId = 16591, x = 50.0, y = 50.0 },
    { label = "Tanaris Lv45 Human Warlock", level = 45, zoneId = 440, x = 52.5, y = 27.9 },
    { label = "WPL Lv55 Human Warlock", level = 55, zoneId = 28, x = 42.9, y = 84.5 },
  }
  for _, hub in ipairs(hubs) do
    local _, steps = planAndAudit(hub.label, makeSnap({
      level = hub.level, class = "Warlock", race = "Human", faction = "Alliance",
      zoneId = hub.zoneId, x = hub.x, y = hub.y,
      hearthstoneLocation = { zoneId = hub.zoneId, x = hub.x, y = hub.y },
    }))
    check(hub.label .. ":non_empty", #steps >= 1, "empty horizon")
  end
end

-- 5. Duo symmetry check (Lv 3 Human Warlock + Human Warrior in Northshire)
do
  local lockDone = { [783] = true, [7] = true, [5261] = true, [33] = true, [15] = true }
  local snapA = makeSnap({
    name = "PlayerOne", level = 3, class = "Warlock", race = "Human", faction = "Alliance",
    zoneId = 12, x = 48.9, y = 41.6, completed = lockDone,
    hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
    partner = {
      name = "PlayerTwo", level = 3, class = "Warrior", race = "Human", faction = "Alliance",
      zoneId = 12, x = 48.9, y = 41.6, completedQuests = lockDone, questLog = {},
      flightPaths = {}, dungeonModes = {}, runIntent = {},
      hearthAvailable = true, hearthCooldownSeconds = 0,
      hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
    },
  })
  local snapB = makeSnap({
    name = "PlayerTwo", level = 3, class = "Warrior", race = "Human", faction = "Alliance",
    zoneId = 12, x = 48.9, y = 41.6, completed = lockDone,
    hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
    partner = {
      name = "PlayerOne", level = 3, class = "Warlock", race = "Human", faction = "Alliance",
      zoneId = 12, x = 48.9, y = 41.6, completedQuests = lockDone, questLog = {},
      flightPaths = {}, dungeonModes = {}, runIntent = {},
      hearthAvailable = true, hearthCooldownSeconds = 0,
      hearthstoneLocation = { zoneId = 12, x = 48.9, y = 41.6 },
    },
  })
  local hA, _ = planAndAudit("Duo Lv3 Seat A (PlayerOne/Warlock)", snapA)
  local hB, _ = planAndAudit("Duo Lv3 Seat B (PlayerTwo/Warrior)", snapB)
  check("duo_lv3_planhash_identical",
    hA ~= nil and hB ~= nil and hA.planHash == hB.planHash,
    string.format("%s vs %s", tostring(hA and hA.planHash), tostring(hB and hB.planHash)))
end

io.write(string.format("\nsim_progression: %d checks, %d failed\n", checks, failures))
if failures > 0 then os.exit(1) end
