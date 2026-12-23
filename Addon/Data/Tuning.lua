-- Tuning constants for the Milestone 1 planner, all in one table.
-- Values marked starting value are provisional per plan Section 6 (O-13,
-- O-16) and are reversible at the Milestone 1 gate review.
-- Values marked UNVERIFIED have no Phase 0 measurement behind them yet.

local _, FG = ...
local Tuning = {
  version = "1.0.0",

  -- Bridge value discount per hop, plan Section 2.6 Step 4 (O-16).
  -- Jimmi's 0.6 schedule, authorized provisional choice.
  bridgeDiscounts = { 0.6, 0.36, 0.216 },
  bridgeMaxHops = 3,

  -- A low XP quest stays in the horizon when its unlock value is at
  -- least this fraction of the best unlock value in its cluster.
  bridgeRetentionFraction = 0.5,

  -- A quest is trivial for XP when its own XP is at or below this cap,
  -- or when the player outlevels it by outlevelGap. Starting values.
  -- The gap mirrors the fixture max useful levels (quest level plus 6),
  -- so a quest goes trivial once the player is 7 above its level.
  trivialXpCap = 100,
  outlevelGap = 7,

  -- Cluster radius in yards, plan Section 2.6 Step 5.
  clusterRadiusYards = 100,

  -- Objective time, plan Section 2.6 Step 3. Seconds per objective unit.
  turninSeconds = 15,
  objectiveSecondsPerKill = 20,
  objectiveSecondsPerCollect = 12,
  objectiveSecondsPerOther = 10,
  objectiveSecondsCap = 600,
  -- Solo remote pickup bids by validated class and level. The Druid
  -- trial reached 40 sooner but was slower to 60. Keep its old bids.
  combatProjectionThrough = { Hunter = 40 },

  -- Travel model v1, plan Section 2.7. Ground factors and speed are
  -- starting estimates, marked UNVERIFIED in the manifest.
  groundSpeedYardsPerSecond = 7,
  groundFactorOpen = 1.3,
  -- groundFactorDense (1.6) was deleted in corrective pass 4,
  -- P4 (DR3-08): it had no reader anywhere in the addon,
  -- tools, or tests, and its presence beside the indoor
  -- factor made the in-instance factor set ambiguous. The
  -- indoor factor below is the single in-instance ground
  -- factor, read by Planner, Eligibility, and TravelRouter.
  groundFactorIndoor = 2.0,

  -- Yards per map coordinate unit. UNVERIFIED placeholder: the plan and
  -- the compiled data give speed in yards per second but no map scale.
  -- Only relative ordering depends on it in Milestone 1.
  mapUnitYards = 10,

  -- Flight, boat, and hearth, plan Section 2.7.
  -- Flight pricing is the shared model wago_geometry_v1: a flight
  -- edge with a recorded cost costs that (the live ingest bakes it
  -- from wago TaxiPath geometry at 32 yards per second), otherwise
  -- flightBaseSeconds flat per leg, the fallback for edges with no
  -- recorded cost. One definition, implemented identically in
  -- Addon/Core/TravelRouter.lua flightCost and in
  -- tools/compile_data.py _flight_seconds. Durations are
  -- geometry-derived and pending Capture calibration.
  -- flightSecondsPer1000Yards is not read by this model: zone-local
  -- percentage coordinates are not comparable across zones, so no
  -- distance term is computed from them.
  flightBaseSeconds = 60,
  flightSecondsPer1000Yards = 30,
  boatDefaultSeconds = 120,
  hearthSaveThresholdSeconds = 120,
  hearthCastSeconds = 10,

  -- Zone border penalty, plan Section 2.7.
  -- Documentation only (fix pass 18, planner G-1): nothing in
  -- Addon/ reads this key. The priced value lives in the
  -- shipped edge costs: each zone_border edge in the travel
  -- graph carries cost_seconds 30, baked in at compile time,
  -- and TravelRouter charges it as a generic edge cost.
  -- Retuning the border price means recompiling the data, not
  -- editing this number.
  zoneBorderPenaltySeconds = 30,

  -- Fixed cost to reach a dungeon entrance when the fixture data has no
  -- entrance coordinates. UNVERIFIED placeholder for Milestone 1.
  dungeonEntrySeconds = 120,

  -- Tactical ordering, plan Section 2.6 Step 6. Starting values.
  clusterStayBonusSeconds = 20,
  backtrackPenaltySeconds = 60,

  -- Regional history retention (corrective pass 9, V3;
  -- DR-R2-09): the most departed regions the observed
  -- regional history retains, least recently departed
  -- evicted first. The value comes from the design's
  -- retention sweep over the standard journey (the V3
  -- section of docs/fix-corrective-pass-9.md): caps 4,
  -- 6, 8 and 12 all reproduced the unbounded (50)
  -- journey exactly, action for action, while caps 1
  -- and 2 priced a different route and cap 3 diverged
  -- outright (829 turn-ins against 814), so 4 is the
  -- smallest cap that preserved the unbounded run's
  -- behaviour on that workload. The sweep is evidence
  -- for that workload, not proof of general
  -- optimality. The shipped data's region count under
  -- rule R (50) is the hard ceiling.
  regionalHistoryMaxRegions = 4,

  -- Cleanup valuation for held quests (corrective pass 9,
  -- family V4; DR2-04). A trivial in-log leaf is blocked
  -- outright by the frontier while it is fresh; once the
  -- player has held it across a full level band (the gap
  -- reaches cleanupRotLevelBand, the same span that makes
  -- a quest trivial by level) the block becomes a
  -- valuation instead: the quest re-enters the frontier
  -- as cleanup-valued work, and the greedy scan may take
  -- it only when reaching its remaining work costs at
  -- most cleanupDetourMaxSeconds of travel, the
  -- opportunistic bound. Past the bound it is not planned,
  -- and the horizon publishes it as a cleanup candidate
  -- carrying the priced detour, so the disposition is the
  -- player's explicit choice in the cleanup drawer, never
  -- an automatic abandonment. The band value equals
  -- outlevelGap deliberately: the rot question only arises
  -- for a quest the level gap alone already condemns.
  cleanupRotLevelBand = 7,
  cleanupDetourMaxSeconds = 300,

  -- (Corrective pass 9, family V4, DR2-02: portfolio
  -- batching constants stood here during the family's
  -- measurement phase. Both DR2-02 mechanisms were
  -- measured and reverted within the family; see the V4
  -- DR2-02 section of docs/fix-corrective-pass-9.md.)

  -- Hysteresis, plan Sections 1.5 and 2.6 Step 7. Starting values.
  -- The strategic (zone or cluster change) soft bar is the soft
  -- triple: at least 20 percent better, at least 60 seconds saved,
  -- and the 30 second target dwell. The tactical bar (same zone or
  -- same cluster) is lower: at least 10 percent better, at least
  -- 30 seconds saved, and the 5 second dwell, which is also the
  -- challenger re-evaluation window (challengerRecheckSeconds):
  -- a challenger meeting a bar must still be better when
  -- re-evaluated that many seconds later. Strategic switches also
  -- require at least strategicMinIntervalSeconds since the last
  -- strategic switch, and at most maxStrategicSwitchesPer10Min
  -- strategic switches in any 10 minutes of normal play, hard
  -- invalidations excluded. Hysteresis.lua reads every one of
  -- these from this table and carries no threshold literals.
  softImprovementPercent = 20,
  softDetourSeconds = 60,
  minDwellSeconds = 30,
  tacticalImprovementPercent = 10,
  tacticalDetourSeconds = 30,
  tacticalDwellSeconds = 5,
  challengerRecheckSeconds = 5,
  strategicMinIntervalSeconds = 300,
  maxStrategicSwitchesPer10Min = 1,
  -- Maximum age of a standing proposal (Init.AcceptProposal):
  -- a proposal older than this cannot be adopted without a
  -- fresh evaluation (corrective pass 3, G6). The value is
  -- the codebase's existing commitment-staleness window, the
  -- same 600 seconds the strategic switch bookkeeping keeps
  -- (maxStrategicSwitchesPer10Min's window; the prune in
  -- Init): switch-relevant state older than that is treated
  -- as history everywhere else in the switch machinery, so
  -- a stored horizon earns no longer trust than that.
  proposalMaxAgeSeconds = 600,

  -- Yoyo fix: the "current step abandoned" hard invalidation
  -- (an in-log step's quest vanishing from the log) fires
  -- only when the absence has been confirmed by this many
  -- independent snapshots. A single degraded quest log read
  -- (the client surface returning an empty or partial log
  -- for one read) must not be able to discard the committed
  -- plan; a real abandon persists across reads and confirms
  -- on the next recompute.
  hardInvalidationConfirmReads = 2,

  -- Horizon shape, plan Section 1.5: current step plus up to 4 next.
  horizonMaxNextSteps = 4,
  whyMaxChars = 140,

  -- Phase 4 duo scoring tuning (plan 2.6 Step 8). catchUpPreference
  -- is a value from 0 to 1, default 0.5: it weights goals that close
  -- a level or prerequisite gap for the lower-level player.
  catchUpPreference = 0.5,
  -- Step 8: an independent nearby goal (Bucket 3) counts at this
  -- fraction of its owner's utility in the joint score.
  duoIndependentUtilityFraction = 0.5,
  -- Step 8: the split-party travel penalty, subtracted in score
  -- units (XP per second) from a cluster whose Bucket 3 goal would
  -- pull one player into a different zone from the partner.
  duoSplitPenaltyScore = 0.05,
  duoMaxSyncDistanceYards = 150,

  -- Party position deltas (fix pass 9 Wave C, F09): Init
  -- .PollPosition feeds movement to PartySync.SendDelta when the
  -- live position is more than positionDeltaMinUnits map units
  -- from the last snapshot position and at least
  -- positionDeltaIntervalSeconds have passed since the last
  -- position send. The values deliberately mirror the wire gate in
  -- PartySync.SendTypedDelta (POSITION_MIN_YARDS 10 at
  -- mapUnitYards 10 yards per unit is 1 map unit;
  -- POSITION_MIN_INTERVAL is 5 seconds), so the poll never tries
  -- to outrun the gate: SendDelta still applies the gate itself to
  -- whatever the poll hands it.
  positionDeltaMinUnits = 1.0,
  positionDeltaIntervalSeconds = 5,

  -- Hunter pet suggestions (fix pass 14). Starting values. The
  -- planner does not read any of these; they tune only the pet
  -- suggestion layer in Core/PetGuide.lua, which is why this
  -- block lands without a Tuning.version bump: a bump would
  -- move every plan hash for no planner reason.
  -- A beast or skill teacher counts as near the route when one
  -- of its spawns is within this many yards of a route point.
  petDetourBudgetYards = 600,
  -- Taming unlocks at this character level; the starter pick is
  -- only offered at or above it.
  petTamingMinLevel = 10,
  -- A different family must beat the current family's score by
  -- at least this much to be offered as the new main pet on
  -- score alone.
  petNewMainMinDelta = 0.03,
  -- Or it qualifies at any non-negative score delta when its
  -- attack speed beats the current pet's by this many seconds.
  petSpeedDeltaSeconds = 0.2,
  -- Score bonus for a family whose signature skill is usable at
  -- the pet's level while the current family's is not.
  petSignatureBonus = 0.02,

  -- Town-stop services card (fix pass 17). Starting values. The
  -- planner does not read any of these; they tune only the
  -- display-only card in Core/TownStop.lua and
  -- UI/TownStopPanel.lua, which is why this block lands without
  -- a Tuning.version bump, on the fix pass 14 precedent.
  -- The card shows when the nearest shipped service point (a
  -- utility NPC spawn or a keyed inn) in the player's zone is
  -- within this many yards and at least one line is true.
  townStopRadiusYards = 150,
  -- An inn counts as "at the inn" inside this tighter radius:
  -- inn points are innkeeper spawns, and a rebind decision is
  -- only one glance away when the player is at the building.
  townStopInnRadiusYards = 50,
  -- The repair line fires when the lowest equipped durability
  -- percentage reads below this.
  townStopRepairThresholdPct = 35,
  -- The ammo line fires when the equipped ammo count reads
  -- below this (one full stack is 200).
  townStopAmmoThreshold = 200,
  -- The pet line fires when GetPetHappiness reads at or below
  -- this: 1 is unhappy, 2 content, 3 happy.
  townStopPetHappinessMax = 1,

  -- Routing, sequencing, and travel overhaul (fix pass 57).
  -- Scaled combat/pickup safety window: never above +3 unpinned.
  -- Solo and duo use +2 through level 4 and +3 from level 5.
  combatWindowLowCutoff = 4,
  combatWindowLowMax = 2,
  combatWindowMax = 3,
  -- Orange-quest combat completion-time multipliers so green/yellow
  -- quests naturally out-rate orange camps until the player dings.
  combatDifficultyMultipliers = { [2] = 1.45, [3] = 2.40 },
  duoCombatDifficultyMultipliers = { [2] = 1.25, [3] = 1.75 },
  -- Town sweep batching, camp overlap synergy, exit breadcrumb
  -- deferral, and macro zone momentum.
  townBatchRadiusYards = 120,
  campOverlapRadiusYards = 175,
  campOverlapTimeDiscount = 0.35,
  exitBreadcrumbDistanceYards = 300,
  zoneStayBonusFraction = 0.15,
  -- Class milestone unlock priority boost (applied only once the
  -- quest is at a safe level <= effectiveLevel + 1).
  classMilestoneMultiplier = 1.60,
  -- Quest log capacity (Classic/Forever 20-quest cap), rested XP,
  -- and grind-to-ding / drought advice thresholds.
  questLogMaxSlots = 20,
  questLogTightSlots = 3,
  restedKillXpBonus = 0.35,
  grindToDingMaxFraction = 0.20,
  grindDroughtXpPerHourFloor = 1800,
  -- Level/class/mount-aware ground travel speeds (yards/sec).
  dynamicGroundSpeed = true,
  mountSpeed60YardsPerSecond = 11.2,
  mountSpeed100YardsPerSecond = 14.0,
  aspectCheetahSpeedYardsPerSecond = 9.1,
  ghostWolfSpeedYardsPerSecond = 9.8,
  travelFormSpeedYardsPerSecond = 9.8,
  -- Hearthstone opportunity-cost lookahead, smart TownStop bind
  -- advisor minimum savings, and FP discovery detour radius.
  hearthOpportunityCostSeconds = 120,
  hearthBindMinSavingsSeconds = 120,
  fpDiscoveryDetourMaxYards = 200,
  -- A farther walk needs a priced return and a useful future flight.
  fpForecastMaxYards = 400,
  fpForecastMinSavingsSeconds = 60,
  -- Local field sweep protection: keep remote turn-ins and one-way
  -- Hearthstone jumps from pulling the player out of an active field
  -- area while unfinished safe in-log objectives remain nearby.
  localFieldSweepRadiusYards = 600,
  hearthLocalFieldMaxSeconds = 120,
  hearthAbandonMinRetreatSeconds = 90,
  -- Class travel shortcut cast time (Mage Teleports/Portals,
  -- Druid Teleport: Moonglade, Shaman Astral Recall).
  classTeleportCastSeconds = 10,
  -- Modeled cooldowns of the class travel shortcuts, used only
  -- for the in-horizon recast rule (Gemini pass B): a shortcut
  -- spent inside one hypothetical horizon may be priced again
  -- only once the horizon's own modeled elapsed time covers
  -- the cooldown. These durations are modeling constants, not
  -- catalog facts: the pinned Forever API catalog declares the
  -- cooldown query (C_Spell.GetSpellCooldown) but carries no
  -- spell data, so no duration is verified against it. Values
  -- sit at the long end of the plausible range, so an error
  -- under-uses a shortcut rather than pricing a cast the
  -- client would refuse; live evidence (a probe read of the
  -- running cooldown's duration after a cast) can correct
  -- them. The snapshot's spellCooldownSeconds (the remaining
  -- cooldown read from the client) gates availability now;
  -- this table governs only hypothetical recasts.
  shortcutCooldownSeconds = { [556] = 1800, default = 3600 },

  -- Turn-in precedence (fix pass 58 stage 2; Rowan Pass-Aware
  -- Sequencing Contract R4, provisional thresholds). A local
  -- block of in-log field work is protected when it holds at
  -- least this many distinct worthwhile quests, or one quest
  -- with at least this many seconds of estimated remaining
  -- work. While a block is protected, a ready turn-in away from
  -- it loses the tight-log lead promotion and is priced as a
  -- round trip out of the block.
  turnInBlockMinQuests = 2,
  -- Retention hold renewal bound (corrective pass 3, G7;
  -- contract R6: a hold must not renew itself indefinitely
  -- across recomputes). A retention hold survives at most
  -- this many successive generations: the first hold is
  -- generation 1 (its witness is the committed plan normal
  -- evaluation produced), each replan that re-holds the
  -- same quest on the strength of the previous hold alone
  -- advances the generation, and a candidate whose next
  -- generation would exceed the bound no longer qualifies
  -- (a fresher witness later in the same horizon can
  -- still be held). A genuinely new witness (the quest
  -- reaches the committed horizon by normal evaluation
  -- again) restarts the count: the bound is on renewal,
  -- not a blacklist.
  retentionMaxGenerations = 2,
  turnInBlockMinSeconds = 60,
  -- Reorder a same-zone batch of ready turn-ins before an already
  -- selected cross-zone excursion only when the exact priced horizon
  -- saves at least this much travel. Rowan contract R3 provisional floor.
  turnInReturnSweepMinQuests = 2,
  turnInReturnSweepMinSavingsSeconds = 10,
  -- Leg stability (yoyo ordering pass, deep review R7). The
  -- active travel leg advances on the router's six-yard entry
  -- ring; a re-solved route of identical structure keeps the
  -- published leg unless the player has genuinely travelled
  -- back beyond this wider exit ring around the crossed leg's
  -- destination. 20 yards is about three times the entry
  -- ring: dock-edge shuffling and arrow retargeting move a
  -- few yards, while any real departure from a leg
  -- destination covers tens of yards or more.
  legExitYards = 20,
  -- A ready turn-in counts as out-of-block only when its
  -- destination is farther than this from the active route
  -- position: a turn-in inside the immediate camp area batches
  -- with the block instead of competing against it. Aligned with
  -- townStopRadiusYards (150 yd) so adjacent field camps 200+ yd
  -- outside town finish local work before turning in.
  turnInBlockRadiusYards = 150,
  -- Ready turn-in staleness (corrective pass 9, V2; DR2-03).
  -- State stamps each ready local log entry with the snapshot
  -- clock at its first ready observation, carried forward
  -- while it stays ready. Past this age a held ready turn-in
  -- stops deferring: its exit-breadcrumb demotion releases and
  -- its scan price earns a credit of turnInStalenessRate
  -- seconds per second of age past the window, capped at
  -- turnInStalenessCapSeconds. The window is the codebase's
  -- existing commitment-staleness window, the same 600
  -- seconds as proposalMaxAgeSeconds: state older than that
  -- is treated as history by the switch machinery, and a
  -- banked turn-in is no different. The cap is the batching
  -- bound: regional work whose price advantage over the
  -- turn-in exceeds it still goes first, so the credit can
  -- never act as an unconditional priority override. The
  -- clock is client uptime, so idle time accrues age; the
  -- cap bounds what that can buy.
  turnInStalenessAgeSeconds = 600,
  turnInStalenessRate = 0.5,
  turnInStalenessCapSeconds = 600,
  -- An outside pickup may precede protected work if the priced detour is small.
  protectedPickupDetourSeconds = 10,

  -- The early-level floor is 1% of live UnitXPMax, capped by trivialXpCap.
  -- These fallback caps apply when the XP requirement is unavailable.
  trivialXpCapLevelFraction = 0.01,
  trivialXpCapLowLevels = {
    [1] = 20, [2] = 35, [3] = 50, [4] = 75, [5] = 75,
    [6] = 75, [7] = 75, [8] = 75, [9] = 75, [10] = 75,
  },

  -- Live 1-60 bridge lookahead schedule (6 hops along the 0.6^k curve),
  -- activated when BridgeChains.lua ships max_hops > bridgeMaxHops.
  liveBridgeMaxHops = 6,
  liveBridgeDiscounts = { 0.6, 0.36, 0.216, 0.1296, 0.07776, 0.046656 },

  -- Zone lethality gating for overland transit (TravelRouter): crossing
  -- a border, walking between hubs, or leaving a transport landing on
  -- foot for a distant destination in a zone above travellerLevel +
  -- margin incurs a risk penalty. Transfers through the landing and
  -- flights passing overhead are unaffected.
  lethalZoneLevelMargin = 6,
  lethalZonePenaltySeconds = 1800,
  lethalZoneExtraSecondsPerLevel = 120,

  -- Full town-hub quest sweeping (live builds with zone_dimensions):
  -- when standing in town in the active hub's zone (outside active field
  -- camps), sweep all safe same-zone non-breadcrumb Accepts within this
  -- yard radius up to quest-log headroom before heading into the field.
  townSweepRadiusYards = 280,

  -- Macro-zone and continent commitment (live builds with
  -- zone_continents): stronger stay preference for finishing the current
  -- zone and exhausting the current continent before crossing oceans.
  liveZoneStayBonusFraction = 0.35,
  sameContinentBonusFraction = 0.20,
  -- Solo visit batching. Give a town with two level-appropriate
  -- offers another chance at the hub bid when the log empties.
  zoneVisitSavings = 300,
  visitBeamWidth = 8,
  visitBeamSavings = 45,
  visitBatchMinOffers = 2,
  visitBatchLevelGap = 2,
  visitBatchBonusFraction = 1.0,
  -- Both modes batch pickups for a destination in the log. Only
  -- "priced" changes hub bids and can reserve a later delivery.
  crossZoneBatches = { Alliance = { Hunter = "priced", Druid = "held" } },
  tripPickupLimit = 4, -- additional offers priced per comparison
  -- Require a minute for a second local field job and five minutes
  -- for a change of region. Smaller gains were lost on later replans.
  outingFieldMinSavingsSeconds = 60,
  outingRegionMinSavingsSeconds = 300,
  -- Reserve one log slot for a cross-continent collection with two independent visits.
  carryMaxSeconds = 14400,
  -- Solo advance pickups. Both limits run from the original stop.
  tripScheduleLevels = 3,
  tripScheduleSeconds = 43200,
  tripReservedSlots = 3, -- cap on simultaneously deferred jobs
  tripFreeSlots = 5, -- room for an unplanned chain beyond tight-log policy
  carryMinLegSeconds = 600,
  carryMinGainSeconds = 300,
  carryPickupSeconds = 90,
  carryLocalFraction = 0.5,
  carryDetourFraction = 0.4,
}

if type(FG) == "table" then
  FG.Tuning = Tuning
end

return Tuning
