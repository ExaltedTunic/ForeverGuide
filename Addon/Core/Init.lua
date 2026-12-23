-- Init: live runtime coordinator wiring WoW events, State, Core Planner,
-- TravelRouter, Automation, Capture/Recorder, PartySync, and UI views.

local ADDON_NAME, FG = ...
local Init = {}
FG.Init = Init

Init.lastSnapshot = nil
-- Derived-product marker (corrective pass 5, DR-R4-10):
-- the stateVersion whose frontier, plan, and derived
-- products were successfully built. The body assigns
-- Init.lastSnapshot before the fallible frontier and plan
-- work, so the stored snapshot alone cannot prove its
-- products exist; the no-change early return requires
-- this marker to name the snapshot's version, and the
-- marker is set only on the path that built a candidate.
Init.lastBuiltStateVersion = nil
Init.committedHorizon = nil
Init.campClock = {}
-- Fix pass 34 (cluster B): the most recent recompute's frontier
-- and plan exclusion list, retained read-only so /fg why can
-- explain a quest from the same facts the planner just used.
-- Nil until the first recompute reaches the planner.
Init.lastFrontier = nil
Init.lastPlanExcluded = nil
-- Corrective pass 8 observability (P8-10): bounded recompute
-- diagnostics. The count is a scalar. Three further values are
-- kept distinct (Pass 8 closure, Rowan's correction: the
-- original surface presented the snapshot difference as the
-- recompute's reason, which conflated the observed fact change
-- with the trigger that requested the recomputation):
--   diagLastTrigger: the initiating path, at exactly the
--     granularity the entry path preserves. scheduleRecompute
--     coalesces event bursts into one recompute and carries
--     only the accumulated force flag across the boundary, so
--     the recorded trigger is "partner refresh" for the peer
--     publication path, "forced recompute, initiator unknown"
--     for a forced call, and "scheduled recompute, initiator
--     unknown" otherwise. The specific event or UI action is
--     not recorded anywhere in the entry path, so it is
--     reported as unknown rather than inferred.
--   diagLastRecomputeReason: the OBSERVED FACT CHANGE, the
--     classifier's verdict on the difference between the
--     previous and fresh snapshots. It is what changed, never
--     why the recompute ran.
--   diagLastOutcome: the decision outcome, derived in
--     Init.Recompute from the committed horizon and proposal
--     state the recompute itself produced.
-- None of these values feeds any decision, tie-break, or
-- publication.
Init.diagRecomputeCount = 0
Init.diagLastRecomputeReason = nil
Init.diagLastTrigger = nil
Init.diagLastOutcome = nil
-- Diagnostic build (fp60 diag): the most recent recompute's
-- candidate lead step, retained read-only for /fg diag so a
-- live login defect can be told apart from a commit defect:
-- the committed step above says what the guide is showing,
-- this says what the planner most recently proposed. Storing
-- these two fields is the only write; no decision reads them.
Init.lastCandidateLeadQuestId = nil
Init.lastCandidateLeadStepKind = nil
Init.activeRoute = nil
Init.lastPlayerPos = nil
Init.partySession = nil
Init.recorder = nil
Init.captureStore = nil
Init.lastPickupWarning = nil
Init.pendingProposal = nil
Init.dismissedProposalHash = nil
Init._prevPartnerName = nil
Init.dungeonProposals = nil
Init.petSuggestions = nil
Init.doNotAutomate = {}
Init.lastSwitchAt = -999
Init.lastStrategicAt = -999
Init.switchTimestamps = {}
Init.strategicSwitchTimestamps = {}
Init.challengerHash = nil
Init.challengerFirstSeenAt = nil
-- Fix pass 60: the challenger's identity is its step sequence
-- (see horizonStepKey below), not planHash: the hash carries
-- estimatedSeconds and coordinates, so a looted objective item
-- or a few yards of movement rewrote it under identical steps
-- and reset the challenger clock on every such recompute.
Init.challengerStepKey = nil
Init.challengerRecheckAt = nil
Init.dismissedProposalStepKey = nil
-- Fix pass 61: the dismissal also records the saving the
-- proposal quoted when it was dismissed, so the same steps
-- returning with a materially larger saving can be proposed
-- again (see the re-proposal threshold at the switch
-- evaluation). Nil means a key-only record (written before
-- this pass, or by a build whose describer quoted no saving);
-- those keep the exact pre-pass suppression behavior.
Init.dismissedProposalSecondsSaved = nil
-- Re-proposal threshold (fix pass 61): a dismissed plan whose
-- steps return is proposed again only when the new saving is
-- at least DISMISSED_REPROPOSE_MIN_RATIO times the dismissed
-- saving AND at least DISMISSED_REPROPOSE_MIN_EXTRA_SECONDS
-- larger in absolute terms. The ratio keeps a small dismissal
-- from re-opening on noise; the absolute floor keeps a huge
-- one from re-opening on a merely proportional bump.
local DISMISSED_REPROPOSE_MIN_RATIO = 1.5
local DISMISSED_REPROPOSE_MIN_EXTRA_SECONDS = 120
-- Fix pass 60 hydration gate: after a fresh entering-world
-- (login or reload), no horizon commits until the login inputs
-- have been observed once each (quest log update, a fresh poll
-- position with a valid zone, one successful snapshot build as
-- the hearth/bind read), or the safety valve in
-- hydrationComplete expires. Nil armedAt means no fresh
-- entering-world has armed the gate yet in this session, and
-- since fix pass 61 that state is incomplete, not complete:
-- nothing commits before the first fresh entering-world.
-- Mid-session recomputes run with armedAt set and the done
-- flag latched, so the gate never re-closes behind them.
Init._hydrationArmedAt = nil
Init._hydrationQuestLog = false
Init._hydrationPosition = false
Init._hydrationHearth = false
Init._hydrationDone = false
-- Diagnostic build (fp60 diag): set only where
-- hydrationComplete releases through the timeout valve, so
-- /fg diag can say whether this segment's first commit waited
-- for the real signals or was let through by the clock.
-- Reset when the gate re-arms, with the four fields above.
Init._hydrationValveFired = false
-- Fix pass 8 (routing-core F6): the previous recompute's pinned
-- stop set and instance state, tracked so the next event driven
-- recompute can supply Hysteresis with prevPinnedStops and
-- instanceTransition honestly. Nil until a recompute observes
-- them, which Hysteresis reads as unknown.
Init.prevPinnedStops = nil
Init.prevInstanceState = nil
-- Session-only undo stack for pin/skip toggles (fix pass 59):
-- each entry is the exact pins/skips state from before one
-- ToggleSkip / TogglePin call. Never persisted and never put
-- on the wire; an undo restores the recorded state locally and
-- the normal recompute path carries it to the partner exactly
-- as a manual toggle does.
Init.undoStack = {}
-- Fix pass 18 (capture F7): event names whose registration failed
-- at load, recorded instead of discarded.
Init.failedEventRegistrations = {}
-- Fix pass 18 (capture F3): last hearth cooldown the 1 s tick observed.
Init._prevTickHearthCooldown = nil
-- Gemini pass B round 2: last shortcut readiness digest the
-- 1 s tick observed (the spell counterpart of the hearth
-- tracker above).
Init._prevTickSpellReadiness = nil
-- Gemini pass B round 3: the stateVersion of the snapshot
-- that digest was observed against. A digest is only
-- comparable within one snapshot: an event-driven rebuild
-- (a cast announced by SPELL_UPDATE_COOLDOWN) replaces the
-- snapshot under the tracker, and comparing the next live
-- digest against the old snapshot's digest would read a
-- genuine recovery as no change.
Init._prevTickSpellSnapVersion = nil
-- Fix pass 30 (deep review 4 lens 5 L5-04): the most recent
-- contained runtime failure, as one string, and how many have
-- been contained. Nil until the first failure. This is the
-- visible surface the live path used to lack entirely: a failed
-- recompute or event used to freeze the visible plan with
-- nothing printed and nothing recorded.
Init.lastRuntimeError = nil
Init.runtimeErrorCount = 0

local eventFrame = CreateFrame("Frame", "ForeverGuideEventFrame")
local PARTNER_REFRESH = "partner refresh"
local reevaluateQueued = false
local reevaluateHard = false
-- Fix pass 45 (intake P1.1): whether the pending deferred
-- recompute carries a quest turn-in. The dialog handlers flush
-- exactly that pending state before judging auto-accept; see
-- flushPendingTurnInRecompute below.
local reevaluateFromTurnIn = false
-- Fix pass 50 (V5): set by recomputeInner when the recompute it
-- is running is the one the PartySync stale transition itself
-- scheduled. That commit republishes the kept plan under stale
-- rules; it is not a new horizon change, so commitCandidate does
-- not count it against the stale grace (see NoteHorizonChange).
-- Cleared by Init.Recompute after every run so it can never leak
-- into a later, unrelated commit.
local staleTransitionCommit = false
local initialized = false

local function printMsg(msg)
  if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage("|cffff6100[ForeverGuide]|r " .. tostring(msg))
  end
end

-- Runtime error surface (fix pass 30, L5-04): records a contained
-- failure on Init.lastRuntimeError and prints it once per distinct
-- message, so a deterministic error (a bad data row, one failing
-- API surface) is visible instead of silently freezing the guide.
-- Callers whose failure is an expected transient (a guarded
-- refusal with a reason, like a not-yet-hydrated position) pass
-- silent=true: the failure is still recorded, just not printed.
local lastPrintedRuntimeError = nil
local function noteRuntimeError(source, err, silent)
  local msg = tostring(source) .. " failed: " .. tostring(err)
  Init.lastRuntimeError = msg
  Init.runtimeErrorCount = Init.runtimeErrorCount + 1
  if not silent and msg ~= lastPrintedRuntimeError then
    lastPrintedRuntimeError = msg
    printMsg(msg)
  end
end

-- SavedVariables type repair (fix pass 18, sync F14, Init half):
-- a legacy or corrupt value of the wrong type must not survive
-- into Recompute, where it would error on every pass. Known
-- fields are reset to their defaults when their type is wrong;
-- absent fields keep the existing nil handling below.
local function repairTableField(db, key)
  if type(db[key]) ~= "table" then db[key] = {} end
end
local function repairOptionalTableField(db, key)
  if db[key] ~= nil and type(db[key]) ~= "table" then db[key] = nil end
end
local function repairOptionalStringField(db, key)
  if db[key] ~= nil and type(db[key]) ~= "string" then db[key] = nil end
end
local function repairOptionalBooleanField(db, key)
  if db[key] ~= nil and type(db[key]) ~= "boolean" then db[key] = nil end
end
local function repairOptionalNumberField(db, key)
  if db[key] ~= nil and type(db[key]) ~= "number" then db[key] = nil end
end

-- SavedVariables versioning and nested validation (fix pass 30,
-- deep review 4 lens 5 L5-06). The fix pass 18 repair above
-- covers top level field types only; the nested tables it creates
-- were trusted field by field, so one malformed frames entry
-- (hand edited DB, a downgrade from a build that stored a
-- different shape) could abort the ADDON_LOADED branch inside
-- restoreFramePos before initialized was set, and a malformed
-- hearthLocation flowed unchecked into the snapshot. There was
-- also no DB version marker anywhere.
local DB_VERSION = 1
local function stampDbVersion(db)
  -- Stamp only when absent or wrong-typed. A higher stored
  -- version belongs to a newer build and is never stamped down,
  -- the same rule Capture.EnsureStore now applies to its schema
  -- version.
  if type(db.dbVersion) ~= "number" then db.dbVersion = DB_VERSION end
end
local function repairFrameEntries(frames)
  -- A frame position is restorable only when its point is a
  -- string and its optional fields carry their stored types.
  -- Anything else is dropped; the frame keeps its Create default
  -- and the player can drag it again. Valid entries are untouched.
  for key, entry in pairs(frames) do
    if type(entry) ~= "table"
        or type(entry.point) ~= "string"
        or (entry.relPoint ~= nil and type(entry.relPoint) ~= "string")
        or (entry.x ~= nil and type(entry.x) ~= "number")
        or (entry.y ~= nil and type(entry.y) ~= "number") then
      frames[key] = nil
    end
  end
end
local function repairHearthLocation(db)
  -- The hearth location is trusted by GetPlayerState and copied
  -- field by field into the snapshot, so its shape is validated
  -- here: a non-numeric zone makes the whole entry unusable and
  -- it is dropped; wrong-typed coordinates or name are repaired
  -- away individually, keeping the valid zone.
  local h = db.hearthLocation
  if h == nil then return end
  if type(h.zoneId) ~= "number" then
    db.hearthLocation = nil
    return
  end
  if h.x ~= nil and type(h.x) ~= "number" then h.x = nil end
  if h.y ~= nil and type(h.y) ~= "number" then h.y = nil end
  if h.name ~= nil and type(h.name) ~= "string" then h.name = nil end
  -- Name and zone reconciliation (fix pass 39, R01): a record
  -- written before the staging fix paired the innkeeper's
  -- current zone and coordinates with the PREVIOUS bind's
  -- name, because GetBindLocation still returned the old name
  -- when CONFIRM_BINDER fired. When the record's name resolves
  -- through the shipped inn table to an inn in a different
  -- zone than the record claims, the record names one inn and
  -- points at another and cannot be trusted either way, so it
  -- is dropped here at load; GetPlayerState then resolves the
  -- real bind from the current bind name, the same cold-start
  -- path a fresh install takes. A name with no inn entry, or
  -- one whose inn zone agrees with the record, is kept as is:
  -- the recorded location wins for those (fix pass 10 pin).
  if type(h.name) == "string" then
    local inns = type(FG) == "table" and FG.Data and FG.Data.inns
    local entry = inns ~= nil and inns[h.name] or nil
    if entry ~= nil and entry.zone_id ~= nil
        and entry.zone_id ~= h.zoneId then
      db.hearthLocation = nil
    end
  end
end

local function ensureSavedVars()
  if type(ForeverGuideDB) ~= "table" then ForeverGuideDB = {} end
  if type(ForeverGuideCharDB) ~= "table" then ForeverGuideCharDB = {} end
  stampDbVersion(ForeverGuideDB)
  stampDbVersion(ForeverGuideCharDB)
  repairTableField(ForeverGuideCharDB, "dungeonModes")
  repairTableField(ForeverGuideCharDB, "runIntent")
  repairTableField(ForeverGuideCharDB, "pinnedStops")
  repairTableField(ForeverGuideCharDB, "skippedStops")
  repairTableField(ForeverGuideCharDB, "flightPaths")
  repairOptionalTableField(ForeverGuideCharDB, "dismissedPetSuggestions")
  repairOptionalTableField(ForeverGuideCharDB, "hearthLocation")
  repairHearthLocation(ForeverGuideCharDB)
  repairOptionalStringField(ForeverGuideCharDB, "partnerName")
  repairOptionalStringField(ForeverGuideCharDB, "dismissedProposalHash")
  repairOptionalStringField(ForeverGuideCharDB, "dismissedProposalStepKey")
  repairOptionalNumberField(ForeverGuideCharDB,
    "dismissedProposalSecondsSaved")
  repairTableField(ForeverGuideDB, "frames")
  repairFrameEntries(ForeverGuideDB.frames)
  repairTableField(ForeverGuideDB, "doNotAutomate")
  repairOptionalBooleanField(ForeverGuideDB, "autoAcceptPlannedOnly")
  repairOptionalBooleanField(ForeverGuideDB, "autoDisabled")
  -- Fix pass 36 (cluster B): the opt-in automation and sound
  -- flags. All default OFF (read sites test == true), so only a
  -- wrong-typed stored value needs repair, to nil.
  repairOptionalBooleanField(ForeverGuideDB, "autoShareQuests")
  repairOptionalBooleanField(ForeverGuideDB, "autoAcceptPartnerShares")
  repairOptionalBooleanField(ForeverGuideDB, "autoSellGrayItems")
  repairOptionalBooleanField(ForeverGuideDB, "autoRepairAtMerchants")
  repairOptionalBooleanField(ForeverGuideDB, "autoRepairGuildFunds")
  repairOptionalBooleanField(ForeverGuideDB, "autoTakeFlight")
  repairOptionalBooleanField(ForeverGuideDB, "autoMarkTarget")
  repairOptionalBooleanField(ForeverGuideDB, "soundCues")
  -- The TownStop enable flag (fix pass 33): absent means on,
  -- so only a wrong-typed stored value needs repair, to nil.
  repairOptionalBooleanField(ForeverGuideDB, "showTownStop")
  -- Fix pass 34 (cluster B): the same optional repairs for the
  -- action prompt and minimap button visibility flags, and for
  -- the upcoming steps count. Absent means the default applies,
  -- so only a wrong-typed stored value needs repair, to nil.
  -- The count's range is enforced at its read sites, not here.
  repairOptionalBooleanField(ForeverGuideDB, "showActionPrompt")
  repairOptionalBooleanField(ForeverGuideDB, "showMinimapButton")
  repairOptionalNumberField(ForeverGuideDB, "upcomingSteps")
  -- Fix pass 35: the same optional repairs for the wave 2
  -- feature flags. Absent means on for all three, so only a
  -- wrong-typed stored value needs repair, to nil.
  repairOptionalBooleanField(ForeverGuideDB, "showStarterAlerts")
  repairOptionalBooleanField(ForeverGuideDB, "showSpawnDots")
  repairOptionalBooleanField(ForeverGuideDB, "showPartnerPin")
  ForeverGuideCharDB.dungeonModes = ForeverGuideCharDB.dungeonModes or {}
  ForeverGuideCharDB.runIntent = ForeverGuideCharDB.runIntent or {}
  ForeverGuideCharDB.pinnedStops = ForeverGuideCharDB.pinnedStops or {}
  ForeverGuideCharDB.skippedStops = ForeverGuideCharDB.skippedStops or {}
  ForeverGuideCharDB.flightPaths = ForeverGuideCharDB.flightPaths or {}
  Init.dismissedProposalHash = ForeverGuideCharDB.dismissedProposalHash
  Init.dismissedProposalStepKey =
    ForeverGuideCharDB.dismissedProposalStepKey
  Init.dismissedProposalSecondsSaved =
    ForeverGuideCharDB.dismissedProposalSecondsSaved
  -- partnerName is a real persisted field (fix pass 9 Wave C,
  -- F08) but is deliberately NOT defaulted here: it stays absent
  -- (nil) until the player pairs, and Init.ManualSync is its only
  -- writer. A hardcoded default made every fresh profile resolve
  -- the partner to one fixed name, which on that character's own
  -- client is the local player herself, so she could never pair.
  ForeverGuideDB.frames = ForeverGuideDB.frames or {}
  ForeverGuideDB.doNotAutomate = ForeverGuideDB.doNotAutomate or {}
  Init.doNotAutomate = ForeverGuideDB.doNotAutomate
  -- Planned-only auto-accept is the shipped default (fix pass 7
  -- Wave D): the setting lives in ForeverGuideDB, is stamped onto
  -- every snapshot in Recompute, and Automation reads it there.
  if ForeverGuideDB.autoAcceptPlannedOnly == nil then
    ForeverGuideDB.autoAcceptPlannedOnly = true
  end
  if FG.Capture then
    Init.captureStore = FG.Capture.EnsureStore(ForeverGuideDB)
    -- Session hygiene: once per addon load, start a fresh capture
    -- session. In-flight records from a previous session are
    -- dropped by StartSession; their clock is dead.
    if not Init._captureSessionStarted and FG.Capture.StartSession then
      Init._captureSessionStarted = true
      local charName = "unknown"
      local charLevel = nil
      if FG.ApiCompat and FG.ApiCompat.GetPlayerState then
        local okPs, ps = pcall(FG.ApiCompat.GetPlayerState)
        if okPs and ps ~= nil then
          charName = ps.name or charName
          charLevel = ps.level
        end
      end
      local now = (FG.ApiCompat and FG.ApiCompat.GetTimeSeconds
        and FG.ApiCompat.GetTimeSeconds()) or 0
      local sessionId = "s" .. tostring(math.floor(now))
        .. "-" .. tostring(charName)
      FG.Capture.StartSession(Init.captureStore, sessionId,
        charName, charLevel, now)
    end
  end
  if FG.Recorder and Init.recorder == nil then
    Init.recorder = FG.Recorder.New(200)
  end
end

function Init.SaveFramePos(key, frame)
  if ForeverGuideDB == nil or frame == nil then return end
  local point, _, relPoint, x, y = frame:GetPoint()
  ForeverGuideDB.frames = ForeverGuideDB.frames or {}
  ForeverGuideDB.frames[key] = { point = point, relPoint = relPoint, x = x, y = y }
end

local function restoreFramePos(key, frame)
  local pos = ForeverGuideDB and ForeverGuideDB.frames and ForeverGuideDB.frames[key]
  -- Type guards (fix pass 30, L5-06): ensureSavedVars already
  -- dropped malformed entries, and these guards keep a bad entry
  -- from ever reaching SetPoint with wrong-typed arguments even
  -- if one slips past the repair (defense in depth on the one
  -- call that runs before initialized is set).
  if pos ~= nil and type(pos.point) == "string" then
    local relPoint = type(pos.relPoint) == "string" and pos.relPoint
      or pos.point
    local x = type(pos.x) == "number" and pos.x or 0
    local y = type(pos.y) == "number" and pos.y or 0
    frame:ClearAllPoints()
    frame:SetPoint(pos.point, UIParent, relPoint, x, y)
  end
end

-- Frame defaults (fix pass 20, Item 6): the anchor each module's
-- Create sets before restoring a saved position. Kept in step
-- with those Create defaults by a drift guard in
-- tools/test_fp20_frames.lua.
local FRAME_DEFAULTS = {
  viewer = { point = "RIGHT", relPoint = "RIGHT", x = -36, y = 40 },
  arrow = { point = "TOP", relPoint = "TOP", x = 0, y = -110 },
  actionPrompt = { point = "TOP", relPoint = "TOP", x = 0, y = -110 },
  compass = { point = "TOP", relPoint = "TOP", x = 0, y = -18 },
  dungeonPanel = { point = "CENTER", relPoint = "CENTER", x = -220, y = 40 },
  townStop = { point = "CENTER", relPoint = "CENTER", x = 230, y = 120 },
  cleanupDrawer = { point = "CENTER", relPoint = "CENTER", x = 200, y = -40 },
  settingsPanel = { point = "CENTER", relPoint = "CENTER", x = 0, y = 20 },
  -- Fix pass 37 (intake D): the two fp35/fp36 prompts sit
  -- below the Arrow span (-110 to -202) and the ActionPrompt
  -- span (about -204 to -242), clear of both, matching the
  -- Create anchors in their own modules.
  starterAlert = { point = "TOP", relPoint = "TOP", x = 0, y = -244 },
  shareOfferPrompt = { point = "TOP", relPoint = "TOP", x = 0, y = -284 },
}

function Init.FrameRegistry()
  local reg = {}
  if FG.Viewer and FG.Viewer.frame then reg.viewer = FG.Viewer.frame end
  if FG.Arrow and FG.Arrow.frame then reg.arrow = FG.Arrow.frame end
  if FG.Compass and FG.Compass.frame then reg.compass = FG.Compass.frame end
  if FG.DungeonPanel and FG.DungeonPanel.frame then
    reg.dungeonPanel = FG.DungeonPanel.frame
  end
  if FG.CleanupDrawer and FG.CleanupDrawer.frame then
    reg.cleanupDrawer = FG.CleanupDrawer.frame
  end
  if FG.TownStopPanel and FG.TownStopPanel.frame then
    reg.townStop = FG.TownStopPanel.frame
  end
  if FG.SettingsPanel and FG.SettingsPanel.frame then
    reg.settingsPanel = FG.SettingsPanel.frame
  end
  if FG.ActionPrompt and FG.ActionPrompt.frame then
    reg.actionPrompt = FG.ActionPrompt.frame
  end
  if FG.StarterAlert and FG.StarterAlert.frame then
    reg.starterAlert = FG.StarterAlert.frame
  end
  if FG.ShareOfferPrompt and FG.ShareOfferPrompt.frame then
    reg.shareOfferPrompt = FG.ShareOfferPrompt.frame
  end
  return reg
end

function Init.ApplyFrameSettings()
  if FG.ApiCompat and FG.ApiCompat.IsInCombatLockdown and FG.ApiCompat.IsInCombatLockdown()
      and FG.ApiCompat.RunOutOfCombat then
    FG.ApiCompat.RunOutOfCombat("frame_settings", Init.ApplyFrameSettings)
    return
  end
  ensureSavedVars()
  local s = ForeverGuideDB.frameScale
  local reg = Init.FrameRegistry()
  if type(s) == "number" then
    if s < 0.8 then s = 0.8 end
    if s > 1.2 then s = 1.2 end
    for _, frame in pairs(reg) do
      if frame.SetScale then frame:SetScale(s) end
    end
  end
  local locked = ForeverGuideDB.framesLocked == true
  for _, frame in pairs(reg) do
    if frame.SetMovable then frame:SetMovable(not locked) end
    if frame.SetScript and frame.StartMoving then
      if frame._fgDragStart == nil then
        frame._fgDragStart = frame.GetScript and frame:GetScript("OnDragStart")
          or frame.StartMoving
      end
      if locked then
        frame:SetScript("OnDragStart", function() end)
      else
        frame:SetScript("OnDragStart", frame._fgDragStart)
      end
    end
  end
  if FG.Arrow and FG.Arrow.frame and FG.Arrow.frame.EnableMouse then
    FG.Arrow.frame:EnableMouse(not locked)
  end
  if FG.SettingsPanel and FG.SettingsPanel.Layout then FG.SettingsPanel.Layout() end
end

function Init.ResetFramePositions()
  if FG.ApiCompat and FG.ApiCompat.IsInCombatLockdown and FG.ApiCompat.IsInCombatLockdown()
      and FG.ApiCompat.RunOutOfCombat then
    FG.ApiCompat.RunOutOfCombat("frame_positions", Init.ResetFramePositions)
    return
  end
  ensureSavedVars()
  ForeverGuideDB.frames = {}
  local reg = Init.FrameRegistry()
  for key, frame in pairs(reg) do
    local d = FRAME_DEFAULTS[key]
    if d then
      frame:ClearAllPoints()
      frame:SetPoint(d.point, UIParent, d.relPoint, d.x, d.y)
    end
  end
  printMsg("Frame positions reset to defaults.")
end

-- Zone dimensions feed PartySync's position yardage gate. The
-- session can be created before the zone data has loaded, so the
-- dimensions are re-read from the data whenever the session is
-- ensured and on every position poll, instead of being captured
-- once at creation and silently staying empty or stale for the
-- whole session (fix pass 29).
local function refreshZoneDimensions(session)
  if session ~= nil and FG.Data ~= nil and FG.Data.zones ~= nil then
    session.zoneDimensions = FG.Data.zones.zone_dimensions
  end
end

local function ensurePartySession()
  if Init.partySession ~= nil then
    refreshZoneDimensions(Init.partySession)
    return Init.partySession
  end
  if FG.PartySync == nil or FG.ApiCompat == nil or FG.Data == nil or FG.Tuning == nil then
    return nil
  end
  -- Identity pass-through (fix pass 30, L5-01): the session takes
  -- the name and faction exactly as read, pcall'd like the sibling
  -- call sites in this file. A failed read stays nil (PartySync
  -- invents neither, per its own no-default rule); this site used
  -- to repeat the adapter's old "Player" and "Alliance"
  -- fallbacks, which would have re-fabricated the identity one
  -- layer up even with the adapter honest.
  local okPs, pState = pcall(FG.ApiCompat.GetPlayerState)
  if not okPs then pState = nil end
  local myName = pState and pState.name or nil
  local faction = pState and pState.faction or nil
  local dv, tv = FG.ApiCompat.GetDataVersions()
  -- The configured partner comes from the persisted CharDB field
  -- only (fix pass 9 Wave C, F08). Unset means NO configured
  -- partner: the session is built with partnerName nil, the roster
  -- never guesses, and the PartyStatus pairing offer is how a
  -- fresh profile pairs.
  local configuredPartner = nil
  if type(ForeverGuideCharDB) == "table" then
    configuredPartner = ForeverGuideCharDB.partnerName
  end
  Init.partySession = FG.PartySync.NewSession({
    myName = myName,
    partnerName = configuredPartner,
    faction = faction,
    dataVersion = dv,
    tuningVersion = tv,
    buildVersion = (FG.ApiCompat.GetBuildVersion and FG.ApiCompat.GetBuildVersion()) or "unknown",
    partyLeaderName = FG.ApiCompat.GetPartyLeaderName(),
    -- The return value is PartySync's delivery signal (fix pass
    -- 29): false means neither channel accepted the frame, and
    -- PartySync then refuses to advance its sent baselines.
    sendFn = function(frameStr, target)
      if FG.ApiCompat.SendPartyMessage(frameStr) then return true end
      if target ~= nil then
        return FG.ApiCompat.SendWhisperMessage(target, frameStr)
      end
      return false
    end,
  })
  refreshZoneDimensions(Init.partySession)
  return Init.partySession
end

-- Saved-partner reconciliation (fix pass 24, F08): start the
-- handshake when the configured partner is in the current party
-- and the session is solo or stale. Pairing engages ONLY on that
-- exact match: no configured partner, a partner name equal to the
-- local player, or a partner absent from the roster all leave the
-- session solo with zero traffic, and no partner is ever guessed
-- or defaulted here. Returns true when a handshake was started.
-- A snapshot must already exist: StartHandshake returns on a nil
-- snapshot, so callers gate on Init.lastSnapshot, which is why
-- this runs again when the first snapshot is created and from
-- PLAYER_ENTERING_WORLD, not only from the roster handler (a
-- roster event that lands before the first snapshot otherwise
-- paired with nothing and was never retried).
local function reconcileSavedPartner(session)
  if session == nil or Init.lastSnapshot == nil then return false end
  if FG.PartySync == nil or FG.PartySync.StartHandshake == nil then
    return false
  end
  if session.status ~= "solo" and session.status ~= "stale"
      and session.status ~= "stale_fallback" then
    return false
  end
  local partnerName = session.configuredPartnerName
  if partnerName == nil or partnerName == ""
      or partnerName == session.myName then
    return false
  end
  if FG.ApiCompat == nil or FG.ApiCompat.GetPartyMemberInfo == nil then
    return false
  end
  local strip = FG.PartySync.StripRealm
    or function(s) return s end
  local members = FG.ApiCompat.GetPartyMemberInfo() or {}
  for i = 1, #members do
    if strip(members[i].name) == partnerName then
      session.offerPartnerName = nil
      FG.PartySync.StartHandshake(
        session, Init.lastSnapshot, FG.ApiCompat.GetTimeSeconds())
      return true
    end
  end
  return false
end

-- Closest travel node in a zone, optionally restricted to one
-- node kind (fix pass 8, report F2). The kind filter matters: a
-- flight leg must start and end at flight nodes, never at a boat
-- dock or portal that happens to sit closer to the player.
local function findClosestTravelNode(zoneId, x, y, kind)
  local nodes = FG.Data and FG.Data.travel and FG.Data.travel.nodes
  if nodes == nil or zoneId == nil then return nil end
  local bestId, bestDist = nil, nil
  for nid, n in pairs(nodes) do
    if n.zone_id == zoneId and n.x ~= nil and n.y ~= nil
        and (kind == nil or n.kind == kind) then
      local dx = (x or 50) - n.x
      local dy = (y or 50) - n.y
      local d = dx * dx + dy * dy
      if bestDist == nil or d < bestDist then
        bestDist = d
        bestId = nid
      end
    end
  end
  return bestId
end

-- Known-zone test (fix pass 60 gate fix): is this zone one the
-- shipped data knows as a place? The registry is the compiled
-- data's own zone universe: every zone it prices ground travel
-- in (zones.zone_dimensions), places quest content in (a
-- zone_id on some quest record), or defines as a dungeon area
-- (an area_id or instance area in the dungeon data; fix pass
-- 61). No single table is the universe: dimensions has no
-- entry for Dun Morogh or the battlegrounds, quest zones miss
-- the dungeon areas entirely (dungeon quests record their
-- parent zone, so Razorfen Kraul and Uldaman appear in no
-- quest record's zone_id despite carrying objectives), and
-- the dungeon table is what names those areas as places. The
-- continent and world areas (10073 Kalimdor, 10074 Eastern
-- Kingdoms, 10089 Azeroth) stay out of all three: they have
-- no ground dimensions and no dungeon record, and a position
-- read on them is a map-surface position whose coordinates
-- are continent scale, not ground scale, so travel priced
-- from one is meaningless however real the surface is. They
-- are not content-free (the Blackrock Mountain quest NPCs
-- are recorded against 10074, fix pass 61 correction of the
-- fp60 gate note); the exclusion is the coordinate scale and
-- the missing ground geometry, not an absence of records.
-- Zone 0 is never known: it is State.Build's fabricated
-- default for an unread position, not a place. When no
-- registry data is loaded at all (a test stub that ships no
-- zone tables), there is nothing to check against and the
-- test passes, the pre-fix behavior; in the real client the
-- data files always load before this code runs.
local questZoneIndex = nil
local dungeonZoneIndex = nil
local function snapshotZoneKnown(zoneId)
  if type(zoneId) ~= "number" or zoneId == 0 then return false end
  local data = FG.Data
  local dims = data ~= nil and data.zones ~= nil
    and data.zones.zone_dimensions or nil
  local hasRegistry = false
  if type(dims) == "table" then
    hasRegistry = true
    if dims[zoneId] ~= nil then return true end
  end
  if data ~= nil and type(data.quests) == "table" then
    if questZoneIndex == nil then
      questZoneIndex = {}
      for _, record in pairs(data.quests) do
        if type(record) == "table"
            and type(record.zone_id) == "number" then
          questZoneIndex[record.zone_id] = true
        end
      end
    end
    if next(questZoneIndex) ~= nil then hasRegistry = true end
    if questZoneIndex[zoneId] then return true end
  end
  if data ~= nil and type(data.dungeons) == "table"
      and type(data.dungeons.dungeons) == "table" then
    if dungeonZoneIndex == nil then
      dungeonZoneIndex = {}
      for _, record in pairs(data.dungeons.dungeons) do
        if type(record) == "table" then
          if type(record.area_id) == "number" then
            dungeonZoneIndex[record.area_id] = true
          end
          if type(record.instance_areas) == "table" then
            for areaId in pairs(record.instance_areas) do
              if type(areaId) == "number" then
                dungeonZoneIndex[areaId] = true
              end
            end
          end
        end
      end
    end
    if next(dungeonZoneIndex) ~= nil then hasRegistry = true end
    if dungeonZoneIndex[zoneId] then return true end
  end
  if not hasRegistry then return true end
  return false
end

-- The paired action publication (corrective pass 6,
-- DR-R5-10; follow-up for the paths the E3 closure did not
-- reach). The step card's action buttons and the floating
-- action prompt are ONE publication generation: either
-- both publish the committed step's actions or neither
-- stands, and the generation stamp represents only a
-- published pair. Every orchestrated publication of the
-- pair runs through this one sequence: presentDerived's
-- presentation tail, and the PollPosition route-progress
-- block below, which before the follow-up called the two
-- Refresh functions directly, so a card fault escaped the
-- poll (whose caller is an OnUpdate handler with no
-- containment), the prompt refresh was never reached, and
-- the previous leg's prompt arm stood beside a disarmed
-- card.
--
-- The sequence opens a publication attempt with the
-- coordinator (Core/Publication.lua), refreshes the card,
-- the arrow, and the prompt under containment, and
-- reports a synchronous card fault the coordinator may
-- not have seen (a Refresh fault before publishActions
-- ran). The pair's resolution does NOT rest on these
-- pcalls: the prompt's writes execute inside
-- ApiCompat.RunOutOfCombat, which records errors instead
-- of propagating them, and in combat both surfaces defer
-- through the combat queue and execute after this
-- sequence has returned. Those outcomes are reported by
-- the surfaces themselves, at the point of execution,
-- into the coordinator, which disarms both surfaces on
-- any failure report and advances the stamp only on a
-- completed pair. The pcalls here keep one surface's
-- synchronous fault from skipping the rest of the
-- presentation, exactly the containment presentDerived
-- has always applied; the coordinator carries the
-- guarantee across the deferred paths.
--
-- onError receives each synchronous fault this sequence
-- contains, for the caller's own recording.
--
-- Final correction (Rowan's third E3 hold): the sequence
-- below still leaves the deferred half of the lifecycle
-- outside the pair. In combat, Viewer.Refresh queues
-- ITSELF under viewer_refresh, so at drain ApiCompat
-- invokes the complete refresh, with its fallible title
-- and progress writes before publishActions, outside
-- this sequence entirely: a fault there produced no card
-- report, the attempt never settled, and the prompt's
-- queued write published beside a card still holding the
-- previous step's arm. The transaction boundary is now
-- the complete publication lifecycle, owned by the
-- coordinator: PublishPair opens the attempt and
-- registers one keyed out-of-combat callback that
-- executes both surfaces' complete refreshes and settles
-- the attempt on every outcome. This sequence delegates
-- to it whenever the pair can be coordinated, forwarding
-- a synchronous lifecycle fault to onError exactly as
-- the card's fault was forwarded below; the Arrow is not
-- part of the pair and refreshes after it, contained as
-- before. The hand-rolled sequence remains as the
-- fallback for a build or harness where the pair cannot
-- be coordinated (no coordinator, or a surface without
-- the prompt's Disarm), where every surface keeps its
-- legacy behaviour.
local function presentActionPair(onError)
  local arrowRefreshed = false
  if FG.Publication ~= nil
      and type(FG.Publication.PublishPair) == "function" then
    if FG.Arrow then
      arrowRefreshed = true
      local ok, err = pcall(FG.Arrow.RefreshTarget)
      if not ok then onError(err) end
    end
    local attemptId, syncErr = FG.Publication.PublishPair()
    if attemptId ~= nil then
      if syncErr ~= nil then onError(syncErr) end
      return
    end
  end
  if FG.Publication ~= nil
      and type(FG.Publication.BeginPair) == "function" then
    FG.Publication.BeginPair()
  end
  local viewerFailed = false
  if FG.Viewer then
    local ok, err = pcall(FG.Viewer.Refresh)
    if not ok then
      viewerFailed = true
      onError(err)
      if FG.Publication ~= nil
          and type(FG.Publication.ReportCard) == "function" then
        FG.Publication.ReportCard(false, err)
      end
    end
  end
  if not arrowRefreshed and FG.Arrow then
    local ok, err = pcall(FG.Arrow.RefreshTarget)
    if not ok then onError(err) end
  end
  if FG.ActionPrompt then
    if viewerFailed
        and type(FG.ActionPrompt.Disarm) == "function" then
      -- The pair cannot publish this cycle: the prompt
      -- must not stand armed beside a failed card (the
      -- accepted E3 closure discipline). Where a pair
      -- attempt is open, the coordinator's own failure
      -- resolution has already queued the same disarm;
      -- Disarm replaces the queued arm write under the
      -- same queue key, so the two never stack.
      local ok, err = pcall(FG.ActionPrompt.Disarm)
      if not ok then onError(err) end
    else
      local ok, err = pcall(FG.ActionPrompt.Refresh)
      if not ok then
        onError(err)
        if FG.Publication ~= nil
            and type(FG.Publication.ReportPrompt) == "function" then
          FG.Publication.ReportPrompt(false, err)
        elseif type(FG.ActionPrompt.Disarm) == "function" then
          local ok2, err2 = pcall(FG.ActionPrompt.Disarm)
          if not ok2 then onError(err2) end
        end
      end
    end
  end
end

function Init.PollPosition()
  if not initialized or FG.ApiCompat == nil then return end
  -- Guarded read (fix pass 30, L5-04): this poll runs every
  -- 0.2 s, and the reader used to be called bare, so one failing
  -- map surface raised out of every tick. A failed read is
  -- recorded (silently; a repeat is the same fact) and the poll
  -- simply skips this beat.
  local okPos, livePos = pcall(FG.ApiCompat.GetLivePlayerPosition)
  if not okPos then
    noteRuntimeError("Position read", livePos, true)
    return
  end
  if livePos == nil then return end
  local prevZone = Init.lastPlayerPos and Init.lastPlayerPos.zoneId
  Init.lastPlayerPos = {
    name = Init.lastPlayerPos and Init.lastPlayerPos.name,
    level = Init.lastPlayerPos and Init.lastPlayerPos.level,
    class = Init.lastPlayerPos and Init.lastPlayerPos.class,
    faction = Init.lastPlayerPos and Init.lastPlayerPos.faction,
    race = Init.lastPlayerPos and Init.lastPlayerPos.race,
    zoneId = livePos.zoneId,
    uiMapId = livePos.uiMapId,
    x = livePos.x,
    y = livePos.y,
  }
  local now = FG.ApiCompat.GetTimeSeconds()
  -- Fresh-position note (fix pass 18, capture F9): State tracks
  -- how fresh the last live position is when it provides the
  -- hook; the guard keeps older State builds inert.
  if FG.State ~= nil and type(FG.State.NoteFreshPosition) == "function" then
    FG.State.NoteFreshPosition(livePos.zoneId, livePos.x, livePos.y)
  end
  -- Hydration signal (fix pass 60): a fresh position through
  -- the normal poll path with a valid zone. Gate fix (fix pass
  -- 60): valid means a zone the shipped data knows. At login
  -- the map surface can answer with the continent area (zone
  -- 10074 at (45.00, 82.19) live) before the zone map hydrates;
  -- that read carries a non-nil zone and tripped this signal,
  -- so the gate opened on the loading-screen snapshot it
  -- exists to distrust.
  if snapshotZoneKnown(livePos.zoneId) then
    Init._hydrationPosition = true
  end
  -- Phase 3 Capture hooks: taxi leg timing + instance enter/exit.
  -- Fix pass 8 (report F2): the only transit transition this poll
  -- can observe is IsOnTaxi (UnitOnTaxi), which is true exactly
  -- while the player rides a flight path, so a leg recorded here
  -- is a flight leg and its endpoints are flight nodes. Boat and
  -- zeppelin rides expose no equivalent transition to this poll,
  -- so they are not recorded here at all rather than being
  -- mislabelled as flights. Leg discipline:
  --   - The first poll of a session only establishes the baseline.
  --     A player already on a taxi at load is mid-ride; that ride
  --     is never recorded, because its start was never observed.
  --   - A leg starts only on an observed off-to-on transition and
  --     only when a flight node matches the start zone.
  --   - A leg completes only on the on-to-off transition of the
  --     same ride and only when a flight node matches the end
  --     zone. Otherwise the in-flight leg is discarded, so a ride
  --     ending in a node-less zone cannot strand a start that a
  --     later ride would complete.
  if Init.captureStore ~= nil and FG.Capture ~= nil then
    local onTaxi = FG.ApiCompat.IsOnTaxi()
    if Init._wasOnTaxi == nil then
      Init._wasOnTaxi = onTaxi
      Init._taxiLegTracked = false
      if onTaxi then
        -- Mid-ride at load: drop any in-flight leg a previous
        -- session left behind; it does not belong to this ride.
        FG.Capture.DiscardTravelLeg(Init.captureStore)
      end
    elseif onTaxi and not Init._wasOnTaxi then
      local fromId = findClosestTravelNode(livePos.zoneId, livePos.x, livePos.y, "flight")
      Init._taxiLegTracked = fromId ~= nil
      if fromId then
        FG.Capture.StartTravelLeg(Init.captureStore, fromId, livePos.zoneId, livePos.x, livePos.y, "flight", now)
      end
    elseif not onTaxi and Init._wasOnTaxi then
      local completed = false
      if Init._taxiLegTracked then
        local toId = findClosestTravelNode(livePos.zoneId, livePos.x, livePos.y, "flight")
        if toId then
          FG.Capture.CompleteTravelLeg(Init.captureStore, toId, livePos.zoneId, livePos.x, livePos.y, now)
          completed = true
        end
      end
      if not completed then
        FG.Capture.DiscardTravelLeg(Init.captureStore)
      end
      Init._taxiLegTracked = false
    end
    Init._wasOnTaxi = onTaxi

    local inInst = FG.ApiCompat.IsInDungeonInstance()
    if inInst ~= Init._wasInInstance then
      Init._wasInInstance = inInst
      if prevZone ~= nil then
        FG.Capture.RecordDungeonEvent(Init.captureStore, "zone_" .. tostring(livePos.zoneId),
          inInst and "enter" or "exit", now)
      end
    end
  end

  -- PartySync snapshot trigger: instance exit (plan 1.7 lists join,
  -- reconnect, instance exit, and checksum mismatch as the triggers).
  local inInstNow = FG.ApiCompat.IsInDungeonInstance()
  if Init._partyWasInInstance and not inInstNow
      and Init.partySession ~= nil and Init.lastSnapshot ~= nil
      and FG.PartySync ~= nil then
    FG.PartySync.SendFullSnapshot(Init.partySession, Init.lastSnapshot, now)
  end
  Init._partyWasInInstance = inInstNow

  if Init.partySession and FG.PartySync and FG.PartySync.SendPosition then
    refreshZoneDimensions(Init.partySession)
    -- Fix pass 61: an unknown-zone read is never transmitted.
    -- The partner prices plans from the last position this
    -- client sent (the plan-agreement baseline), so sending
    -- the login continent read would export the bogus
    -- position and let it price the partner's plan. The send
    -- resumes on the first known-zone poll; the baseline the
    -- partner already holds stays in force meanwhile.
    if snapshotZoneKnown(livePos.zoneId) then
      -- D10 sample stamp (pass 5 closure): the typed
      -- position carries the server time it was sampled
      -- at, the clock the receiver ages it against. The
      -- poll's own `now` stays GetTime for local elapsed
      -- work; only the transmitted stamp is server time.
      if livePos.serverTimeSeconds == nil
          and FG.ApiCompat.GetServerTimeSeconds ~= nil then
        livePos.serverTimeSeconds =
          FG.ApiCompat.GetServerTimeSeconds()
      end
      FG.PartySync.SendPosition(Init.partySession, livePos, now)
    end
  end

  if Init.activeRoute ~= nil and FG.TravelRouter ~= nil then
    local beforeIdx = Init.activeRoute.activeLegIndex
    FG.TravelRouter.ActiveWaypoint(Init.activeRoute, Init.lastPlayerPos)
    if Init.activeRoute.activeLegIndex ~= beforeIdx then
      if FG.MapPins then FG.MapPins.Update(Init.committedHorizon, Init.activeRoute) end
      -- The republication runs through the paired
      -- publication sequence (corrective pass 6 follow-up,
      -- DR-R5-10 Gap 1): before the follow-up these were
      -- three bare calls, so a card fault escaped the poll
      -- and the previous leg's prompt arm stood.
      presentActionPair(function(err)
        noteRuntimeError("Route progress presentation", err)
      end)
    end
  end

  -- Minimap pin tracking (fix pass 10, Wave 5 hunk): the pin's
  -- offset from the minimap centre depends on the live player
  -- position, so refresh it on every position poll, not only
  -- when a new plan commits. The waypoint is built by
  -- MapPins.CurrentWaypoint, the one construction MapPins.Update
  -- also uses (corrective pass 6, DR-R5-05): the active leg's
  -- destination or the current step, with the live block pick
  -- substituted at the shared points. The inline construction
  -- stays as the fallback for a build whose MapPins predates
  -- the export.
  if FG.MapPins ~= nil and FG.MapPins.UpdateMinimapPin ~= nil then
    local wp = nil
    if type(FG.MapPins.CurrentWaypoint) == "function" then
      wp = FG.MapPins.CurrentWaypoint(Init.committedHorizon,
        Init.activeRoute)
    else
      local route = Init.activeRoute
      if route ~= nil and route.reachable and route.activeLeg ~= nil then
        local leg = route.activeLeg
        wp = { zoneId = leg.toZoneId, x = leg.toX, y = leg.toY, label = leg.label }
      elseif Init.committedHorizon ~= nil
          and Init.committedHorizon.currentStep ~= nil then
        local s = Init.committedHorizon.currentStep
        wp = { zoneId = s.zoneId, x = s.x, y = s.y, label = s.targetName }
      end
    end
    FG.MapPins.UpdateMinimapPin(wp)
  end
end

local function pruneSwitches(now)
  local keep = {}
  for i = 1, #Init.switchTimestamps do
    if (now - Init.switchTimestamps[i]) <= 300 then
      keep[#keep + 1] = Init.switchTimestamps[i]
    end
  end
  Init.switchTimestamps = keep
  return #keep
end

-- Strategic switches in the last 10 minutes (fix pass 7 Wave B,
-- plan 1.5 rate cap). The history holds soft strategic switches
-- only: hard invalidations are never recorded here, so the count
-- Hysteresis receives already excludes them, as the plan cap
-- requires. Entries older than the window are pruned on read.
local function pruneStrategicSwitches(now)
  local keep = {}
  for i = 1, #Init.strategicSwitchTimestamps do
    if (now - Init.strategicSwitchTimestamps[i]) <= 600 then
      keep[#keep + 1] = Init.strategicSwitchTimestamps[i]
    end
  end
  Init.strategicSwitchTimestamps = keep
  return #keep
end

-- Whether accepting this candidate is a strategic switch under
-- plan 1.5. The classification is Hysteresis's, shared through
-- Hysteresis.ClassifySwitch (corrective pass 3, G3): this
-- bookkeeping used to carry a local copy whose zone and
-- cluster tests were not the complement of the evaluation's
-- tactical test, so the two surfaces classified the same
-- switch differently in both directions (DR-R3-05). One
-- classification now serves both. Where the Hysteresis
-- module is not loaded (unit isolation envs that stub it),
-- no strategic history is recorded, as before.
local function isStrategicSwitch(committed, candidate)
  local current = committed and committed.currentStep
  local cand = candidate and candidate.currentStep
  if current == nil or cand == nil then return false end
  local classify = FG.Hysteresis
    and FG.Hysteresis.ClassifySwitch
  if classify == nil then return false end
  return classify(current, cand) == "strategic"
end

-- Adapter proxy handed to State.Build (fix pass 7 Wave D): the
-- contract GetPartyState returns the member list, while State
-- consumes the partner record. The proxy routes State's partner
-- read to GetPartnerState and delegates every other method to
-- ApiCompat unchanged.
local stateAdapterProxy = nil
function Init.StateAdapter()
  if stateAdapterProxy ~= nil then return stateAdapterProxy end
  local proxy = {}
  proxy.GetPartyState = function()
    return FG.ApiCompat.GetPartnerState()
  end
  -- Party-session meta for State's regional-history fold
  -- (corrective pass 9, family V3; DR-R2-09): whether a
  -- partner session is currently admitted, answered from
  -- the session lifecycle itself, never from the partner
  -- record's presence. A session that is connecting,
  -- synced, stale or in stale fallback is admitted: a
  -- temporarily unavailable record is not a session end.
  -- Solo and the mismatch statuses are not admitted: a
  -- mismatch means no partner state was ever incorporated
  -- (and a live session's sync state was already cleared
  -- by the mismatch path), so solo accumulation may
  -- (re)start from empty there.
  proxy.GetPartySessionMeta = function()
    local session = Init.partySession
    if session == nil then return { admitted = false } end
    local st = session.status
    return { admitted = st == "connecting" or st == "synced"
      or st == "stale" or st == "stale_fallback" }
  end
  setmetatable(proxy, {
    __index = function(_, key) return FG.ApiCompat[key] end,
  })
  stateAdapterProxy = proxy
  return proxy
end

-- Horizon publisher enrichment (fix pass 7 Wave D): the Planner
-- emits autoAcceptAllowed = false on every step (the Milestone 1
-- blanket, from when no automation existed). The publisher, which
-- owns the committed horizon the automation layer reads, stamps
-- the real per-step value: true only for an Accept step whose
-- quest is not a dungeon quest (plan 1.5, A2).
local function enrichStepAutoAccept(step, unresolved)
  if step == nil then return end
  local quest = FG.Data and FG.Data.quests and FG.Data.quests[step.questId]
  step.pickupUnverified = step.stepKind == "Accept" and unresolved[step.questId] == true
  step.autoAcceptAllowed = step.stepKind == "Accept"
    and quest ~= nil and quest.dungeon_id == nil and not step.pickupUnverified
end

-- Commit a candidate horizon with exactly the bookkeeping a
-- commit inside Recompute performs. switchKind is the Hysteresis
-- kind for a switch-driven commit ("hard" or "soft"), or nil for
-- a cold start or forced commit, which record no switch timestamp
-- and no strategic history, as before.
local function commitCandidate(candidate, now, switchKind)
  if switchKind ~= nil then
    Init.switchTimestamps[#Init.switchTimestamps + 1] = now
    Init.lastSwitchAt = now
    if switchKind == "soft"
        and isStrategicSwitch(Init.committedHorizon, candidate) then
      Init.strategicSwitchTimestamps[#Init.strategicSwitchTimestamps + 1] = now
      Init.lastStrategicAt = now
    end
  end
  -- Horizon provenance (publication contract D14): the
  -- committed horizon records what it was priced from, the
  -- partner planning revision incorporated in the snapshot
  -- that priced it and that snapshot's per-source local
  -- generations. Receiver-local bookkeeping for audit and
  -- later diagnosis; no gate reads these fields, and the
  -- PLAN_COMMIT provenance (D18) quotes the same revision
  -- from the session's bookkeeping.
  local pricedSnap = Init.lastSnapshot
  if pricedSnap ~= nil then
    candidate.pricedPartnerRevision =
      pricedSnap.partner ~= nil
        and pricedSnap.partner.projectionRev or nil
    candidate.pricedLocalLogGeneration =
      pricedSnap.questLogGeneration
    candidate.pricedLocalCompletedGeneration =
      pricedSnap.completedGeneration
  end
  Init.committedHorizon = candidate
  Init.campUntil = candidate.camp and pricedSnap and pricedSnap.campBudget
    and math.min(pricedSnap.timeSeconds + pricedSnap.campBudget, candidate.camp.deadline or math.huge) or nil
  if candidate.itinerary then
    local cursor = candidate.itinerary
    local old = ForeverGuideCharDB.itinerary or {}
    ForeverGuideCharDB.itinerary = {key=cursor.key, index=cursor.index, replaced=cursor.replaced,
      skip=old.key == cursor.key and old.skip or nil}
  end
  Init.challengerHash = nil
  Init.challengerFirstSeenAt = nil
  Init.challengerStepKey = nil
  Init.challengerRecheckAt = nil
  local session = Init.partySession
  if session ~= nil and FG.PartySync ~= nil then
    FG.PartySync.BroadcastPlanCommit(session, Init.committedHorizon, now)
    if session.status == "stale" then
      -- The stale transition's own republishing commit is not a
      -- horizon change (fix pass 50, V5): without this exemption
      -- the forced recompute the STALE tick schedules consumed
      -- the one-change grace in the same tick, and the partner
      -- record the tick had just promised to keep was destroyed
      -- before the grace window began.
      if staleTransitionCommit then
        staleTransitionCommit = false
      else
        FG.PartySync.NoteHorizonChange(session)
      end
    end
  end
end

-- Step identity of a horizon (fix pass 60): the step sequence
-- reduced to the fields that say WHAT the plan does: quest,
-- objective, kind, assignee, zone, and target for the current
-- step and each next step, in order. estimatedSeconds, x, y,
-- why, and travelMethod are deliberately excluded: they reprice
-- under an unchanged route (one looted objective item, a few
-- yards of movement), and identity that moves with them made
-- the challenger clock and the proposal match reset on exactly
-- that churn. planHash keeps its full precision for every other
-- consumer. Init uses this identity for commitment and proposal
-- bookkeeping.
local function stepKey(step)
  if step == nil then return nil end
  if FG.Planner and FG.Planner.BlockKey then
    local key = FG.Planner.BlockKey(step)
    if key then return key end
  end
  -- A consolidated step is the quest's job at this place even
  -- when the picked objective or member list changes (fp63).
  local quest = tostring(step.questId)
  if step.consolidated then
    return quest .. ":objectives:" .. tostring(step.assignee)
      .. ":" .. tostring(step.zoneId)
  end
  return quest .. ":" .. tostring(step.objectiveIndex)
    .. ":" .. tostring(step.stepKind) .. ":" .. tostring(step.assignee)
    .. ":" .. tostring(step.zoneId) .. ":" .. tostring(step.targetName)
end

local function horizonStepKey(horizon)
  if horizon == nil or horizon.currentStep == nil then return nil end
  local parts = { stepKey(horizon.currentStep) }
  for _, step in ipairs(horizon.nextSteps or {}) do
    parts[#parts + 1] = stepKey(step)
  end
  return table.concat(parts, ";")
end

local function completedDuoTail(horizon, snap)
  if snap == nil or snap.partner == nil then return nil end
  local mine = snap.completedQuests or {}
  local theirs = snap.partner.completedQuests or {}
  local myName = snap.player and snap.player.name or nil
  local partnerName = snap.partner.name or nil
  -- Confidence carriage (corrective pass 5, DR-R4-09; H-13d):
  -- the truncation is a destructive use of completed evidence,
  -- so partner completion requires both snapshot freshness
  -- (partnerCompletedStatus == "trusted") and explicit source
  -- trust (partner.completedSrcStatus == "trusted"), refusing
  -- legacy metadata-less records just like resolveStepOwner.
  local localTrusted =
    ((snap.completedStatus) or "trusted") == "trusted"
  local partnerTrusted =
    snap.partnerCompletedStatus == "trusted"
    and snap.partner.completedSrcStatus == "trusted"
  for i, step in ipairs(horizon.nextSteps or {}) do
    local id, owner = step.questId, step.assignee
    if (myName ~= nil and myName ~= "" and owner == myName
          and mine[id] and localTrusted)
        or (partnerName ~= nil and partnerName ~= ""
          and owner == partnerName and theirs[id]
          and partnerTrusted)
        or (owner == "Both" and mine[id] and theirs[id]
          and localTrusted and partnerTrusted) then
      return i
    end
  end
end

local function retainHorizonPrefix(horizon, beforeIndex)
  local prefix = {}
  for k, v in pairs(horizon) do prefix[k] = v end
  prefix.nextSteps = {}
  for i = 1, beforeIndex - 1 do prefix.nextSteps[i] = horizon.nextSteps[i] end
  prefix.planHash = FG.Planner.HashHorizon(prefix)
  return prefix
end

-- Hydration gate (fix pass 60): how long after a fresh
-- entering-world the gate may still hold commits back while
-- waiting for the login inputs to be observed. Past this, the
-- current candidate commits anyway, so the guide is never
-- plan-less indefinitely on a client where one signal never
-- lands. Gate fix (fix pass 60): the valve releases only for a
-- candidate priced from a known zone (the caller passes that
-- verdict in). A position still resolving to an unknown zone
-- at valve time is the bogus login read itself, not a stuck
-- signal: the gate stays closed and the tick driver keeps the
-- recomputes coming until the position resolves.
local HYDRATION_COMMIT_TIMEOUT_SECONDS = 5

local function hydrationComplete(now, valveZoneKnown)
  if Init._hydrationDone then return true end
  -- Fix pass 61: never-armed is incomplete, not complete.
  -- fp60 returned true here, so any recompute that ran
  -- between ADDON_LOADED and the first fresh
  -- PLAYER_ENTERING_WORLD was ungated and could commit on
  -- unobserved inputs (audit Q1: ADDON_LOADED, an early
  -- event, the timer fires, and a cold candidate commits
  -- with no quest-log event and no position poll ever seen).
  -- The gate arms at the fresh entering-world; before that
  -- there is nothing a commit may stand on.
  if Init._hydrationArmedAt == nil then return false end
  if Init._hydrationQuestLog and Init._hydrationPosition
      and Init._hydrationHearth then
    Init._hydrationDone = true
    return true
  end
  if now ~= nil
      and (now - Init._hydrationArmedAt)
        >= HYDRATION_COMMIT_TIMEOUT_SECONDS
      and valveZoneKnown then
    Init._hydrationDone = true
    Init._hydrationValveFired = true
    return true
  end
  return false
end

local function updatePickupWarning(session, partner, presenceOnly)
  -- Fix pass 36 (cluster B): remember the warning that was up
  -- before this call so the missing-pickup sound cue below can
  -- fire only when a NEW warning appears, not while one merely
  -- persists across recomputes.
  local prevWarningQuestId = Init.lastPickupWarning
    and Init.lastPickupWarning.questId
  local eligible = Init.pickupEligibility
  if not eligible or not FG.PartySync.CheckMissingPickupWarning then return end
  local warning = FG.PartySync.CheckMissingPickupWarning(
    Init.lastSnapshot, partner, FG.Data, FG.Tuning, {
      session = session, horizon = Init.committedHorizon,
      eligibleLocal = eligible.eligibleLocal, eligiblePartner = eligible.eligiblePartner,
    })
  if warning then
    Init.lastPickupWarning = warning
  elseif not presenceOnly then
    local current = Init.lastPickupWarning
    local qid = current and current.questId
    local active = qid and partner and eligible.eligibleLocal[qid]
      and eligible.eligiblePartner and eligible.eligiblePartner[qid]
      and not (partner.completedQuests or {})[qid]
      and session.status == "synced"
    if active then
      local horizon = Init.committedHorizon
      active = horizon and FG.Automation ~= nil and FG.Automation.HorizonStep(qid, horizon) ~= nil
      for _, entry in ipairs(partner.questLog or {}) do
        if entry.questId == qid then active = false break end
      end
      local stillMyQuest = false
      for _, entry in ipairs(Init.lastSnapshot.questLog or {}) do
        if entry.questId == qid then stillMyQuest = true break end
      end
      active = active and stillMyQuest
    end
    if not active then Init.lastPickupWarning = nil end
  end
  local warningNow = Init.lastPickupWarning
  if warningNow ~= nil and warningNow.questId ~= nil
      and warningNow.questId ~= prevWarningQuestId
      and FG.SoundCues ~= nil
      and type(FG.SoundCues.Play) == "function" then
    FG.SoundCues.Play("missingPickup",
      "pickup:" .. tostring(warningNow.questId))
  end
end

-- The travel method THIS seat's approach was priced with
-- (corrective pass 9, V5 Stage F; DR-R4-11 publication):
-- on a shared step, step.travelMethod is the joint
-- (determining) seat's method, which is not evidence about
-- this seat's own approach: the determining seat's hearth
-- does not establish that this player should spend their
-- own stone, and the determining seat's ground price must
-- not withhold a stone this seat's own approach spent.
-- The Planner stamps each seat's own method on the step
-- (approachMethods, keyed by player name); publication
-- decisions about this seat's hearthstone read the seat's
-- own method, falling back to the joint method when the
-- step carries no per-seat stamp (every non-shared step,
-- and shared steps priced before the stamp existed).
local function stepOwnMethod(step, snap)
  local methods = step ~= nil and step.approachMethods
    or nil
  if type(methods) == "table" and snap ~= nil
      and snap.player ~= nil then
    local own = methods[snap.player.name]
    if own ~= nil then return own end
  end
  return step ~= nil and step.travelMethod or nil
end

-- Same-zone hearth composition (fix pass 45, intake 2.3): the
-- Planner prices a same-zone hearth in its leg pricing and
-- publishes the decision on step.travelMethod, but SolveRoute
-- cannot return one: its hearth rule requires the bind zone to
-- differ from the origin zone, and fix pass 39 R02 keeps the
-- same-zone contest out of the router's pricing. So when the
-- committed step's Planner decision is a same-zone hearth, the
-- published route is composed here from that decision, in the
-- shape a cross-zone hearth route already has (method
-- "hearth", one hearth leg from the player position to the
-- step destination, priced as the cast plus the walk from the
-- bind point at the router's ground factor), so Viewer
-- ResolveActions and ActionPrompt arm the hearth action with
-- no special case. Any other step keeps the SolveRoute result
-- untouched; nothing here re-prices the router's graph.
-- Fix pass 47: composition is additionally gated on the
-- stone still being usable in the current snapshot and on
-- the composed price still beating the router's answer by
-- the save threshold, both checked below; a held step whose
-- hearth went stale publishes the ground route instead.
local function composeSameZoneHearthRoute(fromPos, step, snap)
  local route = Init.activeRoute
  if route == nil or route.reachable ~= true then return end
  if stepOwnMethod(step, snap) ~= "hearth" then return end
  -- A spent hearthstone cannot carry the route (fix pass 47,
  -- follow-up review section 2): the Planner priced the
  -- decision while the stone was ready, and the committed
  -- step can outlive it, because Hysteresis holds an
  -- identical step ("current step unchanged") across the
  -- recompute the hearth itself triggers. Composition
  -- therefore re-checks the snapshot's hearth state under
  -- the Planner's own usability rule (plan line 411, at the
  -- Planner's hearth edge): the stone is
  -- present with a cooldown known to be 0. Fix pass 48 (Opus
  -- intake D3): the fix pass 47 form of this gate also
  -- admitted an UNKNOWN cooldown (nil), on a comment that
  -- misattributed the predicate to State.Build; State.Build
  -- documents the opposite (a nil cooldown never means
  -- available downstream), and the Planner's gate has always
  -- required == 0. An unreadable cooldown stands the gate
  -- down, like a spent stone.
  if snap.hearthAvailable ~= true then return end
  if snap.hearthCooldownSeconds ~= 0 then return end
  if fromPos == nil or fromPos.zoneId ~= step.zoneId then return end
  local hearth = snap.hearthstoneLocation
  if hearth == nil or hearth.zoneId ~= step.zoneId
      or hearth.x == nil or hearth.y == nil then return end
  if step.x == nil or step.y == nil then return end
  -- A route that already leads with a hearth leg (the router's
  -- own cross-zone answer) stands as returned.
  local firstLeg = route.activeLeg
    or (route.legs or {})[route.activeLegIndex or 1]
  if firstLeg ~= nil and firstLeg.kind == "hearth" then return end
  local tuning = FG.Tuning
  if tuning == nil
      or type(tuning.hearthCastSeconds) ~= "number"
      or type(tuning.groundFactorOpen) ~= "number"
      or type(tuning.groundSpeedYardsPerSecond) ~= "number" then
    return
  end
  if FG.Distance == nil or type(FG.Distance.Yards) ~= "function" then
    return
  end
  local dims = FG.Data and FG.Data.zones
    and FG.Data.zones.zone_dimensions
  local yards = FG.Distance.Yards(step.zoneId, hearth.x, hearth.y,
    step.x, step.y, dims, tuning)
  if yards == nil then return end
  local names = FG.Data and FG.Data.zones
    and FG.Data.zones.area_names
  local zoneName = (names and names[step.zoneId])
    or ("Zone " .. tostring(step.zoneId))
  -- The post-hearth walk prices at the traveller's effective
  -- ground speed (Gemini pass B, G10): the router's own model
  -- (TravelRouter.EffectiveGroundSpeed, the mount, form, and
  -- aspect tiers SolveRoute prices with), not the static base
  -- rate, so a mounted or formed player's valid same-zone
  -- hearth route is not rejected against a threshold the
  -- router never applied. The static tuning value remains
  -- the fallback when the router cannot answer, the same
  -- fallback shape Planner.effectiveGroundSpeed uses.
  local walkSpeed = tuning.groundSpeedYardsPerSecond
  if FG.TravelRouter ~= nil
      and type(FG.TravelRouter.EffectiveGroundSpeed) == "function" then
    local eff = FG.TravelRouter.EffectiveGroundSpeed(snap, tuning)
    if type(eff) == "number" and eff > 0 then walkSpeed = eff end
  end
  local rect = dims and dims[step.zoneId]
  local walk = rect and rect.walks and FG.Terrain.Seconds(rect, snap.player and snap.player.faction,
    hearth.x, hearth.y, step.x, step.y, walkSpeed, yards)
  local seconds = tuning.hearthCastSeconds + (walk or yards * tuning.groundFactorOpen / walkSpeed)
  -- The composition must still beat the router's ground
  -- answer by the save threshold (fix pass 47): a player who
  -- walked most of the way before this recompute landed
  -- keeps the ground route instead of a stone that no longer
  -- saves its threshold.
  if seconds + (tuning.hearthSaveThresholdSeconds or 0)
      > (route.totalSeconds or math.huge) then return end
  local leg = {
    kind = "hearth",
    fromZoneId = fromPos.zoneId, fromX = fromPos.x,
    fromY = fromPos.y,
    toZoneId = step.zoneId, toX = step.x, toY = step.y,
    seconds = seconds,
    label = "Use Hearthstone to " .. zoneName,
  }
  Init.activeRoute = {
    reachable = true,
    method = "hearth",
    totalSeconds = seconds,
    activeLegIndex = 1,
    activeLeg = leg,
    legs = { leg },
    summary = leg.label,
  }
end

-- Derive the travel route for one step against one
-- snapshot: the SolveRoute call, the same-zone hearth
-- composition, and the leg-stability hold, exactly the
-- derivation publishDerived used to perform inline. The
-- result is installed on Init.activeRoute as it is built
-- (the composition and the stabilizer work on the
-- installed route); callers that stage a derivation
-- before committing (stageRoute below) capture and
-- restore around it. Fallible: SolveRoute can raise, and
-- that is the point of staging it.
local function deriveRoute(snap, step)
  do
    local q = FG.Data and FG.Data.quests and FG.Data.quests[step.questId]
    -- A zone-level drop step (Council Pass 5 step 3) routes to
    -- its drop instance's entrance: the step itself carries no
    -- coordinate, so the route solves against the dungeon, the
    -- same shape a dungeon quest's own step publishes.
    local stepDungeonId = (q and q.dungeon_id)
      or (step and step.dropDungeonId)
    local fromPos = Init.lastPlayerPos or snap.player
    local prevRoute = Init.activeRoute
    -- Publication consumes the committed step's recorded
    -- hearth decision (corrective pass 4, P1 (B); DR-R3-02):
    -- the Planner priced this step, and when its price did
    -- not spend the hearthstone, the published route must
    -- not spend it either. The router's gate cannot see the
    -- whole-quest reservation the price embodies (the
    -- opportunity-cost guard, the chain leg the preserved
    -- stone serves), so a step not priced "hearth" is
    -- solved under a hearth-withheld copy of the snapshot,
    -- for both seats; a "hearth" step solves under the real
    -- snapshot as before. The shared snapshot is never
    -- mutated. This is a policy-selection change: no price
    -- is computed differently, only whose decision governs.
    -- Stage F (V5, DR-R4-11): the decision read here is
    -- THIS seat's own priced method (stepOwnMethod), not
    -- the joint method a shared step publishes: the joint
    -- price takes the later arrival and carries the
    -- determining seat's method, so reading it for this
    -- seat's stone both withheld a stone this seat's own
    -- approach spent (when the partner's longer non-hearth
    -- approach determined the joint price) and offered a
    -- stone this seat's approach deliberately preserved
    -- (when the partner's hearth determined it).
    local solveSnap = snap
    if stepOwnMethod(step, snap) ~= "hearth" then
      solveSnap = {}
      for k, v in pairs(snap) do solveSnap[k] = v end
      solveSnap.hearthAvailable = false
      if type(snap.partner) == "table" then
        local partnerCopy = {}
        for k, v in pairs(snap.partner) do
          partnerCopy[k] = v
        end
        partnerCopy.hearthAvailable = false
        solveSnap.partner = partnerCopy
      end
    end
    Init.activeRoute = FG.TravelRouter.SolveRoute(fromPos, {
      zoneId = step.zoneId,
      x = step.x,
      y = step.y,
      dungeonId = stepDungeonId,
      label = step.targetName,
    }, solveSnap, FG.Data, FG.Tuning, false, prevRoute)
    composeSameZoneHearthRoute(fromPos, step, snap)
    -- A solved route starts at leg 1. Advance it against the
    -- position it was solved from, as PollPosition does, so a
    -- recompute never rewinds a leg the poll already advanced
    -- (the Auberdine dock flip between "Head to" and "Take
    -- boat", docs/fix-route-leg-rewind.md).
    if FG.TravelRouter.ActiveWaypoint ~= nil then
      FG.TravelRouter.ActiveWaypoint(Init.activeRoute, fromPos)
    end
    -- Stateful leg stability (yoyo ordering pass, deep
    -- review R7): the derivation above is memoryless against
    -- the six-yard entry ring, so a player standing a few
    -- yards either side of a leg boundary flipped the
    -- published leg on every recompute. When the re-solved
    -- route is structurally identical to the previously
    -- published one, hold the published leg unless the
    -- player has genuinely travelled back beyond the exit
    -- ring; a structurally new route derives fresh.
    if FG.TravelRouter.StabilizeActiveLeg ~= nil then
      FG.TravelRouter.StabilizeActiveLeg(Init.activeRoute,
        prevRoute, fromPos, FG.Tuning)
    end
  end
end

-- Stage a route derivation without installing it
-- (corrective pass 5 closure, DR-R4-10 completed): the
-- derivation runs against the currently published route as
-- its stability predecessor, the derived route is captured,
-- and the published route is restored, so the caller can
-- commit first and install the staged route at the
-- commitment. On a derivation failure the published route
-- is restored untouched and the error is returned, so the
-- caller can abort the commitment with every prior product
-- (horizon, route, PLAN_COMMIT, build marker) unmoved.
local function stageRoute(snap, step)
  if step == nil or FG.TravelRouter == nil or snap == nil then
    return { route = nil }
  end
  local prevRoute = Init.activeRoute
  local ok, err = pcall(deriveRoute, snap, step)
  if not ok then
    Init.activeRoute = prevRoute
    return nil, err
  end
  local route = Init.activeRoute
  Init.activeRoute = prevRoute
  return { route = route }
end

-- The presentation half of publication: the party status
-- and the UI views over the committed horizon and the
-- installed route. Separately contained (publishDerived
-- pcalls it): a Viewer or panel exception is a display
-- failure, never a planning-state failure, and it must
-- not stop the remaining surfaces from publishing.
local function presentDerived()
  local snap = Init.lastSnapshot
  -- Each surface is contained SEPARATELY (pass 5 closure):
  -- one surface's exception neither corrupts planning
  -- state (the commitment and the route are already
  -- installed by the time presentation runs) nor stops
  -- the remaining surfaces from publishing. The first
  -- failure is re-raised at the end so publishDerived's
  -- containment records it exactly once.
  local firstErr = nil
  local function call(fn, ...)
    local ok, err = pcall(fn, ...)
    if not ok and firstErr == nil then firstErr = err end
  end
  if FG.PartyStatus then
    call(FG.PartyStatus.Update, Init.partySession, snap,
      Init.committedHorizon, Init.lastPickupWarning)
  end
  -- Fail-closed publication (corrective pass 6 closure,
  -- DR-R5-10; follow-up for the deferred paths): the card's
  -- action buttons and the action prompt are ONE
  -- publication generation, published through the shared
  -- paired sequence (presentActionPair, above
  -- PollPosition). The closure form gated the prompt's
  -- refresh on the card's synchronously, and a prompt
  -- refresh that faulted synchronously was followed by its
  -- disarm; Rowan's follow-up review showed the prompt's
  -- real writes do not fault synchronously at all, since
  -- they execute inside RunOutOfCombat's error-recording
  -- callback, and that in combat both surfaces execute
  -- later still, at queue drain. The paired sequence now
  -- opens a coordinator attempt whose resolution the
  -- surfaces report at execution time, so the guarantee
  -- covers those paths too; the synchronous gating is
  -- retained inside the sequence. The Viewer's failure
  -- still records as this cycle's first error, exactly as
  -- the shared call helper recorded it.
  presentActionPair(function(err)
    if firstErr == nil then firstErr = err end
  end)
  -- Fix pass 35: the starter alert refresh rides the recompute
  -- tail, so it always reads a fresh snapshot. Both of its
  -- trigger events (PLAYER_ENTERING_WORLD and
  -- BAG_UPDATE_DELAYED) already schedule a recompute, so no
  -- dedicated dispatcher branch is needed.
  if FG.StarterAlert and FG.StarterAlert.Refresh then
    call(FG.StarterAlert.Refresh)
  end
  if FG.MapPins then
    call(FG.MapPins.Update, Init.committedHorizon,
      Init.activeRoute)
  end
  if FG.DungeonPanel and FG.DungeonPanel.frame and FG.DungeonPanel.frame:IsShown() then
    call(FG.DungeonPanel.Refresh)
  end
  if FG.CleanupDrawer and FG.CleanupDrawer.frame and FG.CleanupDrawer.frame:IsShown() then
    call(FG.CleanupDrawer.Refresh)
  end
  -- Fix pass 17: the town-stop card decides its own visibility
  -- (it is hidden exactly when it has nothing to say), so it
  -- refreshes unconditionally here, unlike the panels above.
  if FG.TownStopPanel then call(FG.TownStopPanel.Refresh, true) end
  if FG.DeathSkip then call(FG.DeathSkip.OnPublished, Init, printMsg) end
  if firstErr ~= nil then error(firstErr) end
end

-- Publish the derived state from the committed horizon:
-- the travel route, then the UI views. Reads
-- Init.lastSnapshot and Init.lastPickupWarning, so a
-- caller that recomputes the pickup warning does so before
-- calling this. stagedRoute, when given, is a stageRoute
-- box whose derivation the caller already completed
-- BEFORE committing the horizon it belongs to (the
-- closure's atomicity rule): publication installs it
-- instead of deriving again, so nothing fallible stands
-- between the commitment and its route.
local function publishDerived(keepRoute, stagedRoute)
  local snap = Init.lastSnapshot
  local step = Init.committedHorizon
    and (Init.committedHorizon.currentStep or Init.committedHorizon.camp)
  if stagedRoute ~= nil then
    Init.activeRoute = stagedRoute.route
  elseif not keepRoute and step ~= nil
      and FG.TravelRouter ~= nil and snap ~= nil then
    deriveRoute(snap, step)
  elseif not keepRoute then
    Init.activeRoute = nil
  end
  local ok, err = pcall(presentDerived)
  if not ok then
    noteRuntimeError("Publish presentation", err)
  end
end

-- Objective-finish cue (fix pass 36, cluster B): when the
-- still-committed current step's quest had an unfinished
-- objective in the previous snapshot and is fully finished in
-- the new one (every objective finished, or the quest landed
-- in the completed set), play the stepComplete cue once for
-- that quest. Snapshot quest log entries carry objectives with
-- have / need / finished fields (State.Build copies them from
-- the adapter entry, fix pass 18 F11), and completedQuests is
-- the snapshot's completed set.
local function findQuestLogEntry(snap, questId)
  if type(snap) ~= "table" or type(snap.questLog) ~= "table" then
    return nil
  end
  for _, entry in ipairs(snap.questLog) do
    if type(entry) == "table" and entry.questId == questId then
      return entry
    end
  end
  return nil
end

local function maybeObjectiveFinishCue(prevSnap, snap)
  if prevSnap == nil or snap == nil then return end
  local prevStep = Init.committedHorizon
    and Init.committedHorizon.currentStep
  if prevStep == nil or prevStep.questId == nil then return end
  local qid = prevStep.questId
  local prevEntry = findQuestLogEntry(prevSnap, qid)
  if prevEntry == nil then return end
  local hadUnfinished = false
  for _, obj in ipairs(prevEntry.objectives or {}) do
    if type(obj) == "table" and obj.finished ~= true
        and (obj.have or 0) < (obj.need or 0) then
      hadUnfinished = true
      break
    end
  end
  if not hadUnfinished then return end
  local done = false
  local newEntry = findQuestLogEntry(snap, qid)
  if newEntry ~= nil and #(newEntry.objectives or {}) > 0 then
    done = true
    for _, obj in ipairs(newEntry.objectives or {}) do
      if type(obj) ~= "table"
          or not (obj.finished == true
            or (obj.have or 0) >= (obj.need or 0)) then
        done = false
        break
      end
    end
  end
  if not done and type(snap.completedQuests) == "table"
      and snap.completedQuests[qid] then
    done = true
  end
  if done and FG.SoundCues ~= nil
      and type(FG.SoundCues.Play) == "function" then
    FG.SoundCues.Play("stepComplete", "objfin:" .. tostring(qid))
  end
end

-- Shared owner resolution (round 3, W1, W2, C1, C2). ONE
-- resolver serves both destructive consumers in the
-- recompute below: the abandonment tracker and the
-- Hysteresis verdict facts. Neither path infers ownership
-- independently ever again. Ownership is a property of
-- the committed step alone, stated explicitly in five
-- states: "nil" (no assignee), "both" (shared), "local",
-- "partner", and "unknown" (an assignee that cannot be
-- classified because the local player's own name is
-- unreadable). Record existence never enters the ownership
-- determination: a partner-owned step is partner-owned
-- whether or not a partner record is present, and when the
-- record is missing or its name does not match the
-- assignee, the owner observation is UNAVAILABLE and no
-- local evidence is substituted for it, ever.
-- Evidence and destructive trust resolve separately from
-- ownership, per source (C2): frame freshness may support
-- ordinary planning, but a destructive verdict, for the
-- log source and the completed source alike, requires an
-- actual trusted source observation carrying its
-- generation. For a partner source that means the
-- record's source generation is present, its carried
-- status is trusted, and the snapshot's freshness stamp
-- for that source is trusted (a distinct observation, not
-- a re-consumption). For a local source it means the
-- snapshot's own per-source trust verdicts, the round 1
-- and 2 rule. The result carries everything both consumers
-- need: the owner's log and completed set (nil when
-- unavailable), the tracker status and observation
-- generation, and the two verdict trust booleans.
local function resolveStepOwner(snap, step)
  local assignee = step ~= nil and step.assignee or nil
  local playerName = snap ~= nil and snap.player ~= nil
    and snap.player.name or nil
  local state
  if assignee == nil then
    state = "nil"
  elseif assignee == "Both" then
    state = "both"
  elseif assignee == "" or playerName == nil or playerName == "" then
    state = "unknown"
  elseif assignee == playerName then
    state = "local"
  else
    state = "partner"
  end
  local res = {
    state = state,
    assignee = assignee,
    partnerOwned = state == "partner",
    recordMatches = false,
    record = nil,
    log = nil,
    completed = nil,
    logGeneration = nil,
    trackerStatus = "unavailable",
    candidateFactsTrusted = false,
    ownerCompletedTrusted = false,
    modesTrusted = false,
  }
  if state == "partner" then
    local record = snap ~= nil and snap.partner or nil
    if record ~= nil and record.name == assignee then
      res.recordMatches = true
      res.record = record
      res.log = record.questLog
      res.completed = record.completedQuests or {}
      local logHasMeta = record.logSrcGen ~= nil
      local compHasMeta = record.completedSrcGen ~= nil
      local logDestructive = logHasMeta
        and record.logSrcStatus == "trusted"
        and snap.partnerLogStatus == "trusted"
      local compDestructive = compHasMeta
        and record.completedSrcStatus == "trusted"
        and snap.partnerCompletedStatus == "trusted"
      res.candidateFactsTrusted = logDestructive == true
      res.ownerCompletedTrusted = compDestructive == true
      res.modesTrusted = (record.buildMismatch ~= true)
        and (record.logSrcStatus ~= "degraded")
        and (snap.partnerLogStatus ~= "degraded")
      if logHasMeta then
        res.logGeneration = tostring(record.logSrcSession)
          .. ":" .. tostring(record.logSrcGen)
      end
      if logDestructive then
        res.trackerStatus = "trusted"
      elseif not logHasMeta then
        res.trackerStatus = "unavailable"
      elseif record.logSrcStatus ~= "trusted" then
        res.trackerStatus = record.logSrcStatus or "unavailable"
      else
        res.trackerStatus = snap.partnerLogStatus or "unavailable"
      end
    end
    return res
  end
  if state == "unknown" then
    return res
  end
  -- "nil", "both", and "local": the local seat's evidence,
  -- judged on the local sources, the same rule in reverse
  -- (Rowan's Q3 table): local trust never substitutes for
  -- partner trust, and partner trust is never required for
  -- a locally owned step.
  res.log = snap ~= nil and snap.questLog or nil
  res.completed = snap ~= nil and snap.completedQuests or {}
  res.logGeneration = snap ~= nil and snap.questLogGeneration
    or nil
  res.trackerStatus = snap ~= nil and snap.questLogStatus
    or "trusted"
  res.candidateFactsTrusted =
    ((snap ~= nil and snap.questLogStatus) or "trusted") == "trusted"
    and ((snap ~= nil and snap.completedStatus) or "trusted")
      == "trusted"
    and (snap == nil or snap.partnerLogStatus ~= "degraded")
  res.ownerCompletedTrusted =
    ((snap ~= nil and snap.completedStatus) or "trusted") == "trusted"
  res.modesTrusted =
    ((snap ~= nil and snap.questLogStatus) or "trusted") ~= "degraded"
    and ((snap ~= nil and snap.completedStatus) or "trusted") ~= "degraded"
  return res
end

-- Recompute body (fix pass 30, L5-04): Init.Recompute below is a
-- pcall boundary around this function. The body used to run bare
-- from the event dispatcher, so a deterministic error in one
-- module froze the visible plan at the same point on every later
-- recompute, with nothing printed or recorded.
-- Observed fact change classification (corrective pass 8,
-- P8-10; wording corrected in the Pass 8 closure): the
-- difference between the previous snapshot and the fresh one
-- the normal path just built, in a fixed precedence order.
-- This is the observed fact change, NOT the trigger that
-- requested the recomputation: the trigger is recorded
-- separately in Init.Recompute from the entry path's force
-- flag, and where the entry path does not preserve the
-- initiator it is reported as unknown. Sets compare as sets;
-- the quest log compares by quest id, status, and objective
-- progress. Returns one bounded string.
local function diagSetDiffers(a, b)
  if a == b then return false end
  if type(a) ~= "table" or type(b) ~= "table" then return true end
  for k in pairs(a) do if not b[k] then return true end end
  for k in pairs(b) do if not a[k] then return true end end
  return false
end

local function diagLogSignature(log)
  if type(log) ~= "table" then return "" end
  local parts = {}
  for i = 1, #log do
    local e = log[i]
    if type(e) == "table" then
      local obj = {}
      for j = 1, #(e.objectives or {}) do
        local o = e.objectives[j]
        obj[#obj + 1] = tostring(o and o.have) .. "/"
          .. tostring(o and o.need) .. ":"
          .. tostring(o and o.finished == true)
      end
      parts[#parts + 1] = tostring(e.questId) .. ":"
        .. tostring(e.readyToTurnIn == true) .. ":"
        .. tostring(e.isFailed == true) .. ":"
        .. tostring(e.status) .. ":" .. table.concat(obj, ",")
    end
  end
  table.sort(parts)
  return table.concat(parts, "|")
end

local function diagClassifyRecompute(prevSnap, snap, forceHard)
  if prevSnap == nil then return "initial snapshot build" end
  if forceHard == "partner refresh" then return "partner refresh" end
  local prevPartner = prevSnap.partner
  local partner = snap.partner
  if (prevPartner == nil) ~= (partner == nil) then
    return "partner joined or left"
  end
  if partner ~= nil and prevPartner ~= nil then
    if diagSetDiffers(prevPartner.completedQuests,
        partner.completedQuests)
        or diagLogSignature(prevPartner.questLog)
          ~= diagLogSignature(partner.questLog) then
      return "partner quest facts changed"
    end
    if (prevPartner.zoneId ~= partner.zoneId)
        or (prevPartner.level ~= partner.level) then
      return "partner position or level changed"
    end
  end
  if diagSetDiffers(prevSnap.completedQuests, snap.completedQuests) then
    return "quest completed or history changed"
  end
  if diagLogSignature(prevSnap.questLog)
      ~= diagLogSignature(snap.questLog) then
    return "quest log changed"
  end
  local pp, sp = prevSnap.player or {}, snap.player or {}
  if pp.level ~= sp.level then return "level changed" end
  if diagSetDiffers(prevSnap.flightPaths, snap.flightPaths) then
    return "flight path learned"
  end
  if diagSetDiffers(prevSnap.knownSpells, snap.knownSpells) then
    return "spellbook changed"
  end
  local ph, sh = prevSnap.hearthstoneLocation, snap.hearthstoneLocation
  if (ph == nil) ~= (sh == nil) or (ph ~= nil and sh ~= nil
      and (ph.zoneId ~= sh.zoneId or ph.x ~= sh.x or ph.y ~= sh.y))
      or prevSnap.hearthCooldownSeconds ~= snap.hearthCooldownSeconds then
    return "hearth state changed"
  end
  if pp.zoneId ~= sp.zoneId then return "zone changed" end
  if pp.x ~= sp.x or pp.y ~= sp.y then return "position moved" end
  if snap.stateVersion == prevSnap.stateVersion then
    if forceHard == true then
      return "forced recompute, facts unchanged"
    end
    return "recompute, facts unchanged"
  end
  return "state version advanced"
end

function Init.DiagClassifyRecompute(prevSnap, snap, forceHard)
  return diagClassifyRecompute(prevSnap, snap, forceHard)
end

local function recomputeInner(forceHard)
  reevaluateQueued = false
  reevaluateFromTurnIn = false
  if not initialized or FG.State == nil or FG.Eligibility == nil
      or FG.Planner == nil or FG.Hysteresis == nil or FG.ApiCompat == nil then
    return
  end
  -- The stale transition's scheduled recompute (fix pass 50,
  -- V5): the marker the tick set is consumed here, so exactly
  -- the commits of this recompute carry the exemption.
  if Init._staleTransitionPending then
    Init._staleTransitionPending = nil
    staleTransitionCommit = true
  end

  local session = ensurePartySession()
  if session ~= nil then
    local ldr = FG.ApiCompat.GetPartyLeaderName()
    if ldr ~= nil then
      session.partyLeaderName = FG.PartySync.StripRealm(ldr)
      FG.PartySync.UpdateLeader(session)
    end
  end
  local partnerState = session and session.partnerState or nil
  -- Planning gate (fix pass 50, V7): while a handshake is in
  -- flight the session's partner record is the HELLO skeleton
  -- (empty completed set and quest log), and planning from it
  -- treats the partner as having done nothing, so the pair could
  -- be routed onto quests the partner already completed. Until
  -- the first SNAPSHOT lands and the session reports synced, the
  -- record does not feed planning, the warning frontier, or the
  -- warning: the pair plans solo for the length of the handshake.
  -- The stale path below is untouched: a stale record is a full
  -- reconciled record, kept by design.
  local planningPartner = partnerState
  if session ~= nil and session.status == "connecting" then
    planningPartner = nil
  end
  if session ~= nil and session.status == "stale" and planningPartner ~= nil then
    -- Stale partner (plan 1.7 timeouts): the record is kept for the last
    -- reconciled plan, but the partner position stops feeding consumers.
    local stripped = {}
    for k, v in pairs(planningPartner) do stripped[k] = v end
    stripped.zoneId = nil
    stripped.x = nil
    stripped.y = nil
    FG.ApiCompat.SetPartnerState(stripped)
  else
    FG.ApiCompat.SetPartnerState(planningPartner)
  end

  local prevSnap = Init.lastSnapshot
  local snap, snapErr = FG.State.Build(
    Init.StateAdapter(), prevSnap, FG.Data, FG.Tuning)
  if snap == nil then
    -- Failed first build (fix pass 30, L5-04): the error used to
    -- be discarded here (snapErr was never read), so a build that
    -- could never succeed failed silently forever.
    if snapErr ~= nil then noteRuntimeError("State build", snapErr) end
    return
  end
  if snapErr ~= nil then
    -- Build failed and State returned the previous snapshot with
    -- the error attached (fix pass 30): surface the failure and
    -- stop. Falling through would stamp the stale snapshot as
    -- current and republish the stale plan through the no-change
    -- early return below, invisibly; the committed horizon stays
    -- exactly as it was and the next event retries the build.
    noteRuntimeError("State build", snapErr)
    return
  end
  if FG.Eligibility and FG.Eligibility.ForFaction and snap.player then
    FG.Data = FG.Eligibility.ForFaction(FG.Data, snap.player.faction)
  end
  -- A commitment can only be replaced by a candidate priced from a
  -- valid position. The cold-start guard below does not protect an
  -- existing horizon: a transient continent read can yield an empty
  -- candidate, which Hysteresis correctly treats as a hard switch.
  -- Refuse that generation before publishing its facts. Retain the
  -- prior snapshot, route, and explicit recompute intent; retry on the
  -- normal tick when the position becomes usable. For synced duo the
  -- priced position is the transmitted baseline, not the live read.
  -- Both must be trustworthy: SendDelta also sends the live snapshot's
  -- position, bypassing the known-zone check in PollPosition.
  local sentPlanPos = session ~= nil and session.status == "synced"
    and session.lastSentRecord or nil
  if sentPlanPos ~= nil and (sentPlanPos.zoneId == nil
      or sentPlanPos.x == nil or sentPlanPos.y == nil) then
    sentPlanPos = nil
  end
  local positionDefaulted = false
  if type(snap.defaultsApplied) == "table" then
    for i = 1, #snap.defaultsApplied do
      if snap.defaultsApplied[i] == "position" then
        positionDefaulted = true
        break
      end
    end
  end
  local pricedPlayer = sentPlanPos or snap.player
  if Init.committedHorizon ~= nil
      and (positionDefaulted
        or not snapshotZoneKnown(snap.player and snap.player.zoneId)
        or not snapshotZoneKnown(pricedPlayer and pricedPlayer.zoneId)) then
    -- Preserve Qualification A chain break (regionalHistory current = nil)
    -- on the retained snapshot so a skipped unknown-zone build cannot let
    -- the next known-zone build claim a continuous regional transition.
    if prevSnap ~= nil and type(prevSnap.regionalHistory) == "table"
        and type(prevSnap.regionalHistory["local"]) == "table"
        and type(snap.regionalHistory) == "table"
        and type(snap.regionalHistory["local"]) == "table"
        and snap.regionalHistory["local"].current == nil then
      prevSnap.regionalHistory["local"].current = nil
    end
    Init._positionCommitRetry = true
    if forceHard == true or not Init._positionCommitForce then
      Init._positionCommitForce = forceHard
    end
    if staleTransitionCommit then Init._staleTransitionPending = true end
    return
  end
  if Init._positionCommitRetry then
    if forceHard ~= true then
      forceHard = Init._positionCommitForce or forceHard
    end
    Init._positionCommitRetry = nil
    Init._positionCommitForce = nil
  end
  -- Completed pins prune (fix pass 62): a pin on a quest the
  -- player has completed can never be planned again, so it is
  -- removed from the persisted pin set here, at recompute
  -- time, and the fresh snapshot's pin list is rewritten to
  -- the pruned list. The removal then propagates through the
  -- same pin delta path a manual unpin takes (the SendDelta
  -- diff further down reads this snapshot's pins against the
  -- previous one), which is the only sync traffic it causes.
  -- Local maintenance only: no undo entry is recorded, and a
  -- pin on any uncompleted quest is left exactly as it was.
  if snap.completedQuests ~= nil and ForeverGuideCharDB ~= nil
      and type(ForeverGuideCharDB.pinnedStops) == "table" then
    local keptPins = {}
    local prunedAny = false
    for i = 1, #ForeverGuideCharDB.pinnedStops do
      local pinQid = ForeverGuideCharDB.pinnedStops[i]
      if snap.completedQuests[pinQid] then
        prunedAny = true
      else
        keptPins[#keptPins + 1] = pinQid
      end
    end
    if prunedAny then
      ForeverGuideCharDB.pinnedStops = keptPins
      local snapPins = {}
      for i = 1, #keptPins do snapPins[i] = keptPins[i] end
      snap.pinnedStops = snapPins
    end
  end
  -- Committed horizon threading (fix pass 9, F16): State.Build's
  -- own committed-horizon copy reads the previous snapshot, a
  -- carrier no live path populates. Init owns
  -- Init.committedHorizon (it is assigned on commit below), so
  -- Init stamps it onto the fresh snapshot here, before the
  -- snapshot is stored or planned from, and the Planner hub
  -- rule sees the prior commitment. (The Build call above now
  -- passes the shipped data and tuning as its third and fourth
  -- arguments, corrective pass 9 V3, for the regional-history
  -- fold; the threading here is unchanged.)
  snap.committedHorizon = Init.committedHorizon
  if FG.RoutePlan and not ForeverGuideCharDB.itineraryOff and not snap.partner
      and (not session or session.status == "solo")
      and FG.ApiCompat.GetGroupMemberCount and FG.ApiCompat.GetGroupMemberCount() == 0
      and not FG.ApiCompat.IsInDungeonInstance() then
    snap.itinerary = ForeverGuideCharDB.itinerary or {}
  end
  local campBudget = FG.Camps and FG.Camps.Budget(Init.campClock, snap.timeSeconds,
    Init.committedHorizon and Init.committedHorizon.camp, snap.player.level)
  if Init.campSeconds and not snap.partner and (not session or session.status == "solo")
      and FG.ApiCompat.GetGroupMemberCount and FG.ApiCompat.GetGroupMemberCount() == 0
      and not (FG.ApiCompat.IsPlayerDeadOrGhost and FG.ApiCompat.IsPlayerDeadOrGhost())
      and not FG.ApiCompat.IsInDungeonInstance() then
    snap.campSeconds = Init.campSeconds
    snap.campFallbackOnly = Init.campFallbackOnly
    snap.campBudget = campBudget
  end
  -- Wave D snapshot fields the State builder does not own: the
  -- planned-only automation setting and the live A8
  -- discrepancy holds. Completed-history partiality is NOT
  -- stamped here anymore (Corrective Pass 1 closure,
  -- DR-R4-12-A): State.Build reads it from the adapter's
  -- completed-history meta at build time and the snapshot
  -- carries it as its own field, so the value State's
  -- version equality compares is the value the snapshot
  -- carries, with no post-build stamp that could disagree.
  -- The post-build stamp this replaces was the defect: the
  -- flip landed on the snapshot only after the equality
  -- gate had already judged the build unchanged.
  snap.autoAcceptPlannedOnly =
    ForeverGuideDB.autoAcceptPlannedOnly ~= false
  if Init.captureStore ~= nil and FG.Capture ~= nil
      and FG.Automation ~= nil and FG.Automation.FactsKey then
    local holds = {}
    local inLog = {}
    for _, e in ipairs(snap.questLog or {}) do inLog[e.questId] = true end
    for _, disc in ipairs(Init.captureStore.discrepancies or {}) do
      if disc.factsKey ~= nil
          and not (snap.completedQuests or {})[disc.questId]
          and not inLog[disc.questId] then
        holds[disc.questId] = {
          questId = disc.questId, factsKey = disc.factsKey,
        }
      end
    end
    snap.a8Discrepancies = holds
  end
  -- The observed fact change (P8-10): the classifier's verdict
  -- on this snapshot against the previous one. The trigger is
  -- recorded in Init.Recompute; the two are not interchangeable.
  Init.diagLastRecomputeReason =
    diagClassifyRecompute(prevSnap, snap, forceHard)
  Init.lastSnapshot = snap
  Init.lastPlayerPos = snap.player
  -- Hydration signal (fix pass 60): reaching this line means
  -- State.Build returned a fresh snapshot with no error. Fix
  -- pass 61: the signal is set only when the snapshot's
  -- hearth fields were actually read from the client. fp60
  -- set it on any successful build, but State.Build fills
  -- missing hearth fields with defaults, so a build that
  -- never saw a real bind or hearth read completed the gate
  -- on fabricated values. State now stamps hearthWasRead on
  -- the snapshot (the bind location was supplied and neither
  -- hearth field had to be defaulted), and only that stamp
  -- trips the signal.
  if snap.hearthWasRead then
    Init._hydrationHearth = true
  end
  -- First snapshot (fix pass 24, F08): a roster event that landed
  -- before any snapshot existed could not pair (StartHandshake
  -- needs a snapshot), and nothing retried it afterwards, so a
  -- saved duo sat in Solo until an unrelated roster change. The
  -- moment the first snapshot exists, re-run the saved-partner
  -- reconciliation the roster handler attempted.
  if prevSnap == nil then
    reconcileSavedPartner(session)
  end

  -- Handshake window (fix pass 50, V7): while a duo handshake
  -- is in flight the partner's facts are not yet known, so no
  -- plan is committed at all. Planning solo for the length of
  -- the window would commit a route the completed handshake
  -- immediately contradicts (and planning duo would have to use
  -- the HELLO skeleton, the original defect); the honest state
  -- is the one the status line already reports, Connecting, with
  -- the previously committed plan (or none, at cold start) left
  -- exactly as it was. Planning resumes on the recompute the
  -- completed handshake schedules, and the window is bounded by
  -- the connecting stale timeout in PartySync.Tick, after which
  -- the stale and solo paths plan again. The snapshot above is
  -- still stored, so the first post-handshake recompute plans
  -- from current facts.
  if session ~= nil and session.status == "connecting" then
    publishDerived(true)
    return
  end

  if FG.Recorder and Init.captureStore then
    FG.Recorder.Observe(Init.recorder, Init.captureStore, snap, FG.Data)
  end

  -- Yoyo fix: confirm the log absence observation behind
  -- Hysteresis's "current step abandoned" verdict before it
  -- may fire. The verdict trusts one snapshot's log set: an
  -- in-log step's quest vanishing reads as abandoned. A
  -- degraded read makes that condition true spuriously (the
  -- flipping session's probe capture recorded the client's
  -- quest log surface returning an empty log for a whole
  -- session), and on the base code one such read
  -- hard-switched the committed plan to whatever the degraded
  -- snapshot planned. The observation is therefore tracked
  -- here, on every recompute that stores a snapshot, against
  -- the step owner's log (the partner record's log for a
  -- partner-owned step, the same relativization the verdict
  -- facts use below): the absence must hold for the same
  -- committed step across hardInvalidationConfirmReads
  -- recomputes before the verdict may fire. A real abandon
  -- persists and confirms on the next recompute; a torn read
  -- never gets to commit. The Accept presence verdict is not
  -- gated: omission cannot fabricate a quest's presence, and
  -- that presence is corroborated by the same snapshot's
  -- frontier (see the Hysteresis header). The
  -- tracking sits above the no-change early return because
  -- that return is itself a recompute that observed the same
  -- facts, and the recompute on which confirmation lands
  -- bypasses the return, so a confirmed invalidation is
  -- evaluated at once instead of waiting for an unrelated
  -- fact change.
  -- Trust boundary (deep review 2026-11-28, R1): counting
  -- alone was not enough, because two consecutive degraded
  -- reads satisfied the count and displaced the plan
  -- permanently (the lens 7 glitch reproduction). The
  -- tracking below therefore counts only trustworthy
  -- observations, identified per source by the snapshot's
  -- trust stamps, and counts each distinct observation once:
  -- an untrusted observation never advances the counter, and
  -- a re-consumed observation is not a second confirmation.
  local logTrustConfirmed = false
  local trustBypass = false
  do
    local step = Init.committedHorizon
      and Init.committedHorizon.currentStep
    if step ~= nil then
      -- Owner resolution is shared (round 3, W1, C1):
      -- resolveStepOwner above states the ownership from
      -- the step's assignee alone and resolves the owner's
      -- evidence and destructive trust per source. The
      -- tracker consumes that one result here; the verdict
      -- facts further down consume the same function, so
      -- the two destructive paths can never again disagree
      -- about whose observation they are judging. The
      -- partner cases the resolver encodes, for the record:
      -- a matching record carrying source metadata judges
      -- on the sender's source generation scoped to the
      -- remote session (round 2, V6), refined by the
      -- snapshot's freshness stamp; a matching record
      -- WITHOUT source metadata (an older protocol 6 peer)
      -- is unavailable for destructive confirmation (Rowan
      -- Q2), because the applied-frame identity and the
      -- stateVersion are delivery and rebuild bookkeeping,
      -- never observation identities; a missing or
      -- mismatched record (B8) is unavailable, and the
      -- local log is never fallback evidence for a
      -- partner-owned step.
      local ownerRes = resolveStepOwner(snap, step)
      local ownerLog = ownerRes.log
      local ownerStatus = ownerRes.trackerStatus
      local ownerGeneration = ownerRes.logGeneration
      local present = false
      for _, e in ipairs(ownerLog or {}) do
        if e.questId == step.questId then present = true break end
      end
      -- Only the absence condition is tracked: it is the one
      -- a degraded (omission) read can fabricate. The Accept
      -- presence verdict is not gated (see Hysteresis), so an
      -- Accept step needs no mark.
      local condition = false
      if step.stepKind == "TurnIn" or step.stepKind == "Kill"
          or step.stepKind == "Collect" or step.stepKind == "Interact"
          or step.stepKind == "Use" or step.stepKind == "Explore" then
        condition = not present
      end
      if condition and ownerStatus ~= "trusted" then
        -- An untrusted observation of absence: the committed
        -- plan is left untouched and the counter does not
        -- move. With last-known-good preservation in State
        -- the quest usually still reads present here, so this
        -- branch is the second wall, not the only one.
        logTrustConfirmed = false
      elseif condition then
        local key = tostring(Init.committedHorizon.planHash) .. "|"
          .. tostring(step.questId) .. "|" .. tostring(step.stepKind)
        local mark = Init._logTrustMark
        if mark == nil or mark.key ~= key then
          mark = { key = key, count = 0, confirmed = false,
            lastGeneration = nil }
          Init._logTrustMark = mark
        end
        local distinct = ownerGeneration == nil
          or mark.lastGeneration ~= ownerGeneration
        if distinct then
          mark.count = mark.count + 1
          mark.lastGeneration = ownerGeneration
        end
        logTrustConfirmed = mark.count
          >= (FG.Tuning.hardInvalidationConfirmReads or 2)
        if logTrustConfirmed and not mark.confirmed then
          mark.confirmed = true
          trustBypass = true
        end
      else
        Init._logTrustMark = nil
      end
    end
  end

  -- Fix pass 11 (Item C, runtime intake 3b): no-change early
  -- return. State.Build increments stateVersion only when a game
  -- fact actually changes, so a fresh snapshot whose stateVersion
  -- equals the previous snapshot's proves every fact the Planner
  -- and Eligibility read is unchanged: completed set, quest log
  -- (objectives and ready flags), level, position, professions,
  -- reputations, spells, hearth state, flight paths, dungeon
  -- modes, run intent, pins, skips, partner record, and data and
  -- tuning versions. With a horizon already committed, planning
  -- again could only reproduce it, so BuildFrontier and
  -- Planner.Plan are skipped. The guard sits here, after the
  -- work that is NOT a pure function of those facts:
  --   - PartySync leader refresh and the stale partner strip ran
  --     at the top, before State.Build. UpdateLeader can set
  --     session.needsPlanCommit (leader failover), a session fact
  --     stateVersion never sees, so the failover broadcast below
  --     still runs on this path.
  --   - The snapshot stamps above (committedHorizon,
  --     autoAcceptPlannedOnly, completed-history meta, and the A8
  --     discrepancy holds) already landed on Init.lastSnapshot.
  --     The A8 holds matter most: Capture.RecordDiscrepancy can
  --     add a discrepancy between recomputes (a QUEST_DETAIL
  --     rejection) with no game fact changing, and Automation
  --     reads the holds from the stored snapshot, so stamping
  --     before the guard keeps a fresh hold live.
  --   - Recorder.Observe above already ran: it diffs the quest
  --     log against its own previous snapshot for Capture, work
  --     keyed to the recorder, not to the plan.
  -- What this path deliberately does NOT run, and why each is
  -- provably a no-op or safely deferred on unchanged facts:
  --   - Dungeon run proposals: BuildRunProposals is a pure
  --     function of dungeonModes, runIntent, completed set, and
  --     quest log (all stateVersion facts) over static Data, so
  --     Init.dungeonProposals already holds its exact output.
  --     Pet suggestions join that list: BuildSuggestions is a
  --     pure function of stateVersion facts (pet state is one
  --     since fix pass 14 put it in the State equality chain),
  --     the committed horizon, static Data, and the persisted
  --     dismissed set, so Init.petSuggestions already holds its
  --     exact output too.
  --   - Missing-pickup warning: its inputs are the two frontier
  --     eligible sets (pure functions of the same unchanged
  --     facts), the committed horizon, and the partner position
  --     (inside the partner record, so unchanged; the position
  --     history recorder only refreshes a timestamp on a repeat
  --     position). Init.lastPickupWarning already holds its
  --     exact output, and publishDerived below re-publishes it.
  --   - Proposal and Hysteresis bookkeeping: prevPinnedStops is
  --     not advanced (the next full recompute derives the
  --     previous pin set from the previous snapshot directly,
  --     and this snapshot's pins equal it), prevInstanceState is
  --     not advanced (an instance flip that somehow changed no
  --     snapshot fact stays visible as a transition to the next
  --     full recompute instead of being consumed unseen), and
  --     the challenger stamps are left alone so challenger
  --     duration keeps accruing from its first improvement.
  --   - PartySync.SendDelta DOES run below: its diff covers only
  --     stateVersion facts, so on unchanged facts it emits no
  --     frames, except when session.lastSentSnapshot is nil
  --     (sync state cleared since the last send), where it sends
  --     the full snapshot a fresh peer still needs. That case is
  --     session state, invisible to stateVersion, so the call is
  --     kept rather than assumed away.
  --   - publishDerived DOES run below: PartyStatus.Update is its
  --     only caller path, and the GROUP_ROSTER_UPDATE pairing
  --     offer (offerPartnerName set, then scheduleRecompute(false))
  --     changes no snapshot fact, so the offer renders only
  --     because this path still publishes.
  -- Challenger bypass: when the last full recompute left a
  -- challenger standing (a candidate whose step identity
  -- differs from the committed plan's; fix pass 60 keys this on
  -- the step key, where the pre-pass rule compared planHash),
  -- Hysteresis time gates (committed dwell, the challenger
  -- window, the strategic interval, the switch rate windows) can
  -- mature on time alone, with no fact change. Skipping those
  -- recomputes would stall the challenger until the next fact
  -- change, so the guard requires challengerStepKey to be nil
  -- (the last candidate seen WAS the committed plan in step
  -- terms, the case with nothing maturing).
  -- Yoyo fix bypass: the recompute on which a log presence
  -- observation confirms (trustBypass, tracked above) also
  -- falls through, for the same reason: a confirmed hard
  -- invalidation matures on the confirmation clock, not on a
  -- fact change, and skipping it would hold a plan the player
  -- has genuinely finished or abandoned until they move.
  -- Forced recomputes (forceHard) always bypass: every direct
  -- caller passes true (ToggleSkip, TogglePin, ClearPinsAndSkips,
  -- SetDungeonMode, ToggleDungeonIntent, /fg planned, which
  -- flips autoAcceptPlannedOnly, a setting stateVersion does not
  -- cover, and /fg solo), as do the hard scheduleRecompute paths
  -- (party SNAPSHOT, DELTA, BYE, VERSION_MISMATCH, PROTOCOL_MISMATCH
  -- and HELLO frames, roster disconnects, and the PartySync stale tick),
  -- because the hard flag already accumulated through
  -- scheduleRecompute upgrades.
  if not forceHard and prevSnap ~= nil
      and snap.campSeconds == prevSnap.campSeconds
      -- A single kill can pay for a trip inside one normal XP bucket.
      and not (Init.committedHorizon and Init.committedHorizon.camp
        and snap.player.xp ~= prevSnap.player.xp)
      and snap.stateVersion == prevSnap.stateVersion
      and Init.lastBuiltStateVersion == snap.stateVersion
      and Init.committedHorizon ~= nil
      and Init.challengerStepKey == nil
      and not trustBypass then
    if session ~= nil then
      local nowEarly = snap.timeSeconds
        or FG.ApiCompat.GetTimeSeconds()
      if session.needsPlanCommit then
        FG.PartySync.BroadcastPlanCommit(
          session, Init.committedHorizon, nowEarly)
      end
      FG.PartySync.SendDelta(session, snap, nowEarly)
    end
    publishDerived(true)
    return
  end

  -- Plan-agreement position (fix pass 50, V6): the plan hash
  -- prices travel from each seat's position, and the only
  -- position both clients hold identically for a seat is the
  -- last one that seat transmitted. The partner seat is already
  -- priced from its record (transmitted positions only), but the
  -- local seat was priced from the live position, so any move
  -- the POSITION delta gate held back (under 10 yards, or inside
  -- the 5 second interval) left the two clients pricing the same
  -- route from different positions while both reported synced.
  -- While synced, the frontier and the plan are therefore built
  -- from a planning copy of the snapshot whose player position
  -- is the last transmitted one (the session's sent baseline).
  -- The stored snapshot keeps the live position: SendDelta's
  -- diff, the Recorder, and every other consumer still see the
  -- truth, and the next transmitted position re-bases the copy.
  local planSnap = snap
  if sentPlanPos ~= nil and snap.player ~= nil then
    local playerCopy = {}
    for k, v in pairs(snap.player) do playerCopy[k] = v end
    playerCopy.zoneId = sentPlanPos.zoneId
    playerCopy.x = sentPlanPos.x
    playerCopy.y = sentPlanPos.y
    planSnap = {}
    for k, v in pairs(snap) do planSnap[k] = v end
    planSnap.player = playerCopy
  end

  local frontier, frontierErr = FG.Eligibility.BuildFrontier(
    planSnap, FG.Data, FG.Tuning)
  if frontier == nil then
    -- Guarded refusal with a reason (fix pass 30): recorded, not
    -- printed; a not-yet-hydrated position is an expected
    -- transient, and the reason is on record either way.
    noteRuntimeError("Frontier build", frontierErr, true)
    return
  end

  local candidate, planErr = FG.Planner.Plan(
    planSnap, frontier, FG.Data, FG.Tuning)
  if candidate == nil then
    noteRuntimeError("Plan", planErr, true)
    return
  end
  -- Fix pass 34 (cluster B): retain the frontier and the plan
  -- exclusions read-only for /fg why. Nothing here feeds back
  -- into planning; the next recompute overwrites both.
  Init.lastFrontier = frontier
  Init.lastPlanExcluded = candidate.excluded
  -- Diagnostic build (fp60 diag): retain this candidate's lead
  -- step for /fg diag. Read-only like the two retentions above;
  -- nothing in planning, gating, or the commit decision below
  -- reads these fields.
  if candidate.currentStep ~= nil then
    Init.lastCandidateLeadQuestId = candidate.currentStep.questId
    Init.lastCandidateLeadStepKind = candidate.currentStep.stepKind
  else
    Init.lastCandidateLeadQuestId = nil
    Init.lastCandidateLeadStepKind = nil
  end
  local unresolved = {}
  for _, entry in ipairs(frontier.unresolved or {}) do
    unresolved[entry.questId] = true
  end
  enrichStepAutoAccept(candidate.currentStep, unresolved)
  for i = 1, #(candidate.nextSteps or {}) do
    enrichStepAutoAccept(candidate.nextSteps[i], unresolved)
  end
  -- Review fix C: stamp the generation the candidate belongs
  -- to. A horizon planned from a snapshot carrying a partner
  -- record is a duo generation. The stamp travels with the
  -- horizon (it is not a planHash or step-key input: both read
  -- named step fields only), and the commit decision below
  -- reads it on the COMMITTED horizon to tell an established
  -- duo plan from a solo plan awaiting establishment.
  candidate.duoPlanned = planSnap.partner ~= nil
  if candidate.grindAdvice and FG.Camps and FG.Camps.DungeonOption
      and not candidate.duoPlanned and (not session or session.status == "solo") then
    candidate.dungeonOption = FG.Camps.DungeonOption(snap, FG.Data, FG.Tuning)
  end
  -- Dungeon run proposals (A7 intent half): Off plus runIntent
  -- proposes the run and lists its prerequisite pickups, without
  -- collecting outcome quests.
  if FG.Automation ~= nil and FG.Automation.BuildRunProposals then
    Init.dungeonProposals =
      FG.Automation.BuildRunProposals(snap, FG.Data)
  end

  local now = snap.timeSeconds or FG.ApiCompat.GetTimeSeconds()
  -- The partner frontier, built ONCE per recompute from the
  -- authoritative seat projection (Corrective Program Pass 1)
  -- and consumed by both the verdict facts below and the
  -- pickup warning at the end of this function (corrective
  -- pass 3, G4). The projection is the same one Planner's
  -- pricing snapshot uses, replacing the hand-built
  -- pseudo-snapshot (DR4-03): the partner's captured hearth
  -- state, spell maps and completion-history confidence ride
  -- along instead of the hardcoded hearth-unavailable
  -- stand-in and the dropped fields, and the gate facts (fix
  -- pass 50, V4) keep resolving identically on both seats.
  -- The nested partner record is this seat's own record
  -- projection: the presence marker fix pass 10 required
  -- (without a partner record this frontier computes as solo
  -- and group quests vanish from the partner's eligible set),
  -- now carrying the real facts Eligibility's partner-facts
  -- leg consumes instead of a bare name. Before this pass the
  -- frontier was built only for the pickup warning, after
  -- the verdict, and its blocked and dungeon-gated verdicts
  -- were discarded; the verdict facts now consume them for a
  -- partner-owned committed step (DR-R3-06, DR4-04).
  local partnerFrontier = nil
  local partnerBlockedSet = nil
  local partnerDungeonGatedSet = nil
  local snapPartner = snap.partner
  if snapPartner ~= nil and FG.Eligibility ~= nil
      and FG.Planner ~= nil
      and FG.Planner.ProjectSeat ~= nil then
    local pseudo = FG.Planner.ProjectSeat(snapPartner)
    pseudo.stateVersion = snapPartner.stateVersion or 1
    pseudo.partner = FG.Planner.SeatRecordFromSnapshot(snap)
    local ok, pFrontier = pcall(FG.Eligibility.BuildFrontier,
      pseudo, FG.Data, FG.Tuning)
    if ok and pFrontier ~= nil then
      partnerFrontier = pFrontier
      partnerBlockedSet = {}
      for _, b in ipairs(pFrontier.blocked or {}) do
        partnerBlockedSet[b.questId] = b.reason
      end
      partnerDungeonGatedSet = {}
      for _, qid in ipairs(pFrontier.dungeonGated or {}) do
        partnerDungeonGatedSet[qid] = true
      end
    end
  end
  -- Hysteresis event facts Init owns (fix pass 8, routing-core
  -- F6), computed on every recompute so the tracked previous
  -- values stay current even on forced recomputes: the pinned
  -- stop sets from this snapshot and the previous one, the
  -- dungeon gated set from this frontier plus the committed
  -- step's own dungeon mode, and the instance transition from
  -- the adapter's instance state against the previous recompute.
  local pinnedSet = {}
  if snap.pinnedStops ~= nil then
    for i = 1, #snap.pinnedStops do
      pinnedSet[snap.pinnedStops[i]] = true
    end
  end
  local prevPinnedSet = Init.prevPinnedStops
  if prevSnap ~= nil and prevSnap.pinnedStops ~= nil then
    prevPinnedSet = {}
    for i = 1, #prevSnap.pinnedStops do
      prevPinnedSet[prevSnap.pinnedStops[i]] = true
    end
  end
  Init.prevPinnedStops = pinnedSet
  local dungeonGatedSet = {}
  for i = 1, #(frontier.dungeonGated or {}) do
    dungeonGatedSet[frontier.dungeonGated[i]] = true
  end
  local committedStep = Init.committedHorizon
    and Init.committedHorizon.currentStep
  if committedStep ~= nil and FG.Data ~= nil
      and FG.Data.quests ~= nil then
    local committedQuest = FG.Data.quests[committedStep.questId]
    if committedQuest ~= nil and committedQuest.dungeon_id ~= nil
        and snap.dungeonModes ~= nil
        and snap.dungeonModes[committedQuest.dungeon_id] == "Off" then
      dungeonGatedSet[committedStep.questId] = true
    end
  end
  -- Owner relativization (corrective pass 3, G4; DR4-04):
  -- for a partner-owned committed step rebuild from her frontier
  -- and her sanitized modes; for an unknown owner clear the set
  -- so local dungeon gates never leak onto an unowned step.
  if committedStep ~= nil then
    local gateOwner = resolveStepOwner(snap, committedStep)
    if gateOwner.state == "partner" then
      dungeonGatedSet = {}
      if partnerDungeonGatedSet ~= nil then
        for qid in pairs(partnerDungeonGatedSet) do
          dungeonGatedSet[qid] = true
        end
      end
      if FG.Data ~= nil and FG.Data.quests ~= nil then
        local ownerQuest = FG.Data.quests[committedStep.questId]
        local ownerModes = snapPartner ~= nil
          and snapPartner.dungeonModes or nil
        if ownerQuest ~= nil and ownerQuest.dungeon_id ~= nil
            and ownerModes ~= nil
            and ownerModes[ownerQuest.dungeon_id] == "Off" then
          dungeonGatedSet[committedStep.questId] = true
        end
      end
    elseif gateOwner.state == "unknown" then
      dungeonGatedSet = {}
    end
  end
  local instanceTransition = false
  if FG.ApiCompat.IsInDungeonInstance ~= nil then
    local inInstance = FG.ApiCompat.IsInDungeonInstance()
      and true or false
    if Init.prevInstanceState ~= nil
        and inInstance ~= Init.prevInstanceState then
      instanceTransition = true
    end
    Init.prevInstanceState = inInstance
  end
  -- Proposal flags for Proposal.Describe, computed before the
  -- switch decision on every recompute.
  local dungeonModesChanged = false
  if prevSnap ~= nil then
    local curModes = snap.dungeonModes or {}
    local prevModes = prevSnap.dungeonModes or {}
    for k, v in pairs(curModes) do
      if prevModes[k] ~= v then dungeonModesChanged = true break end
    end
    if not dungeonModesChanged then
      for k in pairs(prevModes) do
        if curModes[k] == nil then dungeonModesChanged = true break end
      end
    end
  end
  local partnerNameNow = partnerState and partnerState.name or nil
  local partnerChanged = Init._prevPartnerName ~= partnerNameNow
    and (Init._prevPartnerName ~= nil or partnerNameNow ~= nil)
  Init._prevPartnerName = partnerNameNow
  local proposalOpts = {
    dungeonModesChanged = dungeonModesChanged,
    partnerChanged = partnerChanged,
  }

  -- Fix pass 36 (cluster B): the objective-finish cue reads
  -- the still-committed horizon, so it runs before the switch
  -- evaluation below can replace it.
  maybeObjectiveFinishCue(prevSnap, snap)

  local committed = false
  -- Deferred commitment (corrective pass 5 closure,
  -- DR-R4-10 completed): the switch decision below does
  -- not commit directly. It records the commitment here,
  -- and the finalization after the decision stages the
  -- candidate's route derivation BEFORE applying it, so a
  -- derivation failure aborts the recompute with the
  -- previous horizon, the previous route, the PLAN_COMMIT
  -- broadcast and the build marker all unmoved. The
  -- staged route box is then installed by the tail's
  -- publishDerived instead of being derived a second time.
  local stagedCommit = nil
  local stagedRouteBox = nil
  local function requestCommit(cand, at, kind)
    stagedCommit = { candidate = cand, now = at,
      switchKind = kind }
  end
  local current = Init.committedHorizon
  local continuingDuo = current ~= nil and current.duoPlanned
    and candidate.duoPlanned and not staleTransitionCommit
  local completedTail = nil
  if continuingDuo and session ~= nil and session.status == "synced"
      and forceHard ~= true then
    completedTail = completedDuoTail(current, snap)
  end
  -- A peer can refresh the facts behind the same lead without
  -- automatically replacing the generation. Explicit mode changes,
  -- establishment and stale republication keep their forced path.
  local forceCommit = forceHard
  if not snapPartner and (candidate.camp or current and current.camp) then forceCommit = true end
  if forceHard and continuingDuo
      and (horizonStepKey(candidate) == horizonStepKey(current)
        or (forceHard == PARTNER_REFRESH and (completedTail ~= nil
          or stepKey(candidate.currentStep) == stepKey(current.currentStep)))) then
    forceCommit = false
  end
  if forceCommit == PARTNER_REFRESH then
    local localDegraded =
      ((snap.questLogStatus or "trusted") ~= "trusted")
      or ((snap.completedStatus or "trusted") ~= "trusted")
    local partnerDegraded =
      snap.partnerLogStatus == "degraded"
      or snap.partnerCompletedStatus == "degraded"
      or (snapPartner ~= nil and snapPartner.buildMismatch == true)
    if candidate.currentStep == nil or localDegraded or partnerDegraded then
      forceCommit = false
    end
  end
  -- Fix pass 61: the zone verdicts below are taken on the
  -- position the candidate was actually priced from, which is
  -- planSnap's, not the live snapshot's. While synced, the
  -- planning copy carries the last transmitted position (the
  -- plan-agreement baseline), and position sends throttle to
  -- one per 5 s, so the priced position can still be the
  -- login continent read after the live read has corrected
  -- (audit E5). Testing the live zone let exactly that
  -- candidate through. planSnap is the snapshot itself when
  -- no override applies, so the solo path is unchanged.
  local pricedZoneKnown = snapshotZoneKnown(
    planSnap.player and planSnap.player.zoneId)
  if not hydrationComplete(now, pricedZoneKnown) then
    -- Hydration gate (fix pass 60): before the login inputs
    -- have been observed, a recompute may build and plan, but
    -- it must not commit a horizon, create a proposal, or
    -- start challenger bookkeeping. A cold snapshot can price
    -- the player at the bind point, where a distant turn-in is
    -- the rational lead; committing that plan is the defect
    -- this gate exists to prevent. The Viewer keeps showing
    -- no committed plan (its loading state) until the first
    -- post-hydration recompute commits directly below.
  elseif Init.committedHorizon == nil and not pricedZoneKnown then
    -- First-commit zone guard (fix pass 60 gate fix): no
    -- horizon has committed yet and this candidate was priced
    -- from a position whose zone the shipped data does not
    -- know: the login continent-map read (zone 10074 at
    -- (45.00, 82.19) live, the player's spot on the Eastern
    -- Kingdoms map before the zone map hydrates). The signal
    -- gate above cannot see this case when the bogus zone
    -- arrives through the snapshot's own adapter read rather
    -- than the poll, so the commit decision checks the priced
    -- position itself, in the same spirit as the unread
    -- position refusal (a fabricated zone 0 snapshot never
    -- plans). Commit nothing and start no challenger
    -- bookkeeping; the next recompute whose position resolves
    -- to a known zone commits directly below. Steady state is
    -- untouched: once a horizon exists, a transient bogus read
    -- cannot strand an already-guided player.
  elseif Init.committedHorizon == nil or forceCommit
      or (Init.committedHorizon.itinerary and Init.committedHorizon.currentStep
        and Init.committedHorizon.currentStep.stepKind == "Bind"
        and (not candidate.itinerary or candidate.itinerary.selected ~= Init.committedHorizon.itinerary.selected)) then
    requestCommit(candidate, now, nil)
    Init.pendingProposal = nil
    committed = true
  else
    -- Preserve the clock across fresh estimates of a sustained
    -- improvement. A different sequence earns its own window.
    local candStepKey = horizonStepKey(candidate)
    local stepIdentical =
      candStepKey == horizonStepKey(Init.committedHorizon)
    local improvedAt = Init.challengerStepKey == candStepKey
      and Init.challengerFirstSeenAt or nil
    local completedSet = snap.completedQuests or {}
    local logSet, logReady = {}, {}
    for _, e in ipairs(snap.questLog or {}) do
      logSet[e.questId] = true
      if e.readyToTurnIn then logReady[e.questId] = true end
    end
    local blockedSet = {}
    for _, b in ipairs(frontier.blocked or {}) do
      blockedSet[b.questId] = b.reason
    end
    -- Council pass 2 (P2-3): a committed step is judged with
    -- its OWNER's log facts. The sets above are the receiving
    -- client's own, and for a step assigned to the duo partner
    -- they say nothing about the step: her quest is absent from
    -- the local log (read as "current step abandoned") and a
    -- quest the local player completed earlier himself reads
    -- as "current step completed", so the non-owner's client
    -- hard-switched a step the owner's client held, and the
    -- two clients diverged on an identical committed horizon.
    -- When the committed step's assignee is the partner, the
    -- completed set and the log sets are rebuilt from the
    -- partner record the snapshot already carries, the same
    -- record the Planner priced her seat from, so both clients
    -- hand ShouldSwitch the owner's facts and judge alike.
    -- The local frontier's blocked reason for her quest is
    -- likewise a local eligibility verdict, not hers, so that
    -- entry is replaced by the owner's own frontier verdict
    -- (corrective pass 3, G4: the partner frontier this
    -- recompute builds is consumed for the entry, her reason
    -- when her frontier blocks the quest and no entry when
    -- it does not; before G4 the entry was simply dropped
    -- and her verdict discarded, DR-R3-06).
    -- Locally owned and shared ("Both") steps, and every solo
    -- recompute, keep the local sets exactly as built above.
    -- Review fix C: the objective log is relativized the same
    -- way. P2-3 left it nil whenever a partner record existed,
    -- so the objective-completed hard invalidation in
    -- Hysteresis could never fire in duo on either client: the
    -- owner's own client judged its committed step without the
    -- objective progress it could see in its own log, held the
    -- finished objective, and diverged from the partner's
    -- client, whose forced recompute had already adopted the
    -- next objective. The step owner's log entries (the local
    -- log for a locally owned or shared step, the partner
    -- record's log for a partner-owned step, the same record
    -- the sets above are rebuilt from) now reach the check on
    -- both seats. Solo is unchanged: the local log, as before.
    local stepOwnerQuestLog = snap.questLog
    -- Shared owner resolution (round 3, W1, C1): the
    -- verdict consumes the SAME resolved owner as the
    -- abandonment tracker above. Round 2 computed
    -- committedPartnerOwned here from record existence and
    -- name match, so a partner-owned step whose record was
    -- missing or mismatched silently fell through to the
    -- LOCAL sets and the LOCAL trust verdicts, and a quest
    -- the local player had completed himself hard-switched
    -- her step on the spot. Now ownership comes from the
    -- step alone: for a partner-owned step the sets are
    -- rebuilt from the matching record when one exists,
    -- and are empty (no evidence) when it does not, because
    -- an unavailable owner observation proves nothing in
    -- either direction. Locally owned, shared, and
    -- unassigned steps keep the local sets exactly as built
    -- above, and an unknown ownership likewise proves
    -- nothing, so its sets are emptied too.
    local ownerRes = resolveStepOwner(snap, committedStep)
    local committedPartnerOwned = ownerRes.partnerOwned
    if committedStep ~= nil
        and (ownerRes.state == "partner"
          or ownerRes.state == "unknown") then
      completedSet = ownerRes.completed or {}
      logSet, logReady = {}, {}
      for _, e in ipairs(ownerRes.log or {}) do
        logSet[e.questId] = true
        if e.readyToTurnIn then logReady[e.questId] = true end
      end
      if ownerRes.state == "partner" then
        if partnerBlockedSet ~= nil then
          blockedSet[committedStep.questId] =
            partnerBlockedSet[committedStep.questId]
        else
          blockedSet[committedStep.questId] = nil
        end
      elseif ownerRes.state == "unknown" then
        blockedSet[committedStep.questId] = nil
      end
      stepOwnerQuestLog = ownerRes.log
    end
    local eventFacts = {
      completedQuests = completedSet,
      logSet = logSet,
      logReady = logReady,
      logTrustConfirmed = logTrustConfirmed,
      -- Trust boundary (R5; round 2, V5 and Rowan's Q3
      -- table): whether the snapshot this candidate was
      -- built from carried trustworthy observations for
      -- the sources that can empty a plan, judged on the
      -- step OWNER's sources, because the empty-candidate
      -- verdict's premise is established through the
      -- owning seat's log (the relativized sets above).
      -- For a partner-owned step the partner log must be
      -- a fresh trusted observation: stale contents are
      -- the last valid observation, useful for planning,
      -- but they cannot authorize a destructive verdict,
      -- and local trust never substitutes for partner
      -- trust. For a locally owned step the local sources
      -- govern, and a degraded partner record blocks, as
      -- before. ownerCompletedTrusted is the same
      -- owner-relativity for the completed source, which
      -- the verdict's completion row consults.
      -- Destructive trust (round 3, W2, C2): both
      -- booleans come from the shared resolver, where a
      -- partner source counts as trusted only through an
      -- actual trusted source observation carrying its
      -- generation. Frame freshness (State's
      -- partnerLogStatus on a metadata-less legacy record)
      -- may support ordinary planning; it cannot authorize
      -- abandonment or completion, for either source.
      candidateFactsTrusted = ownerRes.candidateFactsTrusted,
      ownerCompletedTrusted = ownerRes.ownerCompletedTrusted,
      bagDeliveries = snap.bagDeliveries or false,
      dungeonModesTrusted = ownerRes.modesTrusted,
      questLog = stepOwnerQuestLog,
      blocked = blockedSet,
      pinnedStops = pinnedSet,
      prevPinnedStops = prevPinnedSet,
      dungeonGated = dungeonGatedSet,
      instanceTransition = instanceTransition,
      playerLevel = snap.player and snap.player.level,
      prevLevel = prevSnap and prevSnap.player and prevSnap.player.level,
      challengerDurationSeconds = now - (improvedAt or now),
      switchesLast5Min = pruneSwitches(now),
      strategicSwitchesLast10Min = pruneStrategicSwitches(now),
      lastStrategicAt = Init.lastStrategicAt,
    }
    -- The switch evaluation always runs, step identity or
    -- not: hard invalidations read the event facts, not the
    -- step sequence, and a hard commit of a step-identical
    -- candidate is legitimate (a travel method change alone
    -- republishes the route). Step identity governs only the
    -- challenger clock above and the proposal handling
    -- below: a SOFT verdict for the committed plan's own
    -- steps is not a proposal, it is the same plan with
    -- fresher numbers.
    local shouldSwitch, _, switchKind, improves, recheckAt =
      FG.Hysteresis.ShouldSwitch(Init.committedHorizon, candidate, now,
        FG.Tuning, eventFacts)
    if completedTail ~= nil and not (shouldSwitch and switchKind == "hard") then
      -- The removed step may have supplied the origin for later legs.
      -- Keep only the still-priced prefix on both clients. A real lead
      -- invalidation still takes the fresh candidate through Hysteresis.
      candidate = retainHorizonPrefix(current, completedTail)
      shouldSwitch, switchKind, improves = true, nil, false
    end
    if improves and not stepIdentical then
      Init.challengerHash = candidate.planHash
      Init.challengerStepKey = candStepKey
      Init.challengerFirstSeenAt = improvedAt or now
      Init.challengerRecheckAt = recheckAt
    else
      Init.challengerHash = nil
      Init.challengerStepKey = nil
      Init.challengerFirstSeenAt = nil
      Init.challengerRecheckAt = nil
    end
    if shouldSwitch and switchKind == "soft"
        and not stepIdentical then
      -- A soft switch against a live committed plan is a proposal,
      -- not a commit: the committed horizon does not change, and
      -- no switch timestamp or challenger state is touched.
      -- The candidate's description is computed at most once
      -- per recompute, on first need: the dismissal test below
      -- reads its saving, and the refresh and creation paths
      -- quote it.
      local candDesc = nil
      local function candidateDesc()
        if candDesc == nil then
          candDesc = {
            triggerText = "Route improved", benefitText = "",
          }
          if FG.Proposal ~= nil and FG.Proposal.Describe ~= nil then
            candDesc = FG.Proposal.Describe(prevSnap, snap,
              Init.committedHorizon, candidate, FG.Data,
              proposalOpts)
          end
        end
        return candDesc
      end
      -- Dismissal test. A hash match is the identical plan
      -- under identical numbers and stays suppressed outright.
      -- A step key match is the same steps under moved
      -- numbers: suppressed, except (fix pass 61) when the
      -- dismissal recorded its saving and this candidate's
      -- saving clears the re-proposal threshold, because a
      -- plan dismissed as marginal can come back as the
      -- obviously right route and the player never hears
      -- about it (audit E4). A key-only record (no saving
      -- stored) keeps the exact pre-pass behavior.
      local suppressed = false
      if candidate.planHash == Init.dismissedProposalHash then
        suppressed = true
      elseif candStepKey ~= nil
          and candStepKey == Init.dismissedProposalStepKey then
        if Init.dismissedProposalSecondsSaved == nil then
          suppressed = true
        else
          local prevSaving = Init.dismissedProposalSecondsSaved
          local saving = candidateDesc().secondsSaved
          if saving == nil
              or (prevSaving > 0
                and saving < DISMISSED_REPROPOSE_MIN_RATIO * prevSaving)
              or (prevSaving <= 0 and saving <= 0)
              or (saving - prevSaving)
                < DISMISSED_REPROPOSE_MIN_EXTRA_SECONDS then
            suppressed = true
          end
        end
      end
      if suppressed then
        Init.pendingProposal = nil
      elseif Init.pendingProposal ~= nil
          and Init.pendingProposal.stepKey == candStepKey then
        -- The standing proposal already stands for these
        -- steps: refresh it to the newest candidate so its
        -- numbers stay current (fix pass 60). Fix pass 61:
        -- the refresh also recomputes the quoted text and
        -- saving from the refreshed horizon, so the banner
        -- never promises numbers its horizon does not
        -- deliver.
        local desc = candidateDesc()
        Init.pendingProposal.horizon = candidate
        Init.pendingProposal.hash = candidate.planHash
        Init.pendingProposal.triggerText = desc.triggerText
        Init.pendingProposal.benefitText = desc.benefitText
        Init.pendingProposal.xpGain = desc.xpGain
        Init.pendingProposal.secondsSaved = desc.secondsSaved
        -- A refresh IS a fresh evaluation of the standing
        -- steps (this recompute just re-derived them), so
        -- the commitment age runs from it (corrective pass
        -- 3, G6): the age bound in AcceptProposal measures
        -- time since the proposal's last evaluation, not
        -- since its first appearance.
        Init.pendingProposal.createdAt = now
      else
        local desc = candidateDesc()
        Init.pendingProposal = {
          horizon = candidate,
          hash = candidate.planHash,
          stepKey = candStepKey,
          kind = "soft",
          triggerText = desc.triggerText,
          benefitText = desc.benefitText,
          xpGain = desc.xpGain,
          secondsSaved = desc.secondsSaved,
          createdAt = now,
        }
        -- Fix pass 36 (cluster B): cue the fresh proposal only,
        -- on this assignment path; clearing or dismissing a
        -- proposal never cues.
        if FG.SoundCues ~= nil
            and type(FG.SoundCues.Play) == "function" then
          FG.SoundCues.Play("proposal",
            "prop:" .. tostring(candidate.planHash))
        end
      end
    elseif shouldSwitch then
      requestCommit(candidate, now, switchKind)
      Init.pendingProposal = nil
      committed = true
    else
      Init.pendingProposal = nil
    end
  end

  -- Commitment finalization (pass 5 closure): stage the
  -- recorded candidate's route derivation first. A failure
  -- raises out of the recompute (Init.Recompute's pcall
  -- records it) with nothing irreversible done: the
  -- previous committed horizon and active route stand, no
  -- PLAN_COMMIT was broadcast for the incompletely built
  -- candidate, and the build marker still names the older
  -- version, so the next recompute retries the whole build
  -- instead of taking the no-change early return whose
  -- publishDerived(true) skips route construction. Only
  -- with the derived route in hand does the commitment
  -- land: horizon, broadcast, and (at the tail) marker and
  -- route installation, in that order.
  if stagedCommit ~= nil then
    local sc = stagedCommit
    stagedCommit = nil
    local box, stageErr = stageRoute(snap,
      sc.candidate and (sc.candidate.currentStep or sc.candidate.camp))
    if box == nil then error(stageErr) end
    stagedRouteBox = box
    commitCandidate(sc.candidate, sc.now, sc.switchKind)
  end

  if not committed and session ~= nil and session.needsPlanCommit
      and Init.committedHorizon ~= nil then
    -- Failover: the new leader re-commits its reconciled plan even when
    -- the horizon itself did not change.
    FG.PartySync.BroadcastPlanCommit(session, Init.committedHorizon, now)
  end

  -- Party sync delta + scoped missing-pickup warning (plan 1.7: partner
  -- leaves the quest giver by 25+ yards without accepting).
  if session ~= nil then
    FG.PartySync.SendDelta(session, snap, now)
    -- Eligibility facts for the warning: the local frontier's eligible
    -- set, plus the partner frontier built once above from the
    -- partner record the snapshot carries (own completed set, log,
    -- flight paths, skips, pins, dungeon modes), so dual eligibility
    -- is computed per character and never unioned. The same build
    -- feeds the verdict facts' owner-relativized invalidation
    -- (corrective pass 3, G4).
    local eligiblePartner = nil
    if partnerFrontier ~= nil then
      eligiblePartner = {}
      for _, qid in ipairs(partnerFrontier.eligible or {}) do
        eligiblePartner[qid] = true
      end
    end
    local eligibleLocal = {}
    for _, qid in ipairs(frontier.eligible or {}) do
      eligibleLocal[qid] = true
    end
    Init.pickupEligibility = { eligibleLocal = eligibleLocal, eligiblePartner = eligiblePartner }
    updatePickupWarning(session, session.status ~= "stale" and snapPartner or nil)
  else
    Init.pickupEligibility = nil
    Init.lastPickupWarning = nil
  end

  -- Hunter pet suggestions (fix pass 14): computed here, after
  -- the plan commit bookkeeping, from the snapshot, the committed
  -- horizon, static Data, and the persisted dismissed set. Local
  -- only: nothing here touches PartySync or the committed plan.
  if FG.PetGuide ~= nil and FG.PetGuide.BuildSuggestions ~= nil then
    local dismissedSet = {}
    if type(ForeverGuideCharDB) == "table"
        and type(ForeverGuideCharDB.dismissedPetSuggestions)
          == "table" then
      dismissedSet = ForeverGuideCharDB.dismissedPetSuggestions
    end
    Init.petSuggestions = FG.PetGuide.BuildSuggestions(
      snap, Init.committedHorizon, FG.Data, FG.Tuning, dismissedSet)
  else
    Init.petSuggestions = nil
  end

  -- Every path that reaches this line built a candidate
  -- from this snapshot (committed, retained, or proposed),
  -- so its derived products exist: mark the version built
  -- (DR-R4-10). Failure paths return or raise before this
  -- line and leave the marker naming the older version.
  -- The route for the standing horizon is likewise staged
  -- before the marker moves (pass 5 closure): a retained
  -- horizon's re-derivation that throws leaves the marker
  -- behind too, so the retry rebuilds and re-derives
  -- rather than republishing through the early return. A
  -- committing recompute already holds its staged box
  -- from the finalization above and derives nothing twice.
  if stagedRouteBox == nil then
    local finalStep = Init.committedHorizon
      and (Init.committedHorizon.currentStep or Init.committedHorizon.camp)
    if finalStep ~= nil and FG.TravelRouter ~= nil then
      local box, stageErr = stageRoute(snap, finalStep)
      if box == nil then error(stageErr) end
      stagedRouteBox = box
    end
  end
  Init.lastBuiltStateVersion = snap.stateVersion
  publishDerived(false, stagedRouteBox)
end

-- Recompute (fix pass 30, L5-04): the pcall boundary for the
-- recompute body. The pcall is containment, not transactional
-- integrity (corrective pass 5, DR-R4-10): the body assigns
-- Init.lastSnapshot before the fallible frontier and plan
-- work, so a contained failure can leave a snapshot stored
-- whose derived products were never built. What is
-- guaranteed is narrower, and the marker enforces it, not
-- the pcall: Init.committedHorizon never advances on a
-- failed build, and the no-change early return fires only
-- for a stateVersion whose products were actually built
-- (Init.lastBuiltStateVersion), so the next recompute at a
-- failed version rebuilds instead of republishing stale
-- products. The pass 5 closure completed the boundary at
-- the publication end: a commitment's route derivation is
-- staged before the commitment lands (and a retained
-- horizon's re-derivation before the marker moves), so a
-- SolveRoute failure likewise leaves the horizon, the
-- route, the PLAN_COMMIT broadcast and the marker unmoved,
-- and the retry re-derives. Presentation refreshes are
-- contained inside publishDerived, separately from both.
-- The failure is recorded on the runtime error
-- surface and the next event retries. Nothing on the live
-- path calls recomputeInner directly.
function Init.Recompute(forceHard)
  Init.diagRecomputeCount = (Init.diagRecomputeCount or 0) + 1
  -- P8-10 three-way diagnostic (Pass 8 closure): record the
  -- trigger at the granularity the entry path preserves, and
  -- derive the decision outcome afterwards from the state the
  -- recompute itself produced. The observed fact change is
  -- stamped inside recomputeInner at the snapshot store. None
  -- of the three is inferred from another.
  if forceHard == PARTNER_REFRESH then
    Init.diagLastTrigger = "partner refresh"
  elseif forceHard == true then
    Init.diagLastTrigger = "forced recompute, initiator unknown"
  else
    Init.diagLastTrigger = "scheduled recompute, initiator unknown"
  end
  local snapBefore = Init.lastSnapshot
  local horizonBefore = Init.committedHorizon
  local ok, err = pcall(recomputeInner, forceHard)
  if not ok then noteRuntimeError("Recompute", err) end
  if not ok then
    Init.diagLastOutcome = "recompute error"
  elseif Init.lastSnapshot == snapBefore then
    Init.diagLastOutcome = "not evaluated (no fresh snapshot)"
  elseif Init.committedHorizon ~= horizonBefore
      or horizonStepKey(Init.committedHorizon)
        ~= horizonStepKey(horizonBefore) then
    Init.diagLastOutcome = "committed new horizon"
  elseif Init.committedHorizon == nil then
    Init.diagLastOutcome = "no horizon committed"
  elseif Init.pendingProposal ~= nil then
    Init.diagLastOutcome = "proposal offered, horizon retained"
  else
    Init.diagLastOutcome = "horizon retained"
  end
  staleTransitionCommit = false
end

-- Proposal revalidation (corrective pass 3, G6; DR-R3-09
-- as promoted by DR4-21): whether a standing proposal may
-- still be adopted at acceptance time. Two terms:
--   age: the proposal's last evaluation (createdAt, which
--     the refresh path re-stamps on every re-derivation)
--     is older than Tuning.proposalMaxAgeSeconds. An aged
--     proposal is not adopted; the next recompute's fresh
--     evaluation may propose the same steps again.
--   lead validity: the stored horizon's lead step is
--     judged against CURRENT facts, on the lead step
--     OWNER's relativized sets (the shared
--     resolveStepOwner projection the switch verdict
--     consumes, Pass 2's principle: one classification,
--     shared consumers). Refusal takes a POSITIVE
--     contradiction only: the owner's completed set
--     contains the lead quest; an Accept lead whose quest
--     is already in the owner's log; an in-log lead whose
--     quest is absent from the owner's (known) log.
--     Unknown ownership proves nothing in either
--     direction, exactly as in the verdict. Each
--     contradiction is additionally trust-gated on the
--     resolver's statuses (pass 3 closure): completed
--     evidence must be ownerCompletedTrusted, log evidence
--     must carry trackerStatus "trusted"; untrusted
--     evidence never invalidates on facts. The fresh
--     facts come from a peekOnly State.Build at acceptance
--     after refreshing ApiCompat's partner state from the
--     live session; where no build is available the last
--     snapshot stands in, and where no snapshot exists at
--     all there is nothing to contradict with.
local function proposalStillValid(proposal, now)
  local maxAge = FG.Tuning and FG.Tuning.proposalMaxAgeSeconds
  if maxAge ~= nil and proposal.createdAt ~= nil
      and now - proposal.createdAt > maxAge then
    return false
  end
  local lead = proposal.horizon
    and proposal.horizon.currentStep
  if lead == nil or lead.questId == nil then return true end
  local snap = nil
  if FG.State ~= nil and FG.State.Build ~= nil then
    if FG.ApiCompat ~= nil
        and type(FG.ApiCompat.SetPartnerState) == "function" then
      local session = Init.partySession
      local pState = session and session.partnerState or nil
      if session ~= nil and session.status == "connecting" then
        pState = nil
      elseif session ~= nil and session.status == "stale"
          and pState ~= nil then
        local stripped = {}
        for k, v in pairs(pState) do stripped[k] = v end
        stripped.zoneId = nil
        stripped.x = nil
        stripped.y = nil
        pState = stripped
      end
      FG.ApiCompat.SetPartnerState(pState)
    end
    local ok, built = pcall(FG.State.Build,
      Init.StateAdapter(), Init.lastSnapshot,
      FG.Data, FG.Tuning, { peekOnly = true })
    if ok and built ~= nil then snap = built end
  end
  if snap == nil then snap = Init.lastSnapshot end
  if snap == nil then return true end
  local ownerRes = resolveStepOwner(snap, lead)
  local qid = lead.questId
  -- Trust gating (corrective pass 3 closure, Rowan's G6
  -- finding): a contradiction is destructive evidence, so
  -- it is judged under the resolver's trust statuses, not
  -- its raw facts. A completed-set entry invalidates only
  -- when the owner's completed evidence is trusted
  -- (ownerCompletedTrusted); log presence and absence
  -- invalidate only when the owner's tracker status is
  -- trusted. Unknown, missing, stale or degraded owner
  -- evidence never invalidates on facts. The age term
  -- above is independent of fact trust and unchanged.
  if ownerRes.ownerCompletedTrusted == true
      and ownerRes.completed ~= nil
      and ownerRes.completed[qid] then
    return false
  end
  if ownerRes.trackerStatus == "trusted"
      and ownerRes.log ~= nil then
    local present
    for _, e in ipairs(ownerRes.log) do
      if e.questId == qid then present = e break end
    end
    if present and present.isFailed then return false end
    if lead.stepKind == "Accept" then
      if present or #ownerRes.log >= (FG.Tuning.questLogMaxSlots or 20) then return false end
    elseif lead.stepKind == "TurnIn"
        or lead.stepKind == "Kill" or lead.stepKind == "Collect"
        or lead.stepKind == "Interact" or lead.stepKind == "Use"
        or lead.stepKind == "Explore" then
      if not present then return false end
      if lead.stepKind == "TurnIn" then
        if present.readyToTurnIn == false then return false end
      else
        local progress = (present.objectives or {})[lead.objectiveIndex]
        if present.readyToTurnIn or (progress and (progress.finished
            or ((progress.need or 0) > 0 and (progress.have or 0) >= progress.need))) then
          return false
        end
      end
    end
  end
  return true
end

function Init.AcceptProposal()
  if Init.pendingProposal == nil then return end
  local proposal = Init.pendingProposal
  local now = FG.ApiCompat and FG.ApiCompat.GetTimeSeconds
    and FG.ApiCompat.GetTimeSeconds() or 0
  if not proposalStillValid(proposal, now) then
    -- Refused (corrective pass 3, G6): the stored horizon
    -- is dropped, not committed. Keep the active route intact.
    Init.pendingProposal = nil
    publishDerived(true)
    return
  end
  -- Stage the accepted horizon's route derivation before
  -- committing it (pass 5 closure, the same atomicity rule
  -- as the recompute path): a derivation failure leaves
  -- the proposal standing and the committed horizon
  -- untouched, instead of broadcasting a plan whose route
  -- was never built.
  local stagedBox = nil
  if Init.lastSnapshot ~= nil and proposal.horizon ~= nil
      and proposal.horizon.currentStep ~= nil then
    local box, stageErr = stageRoute(Init.lastSnapshot,
      proposal.horizon.currentStep)
    if box == nil then
      noteRuntimeError("Proposal route", stageErr)
      return
    end
    stagedBox = box
  end
  Init.pendingProposal = nil
  commitCandidate(proposal.horizon, now, "soft")
  local session = Init.partySession
  if session ~= nil and FG.PartySync ~= nil
      and FG.PartySync.SendDelta ~= nil and Init.lastSnapshot ~= nil then
    FG.PartySync.SendDelta(session, Init.lastSnapshot, now)
  end
  publishDerived(false, stagedBox)
end

function Init.DismissProposal()
  if Init.pendingProposal == nil then return end
  local proposal = Init.pendingProposal
  Init.dismissedProposalHash = proposal.hash
  ensureSavedVars()
  ForeverGuideCharDB.dismissedProposalHash = proposal.hash
  Init.dismissedProposalHash = proposal.hash
  -- Fix pass 60: the dismissal also records the proposal's
  -- step identity, persisted alongside the hash, so the same
  -- steps under moved estimates or coordinates stay dismissed.
  -- The hash record keeps its exact pre-pass meaning.
  ForeverGuideCharDB.dismissedProposalStepKey = proposal.stepKey
  Init.dismissedProposalStepKey = proposal.stepKey
  -- Fix pass 61: the dismissal also records the saving the
  -- proposal quoted, so the same steps returning with a
  -- materially larger saving can be proposed again (the
  -- threshold at the switch evaluation). A re-dismissal
  -- overwrites it with the newer figure. A proposal whose
  -- describer quoted no saving records nil, which the
  -- suppression test reads as a key-only record.
  ForeverGuideCharDB.dismissedProposalSecondsSaved =
    proposal.secondsSaved
  Init.dismissedProposalSecondsSaved = proposal.secondsSaved
  Init.pendingProposal = nil
  if FG.Viewer then FG.Viewer.Refresh() end
end

-- Dismiss one pet suggestion (fix pass 14): the dismissal
-- persists per character under dismissedPetSuggestions, the
-- matching entry leaves the live list at once, and the derived
-- views re-publish. Other suggestion kinds are untouched.
function Init.DismissPetSuggestion(key)
  if key == nil then return end
  ensureSavedVars()
  if type(ForeverGuideCharDB.dismissedPetSuggestions) ~= "table" then
    ForeverGuideCharDB.dismissedPetSuggestions = {}
  end
  ForeverGuideCharDB.dismissedPetSuggestions[key] = true
  if Init.petSuggestions ~= nil then
    local kept = {}
    for i = 1, #Init.petSuggestions do
      if Init.petSuggestions[i].key ~= key then
        kept[#kept + 1] = Init.petSuggestions[i]
      end
    end
    Init.petSuggestions = kept
  end
  publishDerived()
end

-- Deferred recompute scheduler (live recompute optimization pass,
-- lever 4: time-sliced recompute). Event driven recomputes are
-- coalesced onto a single short timer, so a burst of events in one
-- tick pays for one Planner.Plan run on a later tick instead of one
-- synchronous plan per event. The planner itself stays synchronous
-- and pure; this only changes when Init calls it, never what it
-- computes.
--
-- Pending state: reevaluateQueued marks that one deferred recompute
-- is pending. Explicit forced requests take precedence over peer
-- refreshes, and both take precedence over soft requests. At most
-- one deferred recompute is pending at a time. When the timer
-- fires it runs Init.Recompute with
-- the accumulated flag and the pending state clears (Init.Recompute
-- also clears reevaluateQueued at entry, the contract direct
-- callers already rely on). Without C_Timer (headless and test
-- environments) the request falls back to a synchronous
-- Init.Recompute with the requested flag, exactly the behavior
-- these call sites had before deferral.
--
-- Stale horizon while pending: Init.committedHorizon only changes
-- inside Init.Recompute, and no event path clears or blanks it, so
-- while a recompute is pending the Viewer, Arrow, and MapPins keep
-- showing the previous committed horizon. The display goes stale
-- for at most the timer delay instead of flickering empty.
--
-- Turn-in exception (fix pass 45, intake P1.1): the display can
-- afford the stale window, but the dialog handlers cannot: they
-- judge auto-accept synchronously against the committed horizon,
-- so a chain follow-up offered in the same tick as a turn-in,
-- absent from the stale horizon, was rejected as
-- outside_horizon before the deferred recompute landed.
-- reevaluateFromTurnIn marks a pending recompute that carries a
-- turn-in, and the dialog dispatch branches flush exactly that
-- state (flushPendingTurnInRecompute below) before evaluating.
-- Any other pending recompute keeps the deferred path, and a
-- dialog with nothing pending recomputes nothing.
--
-- Finer split rejected: BridgeValues and Plan are not split across
-- ticks in this pass. Eligibility keeps its bridge results in
-- call-scoped caches (the whole-result bridgeCache and
-- liveBridgeRing, the whole-frontier liveFrontierRing, and the
-- per-source perSourceStores) whose entries are built, matched, and
-- stored as one whole computation per call; a partial computation
-- abandoned mid-way would leave those stores holding half-built
-- entries the fix pass 7 cache design never intended, and a resumed
-- call could match against them. Plan likewise consumes the
-- frontier as a finished whole. Coalescing plus next-tick is the
-- safe grain; a split would need a cache redesign first.
local function scheduleRecompute(forceHard)
  if reevaluateQueued then
    -- Explicit forced actions take precedence over peer refreshes.
    if forceHard == true or not reevaluateHard then
      reevaluateHard = forceHard or false
    end
    return
  end
  reevaluateQueued = true
  reevaluateHard = forceHard or false
  if type(C_Timer) == "table" and type(C_Timer.After) == "function" then
    C_Timer.After(0.05, function()
      if not reevaluateQueued then
        -- Already run synchronously (the fix pass 45 dialog
        -- flush, or a direct Init.Recompute from a UI helper):
        -- this timer is inert.
        reevaluateHard = false
        return
      end
      local hard = reevaluateHard
      reevaluateHard = false
      Init.Recompute(hard)
    end)
  else
    local hard = reevaluateHard
    reevaluateHard = false
    Init.Recompute(hard)
  end
end

-- Dialog flush (fix pass 45, intake P1.1): run a pending
-- post-turn-in recompute synchronously, with its accumulated
-- hard flag, so the horizon the dialog handlers are about to
-- judge against includes the turn-in's effects. Bounded to
-- exactly that pending state: with no turn-in pending this is
-- a no-op and the dialog takes the deferred path unchanged.
-- Init.Recompute clears the pending flags at entry, which also
-- leaves the already-scheduled timer inert when it fires.
local function flushPendingTurnInRecompute()
  if not reevaluateQueued or not reevaluateFromTurnIn then
    return
  end
  local hard = reevaluateHard
  reevaluateHard = false
  Init.Recompute(hard)
end

-- ---------------------------------------------------------------------------
-- Interactive UI Action Helpers
--
-- The helpers below (and the /fg planned and /fg solo slash
-- commands) call Init.Recompute(true) directly and synchronously on
-- purpose: each one is a deliberate single user action, not an
-- event burst, and the user expects the view to reflect the action
-- immediately. Only event driven recomputes go through the deferred
-- scheduleRecompute path above.
-- ---------------------------------------------------------------------------

-- Undo for pin/skip toggles (fix pass 59, Opus-commissioned
-- safety scope): every ToggleSkip / TogglePin first records
-- the exact prior pins/skips state (pin list indices included)
-- on Init.undoStack, capped at UNDO_STACK_MAX entries with the
-- oldest evicted. Init.UndoLastPinSkip restores the newest
-- entry verbatim and recomputes through the identical forced
-- path the toggles use, so the persisted end state is the one
-- the player had before the action, and a synced partner sees
-- the undo exactly as it sees a manual toggle: the wire format
-- is untouched. An entry is only offered (PeekUndo, which the
-- Viewer Refresh consults) and only applied while it is at
-- most UNDO_FRESH_SECONDS old; a stale top entry is pruned,
-- never applied. ClearPinsAndSkips empties the stack along
-- with the sets it clears, so a bulk clear is never undoable.
local UNDO_STACK_MAX = 5
local UNDO_FRESH_SECONDS = 30

local function undoNowSeconds()
  if FG.ApiCompat and type(FG.ApiCompat.GetTimeSeconds) == "function" then
    return FG.ApiCompat.GetTimeSeconds()
  end
  return 0
end

local function recordUndo(action, qid)
  ensureSavedVars()
  local pins = {}
  for i = 1, #ForeverGuideCharDB.pinnedStops do
    pins[i] = ForeverGuideCharDB.pinnedStops[i]
  end
  local skips = {}
  for id, on in pairs(ForeverGuideCharDB.skippedStops) do
    if on then skips[id] = true end
  end
  Init.undoStack[#Init.undoStack + 1] = {
    pins = pins, skips = skips,
    at = undoNowSeconds(), action = action, questId = qid,
  }
  while #Init.undoStack > UNDO_STACK_MAX do
    table.remove(Init.undoStack, 1)
  end
end

-- The newest undoable entry while it is still fresh, else
-- nil. Stale entries are pruned from the top as they are
-- found, so a refused peek leaves nothing behind to apply.
function Init.PeekUndo()
  local now = undoNowSeconds()
  while #Init.undoStack > 0 do
    local top = Init.undoStack[#Init.undoStack]
    if now - (top.at or 0) <= UNDO_FRESH_SECONDS then
      return top
    end
    Init.undoStack[#Init.undoStack] = nil
  end
  return nil
end

function Init.UndoLastPinSkip()
  local entry = Init.PeekUndo()
  if entry == nil then return false end
  Init.undoStack[#Init.undoStack] = nil
  ensureSavedVars()
  local pins = {}
  for i = 1, #entry.pins do pins[i] = entry.pins[i] end
  ForeverGuideCharDB.pinnedStops = pins
  local skips = {}
  for id, on in pairs(entry.skips) do
    if on then skips[id] = true end
  end
  ForeverGuideCharDB.skippedStops = skips
  Init.Recompute(true)
  return true
end

function Init.ToggleSkip(qid)
  ensureSavedVars()
  if qid == 0 then
    local h = Init.committedHorizon
    if h and h.itinerary and h.currentStep and h.currentStep.stepKind == "Bind" then
      ForeverGuideCharDB.itinerary = {key=h.itinerary.key, index=h.itinerary.index, replaced=h.itinerary.replaced, skip=h.itinerary.selected}
      Init.Recompute(true)
    end
    return
  end
  recordUndo(ForeverGuideCharDB.skippedStops[qid]
    and "unskip" or "skip", qid)
  if ForeverGuideCharDB.skippedStops[qid] then
    ForeverGuideCharDB.skippedStops[qid] = nil
  else
    ForeverGuideCharDB.skippedStops[qid] = true
  end
  Init.Recompute(true)
end

function Init.TogglePin(qid)
  ensureSavedVars()
  local wasPinned = false
  for i = 1, #ForeverGuideCharDB.pinnedStops do
    if ForeverGuideCharDB.pinnedStops[i] == qid then
      wasPinned = true
      break
    end
  end
  recordUndo(wasPinned and "unpin" or "pin", qid)
  local list = ForeverGuideCharDB.pinnedStops
  local removed = false
  for i = #list, 1, -1 do
    if list[i] == qid then
      table.remove(list, i)
      removed = true
    end
  end
  if not removed then
    list[#list + 1] = qid
  end
  Init.Recompute(true)
end

function Init.ClearPinsAndSkips()
  ensureSavedVars()
  Init.undoStack = {}
  ForeverGuideCharDB.pinnedStops = {}
  ForeverGuideCharDB.skippedStops = {}
  Init.Recompute(true)
end

local function writeDungeonMode(dungeonId, mode)
  local modes = ForeverGuideCharDB.dungeonModes
  local previous = modes[dungeonId] or "Off"
  if mode == "Off" then modes[dungeonId] = nil
  else modes[dungeonId] = mode end
  return previous ~= mode
end

function Init.SetDungeonMode(dungeonId, mode)
  ensureSavedVars()
  if writeDungeonMode(dungeonId, mode) then Init.Recompute(true) end
end

function Init.ApplyDungeonModes(changes, clearIntents)
  ensureSavedVars()
  local changed = false
  for dungeonId, mode in pairs(changes) do
    if writeDungeonMode(dungeonId, mode) then changed = true end
  end
  if clearIntents then
    for dungeonId, active in pairs(ForeverGuideCharDB.runIntent) do
      ForeverGuideCharDB.runIntent[dungeonId] = nil
      if active then changed = true end
    end
  end
  if changed then Init.Recompute(true) end
end

function Init.SetAllDungeonModes(mode, dungeonIds)
  local changes = {}
  if dungeonIds then
    for _, dungeonId in ipairs(dungeonIds) do changes[dungeonId] = mode end
  elseif FG.Data and FG.Data.dungeons then
    for dungeonId in pairs(FG.Data.dungeons.dungeons or {}) do changes[dungeonId] = mode end
  end
  Init.ApplyDungeonModes(changes)
end

function Init.ToggleDungeonIntent(dungeonId)
  ensureSavedVars()
  ForeverGuideCharDB.runIntent[dungeonId] = not (ForeverGuideCharDB.runIntent[dungeonId] == true)
  Init.Recompute(true)
end

function Init.ToggleAuto()
  ensureSavedVars()
  ForeverGuideDB.autoDisabled = not (ForeverGuideDB.autoDisabled == true)
  if FG.Viewer then FG.Viewer.Refresh() end
end

function Init.ManualSync(targetName)
  local session = ensurePartySession()
  if session == nil then return end
  -- Partner selection (fix pass 9 Wave C, F08): an explicit name
  -- wins; with no name, a pending pairing offer (the PartyStatus
  -- Sync button path) supplies it. Setting the partner PERSISTS
  -- through ForeverGuideCharDB.partnerName, the field
  -- ensurePartySession reads when the session is rebuilt. This is
  -- the only writer of that field. Selecting the local player's
  -- own name is refused with a visible message and no state
  -- change, and the refusal happens before the snapshot check so
  -- it is never silently swallowed.
  local name = targetName
  if (name == nil or name == "") and session.offerPartnerName ~= nil then
    name = session.offerPartnerName
  end
  if name ~= nil and name ~= "" then
    local okSet, reason = FG.PartySync.SetPartner(session, name)
    if not okSet then
      if reason == "self" then
        printMsg("You cannot sync with yourself. "
          .. "Use /fg sync <partner name> to pair with your partner.")
      end
      return
    end
    ensureSavedVars()
    ForeverGuideCharDB.partnerName = session.configuredPartnerName
    session.offerPartnerName = nil
  end
  -- No picked partner, no handshake (fix pass 9 Wave C
  -- refinement): /fg sync with no name, no pending offer, and no
  -- persisted pick is inert rather than a party-wide guess.
  if FG.PartySync.HasPickedPartner ~= nil
      and not FG.PartySync.HasPickedPartner(session) then
    return
  end
  if Init.lastSnapshot == nil then return end
  local now = FG.ApiCompat.GetTimeSeconds()
  FG.PartySync.StartHandshake(session, Init.lastSnapshot, now)
  printMsg("Initiated Duo Sync handshake"
    .. (session.partnerName and (" with " .. session.partnerName) or " (party)..."))
end

-- ---------------------------------------------------------------------------
-- Safe Automation Hooks
-- ---------------------------------------------------------------------------

-- Planned-only hold before the first plan (fix pass 9, F15):
-- the planned-only gate in ShouldAutoAccept reads the setting
-- from the stamped snapshot, but at cold login the first
-- recompute can fail (completed-history read failed, no previous
-- snapshot), leaving Init.lastSnapshot nil and the gate inert.
-- Until a snapshot has been built successfully in this session,
-- the offer handlers read the saved setting directly from
-- ForeverGuideDB, the same source Recompute stamps from. The
-- hold trigger is exact: the saved setting is on (the shipped
-- default, read with the same ~= false semantics as the stamp)
-- AND Init.lastSnapshot is nil. While it holds, no offer is
-- auto-accepted, regardless of the quest. When the setting is
-- off, or once a stamped snapshot exists, behavior is unchanged.
local function plannedOnlyHoldActive()
  if Init.lastSnapshot ~= nil then return false end
  if type(ForeverGuideDB) ~= "table" then return false end
  return ForeverGuideDB.autoAcceptPlannedOnly ~= false
end

-- Duo-active test (fix pass 36, cluster B): a party session
-- engaged with a named partner, shared by the QUEST_ACCEPTED
-- auto-share path and the partner-share offer check in
-- handleQuestDetail. Returns the session, or nil.
local function duoSession()
  local session = Init.partySession
  if type(session) ~= "table" then return nil end
  if session.status == nil or session.status == "solo" then
    return nil
  end
  if session.partnerName == nil then return nil end
  return session
end

local function handleGossipShow()
  if ForeverGuideDB and ForeverGuideDB.autoDisabled then return end
  if FG.Automation == nil or FG.ApiCompat == nil or FG.ApiCompat.IsShiftPaused() then return end
  local active, available = FG.ApiCompat.GetGossipQuests()
  for _, q in ipairs(active) do
    if q.isComplete and q.questId ~= nil and not Init.doNotAutomate[q.questId] then
      FG.ApiCompat.SelectGossipActiveQuest(q.questId)
      return
    end
  end
  if plannedOnlyHoldActive() then return end
  for _, q in ipairs(available) do
    if q.questId ~= nil and not q.isRepeatable then
      local quest = FG.Data and FG.Data.quests and FG.Data.quests[q.questId]
      local ok = FG.Automation.ShouldAutoAccept(
        q.questId, quest, Init.committedHorizon, Init.lastSnapshot,
        false, Init.doNotAutomate, false)
      if ok then
        FG.ApiCompat.SelectGossipAvailableQuest(q.questId)
        return
      end
    end
  end
end

local function handleQuestGreeting()
  if ForeverGuideDB and ForeverGuideDB.autoDisabled then return end
  if FG.Automation == nil or FG.ApiCompat == nil or FG.ApiCompat.IsShiftPaused() then return end
  local active, available = FG.ApiCompat.GetGreetingQuests()
  for _, q in ipairs(active) do
    -- Do-not-automate check, matching the gossip path: a listed
    -- quest is never selected for turn-in from a greeting either.
    -- Greeting entries carry a questId only when the client exposes
    -- one; when they do, the check applies exactly as in gossip.
    if q.isComplete
        and not (q.questId ~= nil and Init.doNotAutomate[q.questId]) then
      FG.ApiCompat.SelectGreetingActiveQuest(q.index)
      return
    end
  end
  if plannedOnlyHoldActive() then return end
  for _, q in ipairs(available) do
    if not q.isRepeatable and q.questId ~= nil then
      local quest = FG.Data and FG.Data.quests and FG.Data.quests[q.questId]
      local ok = quest ~= nil and FG.Automation.ShouldAutoAccept(
        q.questId, quest, Init.committedHorizon, Init.lastSnapshot,
        false, Init.doNotAutomate, false)
      if ok then
        FG.ApiCompat.SelectGreetingAvailableQuest(q.index)
        return
      end
    end
  end
end

-- The house safeSecret discipline (fix pass 47, follow-up
-- review section 3 remainder to fix pass 45 item 11):
-- ApiCompat's wrapper when it is loaded (the shipped toc
-- order), with the identical issecretvalue predicate as the
-- local fallback, never a raw pass-through of a flagged
-- value. This is consistency with the rest of the boundary
-- only; the earlier intake refuted any crash claim for the
-- reads below.
local function safeSecretValue(val)
  local api = FG.ApiCompat
  if api ~= nil and type(api.SafeSecretValue) == "function" then
    return api.SafeSecretValue(val)
  end
  if type(issecretvalue) == "function" and issecretvalue(val) then
    return nil
  end
  return val
end

-- NPC presence at quest detail (fix pass 37, intake A): a
-- non-player "npc" unit means the detail frame came from
-- talking to a giver, not from a partner share. Read in the
-- guarded pattern ApiCompat uses for UnitExists elsewhere
-- (type check plus pcall); an unreadable unit read fails open
-- (no suppression), matching ApiCompat's member guard. Fix
-- pass 47: both returns also route through safeSecretValue
-- above, so a secret read is unreadable and fails open the
-- same way.
local function npcDialogUnitPresent()
  if type(UnitExists) ~= "function" then return false end
  local okExists, exists = pcall(UnitExists, "npc")
  if not okExists then return false end
  exists = safeSecretValue(exists)
  if not exists then return false end
  if type(UnitIsPlayer) ~= "function" then return false end
  local okPlayer, isPlayer = pcall(UnitIsPlayer, "npc")
  if not okPlayer then return false end
  isPlayer = safeSecretValue(isPlayer)
  if isPlayer == nil then return false end
  return isPlayer ~= true
end

local function handleQuestDetail(questStartItemID)
  -- Declared start-item signal (fix pass 44, deep review 6
  -- item 4): the QUEST_DETAIL payload's questStartItemID is
  -- recorded verbatim on every detail event (nil when the
  -- quest was not item-started), so it sits beside the shipped
  -- giver_kind derivation below as a second, testable signal.
  -- This pass plumbs and records only: the share branch's
  -- giver_kind check further down is where an eligibility
  -- gate on this value would attach, and reinstating the
  -- dropped fix pass 37 gate there remains optional.
  Init.lastQuestStartItemId = questStartItemID
  if ForeverGuideDB and ForeverGuideDB.autoDisabled then return end
  if FG.Automation == nil or FG.ApiCompat == nil then return end
  local qid = FG.ApiCompat.GetActiveQuestId()
  -- Share-offer supersession (corrective pass 6, DR-R5-12): a
  -- detail frame for a different quest replaces the standing
  -- offer's context, whether or not the new quest itself
  -- passes the share gate below and rebinds the prompt.
  if FG.ShareOfferPrompt ~= nil
      and type(FG.ShareOfferPrompt.HideIfNotFor) == "function" then
    FG.ShareOfferPrompt.HideIfNotFor(qid)
  end
  local quest = qid and FG.Data and FG.Data.quests and FG.Data.quests[qid]
  -- Partner-share offer (fix pass 36, cluster B): with the
  -- setting on, an open quest the duo partner already has, that
  -- is not an item-started quest and not one the guide would
  -- auto-accept on its own, is surfaced through the
  -- ShareOfferPrompt for the player's click instead of the
  -- normal auto-accept path (the client never tells addons who
  -- shared an open quest, so this class is never accepted
  -- silently). Quests the guide would auto-accept are the
  -- other class: the gate below suppresses the prompt for them
  -- and the normal path accepts, share or NPC offer alike,
  -- because with no dialog open the two are indistinguishable
  -- (fix pass 40, intake R06: the settings copy says exactly
  -- this, no wider promise).
  -- An NPC dialog being open means this detail frame came from
  -- talking to a giver, not from a share, so it is excluded.
  -- When the prompt module is absent, handling falls through
  -- to the normal path below unchanged.
  if type(ForeverGuideDB) == "table"
      and ForeverGuideDB.autoAcceptPartnerShares == true
      and Init._npcDialogOpen ~= true
      and not npcDialogUnitPresent()
      and type(qid) == "number"
      and quest ~= nil and quest.giver_kind ~= "item"
      and FG.ShareOfferPrompt ~= nil
      and type(FG.ShareOfferPrompt.Show) == "function" then
    local session = duoSession()
    local shiftPaused = nil
    if type(FG.ApiCompat.IsShiftPaused) == "function" then
      shiftPaused = FG.ApiCompat.IsShiftPaused()
    end
    local autoAcceptFlag = nil
    if type(FG.ApiCompat.IsActiveQuestAutoAccept) == "function" then
      autoAcceptFlag = FG.ApiCompat.IsActiveQuestAutoAccept()
    end
    local partnerHas = false
    local partnerState = session and session.partnerState or nil
    if type(partnerState) == "table"
        and type(partnerState.questLog) == "table" then
      for _, entry in ipairs(partnerState.questLog) do
        if type(entry) == "table" and entry.questId == qid then
          partnerHas = true
          break
        end
      end
    end
    local snapSkipped = Init.lastSnapshot ~= nil
      and type(Init.lastSnapshot.skippedStops) == "table"
      and Init.lastSnapshot.skippedStops[qid] == true
    -- Guide verdict gate (fix pass 37, intake A2): the prompt
    -- covers quests the guide would not auto-accept on its own
    -- (the branch comment above), so a ShouldAutoAccept pass
    -- suppresses the offer and the normal path below accepts.
    -- The verdict is read here with the same arguments the
    -- normal path uses; ShouldAutoAccept is a pure verdict, so
    -- the second read below returns the same result.
    local guideAccepts = false
    if type(FG.Automation.ShouldAutoAccept) == "function" then
      local verdict = FG.Automation.ShouldAutoAccept(
        qid, quest, Init.committedHorizon, Init.lastSnapshot,
        shiftPaused, Init.doNotAutomate, false)
      guideAccepts = verdict == true
    end
    if session ~= nil and shiftPaused ~= true
        and not guideAccepts
        and autoAcceptFlag ~= true and partnerHas
        and not (Init.doNotAutomate and Init.doNotAutomate[qid])
        and not snapSkipped then
      FG.ShareOfferPrompt.Show(qid,
        quest.name or ("Quest " .. tostring(qid)),
        session.partnerName)
      return
    end
  end
  local ok, reason = FG.Automation.ShouldAutoAccept(
    qid, quest, Init.committedHorizon, Init.lastSnapshot,
    FG.ApiCompat.IsShiftPaused(), Init.doNotAutomate, false)
  if ok and plannedOnlyHoldActive() then
    -- Held before the first plan (fix pass 9, F15): the accept
    -- never fires. The reason becomes outside_horizon, a policy
    -- rejection, so a held known quest records nothing; an offer
    -- ShouldAutoAccept already refused keeps its own reason and
    -- its recording path below (an unknown quest is still a
    -- genuine failed pickup, fix pass 8 report F5).
    ok, reason = false, "outside_horizon"
  end
  if ok then
    FG.ApiCompat.AcceptActiveQuest()
  elseif qid ~= nil and quest ~= nil and quest.dungeon_id ~= nil then
    printMsg("Dungeon quest held for manual accept: " .. (quest.name or tostring(qid)))
  elseif reason ~= nil and qid ~= nil and Init.captureStore ~= nil then
    local p = Init.lastPlayerPos or {}
    local now = FG.ApiCompat.GetTimeSeconds()
    if reason == "unknown_quest_record" then
      FG.Capture.RecordUnknownQuest(Init.captureStore, qid, "Offered Quest " .. qid,
        p.zoneId, p.x, p.y, now)
      -- Fix pass 8 (report F5): an offer the data does not know is
      -- a genuine failed pickup, not a policy rejection (see the
      -- classification in Capture.lua), so it is recorded as one
      -- alongside the unknown-quest record.
      FG.Capture.RecordFailedPickup(Init.captureStore, qid, p.zoneId, p.x, p.y,
        reason, now)
      -- A8 discrepancy: expected a quest the data knows, observed
      -- an offer the data does not know.
      if FG.Capture.RecordDiscrepancy and FG.Automation.FactsKey then
        FG.Capture.RecordDiscrepancy(Init.captureStore, qid,
          "known_quest", reason, now,
          FG.Automation.FactsKey(Init.lastSnapshot))
      end
    elseif not FG.Capture.IsPolicyRejection(reason) then
      -- Genuine failed pickup only: policy rejections (paused,
      -- skipped, do-not-automate, repeatable, dungeon, off-plan)
      -- are the addon declining, not a pickup failure, and are
      -- never recorded. A discrepancy is recorded alongside, and
      -- Automation holds the quest until the facts change (A8).
      FG.Capture.RecordFailedPickup(Init.captureStore, qid, p.zoneId, p.x, p.y,
        reason, now)
      if FG.Capture.RecordDiscrepancy and FG.Automation.FactsKey then
        FG.Capture.RecordDiscrepancy(Init.captureStore, qid,
          "accept_available", reason, now,
          FG.Automation.FactsKey(Init.lastSnapshot))
      end
    end
  end
end

local function handleQuestProgress()
  if ForeverGuideDB and ForeverGuideDB.autoDisabled then return end
  if FG.ApiCompat == nil or FG.ApiCompat.IsShiftPaused() then return end
  -- Do-not-automate gate (fix pass 42, cluster C): the sibling
  -- completion path routes through Automation.EvaluateTurnIn,
  -- which refuses quests on the do-not-automate list; this
  -- progress-frame path completes directly, so it reads the
  -- active quest id and applies the same refusal itself.
  local qid = nil
  if type(FG.ApiCompat.GetActiveQuestId) == "function" then
    qid = FG.ApiCompat.GetActiveQuestId()
  end
  if qid ~= nil and Init.doNotAutomate ~= nil
      and Init.doNotAutomate[qid] then
    return
  end
  if FG.ApiCompat.CanCompleteActiveQuest() then
    FG.ApiCompat.CompleteActiveQuest()
  end
end

local function handleQuestComplete()
  if ForeverGuideDB and ForeverGuideDB.autoDisabled then return end
  if FG.Automation == nil or FG.ApiCompat == nil then return end
  local qid = FG.ApiCompat.GetActiveQuestId()
  local n, candidates = FG.ApiCompat.GetQuestRewardCandidates()
  local decision = FG.Automation.EvaluateTurnIn(
    qid, n, candidates, FG.ApiCompat.IsShiftPaused(), Init.doNotAutomate, false)
  if decision.action == "complete" then
    FG.ApiCompat.FinishActiveQuest(decision.choiceIndex)
  elseif decision.action == "highlight_only" then
    FG.ApiCompat.HighlightQuestRewardChoice(decision.highlightIndex)
    -- Fix pass 18 (fp15 basis rule): the highlight states the
    -- basis it actually uses, per Automation.BestRewardIndex:
    -- usable first, then item level, then vendor value. It does
    -- not compare stats against what you wear; that advice waits
    -- on a stat source (fp15) and remains optional.
    printMsg("Multiple rewards offered: item highlighted (#"
      .. tostring(decision.highlightIndex)
      .. ") - basis: usable, then item level, then vendor value"
      .. " - please pick manually.")
  end
end

-- ---------------------------------------------------------------------------
-- /fg why and /fg diag (fix pass 34, cluster B)
-- ---------------------------------------------------------------------------

-- A quest id container in this codebase is either a set
-- ({ [questId] = true }) or a list ({ questId, ... }); a list
-- entry can also be a record carrying questId. Read all three
-- shapes so an explanation never depends on which one a given
-- store happened to use.
local function idContainerHas(container, qid)
  if type(container) ~= "table" then return false end
  -- List shaped containers (fix pass 39, R09): a sorted list
  -- like frontier.dungeonGated or frontier.eligible carries
  -- its quest ids as VALUES at indices 1..n, so the raw index
  -- probe container[qid] reads the list's qid-th element, not
  -- membership: for qid 2 any two element list answered true.
  -- A list is detected by a non-boolean first element (a quest
  -- id number or a record table); set shaped containers store
  -- boolean true values, so a set holding quest 1 still reads
  -- as a set. List shaped containers are read by the value
  -- scan below only.
  local first = container[1]
  local isList = first ~= nil and type(first) ~= "boolean"
  if not isList and container[qid] then return true end
  for _, v in ipairs(container) do
    if v == qid then return true end
    if type(v) == "table" and v.questId == qid then return true end
  end
  return false
end

local function findQuestEntry(list, qid)
  if type(list) ~= "table" then return nil end
  for _, entry in ipairs(list) do
    if type(entry) == "table" and entry.questId == qid then
      return entry
    end
  end
  return nil
end

local function capitalizeFirst(text)
  text = tostring(text or "")
  if text == "" then return text end
  return text:sub(1, 1):upper() .. text:sub(2)
end

local function asSentence(text)
  text = tostring(text or "")
  if text:sub(-1) == "." then return text end
  return text .. "."
end

local EXCLUDED_REASON_TEXT = {
  ["library hand-ins unconfirmed"] =
    "This reward needs several book hand-ins. The guide waits for your log to confirm it is ready",
  ["optional library book"] =
    "The book is outside the city and pays little XP. You can pin it to include it",
  ["no travel path to objective"] =
    "The guide cannot find a travel path to it from here",
  ["missing coordinates"] =
    "The guide has no usable location for it",
  ["item starter unconfirmed"] =
    "It starts from an item, and the guide cannot confirm the pickup yet",
  ["dungeon entrance unreachable"] =
    "Its dungeon entrance cannot be reached from here",
  ["dungeon exit unreachable"] =
    "Its dungeon exit cannot be reached from here",
  ["quest failed"] =
    "It is marked failed in your quest log",
}

local BLOCKED_REASON_TEXT = {
  ["low XP leaf, no downstream unlock"] =
    "It gives too little XP and unlocks nothing further",
  ["low XP joint prerequisite, no bridge credit"] =
    "It gives too little XP for the quests it unlocks",
  ["no usable coordinates, excluded from planning"] =
    "The guide has no usable location for it",
  ["excluded by RouteHint"] =
    "A route hint excludes it",
  ["eligibility unknown, needs review"] =
    "The guide cannot confirm you can take it",
}

local function dungeonOffText(name)
  return name .. ": it belongs to a dungeon that is set to Off. "
    .. "Open the Dungeon Panel in Settings if you want to run it."
end

local function skippedText(name)
  return name .. ": you skipped this quest. Open the Cleanup "
    .. "List in Settings to restore it."
end

-- Explain one quest in one plain line, from the snapshot, the
-- committed plan, and the frontier and exclusions the last
-- recompute retained. Read-only: nothing here changes state.
function Init.ExplainQuest(arg)
  local raw = tostring(arg or ""):match("^%s*(.-)%s*$") or ""
  local quests = (FG.Data and FG.Data.quests) or {}
  local qid = nil
  local quest = nil
  if raw:match("^%d+$") then
    qid = tonumber(raw)
    quest = quests[qid]
    if quest == nil then
      return "Quest " .. tostring(qid) .. " is not in the guide data."
    end
  else
    local matches = {}
    local wanted = raw:lower()
    for id, candidateQuest in pairs(quests) do
      if type(candidateQuest) == "table"
          and type(candidateQuest.name) == "string"
          and candidateQuest.name:lower() == wanted then
        matches[#matches + 1] = id
      end
    end
    table.sort(matches)
    if #matches == 0 then
      return 'No quest named "' .. raw .. '" is in the guide data. '
        .. "Check the spelling, or use the quest id from your quest log."
    end
    if #matches > 1 then
      local ids = {}
      for i = 1, #matches do ids[#ids + 1] = tostring(matches[i]) end
      return 'More than one quest is named "'
        .. tostring(quests[matches[1]].name) .. '" (ids '
        .. table.concat(ids, ", ")
        .. "). Use the quest id so the guide can tell them apart."
    end
    qid = matches[1]
    quest = quests[qid]
  end
  local name = tostring(quest.name or ("Quest " .. tostring(qid)))
  local prefix = name .. ": "
  local snap = Init.lastSnapshot

  if snap ~= nil and idContainerHas(snap.completedQuests, qid) then
    return prefix .. "you already completed this quest."
  end
  -- Report what the comparison showed when the first step was
  -- selected. No future stop is guaranteed after progress changes.
  local function circuitNote(step)
    local other = step.circuitQuestId
    if not other or not step.circuitSaving then return "" end
    local job = quests[other]
    local label = job and job.name and (job.name .. " (" .. other .. ")")
      or ("quest " .. other)
    return " Combining this trip with " .. label .. " was projected to save "
      .. step.circuitSaving .. " seconds of travel. The route updates after progress."
  end

  local horizon = Init.committedHorizon
  local function carryNote()
    local function nameFor(id)
      return (quests[id] and quests[id].name or "Quest") .. " (" .. id .. ")"
    end
    for _, trip in ipairs(horizon and horizon.tripSchedule or {}) do
      if trip.questId == qid then
        local minutes = math.max(0, math.ceil((trip.started + FG.Tuning.tripScheduleSeconds
          - (snap and snap.timeSeconds or trip.started)) / 60))
        local back = trip.back and (" and return with " .. nameFor(trip.back)
          .. " from level " .. trip.backLevel) or ""
        return " Planned visit with " .. nameFor(trip.visit) .. " from level "
          .. trip.visitLevel .. back .. ". Estimated travel saved if combined is "
          .. trip.saving .. " seconds. Rechecked for up to " .. minutes
          .. " more min, through level " .. trip.expiry .. ". Pin to go now."
      end
    end
    local h = horizon and horizon.carryTrip
    if not h or (h.questId ~= qid and h.second ~= qid) then return "" end
    local minutes = math.max(0, math.ceil((h.started + FG.Tuning.carryMaxSeconds
      - (snap and snap.timeSeconds or h.started)) / 60))
    if h.delivery then
      local saving = h.second == qid and h.secondSaving or h.saving
      return " Waiting to share a trip with " .. nameFor(h.delivery) .. ". Estimated travel saved if combined is "
        .. saving .. " seconds. Pin to go now. Rechecked until pickup, a route change, level "
        .. (h.level+2) .. " or " .. minutes .. " more min."
    end
    return " Possible collection trip with " .. nameFor(h.field) .. " and the return with "
      .. nameFor(h.back) .. ". The original estimate saved " .. h.saving
      .. " seconds of travel if both trips happen. Pin to prioritize it. Rechecked on each plan for"
      .. " up to " .. minutes .. " more min, while your level and trips still fit."
  end
  -- Fix pass 37 (intake F): the specific reasons below (skipped,
  -- current or next step, plan-excluded, dungeon gated, frontier
  -- blocked) outrank the generic in-log answer, so they are
  -- checked before it. Only the failed and ready-to-turn-in
  -- answers keep priority over them, inside the log branch.
  local logEntry = nil
  if snap ~= nil and type(snap.questLog) == "table" then
    logEntry = findQuestEntry(snap.questLog, qid)
    if logEntry ~= nil then
      if logEntry.isFailed then
        return prefix .. "it is in your quest log but marked failed. "
          .. "Abandon it and pick it up again to retry."
      end
      if logEntry.readyToTurnIn then
        local current = horizon and horizon.currentStep
        local note = ""
        if current and current.questId == qid and current.stepKind == "TurnIn" then
          note = circuitNote(current)
        end
        return prefix .. "it is in your quest log and ready to turn in." .. note .. carryNote()
      end
    end
  end
  if snap ~= nil and idContainerHas(snap.skippedStops, qid) then
    return skippedText(name)
  end

  -- Block explanation (fix pass 63): when the plan step
  -- carrying this quest groups other work with it, the why
  -- names every member and the reason it was grouped
  -- (contract R11): same-quest members are this quest's own
  -- objectives in the same place; other members are
  -- co-located quests worked together here.
  local function blockNote(step)
    if step == nil or type(step.block) ~= "table"
        or type(step.block.members) ~= "table"
        or #step.block.members < 2 then
      return ""
    end
    local own, other, named = {}, {}, {}
    for i = 1, #step.block.members do
      local m = step.block.members[i]
      if m.questId == qid and m.sameQuest then
        own[#own + 1] = m.objectiveText or m.name
          or ("objective " .. tostring(m.objectiveIndex))
      elseif m.questId and m.questId ~= qid and not named[m.questId] then
        named[m.questId] = true
        other[#other + 1] = m.name
          or ("Quest " .. tostring(m.questId))
      end
    end
    local parts = {}
    if #own > 0 then
      parts[#parts + 1] = "Its objectives "
        .. table.concat(own, ", ")
        .. " are grouped into this one step because they are "
        .. "the same quest in the same place."
    end
    if #other > 0 then
      parts[#parts + 1] = "Worked together with it here: "
        .. table.concat(other, ", ")
        .. ", grouped because they are in the same place."
    end
    if #parts == 0 then return "" end
    return " " .. table.concat(parts, " ")
  end

  -- Retention note (Council Pass 4): a step carrying the
  -- planner's heldFromPrevPlan stamp is the active handoff hold;
  -- /fg why names the hold and its release condition (contract
  -- R11: the hold releases when the quest is taken into the log,
  -- completed, or its window passes).
  local function holdNote(step)
    if step ~= nil and step.questId == qid and step.heldFromPrevPlan then
      return " It is held from your previous plan because its"
        .. " window closes at this level; the hold releases"
        .. " when you pick it up, finish it, or outlevel it."
    end
    return ""
  end

  -- The arrow can target any member of the block. All members
  -- share its trip, but only the held quest has a retention note.
  local function includes(step)
    return type(step) == "table" and (step.questId == qid
      or (type(step.block) == "table" and findQuestEntry(step.block.members, qid)))
  end
  if horizon ~= nil and includes(horizon.currentStep) then
    return prefix .. "it is your current step."
      .. blockNote(horizon.currentStep)
      .. holdNote(horizon.currentStep)
      .. circuitNote(horizon.currentStep) .. carryNote()
  end
  local camp = horizon and horizon.pendingCamp
  if not logEntry and camp and camp.questId == qid then
    local other = quests[camp.visit]
    local label = (other and other.name or "quest") .. " (" .. camp.visit .. ")"
    return prefix .. "pick it up with " .. label .. " at level " .. camp.visitLevel
      .. " if the trip still fits. Estimated travel saved is " .. camp.saving
      .. " seconds. Pin to go now."
  end
  if logEntry then
    local note = carryNote()
    if note ~= "" then return prefix .. "it is in your log for a later stop." .. note end
  end
  if horizon ~= nil and type(horizon.nextSteps) == "table" then
    for i = 1, #horizon.nextSteps do
      local step = horizon.nextSteps[i]
      if includes(step) then
        return prefix .. "it is step " .. tostring(i + 1)
          .. " in your current plan." .. blockNote(step)
          .. holdNote(step)
      end
    end
  end

  local excluded = findQuestEntry(Init.lastPlanExcluded, qid)
  if excluded ~= nil then
    if excluded.reason == "dungeon is Off" then
      return dungeonOffText(name)
    end
    local plain = EXCLUDED_REASON_TEXT[excluded.reason]
      or capitalizeFirst(excluded.reason)
    return prefix .. "not in the plan. " .. asSentence(plain)
  end

  local frontier = Init.lastFrontier
  if frontier ~= nil and idContainerHas(frontier.dungeonGated, qid) then
    return dungeonOffText(name)
  end

  local blocked = frontier ~= nil and findQuestEntry(frontier.blocked, qid)
    or nil
  if blocked ~= nil then
    if blocked.reason == "skipped by player" then
      return skippedText(name)
    end
    local plain = BLOCKED_REASON_TEXT[blocked.reason]
      or capitalizeFirst(blocked.reason)
    return prefix .. "not in the plan. " .. asSentence(plain)
  end

  -- The generic in-log answer (fix pass 37, intake F): only
  -- reached when no specific reason above claimed the quest.
  if logEntry ~= nil then
    return prefix .. "it is in your quest log. Finish its objectives "
      .. "and the guide will route you to hand it in."
  end

  if frontier == nil then
    return prefix .. "no plan has been calculated yet, so there is "
      .. "nothing to explain. Move a few steps and try again."
  end

  local unresolved = findQuestEntry(frontier.unresolved, qid) ~= nil
  if idContainerHas(frontier.eligible, qid) then
    local line = prefix .. "you can take this quest, but the plan "
      .. "picked other quests first. It may come up as you finish steps."
    if unresolved then
      line = line .. " Its pickup could not be confirmed, so check "
        .. "at the quest giver."
    end
    return line
  end

  return prefix .. "it is not in the current plan, and the planner "
    .. "recorded no specific reason."
end

-- The diagnostics lines /fg diag prints, one string per line.
-- Read-only: versions, pairing, the current step, and the error
-- counters the runtime already keeps. The diagnostic build
-- (fp60 diag) appends four more lines at the end: the position
-- the most recent snapshot build priced from, the hydration
-- gate's signal state, the most recent candidate's lead step,
-- and whether a route proposal is pending.
function Init.DiagLines()
  local lines = {}
  lines[#lines + 1] = "Diagnostics:"
  local dataVersion = FG.Data and FG.Data.manifest
    and FG.Data.manifest.data_version
  lines[#lines + 1] = "Data version: "
    .. (dataVersion ~= nil and tostring(dataVersion) or "unknown")
  local protocol = FG.PartySync and FG.PartySync.SYNC_PROTOCOL
  lines[#lines + 1] = "Sync protocol: "
    .. (protocol ~= nil and tostring(protocol) or "unknown")
  local session = Init.partySession
  if session == nil or session.status == nil
      or session.status == "solo" then
    lines[#lines + 1] = "Pairing: solo"
  else
    local line = "Pairing: " .. tostring(session.status)
    local partnerName = session.partnerState
      and session.partnerState.name
    if partnerName ~= nil then
      line = line .. " with " .. tostring(partnerName)
    end
    lines[#lines + 1] = line
  end
  local step = Init.committedHorizon
    and Init.committedHorizon.currentStep
  if step ~= nil then
    lines[#lines + 1] = "Current step: " .. tostring(step.questId)
      .. " (" .. tostring(step.stepKind) .. ")"
  else
    lines[#lines + 1] = "Current step: none"
  end
  lines[#lines + 1] = "Runtime errors: "
    .. tostring(Init.runtimeErrorCount or 0)
  if Init.lastRuntimeError ~= nil then
    lines[#lines + 1] = "Last error: "
      .. tostring(Init.lastRuntimeError)
  end
  local failedRegs = Init.failedEventRegistrations
  local failedCount = type(failedRegs) == "table" and #failedRegs or 0
  if failedCount > 0 then
    local names = {}
    for i = 1, failedCount do
      names[#names + 1] = tostring(failedRegs[i])
    end
    lines[#lines + 1] = "Failed event registrations: "
      .. tostring(failedCount) .. ": " .. table.concat(names, ", ")
  else
    lines[#lines + 1] = "Failed event registrations: 0"
  end
  local callbackErrors = FG.ApiCompat
    and FG.ApiCompat.callbackErrors
  local callbackCount = type(callbackErrors) == "table"
    and #callbackErrors or 0
  lines[#lines + 1] = "Callback errors: " .. tostring(callbackCount)
  if callbackCount > 0 then
    local last = callbackErrors[callbackCount]
    lines[#lines + 1] = "Last callback error: "
      .. tostring(last and last.key) .. ": "
      .. tostring(last and last.error)
  end
  -- Diagnostic build (fp60 diag): the position the most recent
  -- State.Build resolved into the snapshot the planner priced
  -- from, retained on the snapshot itself (snap.player). Not a
  -- fresh live read: at diag time the player may have moved,
  -- and the question is what the build saw, not where the
  -- player stands now.
  local snapPlayer = Init.lastSnapshot and Init.lastSnapshot.player
  if snapPlayer ~= nil and snapPlayer.zoneId ~= nil
      and snapPlayer.x ~= nil and snapPlayer.y ~= nil then
    lines[#lines + 1] = "Snapshot position: zone "
      .. tostring(snapPlayer.zoneId) .. " ("
      .. string.format("%.2f", snapPlayer.x) .. ", "
      .. string.format("%.2f", snapPlayer.y) .. ")"
  else
    lines[#lines + 1] = "Snapshot position: none"
  end
  local function flagBit(value) return value and "1" or "0" end
  lines[#lines + 1] = "Hydration: armed="
    .. (Init._hydrationArmedAt ~= nil and "yes" or "no")
    .. " questlog=" .. flagBit(Init._hydrationQuestLog)
    .. " position=" .. flagBit(Init._hydrationPosition)
    .. " hearth=" .. flagBit(Init._hydrationHearth)
    .. " done=" .. flagBit(Init._hydrationDone)
    .. " valve=" .. (Init._hydrationValveFired
      and "fired" or "not fired")
  if Init.lastCandidateLeadQuestId ~= nil then
    lines[#lines + 1] = "Candidate lead: "
      .. tostring(Init.lastCandidateLeadQuestId) .. " ("
      .. tostring(Init.lastCandidateLeadStepKind) .. ")"
  else
    lines[#lines + 1] = "Candidate lead: none"
  end
  local proposal = Init.pendingProposal
  if proposal ~= nil then
    local lead = proposal.horizon and proposal.horizon.currentStep
    if lead ~= nil and lead.questId ~= nil then
      lines[#lines + 1] = "Proposal pending: yes (lead "
        .. tostring(lead.questId) .. ")"
    else
      lines[#lines + 1] = "Proposal pending: yes"
    end
  else
    lines[#lines + 1] = "Proposal pending: no"
  end
  -- Corrective pass 8 observability (P8-09 to P8-13): read-only
  -- surfaces over state the normal paths already produced. No
  -- line here triggers a recomputation, a cache build, or any
  -- decision; absent modules render explicit unknown forms.
  local snap = Init.lastSnapshot
  local function orUnknown(v)
    if v == nil then return "unknown" end
    return tostring(v)
  end
  lines[#lines + 1] = "Sync trust: local log "
    .. orUnknown(snap and snap.questLogStatus) .. " (gen "
    .. orUnknown(snap and snap.questLogGeneration) .. "), completed "
    .. orUnknown(snap and snap.completedStatus) .. " (gen "
    .. orUnknown(snap and snap.completedGeneration)
    .. "); partner log "
    .. (snap ~= nil and snap.partnerLogStatus ~= nil
      and tostring(snap.partnerLogStatus) or "none")
    .. ", partner completed "
    .. (snap ~= nil and snap.partnerCompletedStatus ~= nil
      and tostring(snap.partnerCompletedStatus) or "none")
  local session = Init.partySession
  lines[#lines + 1] = "Session revision: state "
    .. orUnknown(snap and snap.stateVersion) .. ", published "
    .. (session ~= nil and session.lastPublishedRevision ~= nil
      and tostring(session.lastPublishedRevision) or "none")
    .. ", incorporated "
    .. (session ~= nil and session.incorporatedPartnerRev ~= nil
      and tostring(session.incorporatedPartnerRev) or "none")
  lines[#lines + 1] = "Recomputes: "
    .. tostring(Init.diagRecomputeCount or 0) .. ", last trigger: "
    .. (Init.diagLastTrigger or "none") .. ", observed change: "
    .. (Init.diagLastRecomputeReason or "none") .. ", outcome: "
    .. (Init.diagLastOutcome or "none")
  if step ~= nil then
    lines[#lines + 1] = "Current step detail: assignee "
      .. (step.assignee ~= nil and tostring(step.assignee)
        or "unknown") .. ", priced "
      .. (step.estimatedSeconds ~= nil
        and (string.format("%.1f", step.estimatedSeconds) .. "s")
        or "unknown")
  else
    lines[#lines + 1] = "Current step detail: none"
  end
  local frontier = Init.lastFrontier
  if frontier ~= nil and type(frontier.blocked) == "table" then
    local counts = {}
    local order = {}
    for i = 1, #frontier.blocked do
      local reason = tostring(frontier.blocked[i].reason or "unknown")
      if counts[reason] == nil then
        counts[reason] = 0
        order[#order + 1] = reason
      end
      counts[reason] = counts[reason] + 1
    end
    table.sort(order, function(a, b)
      if counts[a] ~= counts[b] then return counts[a] > counts[b] end
      return a < b
    end)
    local shown = {}
    for i = 1, math.min(#order, 8) do
      shown[#shown + 1] = order[i] .. " x" .. tostring(counts[order[i]])
    end
    if #order > 8 then
      shown[#shown + 1] = "+" .. tostring(#order - 8) .. " more classes"
    end
    lines[#lines + 1] = "Blocked reasons: "
      .. tostring(#frontier.blocked) .. " across "
      .. tostring(#order) .. " classes: "
      .. (#shown > 0 and table.concat(shown, ", ") or "none")
  else
    lines[#lines + 1] = "Blocked reasons: none recorded"
  end
  local elig = FG.Eligibility
  local router = FG.TravelRouter
  if elig ~= nil and router ~= nil
      and type(elig.BridgeCacheStats) == "function"
      and type(router.PriceCacheGenerationCount) == "function" then
    local bs = elig.BridgeCacheStats()
    local fs = elig.FrontierReuseStats()
    local staticCount, transientCount = router.PriceCacheClassCounts()
    lines[#lines + 1] = "Caches: price gens "
      .. tostring(router.PriceCacheGenerationCount()) .. " entries "
      .. tostring(router.PriceCacheEntryCount()) .. " (static "
      .. tostring(staticCount) .. ", transient "
      .. tostring(transientCount) .. "), tail memo "
      .. tostring(router.TailMemoEntryCount()) .. ", middle sigs "
      .. tostring(router.MiddleCacheSignatureCount())
      .. "; bridge hits " .. tostring(bs.hits) .. " misses "
      .. tostring(bs.misses) .. "; frontier reuse "
      .. tostring(fs.reused) .. "/" .. tostring(fs.considered)
  else
    lines[#lines + 1] = "Caches: unknown"
  end
  return lines
end

-- ---------------------------------------------------------------------------
-- Slash Commands (/fg)
-- ---------------------------------------------------------------------------

SLASH_FOREVERGUIDE1 = "/fg"
SLASH_FOREVERGUIDE2 = "/foreverguide"
SlashCmdList["FOREVERGUIDE"] = function(msg)
  local cmd, arg = string.match(tostring(msg or ""), "^%s*(%S*)%s*(.-)%s*$")
  cmd = string.lower(cmd or "")
  if cmd == "" or cmd == "show" then
    if FG.Viewer and FG.Viewer.SetShown then FG.Viewer.SetShown(true) end
  elseif cmd == "hide" then
    if FG.Viewer and FG.Viewer.SetShown then FG.Viewer.SetShown(false) end
  elseif cmd == "itinerary" then
    ensureSavedVars()
    if arg == "skip" then Init.ToggleSkip(0) return end
    if arg == "on" or arg == "off" then
      ForeverGuideCharDB.itineraryOff = arg == "off"
      Init.Recompute(true)
    end
    printMsg(not FG.RoutePlan and "No itinerary in this build."
      or (ForeverGuideCharDB.itineraryOff and "Itinerary disabled." or "Itinerary enabled for matching solo runs."))
  elseif cmd == "camps" then
    local seconds = tonumber(arg)
    if arg == "off" then
      Init.campSeconds = nil
      printMsg("Solo camps disabled.")
    elseif seconds and seconds >= FG.Tuning.objectiveSecondsPerKill and seconds <= 600 then
      Init.campSeconds = seconds
      printMsg("Solo camps enabled. Up to 5% of session time, 10 minutes per level including travel. Count recovery and respawns in your pace.")
    else
      printMsg("Use /fg camps <seconds per kill, 20-600> or /fg camps off.")
      return
    end
    Init.Recompute(true)
  elseif cmd == "deathskip" and FG.DeathSkip then
    FG.DeathSkip.Command(arg, Init, printMsg)
  elseif cmd == "auto" then
    Init.ToggleAuto()
    printMsg("Automation: " .. (ForeverGuideDB.autoDisabled and "PAUSED" or "ON"))
  elseif cmd == "planned" then
    ensureSavedVars()
    ForeverGuideDB.autoAcceptPlannedOnly =
      not (ForeverGuideDB.autoAcceptPlannedOnly == true)
    printMsg("Planned-only auto-accept: "
      .. (ForeverGuideDB.autoAcceptPlannedOnly and "ON" or "OFF"))
    Init.Recompute(true)
  elseif cmd == "arrow" then
    if FG.Arrow then FG.Arrow.Toggle() end
  elseif cmd == "compass" then
    if FG.Compass then FG.Compass.Toggle() end
  elseif cmd == "dungeon" then
    local previous = Init.lastSnapshot
    Init.Recompute(true)
    local fresh = Init.lastSnapshot and Init.lastSnapshot ~= previous
      and Init.diagLastOutcome ~= "recompute error" and not Init._positionCommitRetry
      and (not Init.partySession or Init.partySession.status == "solo")
    local offer = fresh and FG.Camps.DungeonOption(Init.lastSnapshot, FG.Data, FG.Tuning)
    if not offer then
      printMsg("No ready dungeon pickup found. See /fg dungeons for all options.")
    elseif arg == tostring(offer.area) then
      Init.SetDungeonMode(offer.id, "Pickup")
      if FG.DungeonPanel and FG.DungeonPanel.ShowQuests then
        FG.DungeonPanel.ShowQuests(offer.id, offer.questId)
      end
      printMsg(offer.directions .. " In /fg dungeons choose Run Dungeon when ready or Off to resume solo.")
    else
      printMsg(offer.prompt)
    end
  elseif cmd == "dungeons" then
    if FG.DungeonPanel then FG.DungeonPanel.Toggle() end
  elseif cmd == "cleanup" then
    if FG.CleanupDrawer then FG.CleanupDrawer.Toggle() end
  elseif cmd == "why" then
    if arg == nil or arg == "" then
      printMsg("Usage: /fg why <quest name or id>")
    else
      printMsg(Init.ExplainQuest(arg))
    end
  elseif cmd == "diag" then
    for _, line in ipairs(Init.DiagLines()) do
      printMsg(line)
    end
  elseif cmd == "sync" then
    Init.ManualSync(arg)
  elseif cmd == "solo" then
    if Init.partySession then
      FG.PartySync.Disconnect(Init.partySession, true)
      Init.Recompute(true)
      printMsg("Switched to Solo mode.")
    end
  elseif cmd == "record" then
    if FG.Recorder then
      local jsonStr = FG.Recorder.ExportJson(Init.captureStore, Init.recorder)
      ForeverGuideDB.lastCaptureExport = jsonStr
      printMsg(string.format("Saved Capture JSON export (%d bytes, %d objectives, %d legs) in SavedVariables.",
        #jsonStr,
        #(Init.captureStore and Init.captureStore.objectives or {}),
        #(Init.captureStore and Init.captureStore.travelLegs or {})))
    end
  elseif cmd == "status" then
    local step = Init.committedHorizon and Init.committedHorizon.currentStep
    printMsg(string.format("Data=%s | Step=%s (%s) | Mode=%s",
      tostring(FG.Data and FG.Data.manifest and FG.Data.manifest.data_version),
      tostring(step and step.questId or "none"),
      tostring(step and step.stepKind or "-"),
      tostring(Init.partySession and Init.partySession.status or "solo")))
  elseif cmd == "scale" then
    ensureSavedVars()
    local current = ForeverGuideDB.frameScale
    if type(current) ~= "number" then current = 1 end
    if arg == nil or arg == "" then
      printMsg(string.format("Frame scale: %.2f", current))
    else
      local v = nil
      if arg == "+" then
        v = current + 0.05
      elseif arg == "-" then
        v = current - 0.05
      else
        v = tonumber(arg)
      end
      if v == nil then
        printMsg(string.format("Frame scale: %.2f", current))
      else
        if v < 0.8 then v = 0.8 end
        if v > 1.2 then v = 1.2 end
        v = math.floor(v * 20 + 0.5) / 20
        ForeverGuideDB.frameScale = v
        Init.ApplyFrameSettings()
        printMsg(string.format("Frame scale: %.2f", v))
      end
    end
  elseif cmd == "lock" then
    ensureSavedVars()
    ForeverGuideDB.framesLocked = true
    Init.ApplyFrameSettings()
    printMsg("Frames: LOCKED")
  elseif cmd == "unlock" then
    ensureSavedVars()
    ForeverGuideDB.framesLocked = false
    Init.ApplyFrameSettings()
    printMsg("Frames: UNLOCKED")
  elseif cmd == "settings" or cmd == "config" or cmd == "options" then
    if FG.SettingsPanel and FG.SettingsPanel.Toggle then
      FG.SettingsPanel.Toggle()
    end
  elseif cmd == "reset" then
    Init.ResetFramePositions()
  else
    printMsg("Commands: /fg [show|hide|settings|auto|planned|arrow|compass|camps|deathskip|dungeon [id]|dungeons|cleanup|sync <name>|solo|record|status|why <quest>|diag|scale <0.8-1.2>|lock|unlock|reset]")
  end
end

-- ---------------------------------------------------------------------------
-- WoW Event Dispatcher & 1s Tick
-- ---------------------------------------------------------------------------

-- Staged hearth bind candidate (fix pass 39, R01):
-- CONFIRM_BINDER fires when the player is ASKED to rebind,
-- before the bind commits, and GetBindLocation still returns
-- the old bind's name at that moment, so the position read
-- there is staged here and committed only when the bind
-- actually lands (HEARTHSTONE_BOUND, or
-- PLAYER_BIND_POINT_UPDATE with a matching bind name). A
-- cancelled bind leaves the staged candidate uncommitted and
-- it is simply never written. Session local, never saved.
local pendingHearthBind = nil

local events = {
  "ADDON_LOADED", "PLAYER_ENTERING_WORLD", "QUEST_LOG_UPDATE",
  "QUEST_ACCEPTED", "QUEST_TURNED_IN", "QUEST_REMOVED",
  "PLAYER_LEVEL_UP",
  "ZONE_CHANGED_NEW_AREA", "ZONE_CHANGED", "GROUP_ROSTER_UPDATE", "CHAT_MSG_ADDON",
  "DISPLAY_SIZE_CHANGED", "UI_SCALE_CHANGED",
  "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED", "GOSSIP_SHOW", "QUEST_GREETING",
  -- Fix pass 36 (cluster B): target changes drive the opt-in
  -- auto raid marker, and GOSSIP_CLOSED clears the NPC dialog
  -- tracking flag the partner-share check reads.
  -- Fix pass 37 (intake A1, A3): QUEST_FINISHED also clears
  -- that flag (the greeting path never raises GOSSIP_CLOSED)
  -- and hides an orphaned share prompt.
  "PLAYER_TARGET_CHANGED", "GOSSIP_CLOSED", "QUEST_FINISHED",
  "QUEST_DETAIL", "QUEST_PROGRESS", "QUEST_COMPLETE",
  "TAXIMAP_OPENED", "CONFIRM_BINDER", "PLAYER_BIND_POINT_UPDATE",
  -- Fix pass 39 (R01): HEARTHSTONE_BOUND is the commit signal
  -- for the staged bind candidate above; registration goes
  -- through the same pcall loop as every other event, so a
  -- client surface without it records a failed registration
  -- instead of raising, and PLAYER_BIND_POINT_UPDATE remains
  -- as the fallback commit path.
  "HEARTHSTONE_BOUND",
  "PLAYER_DEAD", "PLAYER_ALIVE",
  -- Fix pass 10 Wave 4: profession, reputation, resurrection,
  -- and bag changes all feed the snapshot, so they take the same
  -- coalesced scheduleRecompute path as every other event below
  -- (no dedicated dispatcher branch; they land in the final else).
  "SKILL_LINES_CHANGED", "UPDATE_FACTION", "PLAYER_UNGHOST",
  "BAG_UPDATE_DELAYED",
  -- Fix pass 14: pet tames, losses, and pet spellbook changes
  -- feed the snapshot's pet read, so they take the same generic
  -- scheduleRecompute path (no dedicated dispatcher branch).
  "UNIT_PET", "SPELLS_CHANGED",
  -- Gemini pass B round 3: the pinned catalog for this build
  -- declares SPELL_UPDATE_COOLDOWN (C_SpellBook event,
  -- SpellBookDocumentation.lua line 924 in the Forever
  -- target, payload spellID), so a shortcut going on
  -- cooldown is announced and rebuilds the snapshot through
  -- the same generic path, deliberately, instead of being
  -- noticed as a side effect of the tick watcher's poll.
  -- The poll remains the backstop for the reverse
  -- transition: no event announces a cooldown quietly
  -- expiring. Whether the client fires the event at
  -- runtime is a live-client question the declaration
  -- alone cannot settle; if it never fires, the scoped
  -- poll below still catches a cast the next time any
  -- canonical shortcut is pending in the snapshot.
  "SPELL_UPDATE_COOLDOWN",
  -- Fix pass 17: equipment and durability changes feed the
  -- town-stop card's repair and ammo lines. They take the same
  -- generic path; the card itself also refreshes on the 1s tick
  -- below because its facts live outside the snapshot.
  "PLAYER_EQUIPMENT_CHANGED", "UPDATE_INVENTORY_DURABILITY",
  -- Fix pass 57: XP and rested-XP changes feed State's bucketed
  -- XP snapshot (5 pct / 1 pct buckets avoid replan churn) for
  -- ding-aware turn-ins, rested kill boost, and grind-to-ding advice.
  "PLAYER_XP_UPDATE", "UPDATE_EXHAUSTION",
}
-- Registration failures are recorded, not discarded (fix pass
-- 18, capture F7): a silently unregistered event is a silently
-- missing snapshot input. UNIT_PET registers by unit when the
-- client offers RegisterUnitEvent, falling back to RegisterEvent.
-- The unit token is "player" (fix pass 19, item 5): UNIT_PET
-- fires with the OWNER's unit token, never "pet", so registering
-- for "pet" silently never fires on RegisterUnitEvent clients.
Init.failedEventRegistrations = {}
for _, ev in ipairs(events) do
  local ok, res
  if ev == "UNIT_PET"
      and type(eventFrame.RegisterUnitEvent) == "function" then
    ok, res = pcall(eventFrame.RegisterUnitEvent, eventFrame, ev, "player")
  else
    ok, res = pcall(eventFrame.RegisterEvent, eventFrame, ev)
  end
  if not ok or res == false then
    Init.failedEventRegistrations[#Init.failedEventRegistrations + 1] = ev
  end
end

local tickAccum = 0
local posAccum = 0
-- Dispatcher containment (fix pass 30, L5-04): both script
-- handlers run under a pcall (the SetScript calls at the bottom
-- of this section), so an error in any one event branch or tick
-- path is recorded on the runtime error surface instead of
-- escaping the dispatcher and silently killing that event's
-- remaining work on every future firing. The handlers keep their
-- exact call shapes; only the registration wraps them.
-- Shortcut readiness digest for the tick watcher (Gemini
-- pass B round 2): the same two-character-per-spell
-- availability alphabet State compares (cooldown state,
-- then usability state, over the seat's known spells),
-- computed over any record carrying the three maps.
local function tickSpellDigest(knownSpells, cds, usable)
  if type(knownSpells) ~= "table" then return "" end
  local ids = {}
  for id, known in pairs(knownSpells) do
    if known == true then ids[#ids + 1] = id end
  end
  table.sort(ids, function(x, y)
    return tostring(x) < tostring(y)
  end)
  local parts = {}
  for i = 1, #ids do
    local id = ids[i]
    local cd = "K"
    if cds ~= nil then
      if cds[id] == 0 then
        cd = "R"
      elseif type(cds[id]) == "number" and cds[id] > 0 then
        cd = "C"
      else
        cd = "U"
      end
    end
    local use = "K"
    if usable ~= nil then
      if usable[id] == true then
        use = "R"
      elseif usable[id] == false then
        use = "D"
      else
        use = "U"
      end
    end
    parts[#parts + 1] = tostring(id) .. cd .. use
  end
  return table.concat(parts, ",")
end

-- Whether any canonical shortcut spell sits in a
-- time-driven pending state: cooling down, or unknown in
-- the cooldown dimension. Only clock-driven transitions
-- are polled: a captured-unusable spell is NOT pending,
-- because usability flips are driven by inventory and
-- power events that rebuild the snapshot through the
-- normal event path, where State's readiness comparison
-- bumps the version; no event announces a cooldown
-- quietly expiring, while SPELL_UPDATE_COOLDOWN (above)
-- announces the cast that starts one.
-- The scan covers the canonical shortcut set only (Gemini
-- pass B round 3): ApiCompat captures cooldown and
-- usability evidence for those spells alone, so iterating
-- the whole spellbook read every ordinary spell's missing
-- entry as unknown and kept the watcher polling player
-- state every second forever, including on characters
-- with no travel shortcuts at all, and a real cast was
-- detected only as a side effect of that permanent poll.
-- When the router cannot name the set there is nothing to
-- price travel with anyway, so the watcher stays inactive
-- rather than falling back to the spellbook scan; snapshot
-- rebuilds still arrive through the event path.
local function tickSpellPending(knownSpells, cds, usable)
  if type(knownSpells) ~= "table" then return false end
  local router = FG.TravelRouter
  local ids = nil
  if router ~= nil
      and type(router.ShortcutSpellIds) == "function" then
    ids = router.ShortcutSpellIds()
  end
  if type(ids) ~= "table" then return false end
  for i = 1, #ids do
    local id = ids[i]
    if knownSpells[id] == true then
      if cds ~= nil then
        local v = cds[id]
        if v == nil then return true end
        if type(v) == "number" and v > 0 then return true end
      elseif usable ~= nil and usable[id] == nil then
        return true
      end
    end
  end
  return false
end

local function onUpdate(_, dt)
  posAccum = posAccum + dt
  if posAccum >= 0.2 then
    posAccum = 0
    if Init.campUntil and FG.ApiCompat.GetTimeSeconds() >= Init.campUntil then
      Init.Recompute(true)
    end
    Init.PollPosition()
  end
  tickAccum = tickAccum + dt
  if tickAccum < 1.0 then return end
  tickAccum = 0
  -- Fix pass 17: the town-stop card refreshes on this tick (its
  -- own throttle applies) whether or not a party session exists:
  -- durability, ammo, and pet happiness change without any
  -- snapshot-visible event.
  if initialized and FG.TownStopPanel then
    FG.TownStopPanel.Refresh(false)
  end
  if initialized then
    -- Time-only firing paths (fix pass 18, capture F3): some plan
    -- inputs change with the clock alone and no event fires for
    -- them. When the last snapshot had the hearthstone on
    -- cooldown, or its cooldown was unknown (fix pass 48), read
    -- the live cooldown each tick; the tick it crosses to 0, and
    -- the first tick that learns a known value after an unknown
    -- snapshot, schedule a soft recompute. A pending
    -- challenger whose dwell windows (committed dwell, tactical
    -- dwell, challenger recheck) have all matured on time alone
    -- gets a soft recompute at the deadline, so Hysteresis can
    -- re-evaluate it without waiting for the next game event.
    -- Shared per-tick cooldown capture (Gemini pass D step
    -- D2.8, item V1): the hearth watcher below and the
    -- shortcut readiness watcher after it both read the live
    -- cooldown state, and on a tick where both were pending
    -- they used to capture the full player state twice for
    -- overlapping observations. The capture is lazy and
    -- shared: the first watcher that needs it performs ONE
    -- read, preferring ApiCompat's narrowed cooldown capture
    -- (exactly the three fields the watchers consume, read
    -- through the same factored sections the full capture
    -- uses) and falling back to the full player state when
    -- the narrowed reader is absent. Each watcher still
    -- captures only under its own pending condition, so a
    -- tick with nothing pending performs no read at all, and
    -- both watchers observe the same tick state.
    local tickCapture = nil
    local tickCaptureTried = false
    local function cooldownCapture()
      if tickCaptureTried then return tickCapture end
      tickCaptureTried = true
      if FG.ApiCompat ~= nil
          and type(FG.ApiCompat.GetCooldownState) == "function" then
        local ok, ps = pcall(FG.ApiCompat.GetCooldownState)
        if ok and type(ps) == "table" then tickCapture = ps end
      end
      if tickCapture == nil and FG.ApiCompat ~= nil
          and FG.ApiCompat.GetPlayerState ~= nil then
        local ok, ps = pcall(FG.ApiCompat.GetPlayerState)
        if ok and type(ps) == "table" then tickCapture = ps end
      end
      return tickCapture
    end
    local function captureAvailable()
      return FG.ApiCompat ~= nil
        and (type(FG.ApiCompat.GetCooldownState) == "function"
          or FG.ApiCompat.GetPlayerState ~= nil)
    end
    if Init.lastSnapshot ~= nil and FG.ApiCompat ~= nil then
      local snapCd = Init.lastSnapshot.hearthCooldownSeconds
      local curCd = snapCd
      local prevCd = Init._prevTickHearthCooldown
      -- Fix pass 48 (Opus intake D3): the poll also runs when
      -- the snapshot's cooldown is UNKNOWN (nil). The old guard
      -- required a positive snapshot value, so an unknown
      -- snapshot never healed: the tick never learned the real
      -- value, and the plan kept treating the stone as unusable
      -- until an unrelated event rebuilt the snapshot. The
      -- first tick that learns a known value after an unknown
      -- snapshot schedules one soft recompute; the tracker
      -- update below keeps it from repeating.
      if (snapCd == nil or snapCd > 0) and captureAvailable() then
        local ps = cooldownCapture()
        if ps ~= nil and ps.hearthCooldownSeconds ~= nil then
          curCd = ps.hearthCooldownSeconds
          if snapCd == nil and prevCd == nil then
            scheduleRecompute(false)
          end
        end
      end
      if prevCd ~= nil and curCd ~= nil and prevCd > 0 and curCd == 0 then
        scheduleRecompute(false)
      end
      if curCd ~= nil then Init._prevTickHearthCooldown = curCd end
    end
    -- Shortcut cooldown lifecycle (Gemini pass B round 2):
    -- the spell counterpart of the hearth watcher above.
    -- While the last snapshot has a canonical shortcut
    -- spell cooling or unknown (round 3 scoping, see
    -- tickSpellPending), read the live state each tick and
    -- compare READINESS DIGESTS: a counting-down cooldown
    -- changes no digest and schedules nothing, the tick the
    -- state flips (a cooldown expiring, an unknown
    -- resolving) changes the digest and schedules one soft
    -- recompute, and State's readiness-based version
    -- equality lets that recompute reach planning instead
    -- of dying at the version gate. When nothing is pending
    -- the tracker simply follows the snapshot, so a later
    -- cast (which rebuilds the snapshot through the event
    -- path) re-arms the poll from the new baseline; the
    -- tracker is keyed to the snapshot's stateVersion
    -- (round 3), because a digest recorded against the old
    -- snapshot must not mask the first flip observed
    -- against the new one.
    if Init.lastSnapshot ~= nil and FG.ApiCompat ~= nil
        and captureAvailable() then
      local snap = Init.lastSnapshot
      local snapDigest = tickSpellDigest(snap.knownSpells,
        snap.spellCooldownSeconds, snap.spellUsable)
      if tickSpellPending(snap.knownSpells,
          snap.spellCooldownSeconds, snap.spellUsable) then
        local ps = cooldownCapture()
        if type(ps) == "table" then
          local liveDigest = tickSpellDigest(snap.knownSpells,
            ps.spellCooldownSeconds, ps.spellUsable)
          local prevDigest = Init._prevTickSpellReadiness
          if Init._prevTickSpellSnapVersion
              ~= snap.stateVersion then
            -- The snapshot was rebuilt since the tracker
            -- last observed (an event-driven rebuild, round
            -- 3): the stored digest describes the OLD
            -- snapshot, so compare against the current
            -- snapshot's digest, as on the first pending
            -- tick.
            prevDigest = nil
          end
          if prevDigest == nil then
            if liveDigest ~= snapDigest then
              scheduleRecompute(false)
            end
          elseif liveDigest ~= prevDigest then
            scheduleRecompute(false)
          end
          Init._prevTickSpellReadiness = liveDigest
          Init._prevTickSpellSnapVersion = snap.stateVersion
        end
      else
        Init._prevTickSpellReadiness = snapDigest
        Init._prevTickSpellSnapVersion = snap.stateVersion
      end
    end
    -- Hydration valve (fix pass 60): while the gate is armed
    -- and unhydrated past its window, keep a soft recompute
    -- coming so the valve in hydrationComplete gets a candidate
    -- to commit even in total event silence. The recompute the
    -- valve releases marks hydration done, which stops this.
    if Init._hydrationArmedAt ~= nil and not Init._hydrationDone
        and FG.ApiCompat ~= nil
        and type(FG.ApiCompat.GetTimeSeconds) == "function" then
      local nowH = FG.ApiCompat.GetTimeSeconds()
      if nowH ~= nil
          and (nowH - Init._hydrationArmedAt)
            >= HYDRATION_COMMIT_TIMEOUT_SECONDS then
        scheduleRecompute(false)
      end
    end
    -- First-commit retry (fix pass 61): the valve driver
    -- above stops the moment hydration is done, but hydration
    -- can complete while the first-commit zone guard is still
    -- refusing, when the priced position has not resolved to
    -- a known zone yet. In that state nothing event-driven is
    -- guaranteed to arrive: the audit measured sixty seconds
    -- of ticks with zero recomputes after such a refusal, and
    -- recovery waited for a random event. While no horizon
    -- has committed and hydration is done, each tick
    -- schedules one soft recompute; the first commit ends it,
    -- and a committed horizon never re-enters this branch, so
    -- steady state pays nothing for it.
    if Init.committedHorizon == nil and Init._hydrationDone then
      scheduleRecompute(false)
    end
    -- A transient invalid priced position may be corrected without a
    -- quest or zone event. Retry without discarding the committed route.
    if Init._positionCommitRetry then scheduleRecompute(false) end
    if Init.challengerRecheckAt ~= nil and FG.ApiCompat ~= nil then
      local now = FG.ApiCompat.GetTimeSeconds()
      if now ~= nil and now >= Init.challengerRecheckAt then
        Init.challengerRecheckAt = nil
        scheduleRecompute(false)
      end
    end
  end
  if not initialized or Init.partySession == nil or FG.ApiCompat == nil then
    return
  end
  local now = FG.ApiCompat.GetTimeSeconds()
  local res = FG.PartySync.Tick(Init.partySession, Init.lastSnapshot, Init.committedHorizon, now)
  if res == "STALE_TIMEOUT" or res == "STALE" then
    -- The recompute this transition schedules republishes the
    -- kept plan under stale rules; marking it keeps that commit
    -- from consuming the stale grace it is publishing (fix pass
    -- 50, V5).
    if res == "STALE" then Init._staleTransitionPending = true end
    scheduleRecompute(true)
  end
end

local function onEvent(_, event, ...)
  if event == "ADDON_LOADED" then
    local name = ...
    if name == ADDON_NAME then
      ensureSavedVars()
      -- Pets data release (fix pass 19, item 11): the pets
      -- payload (~5.95 MB in Lua memory) has exactly two
      -- consumers, PetGuide.BuildSuggestions (returns {} for
      -- non-Hunters before touching it) and TownStop (its pet
      -- line is Hunter-gated and its modelCacheKey read is a
      -- nil-safe tostring), so a non-Hunter never needs it.
      -- Init is last in the toc, so every data file has already
      -- run; dropping the reference here, before any recompute
      -- can run, frees it for collection. The class comes from
      -- ApiCompat.GetPlayerState, the same read every other
      -- player fact in this file uses; an unreadable class
      -- keeps the data (fail safe, never nil on a guess).
      if type(FG.Data) == "table" and FG.Data.pets ~= nil
          and FG.ApiCompat ~= nil
          and type(FG.ApiCompat.GetPlayerState) == "function" then
        local okPs, ps = pcall(FG.ApiCompat.GetPlayerState)
        if okPs and type(ps) == "table"
            and type(ps.class) == "string"
            and ps.class ~= "Hunter" then
          FG.Data.pets = nil
        end
      end
      if FG.ApiCompat then FG.ApiCompat.RegisterAddonPrefix() end
      if FG.Viewer then
        local vf = FG.Viewer.Create()
        restoreFramePos("viewer", vf)
      end
      if FG.Arrow then
        local af = FG.Arrow.Create()
        restoreFramePos("arrow", af)
      end
      if FG.Compass then
        local cf = FG.Compass.Create()
        restoreFramePos("compass", cf)
      end
      if FG.ActionPrompt then
        local pf = FG.ActionPrompt.Create()
        restoreFramePos("actionPrompt", pf)
      end
      if FG.StarterAlert and FG.StarterAlert.Create then
        local sf = FG.StarterAlert.Create()
        if sf ~= nil then restoreFramePos("starterAlert", sf) end
      end
      -- Fix pass 38 (Gemini intake claim 3): the share prompt
      -- is created here too, not lazily on first Show, so its
      -- dragged position restores and ApplyFrameSettings
      -- below reaches it (scale, lock, opacity) from the
      -- start, in the same sibling pattern as the prompts
      -- above.
      if FG.ShareOfferPrompt and FG.ShareOfferPrompt.Create then
        local spf = FG.ShareOfferPrompt.Create()
        if spf ~= nil then restoreFramePos("shareOfferPrompt", spf) end
      end
      if FG.DungeonPanel then FG.DungeonPanel.Create() end
      if FG.CleanupDrawer then FG.CleanupDrawer.Create() end
      if FG.TownStopPanel then FG.TownStopPanel.Create() end
      if FG.SettingsPanel then FG.SettingsPanel.Create() end
      Init.ApplyFrameSettings()
      if FG.MapPins then FG.MapPins.Init() end
      if FG.MinimapButton then FG.MinimapButton.Create() end
      initialized = true
      -- No recompute is scheduled here (fix pass 10 Wave 4):
      -- ADDON_LOADED fires before PLAYER_ENTERING_WORLD has
      -- hydrated the player state a snapshot is built from, so a
      -- recompute scheduled from here plans on unhydrated facts
      -- and is immediately redone. The first recompute is
      -- scheduled by PLAYER_ENTERING_WORLD, which falls into the
      -- dispatcher's final else like every later one.
    end
  elseif event == "PLAYER_ENTERING_WORLD" then
    -- Corrective pass 2, F2 (DR-R1-04): the turn-in overlay
    -- is NOT cleared here. Its lifetime keys to the evidence
    -- and its consumption, not to session-segment boundaries:
    -- an entry is dropped when a raw bulk read carries the
    -- quest, when the completed lineage changes, or at
    -- session end (see ApiCompat). Clearing it at this
    -- boundary discarded verified turn-in evidence whenever
    -- the bulk completed read still lagged across it.
    -- Hydration gate arming (fix pass 60): the gate arms only
    -- for a fresh entering-world, which the event's own flags
    -- identify: an initial login or a UI reload. A mid-session
    -- entering-world (zoning, an instance transition) carries
    -- both flags false and does not re-arm: the player state
    -- was hydrated earlier in the session and the position
    -- poll never stopped, so the cold-read window this gate
    -- covers does not reopen. A bare firing without the flags
    -- (a harness shape the real client never produces) leaves
    -- the gate as it was.
    local isInitialLogin, isReloadingUi = ...
    if isInitialLogin or isReloadingUi then
      Init._hydrationArmedAt = 0
      if FG.ApiCompat ~= nil
          and type(FG.ApiCompat.GetTimeSeconds) == "function" then
        Init._hydrationArmedAt =
          FG.ApiCompat.GetTimeSeconds() or 0
      end
      Init._hydrationQuestLog = false
      Init._hydrationPosition = false
      Init._hydrationHearth = false
      Init._hydrationDone = false
      Init._hydrationValveFired = false
    end
    -- Entering world (fix pass 24, F08): when a snapshot already
    -- exists, re-run the saved-partner reconciliation here too;
    -- when none exists yet, the scheduled recompute below creates
    -- the first snapshot and Recompute reconciles at that point.
    if Init.lastSnapshot ~= nil then
      reconcileSavedPartner(ensurePartySession())
    end
    scheduleRecompute()
  elseif event == "DISPLAY_SIZE_CHANGED" or event == "UI_SCALE_CHANGED" then
    if FG.SettingsPanel and FG.SettingsPanel.Layout then FG.SettingsPanel.Layout() end
  elseif event == "PLAYER_REGEN_DISABLED" then
    if FG.Viewer and FG.Viewer.SetActionsPaused then FG.Viewer.SetActionsPaused(true) end
    if FG.ActionPrompt and FG.ActionPrompt.SetActionsPaused then FG.ActionPrompt.SetActionsPaused(true) end
    -- Fix pass 37 (intake D): the StarterAlert pauses with the
    -- rest; its pause backs the alert's real secure gate. The
    -- call is type-guarded: a module without SetActionsPaused
    -- is skipped, never errored. ShareOfferPrompt is
    -- deliberately not pause-wired (fix pass 38, Gemini
    -- intake claim 2): it is guard-free by design, so a
    -- cosmetic pause could only stick its labels.
    if FG.StarterAlert and type(FG.StarterAlert.SetActionsPaused) == "function" then FG.StarterAlert.SetActionsPaused(true) end
  elseif event == "PLAYER_REGEN_ENABLED" then
    if FG.Viewer and FG.Viewer.SetActionsPaused then FG.Viewer.SetActionsPaused(false) end
    if FG.ActionPrompt and FG.ActionPrompt.SetActionsPaused then FG.ActionPrompt.SetActionsPaused(false) end
    if FG.StarterAlert and type(FG.StarterAlert.SetActionsPaused) == "function" then FG.StarterAlert.SetActionsPaused(false) end
    if FG.ApiCompat then FG.ApiCompat.FlushCombatQueue() end
  elseif event == "GOSSIP_SHOW" then
    -- Fix pass 45 (intake P1.1): flush a pending post-turn-in
    -- recompute before the auto-accept evaluation inside.
    flushPendingTurnInRecompute()
    -- Fix pass 36 (cluster B): NPC dialog tracking. A quest
    -- detail opened while talking to an NPC is a giver offer,
    -- not a partner share; handleQuestDetail reads this flag.
    Init._npcDialogOpen = true
    -- Corrective pass 6 (DR-R5-12): a dialog opening
    -- supersedes a standing share offer's context, the same
    -- invalidation QUEST_FINISHED already performs.
    if FG.ShareOfferPrompt ~= nil
        and type(FG.ShareOfferPrompt.Hide) == "function" then
      FG.ShareOfferPrompt.Hide()
    end
    handleGossipShow()
  elseif event == "QUEST_GREETING" then
    flushPendingTurnInRecompute()
    Init._npcDialogOpen = true
    if FG.ShareOfferPrompt ~= nil
        and type(FG.ShareOfferPrompt.Hide) == "function" then
      FG.ShareOfferPrompt.Hide()
    end
    handleQuestGreeting()
  elseif event == "GOSSIP_CLOSED" then
    -- Fix pass 36 (cluster B): clears the dialog flag only.
    -- This event is new to the dispatcher and deliberately
    -- does not schedule a recompute.
    -- Declared payload (fix pass 44, deep review 6 item 3):
    -- GOSSIP_CLOSED carries one field, interactionIsContinuing
    -- (GossipInfoDocumentation.lua:230). When the interaction
    -- is continuing, the player is still in the NPC dialog, so
    -- the flag stays set; clearing it unconditionally let a
    -- continuing NPC offer fall into handleQuestDetail's
    -- partner-share classification. Only a final close (false
    -- or no payload) clears the flag.
    local interactionIsContinuing = ...
    if interactionIsContinuing ~= true then
      Init._npcDialogOpen = false
    end
  elseif event == "QUEST_FINISHED" then
    -- Fix pass 37 (intake A1, A3): the greeting path closes
    -- with QUEST_FINISHED, not GOSSIP_CLOSED, so the dialog
    -- flag clears here too, and a share prompt whose detail
    -- frame closed without an accept (Decline, ESC, walking
    -- away) is hidden instead of orphaned. Like GOSSIP_CLOSED,
    -- this branch deliberately does not schedule a recompute.
    Init._npcDialogOpen = false
    if FG.ShareOfferPrompt ~= nil
        and type(FG.ShareOfferPrompt.Hide) == "function" then
      FG.ShareOfferPrompt.Hide()
    end
  elseif event == "QUEST_DETAIL" then
    -- Fix pass 45 (intake P1.1): same flush as the gossip and
    -- greeting branches; handleQuestDetail judges the share
    -- gate and the normal accept against the committed
    -- horizon, so a same-tick turn-in must land first.
    flushPendingTurnInRecompute()
    -- Declared payload (fix pass 44, deep review 6 item 4):
    -- QUEST_DETAIL carries exactly one field, questStartItemID
    -- (QuestLogDocumentation.lua:1346); the dispatcher used to
    -- discard it. It is plumbed through to the handler, which
    -- records it alongside the shipped giver_kind signal.
    handleQuestDetail(...)
  elseif event == "TAXIMAP_OPENED" then
    ensureSavedVars()
    if FG.ApiCompat and FG.ApiCompat.RecordDiscoveredFlightNodes(ForeverGuideCharDB.flightPaths) > 0 then
      scheduleRecompute(false)
    end
  elseif event == "CONFIRM_BINDER" then
    -- Stage only (fix pass 39, R01): the bind has not
    -- committed yet and ps.bindLocationName still names the
    -- OLD bind, so writing the record here paired the new
    -- innkeeper's position with the old inn's name, and a
    -- cancelled bind left that mismatched record behind. The
    -- position is staged in pendingHearthBind; the commit
    -- branches below write it once the bind lands, with the
    -- bind name read fresh at that moment.
    ensureSavedVars()
    if FG.ApiCompat then
      -- Guarded read (fix pass 30, L5-04): every sibling call site
      -- in this file pcall's GetPlayerState; this branch used to
      -- call it bare, so a failing read escaped the dispatcher
      -- from a binder confirmation.
      local okPs, ps = pcall(FG.ApiCompat.GetPlayerState)
      if not okPs then ps = nil end
      if ps ~= nil and ps.zoneId and ps.zoneId > 0 then
        pendingHearthBind = { zoneId = ps.zoneId, x = ps.x, y = ps.y }
      end
    end
  elseif event == "HEARTHSTONE_BOUND" or event == "PLAYER_BIND_POINT_UPDATE" then
    ensureSavedVars()
    if FG.ApiCompat then
      local okPs, ps = pcall(FG.ApiCompat.GetPlayerState)
      if not okPs then ps = nil end
      if ps ~= nil and ps.zoneId and ps.zoneId > 0 then
        local staged = pendingHearthBind
        pendingHearthBind = nil
        if staged ~= nil and event == "PLAYER_BIND_POINT_UPDATE" then
          -- Name match gate (fix pass 39, R01): the update
          -- event is accepted as the staged candidate's
          -- commit signal only when the fresh bind name
          -- resolves through the inn table to the staged
          -- zone. A name resolving to a different zone means
          -- this update is not the staged bind landing, so
          -- the candidate is dropped and nothing is written;
          -- an unresolvable name cannot disprove the match
          -- and the candidate commits.
          local inns = FG.Data and FG.Data.inns
          local entry = inns ~= nil and ps.bindLocationName ~= nil
            and inns[ps.bindLocationName] or nil
          if entry ~= nil and entry.zone_id ~= nil
              and entry.zone_id ~= staged.zoneId then
            staged = nil
          end
          if staged ~= nil then
            ForeverGuideCharDB.hearthLocation = {
              zoneId = staged.zoneId, x = staged.x, y = staged.y,
              name = ps.bindLocationName,
            }
            scheduleRecompute(false)
          end
        elseif staged ~= nil then
          -- HEARTHSTONE_BOUND is the bind committing, so the
          -- staged position and the fresh bind name are the
          -- same inn by construction.
          ForeverGuideCharDB.hearthLocation = {
            zoneId = staged.zoneId, x = staged.x, y = staged.y,
            name = ps.bindLocationName,
          }
          scheduleRecompute(false)
        else
          -- No staged candidate: the update event keeps its
          -- longstanding direct record (a bind changed
          -- outside the confirm dialog), where the position
          -- and the fresh name are read in the same moment.
          ForeverGuideCharDB.hearthLocation = {
            zoneId = ps.zoneId, x = ps.x, y = ps.y, name = ps.bindLocationName,
          }
          scheduleRecompute(false)
        end
      end
    end
  elseif event == "QUEST_PROGRESS" then
    handleQuestProgress()
  elseif event == "QUEST_COMPLETE" then
    handleQuestComplete()
  elseif event == "CHAT_MSG_ADDON" then
    local prefix, payload, channel, sender = ...
    if prefix == "FGUIDE" and Init.partySession ~= nil then
      local now = FG.ApiCompat.GetTimeSeconds()
      -- The channel travels into PartySync (fix pass 18, sync
      -- F3): party-channel traffic and whispers are not the same
      -- evidence about the sender's party membership.
      local wasSynced = Init.partySession.status == "synced"
      local msgType = FG.PartySync.ReceiveFrame(
        Init.partySession, sender, payload, Init.lastSnapshot, Init.committedHorizon, now, channel)
      if msgType == "POSITION" then
        updatePickupWarning(Init.partySession, Init.partySession.partnerState, true)
        -- Fix pass 37 (intake G1): a partner position update
        -- also refreshes the world map pins, so an open map
        -- tracks the partner pin without waiting for a
        -- recompute or a map interaction.
        if FG.MapPins ~= nil
            and type(FG.MapPins.UpdateWorldMapPins) == "function" then
          FG.MapPins.UpdateWorldMapPins(Init.committedHorizon)
        end
        if FG.PartyStatus then
          FG.PartyStatus.Update(Init.partySession, Init.lastSnapshot,
            Init.committedHorizon, Init.lastPickupWarning)
        end
      elseif wasSynced and (msgType == "DELTA" or msgType == "SNAPSHOT") then
        scheduleRecompute(PARTNER_REFRESH)
      elseif msgType == "SNAPSHOT" or msgType == "DELTA" or msgType == "BYE"
          or msgType == "VERSION_MISMATCH" or msgType == "HELLO"
          or msgType == "FACTION_MISMATCH"
          or msgType == "PROTOCOL_MISMATCH" then
        scheduleRecompute(true)
      end
    end
  elseif event == "GROUP_ROSTER_UPDATE" then
    local session = ensurePartySession()
    if session ~= nil and FG.ApiCompat ~= nil then
      local ldr = FG.ApiCompat.GetPartyLeaderName()
      if ldr ~= nil then
        session.partyLeaderName = FG.PartySync.StripRealm(ldr)
        FG.PartySync.UpdateLeader(session)
      end
      local members = FG.ApiCompat.GetPartyMemberInfo()
      -- Roster handoff (fix pass 18, sync F3): PartySync gates
      -- state-bearing frames on current party membership, and
      -- this roster is the membership knowledge Init maintains.
      if FG.PartySync.SetPartyRoster ~= nil then
        local rosterNames = {}
        for i = 1, #members do
          rosterNames[#rosterNames + 1] = members[i].name
        end
        FG.PartySync.SetPartyRoster(session, rosterNames)
      end
      -- Picked partner absent (fix pass 9 Wave C refinement,
      -- owner ruling): if a partner was explicitly picked and is
      -- no longer in the party, an engaged session disengages
      -- quietly. No BYE is sent to or about the absent partner, no
      -- resync loop starts, and the status returns to solo; the
      -- pick itself persists, so the session re-engages through
      -- the normal handshake when the partner is grouped again.
      local pickedPartner = session.configuredPartnerName
      if pickedPartner ~= nil and pickedPartner ~= ""
          and pickedPartner ~= session.myName
          and session.status ~= "solo" then
        local pickedPresent = false
        for i = 1, #members do
          if FG.PartySync.StripRealm(members[i].name) == pickedPartner then
            pickedPresent = true
            break
          end
        end
        if not pickedPresent then
          FG.PartySync.Disconnect(session, false)
          printMsg(pickedPartner .. " left the group. Duo sync is off and you are planning solo now. It restarts on its own when you group with " .. pickedPartner .. " again.")
          scheduleRecompute(true)
        end
      end
      if #members == 0 then
        if session.offerPartnerName ~= nil then
          session.offerPartnerName = nil
          if session.status == "solo" then scheduleRecompute(false) end
        end
        if session.status == "synced" or session.status == "connecting"
            or session.status == "stale" or session.status == "stale_fallback" then
          FG.PartySync.Disconnect(session, false)
          local leftName = session.partnerName
            or session.configuredPartnerName
          if leftName ~= nil then
            printMsg(leftName .. " left the group. Duo sync is off and you are planning solo now. It restarts on its own when you group with " .. leftName .. " again.")
          end
          scheduleRecompute(true)
        end
      elseif #members >= 1 and Init.lastSnapshot ~= nil
          and (session.status == "solo" or session.status == "stale"
            or session.status == "stale_fallback") then
        -- Pair only with the configured named partner, never with the
        -- first group member who happens to be listed. The configured
        -- partner is the persisted ForeverGuideCharDB.partnerName
        -- (fix pass 9 Wave C, F08): with none configured the roster
        -- does not guess. Instead, a group of exactly two is OFFERED
        -- the pairing: the offer name lands on the session, the
        -- PartyStatus strip shows it in Solo with a Sync control
        -- naming that player, and accepting it pairs and persists
        -- through Init.ManualSync.
        local partnerName = session.configuredPartnerName
        if partnerName ~= nil and partnerName ~= ""
            and partnerName ~= session.myName then
          -- Same reconciliation Recompute and
          -- PLAYER_ENTERING_WORLD re-run (fix pass 24, F08).
          reconcileSavedPartner(session)
        elseif #members == 1 then
          local other = FG.PartySync.StripRealm(members[1].name)
          if other ~= nil and other ~= "" and other ~= session.myName
              and session.offerPartnerName ~= other then
            session.offerPartnerName = other
            scheduleRecompute(false)
          end
        else
          session.offerPartnerName = nil
        end
      end
    end
  elseif event == "QUEST_ACCEPTED" then
    -- Fix pass 36 (cluster B): the recompute is exactly what
    -- the generic path did for this event; the additions ride
    -- on top of it.
    scheduleRecompute()
    local acceptedQuestId = ...
    -- If the share offer prompt was up for this quest, the
    -- player accepted through the game UI instead: close it.
    if type(acceptedQuestId) == "number"
        and FG.ShareOfferPrompt ~= nil
        and type(FG.ShareOfferPrompt.IsShownFor) == "function"
        and FG.ShareOfferPrompt.IsShownFor(acceptedQuestId)
        and type(FG.ShareOfferPrompt.Hide) == "function" then
      FG.ShareOfferPrompt.Hide()
    end
    -- Opt-in auto-share: push a newly accepted quest to the
    -- duo partner when the client says it is shareable.
    -- Synced duo scope (fix pass 39, R15): PushQuest pushes to
    -- the whole group, so the auto-share branch requires more
    -- than duoSession's engaged-with-a-partner test, which
    -- also accepts stale and protocol_mismatch sessions: the
    -- session must be synced, and the group must be exactly
    -- two members (the player and the partner) by the
    -- ApiCompat count read. An unreadable count is not a duo
    -- and does not push. This gate lives in this branch only;
    -- duoSession's other consumer (the partner share offer in
    -- handleQuestDetail) and the manual share paths are
    -- unchanged.
    if type(ForeverGuideDB) == "table"
        and ForeverGuideDB.autoShareQuests == true
        and ForeverGuideDB.autoDisabled ~= true
        and type(acceptedQuestId) == "number"
        and FG.ApiCompat ~= nil then
      local session = duoSession()
      local shiftPaused = nil
      if type(FG.ApiCompat.IsShiftPaused) == "function" then
        shiftPaused = FG.ApiCompat.IsShiftPaused()
      end
      if session ~= nil and session.status == "synced"
          and shiftPaused ~= true
          and type(FG.ApiCompat.GetGroupMemberCount) == "function"
          and FG.ApiCompat.GetGroupMemberCount() == 2
          and type(FG.ApiCompat.CanShareQuest) == "function"
          and type(FG.ApiCompat.PushQuest) == "function"
          and FG.ApiCompat.CanShareQuest(acceptedQuestId) == true then
        FG.ApiCompat.PushQuest(acceptedQuestId)
      end
    end
  elseif event == "QUEST_REMOVED" then
    local removedQuestId = ...
    -- Corrective pass 2 (F8, DR-R1-05): note the verified
    -- removal into ApiCompat's accounting store before
    -- anything recomputes, so the empty read that follows
    -- an abandonment is judged against evidence, the same
    -- discipline as the turn-in note below. The event is
    -- declared for the Forever build in the pinned catalog
    -- (C_QuestLog, payload questID); registration goes
    -- through the pcall loop, so a surface without it
    -- records a failed registration instead of raising.
    if type(removedQuestId) == "number"
        and FG.ApiCompat ~= nil
        and type(FG.ApiCompat.NoteQuestRemoved) == "function" then
      FG.ApiCompat.NoteQuestRemoved(removedQuestId)
    end
    scheduleRecompute()
  elseif event == "QUEST_TURNED_IN" then
    local turnedInQuestId = ...
    -- Fix pass 47: note the turn-in into the completed-set
    -- overlay before anything can recompute. The client's
    -- bulk completed read can lag this event, and a dialog
    -- flush in the same tick would otherwise rebuild the
    -- snapshot without the turn-in and take the no-change
    -- early return on the stale set (see ApiCompat).
    if type(turnedInQuestId) == "number"
        and FG.ApiCompat ~= nil
        and type(FG.ApiCompat.NoteQuestTurnedIn) == "function" then
      FG.ApiCompat.NoteQuestTurnedIn(turnedInQuestId)
    end
    -- Fix pass 45 (intake P1.1): mark the pending recompute as
    -- turn-in carrying before scheduling, so a dialog opened
    -- before the timer fires flushes it first. Set before the
    -- schedule call because the no-C_Timer fallback recomputes
    -- synchronously inside it and clears the mark again.
    reevaluateFromTurnIn = true
    scheduleRecompute()
    if type(turnedInQuestId) == "number"
        and FG.SoundCues ~= nil
        and type(FG.SoundCues.Play) == "function" then
      FG.SoundCues.Play("stepComplete",
        "turnin:" .. tostring(turnedInQuestId))
    end
  elseif event == "PLAYER_TARGET_CHANGED" then
    -- Fix pass 36 (cluster B): opt-in auto raid marker. When
    -- the player targets the current step's named target and
    -- may mark (group leader or solo) and the target carries
    -- no marker yet, set the star. Fix pass 39 (R14): the
    -- target must also be attackable or hostile, so a friendly
    -- quest giver matching the step target's name is never
    -- marked. No recompute from here.
    -- Pause gates (fix pass 42, cluster C): like every sibling
    -- automation, the global autoDisabled pause and the Shift
    -- pause both suppress the mark; the auto-share branch
    -- above reads the Shift state the same way (a missing
    -- reader reads as not paused).
    -- Marker hotfix (Nov 26, 2026): the set itself is gone
    -- from this handler. The marker function is restricted on
    -- this client and a call from plain event-handler code is
    -- blocked with the action-forbidden dialog at any combat
    -- state (the owner's out-of-combat live test). An event
    -- handler has no secure dispatch to borrow, so this branch
    -- does the part plain code may do: when every fp36/39/42
    -- gate passes, it prints a one-line hint that the step
    -- target is unmarked, once per target. Marker fallback
    -- (same day): the hotfix had the Target button's click do
    -- the marking through a script line in its secure macro,
    -- and the owner's live test of that build reported the
    -- same block, so the button is target-only now and the
    -- hint is the whole feature: it reminds, the player marks
    -- by hand. Every gate below is a read; reads were never
    -- the problem.
    if type(ForeverGuideDB) == "table"
        and ForeverGuideDB.autoMarkTarget == true
        and ForeverGuideDB.autoDisabled ~= true
        and FG.Viewer ~= nil
        and type(FG.Viewer.ResolveActions) == "function"
        and FG.ApiCompat ~= nil then
      local action = FG.Viewer.ResolveActions(
        Init.committedHorizon and Init.committedHorizon.currentStep,
        Init.activeRoute)
      if type(action) == "table" and action.target ~= nil
          and type(FG.ApiCompat.GetTargetName) == "function"
          and FG.ApiCompat.GetTargetName() == action.target
          -- Hostility gate (fix pass 39, R14): a name match
          -- alone also matches a friendly quest giver who is
          -- the step's target (Deputy Willem hands out quests
          -- naming himself), and marking him helps no one. The
          -- target must read attackable or hostile through the
          -- ApiCompat wrapper before the hint is printed.
          and type(FG.ApiCompat.IsTargetAttackable) == "function"
          and FG.ApiCompat.IsTargetAttackable() == true
          and type(FG.ApiCompat.IsGroupLeaderOrSolo) == "function"
          and FG.ApiCompat.IsGroupLeaderOrSolo() == true
          and type(FG.ApiCompat.GetTargetRaidIndex) == "function"
          and FG.ApiCompat.GetTargetRaidIndex() == nil
          and (type(FG.ApiCompat.IsShiftPaused) ~= "function"
            or FG.ApiCompat.IsShiftPaused() ~= true) then
        if Init._markHintShownFor ~= action.target then
          Init._markHintShownFor = action.target
          printMsg("Step target " .. action.target
            .. " is unmarked. The Target button targets it; marking is manual on this client.")
        end
      elseif Init._markHintShownFor ~= nil
          and type(FG.ApiCompat.GetTargetName) == "function"
          and FG.ApiCompat.GetTargetName() ~= Init._markHintShownFor then
        -- The hinted unit is no longer targeted; a later
        -- acquisition of it may hint again.
        Init._markHintShownFor = nil
      end
    end
  elseif event == "PLAYER_DEAD" or event == "PLAYER_ALIVE" then
    if event == "PLAYER_DEAD" and FG.DeathSkip then FG.DeathSkip.NoteDeath() end
    if FG.Arrow then FG.Arrow.RefreshTarget() end
    -- Death and release move the player (graveyard, spirit) with
    -- no zone event of their own (fix pass 18, capture F4): a
    -- same-zone spirit release must still update the snapshot
    -- position, so this branch recomputes as well as refreshing
    -- the arrow.
    scheduleRecompute()
  elseif event == "QUEST_LOG_UPDATE" then
    -- Hydration signal (fix pass 60): the quest log has been
    -- delivered at least once since the fresh entering-world.
    -- The recompute is the same deferred one this event has
    -- always scheduled through the dispatcher's fallthrough;
    -- the branch exists to record the signal.
    Init._hydrationQuestLog = true
    scheduleRecompute()
  elseif event == "ZONE_CHANGED_NEW_AREA" then
    -- Corrective pass 2, F2 (DR-R1-04): the turn-in overlay
    -- is NOT cleared here (see the PLAYER_ENTERING_WORLD
    -- branch). Turn-ins cluster at hubs the player then
    -- leaves, so a zone boundary inside the bulk read's lag
    -- was exactly the sequence that discarded the evidence.
    -- The recompute is the same deferred one this event has
    -- always scheduled through the dispatcher's fallthrough.
    scheduleRecompute()
  else
    scheduleRecompute()
  end
end

eventFrame:SetScript("OnUpdate", function(frame, dt)
  local ok, err = pcall(onUpdate, frame, dt)
  if not ok then noteRuntimeError("OnUpdate", err) end
end)
eventFrame:SetScript("OnEvent", function(frame, event, ...)
  local ok, err = pcall(onEvent, frame, event, ...)
  if not ok then
    noteRuntimeError("Event " .. tostring(event), err)
  end
end)
