-- Viewer: the guide panel. Subscribes strictly to CommittedHorizon +
-- TravelRouter. Combat-safe secure Target, Hearthstone, and Use Item
-- buttons, Pin, Skip, Undo, and Unpin controls, upcoming steps, and a
-- footer band.
--
-- Design pass 2 direction contract:
-- THESIS: one more EllesmereUI module, not an addon announcing itself;
--   the current step reads as an instruction. Refuses the gold-on-slate
--   premium panel with sheens, coloured side bars, and bracket tags.
-- OWN-WORLD: flat #120F0C surfaces at three lightnesses, a 1px black
--   outer edge, white hairlines, warm white text in three tiers, one
--   accent (EllesmereUI's live accent, else #DCA77F), pins in its
--   quest tracker focus colour #DE40FF.
-- STORY: glance, read the verb and its target, act with a 24px button,
--   glance at what is next and whose step it is.
-- FIRST VIEWPORT: header band (zone, steps, level); the current step as
--   a 15pt imperative headline over a quest line (level, name, owner
--   tags, ETA), progress, route, reason, and the action row; then flat
--   upcoming rows and the footer band with the XP bar.
-- FORM: brief-pinned (owner: "doesn't fit EllesmereUI"), EllesmereUI's
--   native grammar; no concept roll was run, so there is no seed key.

local _, FG = ...
local Viewer = {}

local MAX_NEXT_POOL = 6
local DEFAULT_NEXT = 4

-- Visible upcoming steps cap: ForeverGuideDB.upcomingSteps when
-- it is a number (floored, clamped to 1..MAX_NEXT_POOL), else the
-- historical default of 4.
local function upcomingCap()
  local v = nil
  if type(ForeverGuideDB) == "table" then
    v = ForeverGuideDB.upcomingSteps
  end
  if type(v) ~= "number" then return DEFAULT_NEXT end
  v = math.floor(v)
  if v < 1 then return 1 end
  if v > MAX_NEXT_POOL then return MAX_NEXT_POOL end
  return v
end

-- Zone display name from the shipped area_names table, the same
-- table the Arrow uses (fix pass 8, design review M2). Falls back
-- to a labelled ID only when the table has no name for the zone.
local function zoneLabel(zoneId)
  local names = FG.Data and FG.Data.zones and FG.Data.zones.area_names
  if names ~= nil and names[zoneId] ~= nil then return names[zoneId] end
  return "Zone " .. tostring(zoneId)
end

-- Shipped area name for a zone, or nil when the table has none
-- (design pass 1): travel titles fall back honestly instead of
-- printing the labelled-ID form zoneLabel produces.
local function areaName(zoneId)
  local names = FG.Data and FG.Data.zones and FG.Data.zones.area_names
  if names ~= nil and zoneId ~= nil then return names[zoneId] end
  return nil
end

-- Level band for the header zone title: only shown when the zone's
-- quests form a coherent leveling band (no holiday/endgame outliers
-- stretching Darkshore or Elwynn into a misleading "1-60").
Viewer._bandCache = {}
local function zoneBandText(zoneId)
  if zoneId == nil then return nil end
  local cached = Viewer._bandCache[zoneId]
  if cached ~= nil then
    if cached == false then return nil end
    return cached
  end
  local quests = (FG.Data and FG.Data.quests) or {}
  local lo, hi = nil, nil
  for _, q in pairs(quests) do
    if q ~= nil and q.giver_zone_id == zoneId
        and type(q.level) == "number" then
      if lo == nil or q.level < lo then lo = q.level end
      if hi == nil or q.level > hi then hi = q.level end
    end
  end
  local text = nil
  if lo ~= nil and (hi - lo) <= 18 then
    if lo == hi then text = tostring(lo)
    else text = string.format("%d-%d", lo, hi) end
  end
  Viewer._bandCache[zoneId] = text or false
  return text
end

-- Done checks for the header progress line (design pass 1),
-- mirroring PartyStatus.playerQuestDone and horizonCounts: a
-- quest counts done when the player's own record shows it
-- complete (completed set, ready to turn in, or every objective
-- complete), and the horizon counts the steps assigned to
-- the local player or to Both. Objective completeness uses
-- the planner's rule exactly (fix pass 39, R07): an objective
-- is complete iff its finished flag is true OR it has a
-- positive need and have >= need. An objective with need 0 or
-- nil and no finished flag (an unfinished exploration
-- objective, whose leaderboard line carries no count pair) is
-- NOT complete, however much have it shows.
local function playerQuestDone(record, qid)
  if record == nil then return false end
  if record.completedQuests and record.completedQuests[qid] then
    return true
  end
  local log = record.questLog or {}
  for i = 1, #log do
    if log[i].questId == qid then
      local entry = log[i]
      if entry.readyToTurnIn then return true end
      local objs = entry.objectives or {}
      if #objs == 0 then return false end
      for j = 1, #objs do
        local obj = objs[j]
        local need = obj.need or 0
        if obj.finished ~= true
            and not (need > 0 and (obj.have or 0) >= need) then
          return false
        end
      end
      return true
    end
  end
  return false
end

local function horizonCounts(horizon, record, name)
  local done, total = 0, 0
  if horizon == nil or record == nil then return done, total end
  local steps = {}
  if horizon.currentStep ~= nil then
    steps[#steps + 1] = horizon.currentStep
  end
  for i = 1, #(horizon.nextSteps or {}) do
    steps[#steps + 1] = horizon.nextSteps[i]
  end
  for i = 1, #steps do
    local s = steps[i]
    if s.assignee == "Both"
        or (name ~= nil and s.assignee == name) then
      total = total + 1
      if playerQuestDone(record, s.questId) then
        done = done + 1
      end
    end
  end
  return done, total
end

-- The method word printed on a travel card (design pass 1),
-- mapped from the active leg kind.
local function travelMethodWord(kind)
  if kind == "flight" then return "Fly"
  elseif kind == "hearth" then return "Hearth"
  elseif kind == "portal" then return "Portal"
  elseif kind == "teleport" then return "Teleport"
  elseif kind == "boat" then return "Boat"
  elseif kind == "zeppelin" then return "Zeppelin"
  elseif kind == "ground" then return "Walk"
  end
  return "Travel"
end

-- The card's ETA (design pass 2): "~Nm · Walk", minutes then the
-- method word, in one form everywhere. With no estimate on the
-- step the minutes are left out rather than guessed.
local function etaLabel(seconds, methodWord)
  if type(seconds) ~= "number" or seconds <= 0 then
    return methodWord
  end
  local mins = math.max(1, math.floor(seconds / 60 + 0.5))
  return string.format("~%dm · %s", mins, methodWord)
end

-- Target button label name (fix pass 9, design judgment D1):
-- the old label hard-cut the name at 12 characters with no
-- ellipsis, so "Gelinda Coppergleam" read "Gelinda Copp". Names
-- up to 14 characters show in full, longer names cut to 11
-- characters plus an ellipsis, so a cut name always reads as
-- cut. The button itself flexes to the label (fix pass 10).
-- Cap a wrap-off FontString to its band in pixels (fix pass
-- 18), through the Theme helper: the card's routeText and
-- whyText auto-size machinery handles wrapped lines, but the
-- single-line labels (title, kind, next rows, notice body,
-- pet rows) were set wrap-off with no cap, so a long shipped
-- name drew straight past its band. No-op when the theme
-- lacks the helper (stub themes in test harnesses).
local function ellipsizeFs(fs, maxWidthPx)
  local theme = FG.Theme
  if theme ~= nil and theme.Ellipsize ~= nil then
    theme.Ellipsize(fs, maxWidthPx)
  end
end

-- Target button flex width (fix pass 10): the button is sized
-- from its label's rendered width plus padding, capped at the
-- row space the caller computed, instead of a fixed 96px that
-- 22-24 character labels overflowed by 15-45px.
local function flexTargetButton(btn, capW)
  if btn == nil or btn.label == nil then return end
  local w = nil
  if type(btn.label.GetUnboundedStringWidth) == "function" then
    w = btn.label:GetUnboundedStringWidth()
  elseif type(btn.label.GetStringWidth) == "function" then
    w = btn.label:GetStringWidth()
  end
  if type(w) ~= "number" then
    local text = ""
    if type(btn.label.GetText) == "function" then
      text = btn.label:GetText() or ""
    end
    w = #text * 5.5
  end
  local width = math.floor(w + 16 + 0.5)
  if width < 40 then width = 40 end
  if capW ~= nil and width > capW then width = capW end
  -- Height matches the hearth, item, and skip buttons it shares
  -- the action row with (fix pass 33; it alone was 20). Design
  -- pass 2 raised the whole row to 24.
  btn:SetSize(width, (Viewer.LAYOUT and Viewer.LAYOUT.BTN_H) or 24)
end

-- Rendered height of a card FontString, with the single-line
-- height as fallback when the string reports none (fix pass 10).
local function fsHeight(fs, fallback)
  if fs ~= nil and type(fs.GetHeight) == "function" then
    local h = fs:GetHeight()
    if type(h) == "number" and h > 0 then return h end
  end
  return fallback
end

local function wrappedTextHeight(label, fallback)
  if label.GetStringHeight then
    local height = label:GetStringHeight()
    if type(height) == "number" and height > 0 then return height end
  end
  return fsHeight(label, fallback)
end

local function routeHelp(reason)
  if reason == "missing origin coordinates" then
    return "Your location is unavailable.",
      "Move to an area shown on the world map to resume directions."
  elseif reason == "missing destination coordinates" then
    return "This objective has no map pin.",
      "Check the quest log for directions, or skip this step to keep leveling."
  elseif reason == "dungeon entrance unreachable" then
    -- Fix pass 32 (lens 8 F31): the flight master sentence was
    -- the remedy for every reason, including ones flight paths
    -- cannot fix. Each named reason gets its own next step.
    return "No route to the dungeon entrance.",
      "Flight paths cannot fix this. Head toward the dungeon's zone and try again closer to the entrance."
  elseif reason == "dungeon exit unreachable" then
    return "No route out of the dungeon from here.",
      "Flight paths cannot fix this. Leave the dungeon on foot and try again outside."
  end
  return "No route from here.",
    "Try moving into a neighboring zone. If there is a flight master nearby, learning its flight paths may open a route."
end

local function idleHelp(horizon, snapshot)
  if snapshot == nil then
    -- Fix pass 32 (lens 8 F01): the first-run card says what the
    -- guide does and that no setup is needed, instead of only
    -- announcing that data is being waited on.
    return "ForeverGuide picks your next quest for you",
      "No setup is needed. Directions appear here as soon as your quest log loads; just follow the arrow."
  end
  if horizon ~= nil and type(horizon.grindAdvice) == "table"
      and type(horizon.grindAdvice.reason) == "string" then
    return horizon.camp and "Optional camp" or "Leveling options", horizon.grindAdvice.reason
  end
  local why = horizon and horizon.why or ""
  if why:find("Quest log full", 1, true) then
    return "Quest log full (20/20)",
      "Turn in a completed quest or abandon a low-priority quest to free a slot."
  elseif why:find("transit unavailable", 1, true)
      or why:find("can be reached from here", 1, true) then
    local _, nextAction = routeHelp()
    return "No route to the next quest", nextAction
  elseif why:find("No coordinates", 1, true) then
    local problem, nextAction = routeHelp("missing destination coordinates")
    return problem, nextAction
  end
  -- Fix pass 32 (lens 8 F02): the old fallback blamed the
  -- Cleanup List even on a fresh profile where nothing was ever
  -- skipped. Name it only when the snapshot shows a skip on
  -- record; otherwise name the causes that can actually apply.
  local hasSkips = false
  if type(snapshot.skippedStops) == "table" then
    for _ in pairs(snapshot.skippedStops) do hasSkips = true break end
  end
  if hasSkips then
    return "No quest suggested",
      "Quests you skipped may be the only ones left nearby. Open Settings and check the Cleanup List to restore them, or look for a quest giver in a new area."
  end
  return "No quest suggested",
    "Nothing nearby fits your level right now. Head to a new area and look for a quest giver, or open the Dungeon Panel in Settings if dungeons are turned off."
end

-- Which seat a step's execution belongs to (corrective pass 6,
-- DR-R5-06): the step's assignee against the local player's
-- name. "local" covers unassigned steps, steps assigned to the
-- local player, and "Both" steps, whose card progress is the
-- local seat's own (the partner's count rides as the suffix).
-- Any other named assignee is the partner seat. When the local
-- name is unreadable, a named assignee is still read as the
-- partner's rather than guessed as local, matching ownerName
-- and WorldTooltips.entryOwner.
local function stepOwner(step, snapshot)
  local assignee = step ~= nil and step.assignee or nil
  if assignee == nil or assignee == "Both" then return "local" end
  local name = snapshot ~= nil and snapshot.player ~= nil
    and snapshot.player.name or nil
  if name ~= nil and assignee == name then return "local" end
  return "partner"
end

-- The resolved objective record for one seat's log entry
-- (corrective pass 6, DR-R5-07): when the log entry carries no
-- usable need, the compiled count supplies it, and the entry's
-- finished flag is preserved rather than dropped. A finished
-- objective reads as complete in counts too: the client can
-- report have below need alongside finished, and every
-- consumer below (pool membership, pick, progress text) reads
-- the counts. The snapshot's own record is never mutated; a
-- copy is returned when the counts are adjusted.
local function resolvedObjective(obj, step)
  if obj == nil then return nil end
  local out = obj
  if (obj.need or 0) <= 0 then
    local quest = FG.Data and FG.Data.quests
      and FG.Data.quests[step.questId]
    local objective = quest
      and (quest.objectives or {})[step.objectiveIndex or 1]
    if objective ~= nil and (objective.count or 0) > 0 then
      out = { text = obj.text, have = obj.have,
        need = objective.count, finished = obj.finished }
    end
  end
  if out.finished == true and (out.need or 0) > 0
      and (out.have or 0) < out.need then
    if out == obj then
      out = { text = obj.text, have = obj.have, need = obj.need,
        finished = obj.finished }
    end
    out.have = out.need
  end
  return out
end

-- Live progress for actionable quest objectives, read from
-- the snapshot quest log entry for the step's quest (fix pass 8,
-- design review H1): the same have/need data PartyStatus reads.
-- Corrective pass 6 (DR-R5-06): the entry is read from the
-- OWNING seat's log on the snapshot, snapshot.partner.questLog
-- for a partner-owned step, so progress, pool membership, and
-- the pick all describe the seat that must do the work.
-- Returns the objective record, or nil when the snapshot carries
-- no usable counts for this step.
local function stepObjective(snapshot, step)
  if snapshot == nil or step == nil then return nil end
  if step.stepKind == "Accept" or step.stepKind == "TurnIn" or step.stepKind == "Travel" then
    return nil
  end
  local log = snapshot.questLog
  if stepOwner(step, snapshot) == "partner" then
    log = snapshot.partner ~= nil
      and snapshot.partner.questLog or nil
  end
  for _, entry in ipairs(log or {}) do
    if entry.questId == step.questId then
      local obj = (entry.objectives or {})[step.objectiveIndex or 1]
      if obj then
        local out = resolvedObjective(obj, step)
        if out ~= nil and (out.need or 0) > 0 then return out end
      end
      return nil
    end
  end
  return nil
end

-- An objective's own text with any leading or trailing count
-- stripped ("Bloodscalp Ear: 7/15" reads "Bloodscalp Ear"), or nil.
local function cleanObjectiveText(text)
  if text == nil then return nil end
  local label = string.gsub(text, ":%s*%d+%s*/%s*%d+%s*$", "")
  label = string.gsub(label, "^%s*%d+%s*/%s*%d+%s+", "")
  label = string.gsub(label, "^%s+", "")
  label = string.gsub(label, "%s+$", "")
  if label == "" then return nil end
  return label
end

-- "Label: have/need" for a step, using the objective's own text
-- with any leading or trailing count stripped, or a plain Progress label.
local function progressTextFor(snapshot, step)
  local obj = stepObjective(snapshot, step)
  if obj == nil then return nil end
  return string.format("%s: %d/%d", cleanObjectiveText(obj.text) or "Progress",
    obj.have or 0, obj.need or 0)
end

-- Live objective record for a block member from the snapshot log.
-- A member without its own assignee inherits the block step's
-- (corrective pass 6, DR-R5-06): the member record the compiler
-- emits does not always restamp the step's owner.
local function memberObjective(snapshot, m, stepAssignee)
  if snapshot == nil or m == nil then return nil end
  return stepObjective(snapshot, {
    questId = m.questId,
    objectiveIndex = m.objectiveIndex,
    stepKind = m.stepKind,
    assignee = m.assignee or stepAssignee,
  })
end

-- Objective completion rule matching Planner and header counts.
local function memberDone(obj)
  if obj == nil then return false end
  if obj.finished == true then return true end
  local need = obj.need or 0
  return need > 0 and (obj.have or 0) >= need
end

-- Recorded target NPC name for a block member, checking both the
-- member record (same-quest) and shipped quest data (cross-quest).
local function memberTargetNpc(m)
  if m == nil then return nil end
  if type(m.targetNpcName) == "string" and m.targetNpcName ~= "" then
    return m.targetNpcName
  end
  local mq = FG.Data and FG.Data.quests and FG.Data.quests[m.questId]
  local mo = mq and (mq.objectives or {})[m.objectiveIndex or 1]
  if mo ~= nil and type(mo.target_npc_name) == "string"
      and mo.target_npc_name ~= "" then
    return mo.target_npc_name
  end
  return nil
end

-- Strip trailing passive quest-log participles ("Stormscale Myrmidon slain"
-- -> "Stormscale Myrmidon") so checklist rows read as imperative instructions.
local function stripObjectiveSuffix(text)
  if type(text) ~= "string" then return nil end
  local s = text
  s = string.gsub(s, "%s+[Ss]lain$", "")
  s = string.gsub(s, "%s+[Kk]illed$", "")
  s = string.gsub(s, "%s+[Cc]ollected$", "")
  s = string.gsub(s, "%s+[Gg]athered$", "")
  s = string.gsub(s, "%s+[Ee]xplored$", "")
  s = string.gsub(s, "%s+[Dd]iscovered$", "")
  s = string.gsub(s, "^%s+", "")
  s = string.gsub(s, "%s+$", "")
  if s == "" then return nil end
  return s
end

local IMPERATIVE_LEAD = {
  kill = true, slay = true, defeat = true, loot = true,
  collect = true, gather = true, find = true, use = true,
  interact = true, talk = true, speak = true, explore = true,
  discover = true, investigate = true, destroy = true,
  free = true, rescue = true, escort = true, protect = true,
  open = true, search = true, read = true, touch = true,
  burn = true, plant = true, place = true, inspect = true,
  activate = true, enter = true, visit = true, reach = true,
  deliver = true, bring = true, clear = true, obtain = true,
  recover = true, steal = true, capture = true,
}

local function startsWithImperative(text)
  local first = type(text) == "string" and text:match("^([A-Za-z]+)%s") or nil
  if first == nil then return false end
  local low = string.lower(first)
  return IMPERATIVE_LEAD[low] == true or low == "return"
end

-- Format a block member as a guide-style checklist row: imperative
-- instruction on the left, clean count ("10/12") on the right, plus
-- normalized (have, need) for the bottom combined progress bar.
local function blockMemberInstruction(m, obj, quests, snapshot)
  local mq = quests and quests[m.questId] or nil
  local mo = mq and (mq.objectives or {})[m.objectiveIndex or 1] or nil
  local raw = cleanObjectiveText(obj and obj.text)
    or cleanObjectiveText(m.objectiveText)
    or m.targetNpcName
    or m.name
    or ("Quest " .. tostring(m.questId))
  local subject = stripObjectiveSuffix(raw) or raw
  local verbLine
  local tool = mo and mo.use_item_name
  if m.stepKind == "Collect" and mo and mo.verb == "buy" then
    verbLine = "Buy " .. (mo.notes or subject)
    if mo.target_npc_name then verbLine = verbLine .. " from " .. mo.target_npc_name end
  elseif m.stepKind == "Interact" and mo and mo.verb == "report" then
    verbLine = "Talk to " .. (mo.target_npc_name or subject)
  elseif m.stepKind == "Interact" and mo and mo.verb == "rescue" then
    verbLine = "Rescue " .. (mo.target_npc_name or subject)
  elseif tool ~= nil and string.find(subject, tool, 1, true) == nil then
    verbLine = "Use " .. tool .. " on " .. subject
  elseif startsWithImperative(subject) then
    verbLine = subject
  elseif m.stepKind == "Kill" then
    verbLine = "Kill " .. subject
  elseif m.stepKind == "Collect" then
    verbLine = (mo and mo.verb == "assemble" and "Assemble " or "Loot ") .. subject
  elseif m.stepKind == "Use" then
    verbLine = "Use " .. subject
  elseif m.stepKind == "Interact" then
    verbLine = "Interact with " .. subject
  elseif m.stepKind == "Explore" then
    verbLine = "Explore " .. subject
  else
    verbLine = subject
  end

  if m.assignee ~= nil and snapshot ~= nil and snapshot.player ~= nil
      and m.assignee ~= snapshot.player.name then
    verbLine = verbLine .. " (" .. m.assignee .. ")"
  end
  if m.pinned then
    if m.pinOwner ~= nil and snapshot ~= nil and snapshot.player ~= nil
        and m.pinOwner ~= snapshot.player.name then
      verbLine = verbLine .. " (Pinned by " .. m.pinOwner .. ")"
    else
      verbLine = verbLine .. " (Pinned by you)"
    end
  end

  local isDone = memberDone(obj)
  local have, need = 0, 0
  local countStr = ""
  if obj ~= nil and type(obj.need) == "number" and obj.need > 0 then
    need = obj.need
    have = type(obj.have) == "number" and obj.have or 0
    if isDone and have < need then have = need end
    countStr = string.format("%d/%d", have, need)
  elseif isDone then
    have, need = 1, 1
    countStr = "Done"
  else
    have, need = 0, 1
  end
  return verbLine, countStr, isDone, math.min(have, need), need
end

-- The name of whoever a step belongs to when it is not the local
-- player (the partner, or Both), else nil. The local name comes
-- from the snapshot's player record, never a hardcoded name (the
-- previous fallback inverted the tags on the second client, fix
-- pass 7 Wave E). With no local name on the snapshot, every
-- assignee is named rather than guessing.
local function ownerName(step, snapshot)
  if step == nil or step.assignee == nil then return nil end
  local myName = snapshot and snapshot.player and snapshot.player.name
  if myName ~= nil and step.assignee == myName then return nil end
  return step.assignee
end

-- The current step's headline (design pass 2): an imperative verb
-- and its target, replacing the bracketed kind tag. A quest item
-- reads "Use <item> on <target>" as before; a scripted objective
-- with an instruction reads "Interact with"; loot names the
-- objective's own item text when the log carries it.
local function actionHeadline(step, objective, target, snapshot)
  local kind = step.stepKind
  if kind == "Bind" then return "Set your hearth at " .. step.targetName end
  local tool = objective and objective.use_item_name
  if tool ~= nil then
    return "Use " .. tool .. " on " .. target
  end
  if kind == "Accept" then
    return "Pick up from " .. target
  elseif kind == "TurnIn" then
    return "Turn in to " .. target
  end
  if kind == "Collect" and objective and objective.verb == "assemble" then
    return "Assemble " .. (objective.notes or target)
  elseif kind == "Collect" and objective and objective.verb == "buy" then
    return "Buy " .. (objective.notes or target)
  elseif kind == "Interact" and objective and objective.verb == "report" then
    return "Talk to " .. (objective.target_npc_name or target)
  elseif kind == "Interact" and objective and objective.verb == "rescue" then
    return "Rescue " .. (objective.target_npc_name or target)
  end
  if objective ~= nil and objective.instruction ~= nil then
    return "Interact with " .. target
  end
  if kind == "Kill" then
    return "Kill " .. target
  elseif kind == "Collect" then
    local obj = stepObjective(snapshot, step)
    return "Loot " .. (cleanObjectiveText(obj and obj.text) or target)
  elseif kind == "Use" then
    return "Use " .. target
  elseif kind == "Interact" then
    return "Interact with " .. target
  elseif kind == "Explore" then
    return "Explore " .. target
  end
  return "Go to " .. target
end

-- Partner progress suffix for the current step card, read from
-- the synced partner quest log on this client. Returns
-- " (Partner H/N)" or nil when there is no usable partner count.
local function partnerProgressSuffix(step)
  if step == nil then return nil end
  -- Corrective pass 6 (DR-R5-06): for a partner-owned step the
  -- main progress text already carries the owner's counts from
  -- the owner's log; the suffix would print the same seat twice.
  if stepOwner(step, FG.Init and FG.Init.lastSnapshot) == "partner" then
    return nil
  end
  local session = FG.Init and FG.Init.partySession
  if session == nil then return nil end
  if session.status == nil or session.status == "solo" then
    return nil
  end
  local partnerState = session.partnerState
  if partnerState == nil then return nil end
  local entry = nil
  for _, e in ipairs(partnerState.questLog or {}) do
    if e.questId == step.questId then entry = e break end
  end
  if entry == nil then return nil end
  local idx = step.objectiveIndex or 1
  local obj = (entry.objectives or {})[idx]
  if obj == nil then return nil end
  local need = nil
  if type(obj.need) == "number" and obj.need > 0 then
    need = obj.need
  else
    local quest = FG.Data and FG.Data.quests
      and FG.Data.quests[step.questId]
    local objective = quest and (quest.objectives or {})[idx]
    if objective ~= nil and type(objective.count) == "number"
        and objective.count > 0 then
      need = objective.count
    end
  end
  if need == nil then return nil end
  return string.format(" (Partner %d/%d)", obj.have or 0, need)
end

-- Layout constants (design pass 2). The panel is one flat
-- EllesmereUI surface: a header band, the current step as a
-- raised section, flat upcoming rows, and a footer band.
local FRAME_W = 356
local PAD = 6           -- gap between the panel edge and a section
local HEADER_H = 44
local ROW_H = 30
local FOOTER_H = 24
-- Floor for the step card: a short card (a hearth or a pick-up)
-- still reads as the panel's main section, but empty lines no
-- longer pad it out (design pass 2).
local CARD_MIN_H = 96
local CARD_TEXT_L = 12  -- card text inset from the card's left edge
local CARD_TEXT_R = 10
local BTN_H = 24        -- every card action button
local NOTICE_BTN_H = 24

Viewer.LAYOUT = {
  FRAME_W = FRAME_W, PAD = PAD, HEADER_H = HEADER_H, ROW_H = ROW_H,
  FOOTER_H = FOOTER_H, CARD_MIN_H = CARD_MIN_H, BTN_H = BTN_H,
}

-- Cap a wrapping FontString at n lines where the client supports
-- it (SetMaxLines is declared for this client); the caller also
-- ellipsizes to n bands so the cut is visible in either case.
local function maxLines(fs, n)
  if fs ~= nil and type(fs.SetMaxLines) == "function" then
    fs:SetMaxLines(n)
  end
end

function Viewer.Create()
  local Theme = FG.Theme
  if Theme.SyncExternalStyle then Theme.SyncExternalStyle() end
  -- Colour lookup that tolerates partial themes (test stubs carry
  -- only the tokens they exercise): a missing token resolves to
  -- TextMain, or white, instead of failing at Create.
  local C = setmetatable({}, { __index = function(_, key)
    local colors = Theme.Colors or {}
    return colors[key] or colors.TextMain or { 1, 1, 1, 1 }
  end })
  local FS = Theme.FontSize or { Meta = 11, Body = 12, Heading = 13, Title = 15 }
  local createDisplayLabel = Theme.CreateDisplayLabel
    or Theme.CreateLabel
  local f = CreateFrame("Frame", "ForeverGuideViewerFrame", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(FRAME_W, 336)
  f:SetPoint("RIGHT", UIParent, "RIGHT", -36, 40)
  f:SetFrameStrata("MEDIUM")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  local function canDrag()
    return not (ForeverGuideDB and ForeverGuideDB.framesLocked)
      and not (FG.ApiCompat and FG.ApiCompat.IsInCombatLockdown
        and FG.ApiCompat.IsInCombatLockdown())
  end
  f:SetScript("OnDragStart", function() if canDrag() then f:StartMoving() end end)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init then FG.Init.SaveFramePos("viewer", self) end
  end)
  Theme.ApplyBackdrop(f, C.BgDark, C.BorderPanel or C.Border)

  -- Header band: zone title over a quiet progress line on the
  -- left, Settings and Collapse on the right, a white hairline
  -- underneath.
  local header = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  header:SetHeight(HEADER_H)
  header:SetPoint("TOPLEFT", f, "TOPLEFT", 1, -1)
  header:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -1)
  Theme.ApplyBackdrop(header, C.BgHeader, C.BorderNone, false, true)
  if Theme.CreateRule then
    header.rule = Theme.CreateRule(header, "BOTTOM", 0, C.Border)
  end
  f.header = header

  if type(header.EnableMouse) == "function" then
    header:EnableMouse(true)
  end
  header:RegisterForDrag("LeftButton")
  header:SetScript("OnDragStart", function() if canDrag() then f:StartMoving() end end)
  header:SetScript("OnDragStop", function()
    f:StopMovingOrSizing()
    if FG.Init then FG.Init.SaveFramePos("viewer", f) end
  end)

  f.zoneTitle = createDisplayLabel(header, FS.Heading, C.TextMain, "LEFT")
  f.zoneTitle:SetPoint("TOPLEFT", header, "TOPLEFT", 12, -8)
  if type(f.zoneTitle.SetWordWrap) == "function" then
    f.zoneTitle:SetWordWrap(false)
  end
  f.zoneTitle:SetText("ForeverGuide")

  f.progressText = Theme.CreateLabel(header, FS.Meta, C.TextMuted, "LEFT")
  f.progressText:SetPoint("TOPLEFT", header, "TOPLEFT", 12, -26)
  if type(f.progressText.SetWordWrap) == "function" then
    f.progressText:SetWordWrap(false)
  end
  f.progressText:SetText("")

  f.minBtn = Theme.CreateButton(header, 24, 24, "_")
  f.minBtn:SetPoint("RIGHT", header, "RIGHT", -8, 0)
  f.compact = false
  f.minBtn:SetScript("OnClick", function()
    f.compact = not f.compact
    Viewer.Refresh()
  end)

  f.settingsBtn = Theme.CreateButton(header, 24, 24, "")
  f.settingsBtn:SetPoint("RIGHT", f.minBtn, "LEFT", -4, 0)
  f.settingsBtn.icon = f.settingsBtn:CreateTexture(nil, "OVERLAY")
  f.settingsBtn.icon:SetSize(14, 14)
  f.settingsBtn.icon:SetPoint("CENTER", f.settingsBtn, "CENTER", 0, 0)
  f.settingsBtn.icon:SetTexture("Interface\\AddOns\\ForeverGuide\\Media\\Cog")
  if type(f.settingsBtn.icon.SetVertexColor) == "function" then
    local ic = C.TextSoft
    f.settingsBtn.icon:SetVertexColor(ic[1], ic[2], ic[3], 1)
  end
  f.settingsBtn:SetScript("OnClick", function()
    if FG.SettingsPanel and FG.SettingsPanel.Toggle then
      FG.SettingsPanel.Toggle()
    end
  end)
  f.zoneTitle:SetPoint("RIGHT", f.settingsBtn, "LEFT", -8, 0)
  f.progressText:SetPoint("RIGHT", f.settingsBtn, "LEFT", -8, 0)

  -- Duo PartyStatus strip right under the header.
  local partyStrip = FG.PartyStatus.Create(f)
  partyStrip:SetPoint("TOPLEFT", header, "BOTTOMLEFT", PAD - 1, -PAD)
  partyStrip:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -(PAD - 1), -PAD)
  f.partyStrip = partyStrip

  -- Route proposal: an accent-tinted section shown while Core
  -- holds a pending proposal. The reason wraps to two lines
  -- instead of being cut to one.
  local notice = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  notice:SetHeight(80)
  Theme.ApplyBackdrop(notice, C.AccentBg, C.BorderSubtle)
  if Theme.AttachAccentBar then
    notice.accentBar = Theme.AttachAccentBar(notice, 1)
  end
  notice.title = Theme.CreateLabel(notice, FS.Body, C.AccentLabel or C.Accent, "LEFT")
  notice.title:SetPoint("TOPLEFT", notice, "TOPLEFT", CARD_TEXT_L, -9)
  notice.title:SetPoint("RIGHT", notice, "RIGHT", -CARD_TEXT_R, 0)
  if type(notice.title.SetWordWrap) == "function" then
    notice.title:SetWordWrap(false)
  end
  notice.title:SetText("Better route available")
  notice.body = Theme.CreateLabel(notice, FS.Body, C.TextMain, "LEFT")
  notice.body:SetPoint("TOPLEFT", notice.title, "BOTTOMLEFT", 0, -4)
  notice.body:SetPoint("RIGHT", notice, "RIGHT", -CARD_TEXT_R, 0)
  if type(notice.body.SetWordWrap) == "function" then
    notice.body:SetWordWrap(true)
  end
  if type(notice.body.SetJustifyV) == "function" then
    notice.body:SetJustifyV("TOP")
  end
  maxLines(notice.body, 2)
  notice.acceptBtn = Theme.CreateButton(notice, 92, NOTICE_BTN_H, "Switch route")
  notice.acceptBtn:SetPoint("BOTTOMLEFT", notice, "BOTTOMLEFT", CARD_TEXT_L, 9)
  Theme.SetButtonActive(notice.acceptBtn, true)
  notice.acceptBtn:SetScript("OnClick", function()
    if FG.Init and FG.Init.AcceptProposal then FG.Init.AcceptProposal() end
  end)
  notice.keepBtn = Theme.CreateButton(notice, 104, NOTICE_BTN_H, "Keep current")
  notice.keepBtn:SetPoint("LEFT", notice.acceptBtn, "RIGHT", 6, 0)
  notice.keepBtn:SetScript("OnClick", function()
    if FG.Init and FG.Init.DismissProposal then FG.Init.DismissProposal() end
  end)
  notice:Hide()
  f.notice = notice

  -- The current step: a raised section with a 1px accent rule on
  -- top. Reading order: the action as a headline, then the quest
  -- it belongs to (level, name, whose step, time), live progress,
  -- the route, the reason, and the action buttons.
  local card = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  card:SetHeight(CARD_MIN_H)
  card:SetPoint("TOPLEFT", header, "BOTTOMLEFT", PAD - 1, -PAD)
  card:SetPoint("TOPRIGHT", header, "BOTTOMRIGHT", -(PAD - 1), -PAD)
  Theme.ApplyBackdrop(card, C.BgCard, C.BorderSubtle)
  if Theme.AttachAccentBar then
    card.accentBar = Theme.AttachAccentBar(card, 1)
  end
  f.card = card

  card.kindText = Theme.CreateLabel(card, FS.Title, C.TextMain, "LEFT")
  card.kindText:SetPoint("TOPLEFT", card, "TOPLEFT", CARD_TEXT_L, -11)
  card.kindText:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
  if type(card.kindText.SetWordWrap) == "function" then
    card.kindText:SetWordWrap(true)
  end
  if type(card.kindText.SetJustifyV) == "function" then
    card.kindText:SetJustifyV("TOP")
  end
  maxLines(card.kindText, 2)

  if type(card.CreateTexture) == "function" then
    local kindIcon = card:CreateTexture(nil, "ARTWORK", nil, 2)
    if kindIcon ~= nil then
      if type(kindIcon.SetSize) == "function" then kindIcon:SetSize(14, 14) end
      if type(kindIcon.SetPoint) == "function" then
        kindIcon:SetPoint("TOPLEFT", card.kindText, "BOTTOMLEFT", 0, -6)
      end
      if Theme.CropIcon then Theme.CropIcon(kindIcon) end
      if type(kindIcon.Hide) == "function" then kindIcon:Hide() end
      card.kindIcon = kindIcon
    end
  end
  local lineAnchor = card.kindIcon

  card.lvlText = Theme.CreateLabel(card, FS.Body, C.TextMuted, "LEFT")
  if lineAnchor ~= nil then
    card.lvlText:SetPoint("LEFT", lineAnchor, "RIGHT", 5, 0)
  else
    card.lvlText:SetPoint("TOPLEFT", card.kindText, "BOTTOMLEFT", 0, -6)
  end
  card.lvlText:SetText("")

  card.etaText = Theme.CreateLabel(card, FS.Meta, C.TextMuted, "RIGHT")
  card.etaText:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
  if lineAnchor ~= nil then
    card.etaText:SetPoint("TOP", lineAnchor, "TOP", 0, 0)
  else
    card.etaText:SetPoint("TOP", card.lvlText, "TOP", 0, 0)
  end
  if type(card.etaText.SetWordWrap) == "function" then
    card.etaText:SetWordWrap(false)
  end

  -- Whose step it is, and the Group and Together tags. Never
  -- ellipsized: the quest name gives way instead.
  card.ownerText = Theme.CreateLabel(card, FS.Meta, C.AccentLabel or C.Accent, "RIGHT")
  card.ownerText:SetPoint("RIGHT", card.etaText, "LEFT", -8, 0)
  if lineAnchor ~= nil then
    card.ownerText:SetPoint("TOP", lineAnchor, "TOP", 0, 0)
  end
  if type(card.ownerText.SetWordWrap) == "function" then
    card.ownerText:SetWordWrap(false)
  end
  card.ownerText:SetText("")

  card.titleText = createDisplayLabel(card, FS.Body, C.TextSoft, "LEFT")
  card.titleText:SetPoint("LEFT", card.lvlText, "RIGHT", 5, 0)
  card.titleText:SetPoint("RIGHT", card.ownerText, "LEFT", -6, 0)
  if type(card.titleText.SetWordWrap) == "function" then
    card.titleText:SetWordWrap(false)
  end

  card.progressText = Theme.CreateLabel(card, FS.Meta, C.TextSoft, "LEFT")
  if lineAnchor ~= nil then
    card.progressText:SetPoint("TOPLEFT", lineAnchor, "BOTTOMLEFT", 0, -7)
  else
    card.progressText:SetPoint("TOPLEFT", card.lvlText, "BOTTOMLEFT", 0, -7)
  end
  card.progressText:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
  if type(card.progressText.SetHeight) == "function" then
    card.progressText:SetHeight(14)
  end
  if type(card.progressText.SetWordWrap) == "function" then
    card.progressText:SetWordWrap(false)
  end

  -- Objective progress: a 3px accent fill in a recessed track.
  if type(card.CreateTexture) == "function" then
    local progBg = card:CreateTexture(nil, "ARTWORK", nil, 1)
    local progFill = card:CreateTexture(nil, "ARTWORK", nil, 2)
    if progBg ~= nil and progFill ~= nil then
      if type(progBg.SetHeight) == "function" then progBg:SetHeight(3) end
      if type(progBg.SetPoint) == "function" then
        progBg:SetPoint("TOPLEFT", card.progressText, "BOTTOMLEFT", 0, -3)
        progBg:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
      end
      if type(progBg.SetColorTexture) == "function" then
        local w = C.BgWell
        progBg:SetColorTexture(w[1], w[2], w[3], w[4])
      end
      if type(progFill.SetHeight) == "function" then progFill:SetHeight(3) end
      if type(progFill.SetPoint) == "function" then
        progFill:SetPoint("TOPLEFT", progBg, "TOPLEFT", 0, 0)
      end
      if type(progFill.SetColorTexture) == "function" then
        local g = C.Accent
        progFill:SetColorTexture(g[1], g[2], g[3], 0.95)
      end
      if type(progBg.Hide) == "function" then progBg:Hide() end
      if type(progFill.Hide) == "function" then progFill:Hide() end
      card.progBarBg = progBg
      card.progBarFill = progFill
    end
  end

  card.routeText = Theme.CreateLabel(card, FS.Meta, C.TextMuted, "LEFT")
  card.routeText:SetPoint("TOPLEFT", card.progressText, "BOTTOMLEFT", 0, -9)
  card.routeText:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
  card.routeText:SetWordWrap(true)

  -- Block checklist (structured guide-step rows for co-located work):
  -- a 1px hairline under the quest line, reusable checklist rows
  -- (12x12 step icon, 12px imperative verb text, right-aligned 11px
  -- count), and a combined 3px progress bar at the bottom of the card.
  if type(card.CreateTexture) == "function" then
    local bDiv = card:CreateTexture(nil, "ARTWORK", nil, 1)
    if bDiv ~= nil then
      if Theme.TrackRule then
        Theme.TrackRule(bDiv, card)
      elseif type(bDiv.SetHeight) == "function" then
        bDiv:SetHeight(1)
      end
      if type(bDiv.SetColorTexture) == "function" then
        local b = C.BorderSubtle
        bDiv:SetColorTexture(b[1], b[2], b[3], b[4])
      end
      if type(bDiv.Hide) == "function" then bDiv:Hide() end
      card.blockDivider = bDiv
    end
  end

  local function createBlockRow()
    local row = CreateFrame("Frame", nil, card)
    row:SetHeight(18)
    if type(row.CreateTexture) == "function" then
      local icon = row:CreateTexture(nil, "ARTWORK", nil, 2)
      if icon ~= nil then
        if type(icon.SetSize) == "function" then icon:SetSize(12, 12) end
        if type(icon.SetPoint) == "function" then
          icon:SetPoint("TOPLEFT", row, "TOPLEFT", 2, -3)
        end
        if Theme.CropIcon then Theme.CropIcon(icon) end
        row.icon = icon
      end
    end
    row.countText = Theme.CreateLabel(row, FS.Meta, C.TextSoft, "RIGHT")
    row.countText:SetPoint("TOPRIGHT", row, "TOPRIGHT", 0, -3)
    if type(row.countText.SetWordWrap) == "function" then
      row.countText:SetWordWrap(false)
    end
    row.countText:SetText("")
    row.text = Theme.CreateLabel(row, FS.Body, C.TextMain, "LEFT")
    row.text:SetPoint("TOPLEFT", row, "TOPLEFT", 18, -2)
    row.text:SetPoint("RIGHT", row, "RIGHT", -40, 0)
    if type(row.text.SetWordWrap) == "function" then
      row.text:SetWordWrap(true)
    end
    if type(row.text.SetJustifyV) == "function" then
      row.text:SetJustifyV("TOP")
    end
    row.text:SetText("")
    row:Hide()
    return row
  end

  card.blockRows = {}
  for i = 1, 8 do
    card.blockRows[i] = createBlockRow()
  end
  card._ensureBlockRow = function(idx)
    while #card.blockRows < idx do
      card.blockRows[#card.blockRows + 1] = createBlockRow()
    end
    return card.blockRows[idx]
  end

  -- Legacy single-FontString band kept empty and hidden so callers
  -- checking card.blockText never nil-index; live block items render
  -- through card.blockRows above.
  card.blockText = Theme.CreateLabel(card, FS.Meta, C.TextMain, "LEFT")
  card.blockText:SetPoint("TOPLEFT", card.routeText, "BOTTOMLEFT", 0, -5)
  card.blockText:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
  card.blockText:SetWordWrap(true)
  card.blockText:SetText("")
  if type(card.blockText.Hide) == "function" then card.blockText:Hide() end

  card.whyText = Theme.CreateLabel(card, FS.Meta, C.TextSoft, "LEFT")
  card.whyText:SetPoint("TOPLEFT", card.routeText, "BOTTOMLEFT", 0, -5)
  card.whyText:SetPoint("RIGHT", card, "RIGHT", -CARD_TEXT_R, 0)
  card.whyText:SetWordWrap(true)

  -- Combined block progress readout (e.g. "15/32 · 47%") and 3px visual
  -- progress bar anchored at the bottom of the block card body.
  card.blockProgText = Theme.CreateLabel(card, FS.Meta, C.TextSoft, "RIGHT")
  card.blockProgText:SetPoint("TOPRIGHT", card, "TOPRIGHT", -CARD_TEXT_R, -60)
  if type(card.blockProgText.SetWordWrap) == "function" then
    card.blockProgText:SetWordWrap(false)
  end
  card.blockProgText:SetText("")
  if type(card.blockProgText.Hide) == "function" then card.blockProgText:Hide() end

  if type(card.CreateTexture) == "function" then
    local bpBg = card:CreateTexture(nil, "ARTWORK", nil, 1)
    local bpFill = card:CreateTexture(nil, "ARTWORK", nil, 2)
    if bpBg ~= nil and bpFill ~= nil then
      if type(bpBg.SetHeight) == "function" then bpBg:SetHeight(3) end
      if type(bpBg.SetColorTexture) == "function" then
        local w = C.BgWell
        bpBg:SetColorTexture(w[1], w[2], w[3], w[4])
      end
      if type(bpFill.SetHeight) == "function" then bpFill:SetHeight(3) end
      if type(bpFill.SetPoint) == "function" then
        bpFill:SetPoint("TOPLEFT", bpBg, "TOPLEFT", 0, 0)
      end
      if type(bpFill.SetColorTexture) == "function" then
        local g = C.Accent
        bpFill:SetColorTexture(g[1], g[2], g[3], 0.95)
      end
      if type(bpBg.Hide) == "function" then bpBg:Hide() end
      if type(bpFill.Hide) == "function" then bpFill:Hide() end
      card.blockProgBarBg = bpBg
      card.blockProgBarFill = bpFill
    end
  end

  -- Full text on hover for anything the card had to shorten
  -- (design pass 2): Refresh sets card._fgTip only when a line was
  -- cut, so an uncut card shows no tooltip at all.
  if type(card.EnableMouse) == "function" then
    card:EnableMouse(true)
  end
  local function showFullText(owner, tip)
    if tip == nil or GameTooltip == nil then return end
    GameTooltip:SetOwner(owner, "ANCHOR_LEFT")
    GameTooltip:SetText(tip.title or "", 1, 1, 1, 1, true)
    local soft = Theme.Colors.TextSoft or { 0.8, 0.8, 0.8 }
    for _, line in ipairs(tip.lines or {}) do
      if line ~= nil and line ~= "" then
        GameTooltip:AddLine(line, soft[1], soft[2], soft[3], true)
      end
    end
    GameTooltip:Show()
  end
  card:SetScript("OnEnter", function(self) showFullText(self, self._fgTip) end)
  card:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)
  if type(notice.EnableMouse) == "function" then
    notice:EnableMouse(true)
  end
  notice:SetScript("OnEnter", function(self) showFullText(self, self._fgTip) end)
  notice:SetScript("OnLeave", function() if GameTooltip then GameTooltip:Hide() end end)

  -- Action row: secure Target, Hearth, and Item on the left;
  -- Undo, Unpin, and Skip on the right. Every button is 24px tall.
  local targetBtn = CreateFrame("Button", "ForeverGuideSecureTargetBtn", card,
    "SecureActionButtonTemplate,SecureHandlerStateTemplate,BackdropTemplate")
  targetBtn:SetHeight(BTN_H)
  targetBtn:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", CARD_TEXT_L, 10)
  Theme.ApplyBackdrop(targetBtn, C.BgHover, C.BorderStrong or C.Border, true)
  -- Register both down and up edges so SecureActionButton_OnClick works
  -- regardless of the ActionButtonUseKeyDown CVar (default 1 in modern WoW).
  targetBtn:RegisterForClicks("AnyDown", "AnyUp")
  Viewer.GuardSecureAction(targetBtn, "macro")
  -- No PostClick marking (marker hotfix, Nov 26, 2026): a
  -- PostClick handler is plain addon code, and the restricted
  -- marker call from that context is what the client blocked.
  -- The mark line rides in the macrotext itself (see
  -- targetMacroFor), inside this button's secure dispatch.
  targetBtn.label = Theme.CreateLabel(targetBtn, FS.Body, C.TextMain, "CENTER")
  targetBtn.label:SetAllPoints(targetBtn)
  if type(targetBtn.label.SetWordWrap) == "function" then
    targetBtn.label:SetWordWrap(false)
  end
  targetBtn.label:SetText("Target")
  -- Hidden at Create like the hearth and item buttons below
  -- (fix pass 42, lens B9): the button is created armed with
  -- type "macro" but no macrotext until publishActions writes
  -- the payload on the first Refresh, so a click in that window
  -- would dispatch an empty macro.
  targetBtn:Hide()
  f.targetBtn = targetBtn

  local hearthBtn = CreateFrame("Button", "ForeverGuideSecureHearthBtn", card,
    "SecureActionButtonTemplate,SecureHandlerStateTemplate,BackdropTemplate")
  hearthBtn:SetSize(132, BTN_H)
  hearthBtn:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", CARD_TEXT_L, 10)
  Theme.ApplyBackdrop(hearthBtn, C.AccentBg, C.BorderAccent, true)
  hearthBtn:RegisterForClicks("AnyDown", "AnyUp")
  Viewer.GuardSecureAction(hearthBtn, "item")
  hearthBtn.label = Theme.CreateLabel(hearthBtn, FS.Body, C.AccentLabel, "CENTER")
  hearthBtn.label:SetAllPoints(hearthBtn)
  hearthBtn.label:SetText("Use Hearthstone")
  hearthBtn:Hide()
  f.hearthBtn = hearthBtn

  -- The spell button (Gemini pass C, G11): the hearth button's
  -- twin for class shortcut legs, built exactly the same way
  -- (secure template, the combat guard armed with its kind at
  -- Create, hidden until publishActions writes the spell
  -- payload and shows it). Its label is the leg's own label,
  -- written by publishActions per leg.
  local spellBtn = CreateFrame("Button", "ForeverGuideSecureSpellBtn", card,
    "SecureActionButtonTemplate,SecureHandlerStateTemplate,BackdropTemplate")
  spellBtn:SetSize(132, BTN_H)
  spellBtn:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", CARD_TEXT_L, 10)
  Theme.ApplyBackdrop(spellBtn, C.AccentBg, C.BorderAccent, true)
  spellBtn:RegisterForClicks("AnyDown", "AnyUp")
  Viewer.GuardSecureAction(spellBtn, "spell")
  spellBtn.label = Theme.CreateLabel(spellBtn, FS.Body, C.AccentLabel, "CENTER")
  spellBtn.label:SetAllPoints(spellBtn)
  spellBtn.label:SetText("Cast Spell")
  spellBtn:Hide()
  f.spellBtn = spellBtn

  local itemBtn = CreateFrame("Button", "ForeverGuideSecureItemBtn", card,
    "SecureActionButtonTemplate,SecureHandlerStateTemplate,BackdropTemplate")
  itemBtn:SetSize(88, BTN_H)
  itemBtn:SetPoint("LEFT", targetBtn, "RIGHT", 6, 0)
  Theme.ApplyBackdrop(itemBtn, C.AccentBg, C.BorderAccent, true)
  itemBtn:RegisterForClicks("AnyDown", "AnyUp")
  Viewer.GuardSecureAction(itemBtn, "item")
  itemBtn.label = Theme.CreateLabel(itemBtn, FS.Body, C.AccentLabel, "CENTER")
  itemBtn.label:SetAllPoints(itemBtn)
  itemBtn.label:SetText("Use Item")
  itemBtn:Hide()
  f.itemBtn = itemBtn

  local skipBtn = Theme.CreateButton(card, 48, BTN_H, "Skip")
  skipBtn:SetPoint("BOTTOMRIGHT", card, "BOTTOMRIGHT", -CARD_TEXT_R, 10)
  skipBtn:SetScript("OnClick", function(self)
    if self.questId and FG.Init then FG.Init.ToggleSkip(self.questId) end
  end)
  f.skipBtn = skipBtn

  -- One-click Unpin control on the active card: visible only when the
  -- current step is explicitly pinned, so players can release a pin
  -- directly from the card without using Skip or slash commands.
  local unpinBtn = Theme.CreateButton(card, 54, BTN_H, "Unpin", C.PinBg)
  unpinBtn:SetPoint("RIGHT", skipBtn, "LEFT", -5, 0)
  if Theme.SetPinActive then
    Theme.SetPinActive(unpinBtn, true)
  else
    Theme.ApplyBackdrop(unpinBtn, C.PinBg, C.PinOrange, true)
  end
  unpinBtn:SetScript("OnClick", function(self)
    if self.questId and FG.Init and FG.Init.TogglePin then
      FG.Init.TogglePin(self.questId)
    end
  end)
  unpinBtn:Hide()
  f.unpinBtn = unpinBtn

  -- Undo for the most recent pin/skip change (fix pass 59):
  -- sits left of Unpin on the card action row and is shown by
  -- Refresh only while Init holds a fresh undoable action, so
  -- a mistapped skip or pin is one click to take back instead
  -- of a trip through the cleanup drawer.
  local undoBtn = Theme.CreateButton(card, 52, BTN_H, "Undo")
  undoBtn:SetPoint("RIGHT", unpinBtn, "LEFT", -5, 0)
  undoBtn:SetScript("OnClick", function()
    if FG.Init and FG.Init.UndoLastPinSkip then
      FG.Init.UndoLastPinSkip()
    end
  end)
  undoBtn:Hide()
  f.undoBtn = undoBtn

  -- Upcoming steps (pool of 6; the visible cap comes from
  -- upcomingCap()): flat rows on the panel with EllesmereUI's
  -- alternating row shade and a hairline between rows. Left-click
  -- pins a step, right-click skips it; Pin and Skip buttons appear
  -- on hover, and a pinned row keeps its Pin button lit.
  -- Row hover (design pass 2): the Pin and Skip buttons take the
  -- ETA's place at the right end, and the owner label moves left
  -- of them, so whose step it is stays visible while acting on it.
  -- A pinned row says so in its tag label at rest; the button is
  -- for the action, not the state.
  local function placeOwner(row, beforeControls)
    local o = row.ownerText
    if o == nil or type(o.ClearAllPoints) ~= "function" then return end
    o:ClearAllPoints()
    if beforeControls and row.pinBtn ~= nil then
      o:SetPoint("RIGHT", row.pinBtn, "LEFT", -6, 0)
    else
      o:SetPoint("RIGHT", row.metaText, "LEFT", -6, 0)
    end
  end
  local function setRowHovered(row, hovered)
    row._fgHovered = hovered and true or false
    if row._fgHovered then
      Theme.ApplyBackdrop(row, C.BgRowHover, C.BorderNone, false, true)
      if row.metaText and type(row.metaText.Hide) == "function" then row.metaText:Hide() end
      if row.pinBtn and type(row.pinBtn.Show) == "function" then row.pinBtn:Show() end
      if row.skipBtn and type(row.skipBtn.Show) == "function" then row.skipBtn:Show() end
      placeOwner(row, true)
    else
      Theme.ApplyBackdrop(row, row._baseBg or C.BgDark,
        row._baseBd or C.BorderNone, false, true)
      if row.pinBtn and type(row.pinBtn.Hide) == "function" then row.pinBtn:Hide() end
      if row.skipBtn and type(row.skipBtn.Hide) == "function" then row.skipBtn:Hide() end
      if row.metaText and type(row.metaText.Show) == "function" then row.metaText:Show() end
      placeOwner(row, false)
    end
  end

  f.nextRows = {}
  for i = 1, MAX_NEXT_POOL do
    local r = CreateFrame("Button", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
    r:SetHeight(ROW_H)
    if type(r.RegisterForClicks) == "function" then
      r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    end
    r._baseBg = (i % 2 == 0) and (C.BgRowAlt or C.BgCard) or C.BgDark
    r._baseBd = C.BorderNone
    Theme.ApplyBackdrop(r, r._baseBg, r._baseBd, false, true)
    if type(r.CreateTexture) == "function" then
      local div = r:CreateTexture(nil, "ARTWORK", nil, 1)
      if div ~= nil then
        if Theme.TrackRule then
          Theme.TrackRule(div, r)
        elseif type(div.SetHeight) == "function" then
          div:SetHeight(1)
        end
        if type(div.SetPoint) == "function" then
          div:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 8, 0)
          div:SetPoint("BOTTOMRIGHT", r, "BOTTOMRIGHT", -8, 0)
        end
        if type(div.SetColorTexture) == "function" then
          local b = C.BorderSubtle
          div:SetColorTexture(b[1], b[2], b[3], b[4])
        end
        r.divider = div
      end
      local tint = r:CreateTexture(nil, "BACKGROUND", nil, 2)
      if tint ~= nil then
        if type(tint.SetPoint) == "function" then
          tint:SetPoint("TOPLEFT", r, "TOPLEFT", 1, -1)
          tint:SetPoint("BOTTOMLEFT", r, "BOTTOMLEFT", 1, 1)
        end
        if type(tint.SetColorTexture) == "function" then
          local g = C.Accent
          tint:SetColorTexture(g[1], g[2], g[3], 0.07)
        end
        if Theme.TrackTexture then Theme.TrackTexture(tint, Theme.Colors.Accent, 0.07) end
        if type(tint.Hide) == "function" then tint:Hide() end
        r.progTint = tint
      end
      local icon = r:CreateTexture(nil, "ARTWORK", nil, 2)
      if icon ~= nil then
        if type(icon.SetSize) == "function" then icon:SetSize(14, 14) end
        if type(icon.SetPoint) == "function" then
          icon:SetPoint("LEFT", r, "LEFT", 10, 0)
        end
        if Theme.CropIcon then Theme.CropIcon(icon) end
        r.icon = icon
      end
    end

    r.lvlText = Theme.CreateLabel(r, FS.Meta, C.TextMuted, "CENTER")
    r.lvlText:SetWidth(26)
    if r.icon ~= nil then
      r.lvlText:SetPoint("LEFT", r.icon, "RIGHT", 3, 0)
    else
      r.lvlText:SetPoint("LEFT", r, "LEFT", 10, 0)
    end
    r.lvlText:SetText("")

    r.metaText = Theme.CreateLabel(r, FS.Meta, C.TextMuted, "RIGHT")
    r.metaText:SetWidth(44)
    r.metaText:SetPoint("RIGHT", r, "RIGHT", -10, 0)
    r.metaText:SetText("")

    -- Whose step, right-aligned before the time and never cut.
    r.ownerText = Theme.CreateLabel(r, FS.Meta, C.AccentLabel or C.Accent, "RIGHT")
    r.ownerText:SetPoint("RIGHT", r.metaText, "LEFT", -6, 0)
    if type(r.ownerText.SetWordWrap) == "function" then
      r.ownerText:SetWordWrap(false)
    end
    r.ownerText:SetText("")

    r.text = Theme.CreateLabel(r, FS.Body, C.TextMain, "LEFT")
    r.text:SetPoint("LEFT", r.lvlText, "RIGHT", 4, 0)
    r.text:SetPoint("RIGHT", r, "RIGHT", -76, 0)
    if type(r.text.SetWordWrap) == "function" then
      r.text:SetWordWrap(false)
    end

    r.pinBtn = Theme.CreateButton(r, 40, 24, "Pin")
    r.pinBtn:SetPoint("RIGHT", r, "RIGHT", -32, 0)
    r.pinBtn:SetScript("OnClick", function(self)
      if self.questId and FG.Init then FG.Init.TogglePin(self.questId) end
    end)

    r.skipBtn = Theme.CreateButton(r, 24, 24, "X")
    r.skipBtn:SetPoint("RIGHT", r, "RIGHT", -6, 0)
    r.skipBtn:SetScript("OnClick", function(self)
      if self.questId and FG.Init then FG.Init.ToggleSkip(self.questId) end
    end)

    -- Keep row hover controls visible while cursor moves over Pin or X.
    for _, child in ipairs({ r.pinBtn, r.skipBtn }) do
      local prevEnter = child.GetScript and child:GetScript("OnEnter") or nil
      local prevLeave = child.GetScript and child:GetScript("OnLeave") or nil
      child:SetScript("OnEnter", function(self)
        setRowHovered(r, true)
        if prevEnter then prevEnter(self) end
      end)
      child:SetScript("OnLeave", function(self)
        if prevLeave then prevLeave(self) end
        local overRow = type(r.IsMouseOver) == "function" and r:IsMouseOver()
        if not overRow then setRowHovered(r, false) end
      end)
    end

    r._setHovered = setRowHovered
    r:SetScript("OnEnter", function(self) setRowHovered(self, true) end)
    r:SetScript("OnLeave", function(self)
      local overPin = self.pinBtn and type(self.pinBtn.IsMouseOver) == "function" and self.pinBtn:IsMouseOver()
      local overSkip = self.skipBtn and type(self.skipBtn.IsMouseOver) == "function" and self.skipBtn:IsMouseOver()
      if not overPin and not overSkip then
        setRowHovered(self, false)
      end
    end)
    r:SetScript("OnClick", function(self, button)
      if not self.questId or not FG.Init then return end
      if button == "RightButton" then
        FG.Init.ToggleSkip(self.questId)
      else
        FG.Init.TogglePin(self.questId)
      end
    end)

    f.nextRows[i] = r
  end

  -- Footer band: session pace on the left, the data band on the
  -- right, a hairline on top, and a 2px XP bar in a recessed track
  -- along the bottom edge.
  local footer = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  footer:SetHeight(FOOTER_H)
  footer:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, 1)
  footer:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 1)
  Theme.ApplyBackdrop(footer, C.BgHeader, C.BorderNone, false, true)
  f.footer = footer

  if type(footer.CreateTexture) == "function" then
    if Theme.CreateRule then
      footer.topRule = Theme.CreateRule(footer, "TOP", 0, C.BorderSubtle)
    end
    local xpTrack = footer:CreateTexture(nil, "ARTWORK", nil, 1)
    if xpTrack ~= nil then
      if type(xpTrack.SetHeight) == "function" then xpTrack:SetHeight(2) end
      if type(xpTrack.SetPoint) == "function" then
        xpTrack:SetPoint("BOTTOMLEFT", footer, "BOTTOMLEFT", 0, 0)
        xpTrack:SetPoint("BOTTOMRIGHT", footer, "BOTTOMRIGHT", 0, 0)
      end
      if type(xpTrack.SetColorTexture) == "function" then
        local w = C.BgWell
        xpTrack:SetColorTexture(w[1], w[2], w[3], w[4])
      end
      f.xpBarTrack = xpTrack
    end
    local xpFill = footer:CreateTexture(nil, "ARTWORK", nil, 2)
    if xpFill ~= nil then
      if type(xpFill.SetHeight) == "function" then xpFill:SetHeight(2) end
      if type(xpFill.SetPoint) == "function" then
        xpFill:SetPoint("BOTTOMLEFT", footer, "BOTTOMLEFT", 0, 0)
      end
      if type(xpFill.SetColorTexture) == "function" then
        local c = C.XpBarGold or C.Accent
        xpFill:SetColorTexture(c[1], c[2], c[3], c[4] or 0.90)
      end
      if type(xpFill.Hide) == "function" then xpFill:Hide() end
      f.xpBarFill = xpFill
    end
  end

  -- Partner line: hidden unless paired in duo.
  local partnerLine = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  partnerLine:SetHeight(20)
  partnerLine:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", PAD, PAD)
  partnerLine:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, PAD)
  Theme.ApplyBackdrop(partnerLine, C.BgCard, C.BorderSubtle)
  partnerLine.right = Theme.CreateLabel(partnerLine, FS.Meta, C.TextMuted, "RIGHT")
  partnerLine.right:SetPoint("RIGHT", partnerLine, "RIGHT", -8, 0)
  partnerLine.left = Theme.CreateLabel(partnerLine, FS.Meta, C.TextMain, "LEFT")
  partnerLine.left:SetPoint("LEFT", partnerLine, "LEFT", 8, 0)
  partnerLine.left:SetPoint("RIGHT", partnerLine.right, "LEFT", -8, 0)
  partnerLine:Hide()
  f.partnerLine = partnerLine
  f.partnerLeft = partnerLine.left
  f.partnerRight = partnerLine.right

  -- Cold-start flight hint: single line, never wraps.
  local coldHint = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
  coldHint:SetHeight(22)
  coldHint:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", PAD, PAD)
  coldHint:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, PAD)
  Theme.ApplyBackdrop(coldHint, C.BgCard, C.BorderSubtle)
  coldHint.label = Theme.CreateLabel(coldHint, FS.Meta, C.AccentLabel or C.Accent, "LEFT")
  coldHint.label:SetPoint("LEFT", coldHint, "LEFT", 8, 0)
  coldHint.label:SetPoint("RIGHT", coldHint, "RIGHT", -28, 0)
  if type(coldHint.label.SetWordWrap) == "function" then
    coldHint.label:SetWordWrap(false)
  end
  coldHint.label:SetText("Tip: Open any flight master map to learn flight paths.")
  coldHint.dismissBtn = Theme.CreateButton(coldHint, 20, 18, "X")
  coldHint.dismissBtn:SetPoint("RIGHT", coldHint, "RIGHT", -2, 0)
  coldHint.dismissBtn:SetScript("OnClick", function()
    if type(ForeverGuideCharDB) == "table" then
      ForeverGuideCharDB.flightHintDismissed = true
    end
    Viewer.Refresh()
  end)
  coldHint:Hide()
  f.coldHint = coldHint

  -- Pet suggestion stack (up to 3 rows for Hunters).
  f.petRows = {}
  for i = 1, 3 do
    local row = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
    if type(row.EnableMouse) == "function" then
      row:EnableMouse(true)
    end
    row:SetHeight(32)
    row:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", PAD, PAD)
    row:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -PAD, PAD)
    Theme.ApplyBackdrop(row, C.BgCard, C.BorderSubtle)
    row.dismissBtn = Theme.CreateButton(row, 22, 22, "X")
    row.dismissBtn:SetPoint("RIGHT", row, "RIGHT", -5, 0)
    row.dismissBtn:SetScript("OnClick", function(self)
      if self.suggestionKey ~= nil and FG.Init
          and FG.Init.DismissPetSuggestion then
        FG.Init.DismissPetSuggestion(self.suggestionKey)
      end
      Viewer.Refresh()
    end)
    row.title = Theme.CreateLabel(row, FS.Meta, C.TextMain, "LEFT")
    row.title:SetPoint("TOPLEFT", row, "TOPLEFT", 8, -3)
    row.title:SetPoint("RIGHT", row.dismissBtn, "LEFT", -6, 0)
    row.title:SetWordWrap(false)
    row.basis = Theme.CreateLabel(row, FS.Meta, C.TextMuted, "LEFT")
    row.basis:SetPoint("TOPLEFT", row.title, "BOTTOMLEFT", 0, -1)
    row.basis:SetPoint("RIGHT", row.dismissBtn, "LEFT", -6, 0)
    row.basis:SetWordWrap(false)
    row:Hide()
    f.petRows[i] = row
  end

  f.verText = Theme.CreateLabel(footer, FS.Meta, C.TextMuted, "RIGHT")
  f.verText:SetPoint("RIGHT", footer, "RIGHT", -10, 1)

  f.paceText = Theme.CreateLabel(footer, FS.Meta, C.TextMuted, "LEFT")
  f.paceText:SetPoint("LEFT", footer, "LEFT", 10, 1)
  f.paceText:SetPoint("RIGHT", f.verText, "LEFT", -8, 0)
  if type(f.paceText.SetWordWrap) == "function" then
    f.paceText:SetWordWrap(false)
  end
  f.paceText:SetText("")

  if Theme.AttachTooltip then
    Theme.AttachTooltip(f.settingsBtn, "Settings",
      "Customize the arrow, compass, town services, UI scale, opacity, frame lock, and automation.")
    Theme.AttachTooltip(f.minBtn, "Collapse",
      "Hide or show the upcoming steps list.")
    Theme.AttachTooltip(f.coldHint.dismissBtn, "Dismiss hint",
      "Hide this hint. It stays dismissed for this character, so it will not come back.")
    for i = 1, 3 do
      Theme.AttachTooltip(f.petRows[i].dismissBtn, "Dismiss suggestion",
        "Hide this pet suggestion. It stays dismissed for this character, so this suggestion will not come back.")
    end
    Theme.AttachTooltip(notice.acceptBtn, "Switch route",
      "Follow the suggested route from now on.")
    Theme.AttachTooltip(notice.keepBtn, "Keep current",
      "Stay on the route you are following. The guide stops offering this same change.")
    Theme.AttachTooltip(skipBtn, "Skip",
      "Skip this quest for now. The guide plans around it until you clear skips.")
    Theme.AttachTooltip(unpinBtn, "Unpin",
      "Release this pinned step and return to automatic route order.")
    Theme.AttachTooltip(undoBtn, "Undo",
      "Take back your last pin or skip change. Undo is offered within 30 seconds of the change; your pins and skips return to exactly what they were before it.")
    Theme.AttachTooltip(f.targetBtn, "Target",
      "Target the current step's NPC or flight master. On steps that start from an object or item it names that instead and carries no target macro. Marking is manual: this client blocks addons from setting raid markers.")
    Theme.AttachTooltip(f.hearthBtn, "Use Hearthstone",
      "Use your hearthstone to travel to the place it is bound to.")
    Theme.AttachTooltip(f.itemBtn, "Use Item",
      "Use the quest item this step calls for.")
    for i = 1, MAX_NEXT_POOL do
      Theme.AttachTooltip(f.nextRows[i].pinBtn, "Pin",
        "Keep this step in your route even if the planner would drop it. Pinned steps survive replans.")
      Theme.AttachTooltip(f.nextRows[i].skipBtn, "Skip",
        "Skip this quest for now (or right-click anywhere on the step row).")
    end
  end

  Viewer.frame = f
  return f
end

-- The target macro (marker fallback, Nov 26, 2026): the macro
-- is the plain targeting line and nothing else. Two marking
-- routes were tried and both are closed on this client. Plain
-- addon code calling the restricted marker setter (the old
-- PostClick helper) was blocked with the action-forbidden
-- dialog in and out of combat. The marker hotfix then moved
-- the call into this macro as a script line executed by the
-- button's secure dispatch, and the owner's live test of that
-- build on Nov 26 reported the same issue, so the in-macro
-- route is refuted on this client as well. The pinned API
-- catalog offers no third route: it declares no target-marker
-- slash command for this build and does not document
-- SecureHandler snippet execution at all (the full evidence
-- is in docs/hotfix-marker-fallback-notes.md). So the guide
-- does not mark. The Target button targets, the mark hint in
-- Init reminds when a step target carries no marker, and the
-- player sets markers by hand.
local function targetMacroFor(targetOrList)
  local names = type(targetOrList) == "table" and targetOrList or { targetOrList }
  local chosen = {}
  local usedLen = 0
  for i = 1, #names do
    local name = names[i]
    if type(name) == "string" and name ~= "" then
      local line = "/targetexact " .. name
      local addLen = #line + (usedLen > 0 and 1 or 0)
      if usedLen + addLen <= 255 then
        chosen[#chosen + 1] = line
        usedLen = usedLen + addLen
      end
    end
  end
  if #chosen == 0 then return nil end
  -- Emit lowest-priority targets first and highest-priority (nearest)
  -- target last: WoW executes sequentially so any in-range block mob
  -- is targeted while the nearest mob wins when multiple are in range.
  local rev = {}
  for i = #chosen, 1, -1 do
    rev[#rev + 1] = chosen[i]
  end
  return table.concat(rev, "\n")
end

-- Block multi-mob target pool: every distinct mob NPC across
-- a block step's members (both same-quest and cross-quest),
-- ordered nearest-first from the player's live snapshot
-- position. Completed objectives drop out of the incomplete
-- group automatically; when every member is complete the pool
-- falls back to all candidates. Entries carry the member's
-- coordinates alongside its name so navigation consumers can
-- point at the same pick the Target button arms. Returns nil
-- when the step has no block pool. Shared by
-- Viewer.ResolveActions (the button arm) and
-- Viewer.ResolveBlockPick (the arrow's current pick), so the
-- two surfaces resolve the pick from one definition
-- (fix pass 66).
local function blockTargetPool(step, snapshot, localOnly)
  if type(step.block) ~= "table"
      or type(step.block.members) ~= "table"
      or #step.block.members <= 1 then
    return nil
  end
  local p = snapshot and snapshot.player
  local canMeasure = FG.Distance ~= nil
    and type(FG.Distance.Yards) == "function"
    and p ~= nil and p.zoneId ~= nil and p.x ~= nil and p.y ~= nil
  local dims = FG.Data and FG.Data.zones and FG.Data.zones.zone_dimensions
  local incomplete, allCands = {}, {}
  local seenInc, seenAll = {}, {}
  for mi = 1, #step.block.members do
    local m = step.block.members[mi]
    local mOwner = localOnly and stepOwner({
      assignee = m.assignee or step.assignee,
    }, snapshot) or nil
    if not localOnly or mOwner ~= "partner" then
      local npc = memberTargetNpc(m)
      if npc ~= nil then
        local dist = nil
        if canMeasure and m.x ~= nil and m.y ~= nil
            and (m.zoneId or step.zoneId) == p.zoneId then
          dist = FG.Distance.Yards(p.zoneId, p.x, p.y, m.x, m.y, dims, FG.Tuning)
        end
        local objM = memberObjective(snapshot, m, step.assignee)
        local done = memberDone(objM)
        local entry = { name = npc, dist = dist, idx = mi,
          x = m.x, y = m.y, zoneId = m.zoneId or step.zoneId }
        if not seenAll[npc] then
          seenAll[npc] = entry
          allCands[#allCands + 1] = entry
        elseif dist ~= nil and (seenAll[npc].dist == nil or dist < seenAll[npc].dist) then
          seenAll[npc].dist = dist
          seenAll[npc].x = m.x
          seenAll[npc].y = m.y
        end
        if not done then
          if not seenInc[npc] then
            seenInc[npc] = { name = npc, dist = dist, idx = mi,
              x = m.x, y = m.y, zoneId = m.zoneId or step.zoneId }
            incomplete[#incomplete + 1] = seenInc[npc]
          elseif dist ~= nil and (seenInc[npc].dist == nil or dist < seenInc[npc].dist) then
            seenInc[npc].dist = dist
            seenInc[npc].x = m.x
            seenInc[npc].y = m.y
          end
        end
      end
    end
  end
  local pool = (#incomplete > 0) and incomplete or allCands
  if #pool == 0 then return nil end
  table.sort(pool, function(a, b)
    if a.dist ~= nil and b.dist ~= nil and a.dist ~= b.dist then
      return a.dist < b.dist
    end
    if a.dist ~= nil and b.dist == nil then return true end
    if a.dist == nil and b.dist ~= nil then return false end
    return a.idx < b.idx
  end)
  return pool
end

-- The floating prompt and the in-card actions resolve the same
-- target. The return also carries the raw arm values (hearthItem,
-- itemAttr, targetMacro, spellAttr) so every secure surface arms
-- from this one definition: publishActions below for the card
-- buttons, and ActionPrompt.Refresh for the prompt's own
-- attributes (fix pass 28; the values are computed here, never
-- recaptured from Refresh branches).
function Viewer.ResolveActions(step, route)
  if not step then return {} end
  local leg = route and (route.activeLeg
    or (route.legs or {})[route.activeLegIndex or 1])
  if step.stepKind == "Travel" or (route and route.reachable
      and route.method and route.method ~= "ground") then
    local hearth = leg and leg.kind == "hearth"
    local target = FG.TravelRouter and FG.TravelRouter.FlightMaster
      and FG.TravelRouter.FlightMaster(leg, FG.Data) or nil
    -- Class shortcut legs (Gemini pass C, G11): Pass B's leg
    -- contract names the leg's spell and its caster. A locally
    -- castable leg (caster "local", or "both": each seat casts
    -- their own, so this player's cast is theirs to take) arms
    -- the secure spell surfaces. A partner-caster leg arms
    -- nothing here, because the local client cannot cast it;
    -- it is reported as spellPartner so the surfaces present
    -- it as the partner's action instead of a dead button. A
    -- leg with no caster (the pre-contract shape) reads as
    -- "local", the same legacy default Pass B kept for absent
    -- cooldown maps.
    -- Unknown-caster hardening (Gemini pass C follow-up): the
    -- absent-caster default is the ONLY legacy exception. An
    -- unrecognized caster string is not locally castable and
    -- is not the partner either, so it arms nothing and is
    -- reported as neither; and a leg whose spellId is not a
    -- number arms nothing, because the secure payload would
    -- be empty or wrongly typed.
    local spell = leg and (leg.kind == "portal"
      or leg.kind == "teleport") or nil
    local spellPartner = spell and leg.caster == "partner"
      or nil
    local spellArmed = false
    if spell and not spellPartner
        and (leg.caster == nil or leg.caster == "local"
          or leg.caster == "both")
        and type(leg.spellId) == "number" then
      spellArmed = true
    end
    local spellCasterName = nil
    if spellPartner then
      local snap = FG.Init and FG.Init.lastSnapshot
      spellCasterName = (snap and snap.partner
        and snap.partner.name) or "Partner"
    end
    return {
      hearth = hearth,
      target = target,
      hearthItem = hearth and "item:6948" or nil,
      targetMacro = target and targetMacroFor(target) or nil,
      spell = spellArmed and true or nil,
      spellAttr = spellArmed and leg.spellId or nil,
      spellLabel = spell and leg.label or nil,
      spellPartner = spellPartner,
      spellCasterName = spellCasterName,
    }
  end
  -- Corrective pass 6 (DR5-12): a standalone work step owned
  -- by the partner arms nothing on this client. For a mixed-
  -- owner overlap block led by the partner, still resolve any
  -- locally-owned members so the local player can target their
  -- own block mobs while never arming partner-only mobs.
  local snap = FG.Init and FG.Init.lastSnapshot
  if stepOwner(step, snap) == "partner" then
    local localPool = blockTargetPool(step, snap, true)
    if localPool == nil then
      return {}
    end
    local targets = {}
    for i = 1, #localPool do
      targets[i] = localPool[i].name
    end
    local target = targets[1]
    local macroInput = (#targets > 1) and targets or target
    return {
      target = target,
      targets = targets,
      targetMacro = macroInput and targetMacroFor(macroInput) or nil,
    }
  end
  local q = FG.Data and FG.Data.quests and FG.Data.quests[step.questId]
  local obj = q and (q.objectives or {})[step.objectiveIndex or 1]
  local item
  if step.stepKind == "Use" then
    item = step.itemId or (obj and (obj.use_item_id or obj.target_item_id))
  end
  local target, targets, info
  if step.targetKind == "object" or step.targetKind == "item" then
    info = (step.targetKind == "object" and "Interact: " or "Item: ")
      .. (step.targetName or "")
  else
    -- Recorded NPC only (fix pass 45, intake P1.7): for
    -- Collect, Explore and Interact objective steps
    -- targetName is the objective notes (an item or location
    -- string) or the quest name, never an NPC name, so the
    -- old fallback armed a dead /targetexact macro with that
    -- text. With no recorded targetNpcName there is no
    -- target to arm; publishActions and ActionPrompt already
    -- hide or disarm on a nil target.
    target = step.targetNpcName
  end
  -- Block multi-mob targeting: the arm is built from the
  -- shared block target pool filtered to locally actionable
  -- members, ordered nearest-first, so clicking Target never
  -- targets finished or partner-only mobs.
  local pool = blockTargetPool(step, snap, true)
  if pool ~= nil then
    targets = {}
    for i = 1, #pool do
      targets[i] = pool[i].name
    end
    target = targets[1]
    info = nil
  end
  local macroInput = (targets ~= nil and #targets > 1) and targets or target
  return { target = target, targets = targets, info = info, item = item,
    toolName = obj and obj.use_item_name,
    itemAttr = item and ("item:" .. item) or nil,
    targetMacro = macroInput and targetMacroFor(macroInput) or nil }
end

-- The current pick of a consolidated block step, for
-- navigation consumers: the head of the shared block target
-- pool as { name, x, y, zoneId }, or nil when the step has no
-- block pool or the pool head carries no coordinates. This is
-- the same pick Viewer.ResolveActions arms the Target button
-- with (the pool head), resolved from the live snapshot, so
-- the arrow and the button cannot disagree about which mob
-- is current (fix pass 66). When the pool head has no
-- coordinates the caller keeps its frozen destination whole
-- rather than mixing a live name with stale coordinates.
function Viewer.ResolveBlockPick(step, snapshot)
  if step == nil then return nil end
  local pool = blockTargetPool(step, snapshot)
  if pool == nil then return nil end
  local head = pool[1]
  if head == nil or head.x == nil or head.y == nil then
    return nil
  end
  return { name = head.name, x = head.x, y = head.y,
    zoneId = head.zoneId or step.zoneId }
end

-- Install the combat state driver on a secure action button:
-- while the driver reports "locked" the button's type is nil, so
-- a hardware click dispatches nothing; on "ready" the type is
-- restored from the button's fg-action attribute. Returns true
-- when the driver was registered.
--
-- Macro exception (fix pass 66): a button whose fg-action is
-- "macro" keeps its type under "locked". Lockdown restricts
-- attribute WRITES, not the dispatch of an already-armed
-- secure macro, and the target macro is built to stay useful
-- frozen: the block form names every incomplete block mob, so
-- a mid-combat click targets a live objective mob even though
-- the pick changed after the arm. The pre-pass behaviour
-- nilled the type for the whole fight, which is exactly when
-- the player clicks Target (live specimen, Nov 26, 2026: the
-- button read as dead at the Mathystra ruins). The arm itself
-- is still only written out of combat (publishActions and
-- ActionPrompt.Refresh both defer), and the driver restores
-- the type from fg-action on "ready" as before. Item arms
-- keep the nil gate: their payload is a single item, and a
-- frozen item arm going stale is silent in a way a target
-- macro is not.
--
-- When a kind is passed, fg-action is written BEFORE
-- RegisterStateDriver (fix pass 33, Neon intake claim 1): the
-- driver manager resolves the conditional and fires the state
-- handler synchronously during registration, so registering an
-- already-armed button whose fg-action is not yet set wipes its
-- type in that fire, and publishActions never rewrites type, so
-- the button stayed dead until the first combat cycle restored
-- it. GuardSecureAction passes its kind here for exactly that
-- reason. The ActionPrompt passes no kind: it is disarmed at
-- Create (fg-action nil, so the registration fire is a no-op)
-- and writes fg-action ahead of type on every later arm, because
-- its kind changes with the step (fix pass 28).
function Viewer.InstallCombatGuard(button, kind)
  if type(RegisterStateDriver) ~= "function" then return false end
  if kind ~= nil then button:SetAttribute("fg-action", kind) end
  button:SetAttribute("_onstate-fgcombat", [[
    if newstate == "locked" then
      if self:GetAttribute("fg-action") ~= "macro" then
        self:SetAttribute("type", nil)
      end
    else
      self:SetAttribute("type", self:GetAttribute("fg-action"))
    end
  ]])
  RegisterStateDriver(button, "fgcombat", "[combat] locked; ready")
  return true
end

function Viewer.GuardSecureAction(button, kind)
  button:SetAttribute("type", kind)
  Viewer.InstallCombatGuard(button, kind)
end

-- Raid marking after a Target click used to live here as a
-- plain-code helper the buttons' PostClick handlers called.
-- That execution context is exactly what this client blocks
-- for the restricted marker function, in and out of combat,
-- so the helper is gone and stays gone, and the macro itself
-- is target-only now (marker fallback, Nov 26, 2026); see
-- targetMacroFor above.

local function publishActionsNow(frame, step, route)
  local action = Viewer.ResolveActions(step, route)
  local target, item, hearth = frame.targetBtn, frame.itemBtn, frame.hearthBtn
  local spell = frame.spellBtn
  target:SetAttribute("macrotext", action.targetMacro)
  item:SetAttribute("item", action.itemAttr)
  hearth:SetAttribute("item", action.hearthItem)
  if spell ~= nil then
    spell:SetAttribute("spell", action.spellAttr)
  end

  -- Action row layout (design pass 2), from the buttons that are
  -- actually visible: Undo, Unpin, and Skip hold the right end;
  -- Hearth, or Target then Item, run from the left. When the left
  -- group cannot fit beside the right group with Target at its
  -- 72px floor, the left group moves to its own row above. Runs
  -- only from Refresh, which defers itself in combat, so the
  -- secure buttons are never moved or resized under lockdown.
  local L = Viewer.LAYOUT
  local cardW = (frame.card.GetWidth and frame.card:GetWidth()) or 344
  local function shown(btn)
    return btn ~= nil and type(btn.IsShown) == "function" and btn:IsShown()
  end
  local function widthOf(btn, fallback)
    local w = btn ~= nil and type(btn.GetWidth) == "function" and btn:GetWidth() or nil
    if type(w) ~= "number" or w <= 0 then w = fallback end
    return w
  end
  -- Right group: each visible button anchors to the nearest
  -- visible button on its right (a hidden frame keeps its
  -- position, so anchoring through it would leave a gap the width
  -- budget below does not count).
  local rightW = 0
  local rightAnchor = nil
  for _, b in ipairs({ { frame.skipBtn, 48 }, { frame.unpinBtn, 54 }, { frame.undoBtn, 52 } }) do
    local btn = b[1]
    if shown(btn) then
      if type(btn.ClearAllPoints) == "function" then btn:ClearAllPoints() end
      if rightAnchor == nil then
        btn:SetPoint("BOTTOMRIGHT", frame.card, "BOTTOMRIGHT", -10, 10)
      else
        btn:SetPoint("RIGHT", rightAnchor, "LEFT", -5, 0)
      end
      rightAnchor = btn
      rightW = rightW + widthOf(btn, b[2]) + (rightW > 0 and 5 or 0)
    end
  end
  local leftAvail = cardW - 12 - 10 - (rightW > 0 and (rightW + 8) or 0)
  local hasTarget = (action.target or action.info) and true or false
  local itemW = action.item and (widthOf(item, 88) + 6) or 0
  if spell ~= nil and action.spell and spell.label ~= nil then
    spell.label:SetText(action.spellLabel or "Cast Spell")
    flexTargetButton(spell, cardW - 22)
  end
  local rows = 1
  if hasTarget then
    if leftAvail - itemW < 72 then
      rows = 2
      leftAvail = cardW - 22
    end
  elseif action.hearth and leftAvail < widthOf(hearth, 132) then
    rows = 2
    leftAvail = cardW - 22
  elseif action.spell and leftAvail < widthOf(spell, 132) then
    rows = 2
    leftAvail = cardW - 22
  elseif action.item and leftAvail < itemW - 6 then
    rows = 2
    leftAvail = cardW - 22
  end
  local leftY = 10
  if rows == 2 then leftY = 10 + L.BTN_H + 6 end
  frame._fgActionRows = rows

  local function placeLeft(btn)
    if type(btn.ClearAllPoints) == "function" then btn:ClearAllPoints() end
    btn:SetPoint("BOTTOMLEFT", frame.card, "BOTTOMLEFT", 12, leftY)
  end
  placeLeft(hearth)
  if spell ~= nil then placeLeft(spell) end
  if hasTarget then
    local multiTargets = type(action.targets) == "table" and #action.targets > 1
    local label
    if action.info then
      label = action.info
    elseif multiTargets then
      label = string.format("Target: %s (+%d)", action.target, #action.targets - 1)
    else
      label = "Target: " .. action.target
    end
    target.label:SetText(label)
    local width = leftAvail - itemW
    if width < 72 then width = 72 end
    flexTargetButton(target, width)
    ellipsizeFs(target.label, width - 16)
    placeLeft(target)
    if FG.Theme and FG.Theme.AttachTooltip then
      if multiTargets then
        FG.Theme.AttachTooltip(target,
          string.format("Target (%d mobs)", #action.targets),
          "Targets any nearby block mob: "
            .. table.concat(action.targets, ", ")
            .. ". Marking is manual: this client blocks addons from setting raid markers.")
      else
        FG.Theme.AttachTooltip(target, "Target",
          "Target the current step's NPC or flight master. On steps that start from an object or item it names that instead and carries no target macro. Marking is manual: this client blocks addons from setting raid markers.")
      end
    end
    target:Show()
  else
    target:Hide()
  end
  if type(item.ClearAllPoints) == "function" then item:ClearAllPoints() end
  if hasTarget then
    item:SetPoint("LEFT", target, "RIGHT", 6, 0)
  else
    item:SetPoint("BOTTOMLEFT", frame.card, "BOTTOMLEFT", 12, leftY)
  end
  if action.item then item:Show() else item:Hide() end
  if action.hearth then hearth:Show() else hearth:Hide() end
  if spell ~= nil then
    if action.spell then
      spell.label:SetText(action.spellLabel or "Cast Spell")
      flexTargetButton(spell, leftAvail)
      ellipsizeFs(spell.label, widthOf(spell, 132) - 16)
      if FG.Theme and FG.Theme.AttachTooltip then
        FG.Theme.AttachTooltip(spell,
          action.spellLabel or "Cast Spell",
          "Cast this spell to travel. The guide priced this leg on that cast.")
      end
      spell:Show()
    else
      spell:Hide()
    end
  end
end

-- Fail-closed disarm of one action button (corrective
-- pass 6 closure, DR-R5-10): clear the secure payload and
-- hide the button, so nothing it carried stays executable
-- or visible. Every write is type-guarded, like the writes
-- it undoes, so a partial frame (a harness, or a button a
-- future layout drops) degrades to a no-op instead of
-- faulting the disarm itself.
local function disarmButton(btn, attrKey)
  if btn == nil then return end
  if type(btn.SetAttribute) == "function" then
    btn:SetAttribute(attrKey, nil)
  end
  if type(btn.Hide) == "function" then btn:Hide() end
end

local function disarmActions(frame)
  disarmButton(frame.targetBtn, "macrotext")
  disarmButton(frame.itemBtn, "item")
  disarmButton(frame.hearthBtn, "item")
  disarmButton(frame.spellBtn, "spell")
end

-- Disarm the card's action buttons whole (corrective
-- pass 6 follow-up, DR-R5-10): the card half of the
-- publication coordinator's fail-closed resolution, the
-- same writes publishActions' fault path performs. Under
-- combat lockdown the writes are restricted, so the
-- disarm defers itself under the out-of-combat discipline
-- like every other secure write in this module; the
-- queued publication units check the pair's state before
-- writing, so a deferred disarm is a backstop, never the
-- only thing standing between a failed pair and an armed
-- button.
function Viewer.DisarmActions()
  local frame = Viewer.frame
  if frame == nil then return end
  if FG.ApiCompat ~= nil
      and type(FG.ApiCompat.IsInCombatLockdown) == "function"
      and FG.ApiCompat.IsInCombatLockdown()
      and type(FG.ApiCompat.RunOutOfCombat) == "function" then
    local queuedGen = frame._fgActionGeneration
    local pub = FG.Publication
    local queuedFailed = pub ~= nil
      and type(pub.PairFailed) == "function"
      and pub.PairFailed() == true
    FG.ApiCompat.RunOutOfCombat("viewer_disarm", function()
      if frame._fgActionGeneration ~= queuedGen then return end
      local p = FG.Publication
      if queuedFailed and p ~= nil
          and type(p.PairFailed) == "function"
          and not p.PairFailed() then
        return
      end
      disarmActions(frame)
    end)
    return
  end
  disarmActions(frame)
end

-- publishActions, the only writer of the card's action buttons
-- (corrective pass 6, DR-R5-10 and DR5-16). Two disciplines
-- live here so they hold for any caller, not only Refresh:
--
-- Lockdown (DR5-16): under combat lockdown the writer defers
-- itself by queueing Viewer.Refresh, the function, which
-- re-resolves the action set when the queue drains. No
-- payloads are captured into the queue, so the deferral adds
-- no stale-closure surface (the DR-R5-09 fragility stays a
-- property of the two surfaces that already had it).
--
-- Atomicity (DR-R5-10, closure form): if any write faults,
-- every action button is disarmed (payload cleared, button
-- hidden) and the fault is re-raised, so Init's per-surface
-- containment and ApiCompat's callback error record stay
-- the detection path, and the next successful Refresh
-- reconciles. A completed publish stamps the frame's action
-- generation; a faulted one does not. The first form of
-- this wrapper restored the previous published generation
-- whole on a fault; Rowan's closure review showed the
-- restoration is itself the defect. Refresh writes the new
-- step's card text BEFORE this writer runs, so a restored
-- button is a previous step's executable presented under
-- the new step's description, while the ActionPrompt goes
-- on to publish the new step: a mixed generation, the
-- execution-identity mismatch invariant 3 (execution
-- publication) exists to eliminate. The only failure state
-- coherent with the text already on the card is no
-- executable at all, until a clean publish arms the new
-- step whole.
--
-- Pair reporting (E3 follow-up): the outcome of this
-- execution is reported to the publication coordinator
-- (Core/Publication.lua) from here, at the point of
-- execution, whether the caller was Refresh synchronously
-- or the combat queue at drain. When a pair attempt is
-- open, the coordinator owns the generation stamp: it
-- advances only when the prompt's report for the same
-- attempt also lands successful, so the stamp represents
-- a published pair. With no attempt open (card-only
-- republication), the report is not consumed and this
-- writer stamps the frame itself, exactly as before. A
-- queued execution that finds its pair already failed
-- (the prompt's write faulted at drain before this
-- refresh ran) disarms instead of arming: the pair's
-- failure state is no executable at all.
local function publishActions(frame, step, route)
  if FG.ApiCompat ~= nil
      and type(FG.ApiCompat.IsInCombatLockdown) == "function"
      and FG.ApiCompat.IsInCombatLockdown() then
    if type(FG.ApiCompat.RunOutOfCombat) == "function" then
      FG.ApiCompat.RunOutOfCombat("viewer_refresh", Viewer.Refresh)
    end
    return
  end
  if FG.Publication ~= nil
      and type(FG.Publication.PairFailed) == "function"
      and FG.Publication.PairFailed() then
    pcall(disarmActions, frame)
    return
  end
  local ok, err = pcall(publishActionsNow, frame, step, route)
  if not ok then
    pcall(disarmActions, frame)
    if FG.Publication ~= nil
        and type(FG.Publication.ReportCard) == "function" then
      FG.Publication.ReportCard(false, err)
    end
    error(err, 0)
  end
  local consumed = false
  if FG.Publication ~= nil
      and type(FG.Publication.ReportCard) == "function" then
    consumed = FG.Publication.ReportCard(true) == true
  end
  if not consumed then
    frame._fgActionGeneration = (frame._fgActionGeneration or 0) + 1
  end
end

function Viewer.SetShown(shown)
  local frame = Viewer.frame
  if not frame then return end
  local function apply()
    if shown then frame:Show() else frame:Hide() end
  end
  if FG.ApiCompat and FG.ApiCompat.RunOutOfCombat then
    FG.ApiCompat.RunOutOfCombat("viewer_visibility", apply)
  else
    apply()
  end
end

function Viewer.SetActionsPaused(paused)
  local frame = Viewer.frame
  if not frame then return end
  local theme = FG.Theme
  if theme == nil or theme.SetActionPaused == nil then return end
  if frame.targetBtn:IsShown() or not paused then
    theme.SetActionPaused(frame.targetBtn, paused, "Paused", theme.Colors.TextMain)
  end
  if frame.itemBtn:IsShown() or not paused then
    theme.SetActionPaused(frame.itemBtn, paused, "Paused", theme.Colors.AccentLabel)
  end
  if frame.hearthBtn:IsShown() or not paused then
    theme.SetActionPaused(frame.hearthBtn, paused, "Paused", theme.Colors.AccentLabel)
  end
  if frame.spellBtn ~= nil and (frame.spellBtn:IsShown() or not paused) then
    theme.SetActionPaused(frame.spellBtn, paused, "Paused", theme.Colors.AccentLabel)
  end
end

function Viewer.Refresh()
  if FG.ApiCompat and FG.ApiCompat.IsInCombatLockdown and FG.ApiCompat.IsInCombatLockdown() then
    Viewer.SetActionsPaused(true)
    FG.ApiCompat.RunOutOfCombat("viewer_refresh", Viewer.Refresh)
    return
  end
  local f = Viewer.frame
  if f == nil or FG.Init == nil then return end
  if FG.Theme and FG.Theme.SyncExternalStyle then
    FG.Theme.SyncExternalStyle()
  end
  Viewer.SetActionsPaused(false)
  local horizon = FG.Init.committedHorizon
  local route = FG.Init.activeRoute
  local snapshot = FG.Init.lastSnapshot
  local quests = (FG.Data and FG.Data.quests) or {}

  -- Session pace tooltip on the header (fix pass 20, item 5):
  -- attached only when the tracker has a readout; with no
  -- readout the header carries no tooltip at all. AttachTooltip
  -- stores the title and body on the frame, so repeat refreshes
  -- just update the text.
  local xpLine = nil
  if FG.XpTracker and FG.XpTracker.GetReadout
      and FG.ApiCompat and FG.ApiCompat.GetTimeSeconds then
    local r = FG.XpTracker.GetReadout(FG.ApiCompat.GetTimeSeconds())
    if r ~= nil then
      if r.etaSeconds ~= nil then
        local totalMin = math.floor(r.etaSeconds / 60 + 0.5)
        if totalMin < 1 then totalMin = 1 end
        local etaText
        if totalMin < 60 then
          etaText = string.format("%dm", totalMin)
        else
          etaText = string.format("%dh %02dm",
            math.floor(totalMin / 60), totalMin % 60)
        end
        xpLine = string.format(
          "%.0f XP/hr (session pace), about %s to next level",
          r.xpPerHour, etaText)
      else
        xpLine = string.format("%.0f XP/hr (session pace)",
          r.xpPerHour)
      end
    end
  end
  if xpLine ~= nil and FG.Theme and FG.Theme.AttachTooltip
      and f.header ~= nil then
    FG.Theme.AttachTooltip(f.header, "Session pace", xpLine)
  end

  -- Vertical stack (design pass 2): header, party strip,
  -- proposal, card, then rows. Each section's top is computed
  -- from the sections above it instead of hand-tuned offsets.
  local L = Viewer.LAYOUT
  local frameW = (f.GetWidth and f:GetWidth()) or L.FRAME_W
  local partyVisible = f.partyStrip ~= nil and f.partyStrip:IsShown()
  local stackY = L.HEADER_H + 1 + L.PAD
  if partyVisible then
    stackY = stackY + (f.partyStrip._fgHeight or 44) + 4
  end

  -- Proposal notice (design pass 1): visible while Core holds a
  -- pending proposal. Design pass 2 places it under the current
  -- step, above the upcoming rows: the instruction keeps the lead
  -- and the suggestion sits next to the route it would change.
  -- It is sized here and positioned once the card height is known.
  local proposal = FG.Init.pendingProposal
  local noticeH = 0
  if f.notice ~= nil then
    if proposal ~= nil then
      local body = proposal.triggerText or ""
      if proposal.benefitText ~= nil and proposal.benefitText ~= "" then
        body = body .. " (" .. proposal.benefitText .. ")"
      end
      f.notice.body:SetText(body)
      -- Two lines (design pass 2): fix pass 18 cut the reason to
      -- one line to keep it off the button row; the notice now
      -- sizes to the wrapped reason, capped at two lines, and only
      -- text past two lines' worth of width is cut.
      local bandW = frameW - 2 * L.PAD - 22
      if type(f.notice.body.SetMaxLines) ~= "function" then
        ellipsizeFs(f.notice.body, 2 * bandW - 24)
      end
      ellipsizeFs(f.notice.title, bandW)
      local bodyH = wrappedTextHeight(f.notice.body, 14.4)
      if bodyH > 30 then bodyH = 30 end
      noticeH = math.ceil(9 + fsHeight(f.notice.title, 14.4)
        + 4 + bodyH + 10 + L.BTN_H + 9)
      f.notice:SetHeight(noticeH)
      f.notice._fgFullText = body
      f.notice:Show()
    else
      f.notice._fgFullText = nil
      f.notice:Hide()
    end
  end

  f.card:ClearAllPoints()
  f.card:SetPoint("TOPLEFT", f, "TOPLEFT", L.PAD, -stackY)
  f.card:SetPoint("TOPRIGHT", f, "TOPRIGHT", -L.PAD, -stackY)

  local step = horizon and horizon.currentStep

  -- Header (design pass 1): the zone title names the current
  -- step's zone, or the player's zone when there is no step,
  -- with the shipped level band appended when one is derivable.
  -- The progress line counts the committed horizon for the
  -- local player. The percent segment appears only when the
  -- snapshot actually carries an xpPercent number; no
  -- substitute percent is computed.
  local titleZoneId = nil
  if step ~= nil then
    titleZoneId = step.zoneId
  elseif snapshot ~= nil and snapshot.player ~= nil then
    titleZoneId = snapshot.player.zoneId
  end
  if titleZoneId ~= nil then
    local title = zoneLabel(titleZoneId)
    local band = zoneBandText(titleZoneId)
    if band ~= nil then title = title .. " · " .. band end
    f.zoneTitle:SetText(title)
  else
    f.zoneTitle:SetText("ForeverGuide")
  end
  -- Ellipsize to the header band the title actually occupies
  -- (fix pass 33): since fix pass 21 the header's right side
  -- carries only the settings cog (22) and the minimize button
  -- (20), so the band runs from the title's 10px left inset to
  -- 57px of buttons and gaps at the right, plus the header's
  -- own 1px insets: frame width minus 69. The old fixed 142
  -- dated from the header that also carried Dungeons and
  -- Cleanup buttons and truncated zone names mid-bar.
  -- Design pass 2: the band runs from the 12px title inset to
  -- the two 24px header buttons, their 4px gap, 8px right inset,
  -- and the title's 8px gap: frame width minus 81.
  local titleMax = frameW - 81
  if titleMax < 142 then titleMax = 142 end
  ellipsizeFs(f.zoneTitle, titleMax)

  local playerLevel = snapshot and snapshot.player and snapshot.player.level or nil
  if snapshot ~= nil and snapshot.player ~= nil then
    local done, total = horizonCounts(horizon, snapshot,
      snapshot.player.name)
    local line = string.format("%d / %d your steps · Lv %s", done, total,
      tostring(snapshot.player.level or "?"))
    if type(snapshot.player.xpPercent) == "number" then
      line = line .. string.format(" · %.0f%%", snapshot.player.xpPercent)
    end
    f.progressText:SetText(line)
  else
    f.progressText:SetText("")
  end

  local cardProgSlot = false
  local activeBlockMembers = nil
  local activeBlockMixed = false
  if step ~= nil then
    local q = quests[step.questId]
    local qName = (q and q.name) or step.targetName or ("Quest " .. tostring(step.questId))
    local qLvl = q and (q.quest_level or q.level) or nil
    local leg = nil
    if route ~= nil and route.reachable then
      if route.activeLeg == nil and FG.TravelRouter ~= nil
          and FG.TravelRouter.ActiveWaypoint ~= nil
          and snapshot ~= nil then
        FG.TravelRouter.ActiveWaypoint(route, snapshot.player)
      end
      leg = route.activeLeg
      if leg == nil and route.legs ~= nil
          and route.activeLegIndex ~= nil then
        leg = route.legs[route.activeLegIndex]
      end
    end
    local travelForm = step.stepKind == "Travel"
      or (route ~= nil and route.reachable and route.method ~= nil
        and route.method ~= "ground")
    local blockMembers = nil
    if type(step.block) == "table"
        and type(step.block.members) == "table"
        and #step.block.members > 1 then
      blockMembers = step.block.members
    end
    -- Block span: whether the block crosses quests, and the distinct
    -- quest names in member order. A mixed block's quest line names
    -- every quest it spans; a single-quest block keeps its own quest line.
    local blockMixed = false
    local blockQuestNames = nil
    if blockMembers ~= nil then
      local seenQuests = {}
      blockQuestNames = {}
      for mi = 1, #blockMembers do
        local m = blockMembers[mi]
        if m.questId ~= step.questId then blockMixed = true end
        if not seenQuests[m.questId] then
          seenQuests[m.questId] = true
          local mq = quests[m.questId]
          blockQuestNames[#blockQuestNames + 1] =
            (mq and mq.name) or m.name
            or ("Quest " .. tostring(m.questId))
        end
      end
      if not travelForm then
        activeBlockMembers = blockMembers
        activeBlockMixed = blockMixed
      end
    end
    local methodWord = "Travel"
    if leg ~= nil then
      methodWord = travelMethodWord(leg.kind)
    elseif route ~= nil and route.method ~= nil then
      -- Fix pass 48 (Opus intake D5): the active route's method
      -- outranks the held step's own travelMethod, which can be
      -- a stale Planner decision the publish layer replaced.
      methodWord = travelMethodWord(route.method)
    elseif step.travelMethod ~= nil then
      methodWord = travelMethodWord(step.travelMethod)
    end

    -- Step icon and level ride the quest line. On a mixed block,
    -- each checklist row carries its own kind icon, so the header
    -- hides both kindIcon and lvlText rather than crowning one quest.
    local stepIconPath = nil
    if FG.Theme and FG.Theme.StepStyle then
      local _
      _, stepIconPath = FG.Theme.StepStyle(
        step.stepKind, travelForm, leg and leg.kind or nil)
    end
    if f.card.accentBar ~= nil and FG.Theme and FG.Theme.SetAccentBarColor then
      FG.Theme.SetAccentBarColor(f.card.accentBar, FG.Theme.Colors.Accent, 0.80)
    end
    if f.card.kindIcon ~= nil then
      if stepIconPath ~= nil and not (activeBlockMembers ~= nil and activeBlockMixed) then
        if type(f.card.kindIcon.SetTexture) == "function" then
          f.card.kindIcon:SetTexture(stepIconPath)
        end
        if type(f.card.kindIcon.Show) == "function" then
          f.card.kindIcon:Show()
        end
      elseif type(f.card.kindIcon.Hide) == "function" then
        f.card.kindIcon:Hide()
      end
    end
    if f.card.lvlText ~= nil then
      if (not travelForm) and type(qLvl) == "number"
          and not (activeBlockMembers ~= nil and activeBlockMixed) then
        f.card.lvlText:SetText(string.format("[%d]", qLvl))
        local dc = FG.Theme.DifficultyColor
          and FG.Theme.DifficultyColor(qLvl, playerLevel)
          or FG.Theme.Colors.TextMuted
        f.card.lvlText:SetTextColor(dc[1], dc[2], dc[3], dc[4] or 1)
        if type(f.card.lvlText.Show) == "function" then f.card.lvlText:Show() end
      else
        f.card.lvlText:SetText("")
        if type(f.card.lvlText.Hide) == "function" then f.card.lvlText:Hide() end
      end
    end

    -- Whose step it is, and the Group tag (fix pass 10), on the quest
    -- line's right. Never cut; the quest name gives way instead.
    -- Block steps already headline "Do these together here", so we do
    -- not repeat a redundant "Together" tag on the quest line.
    local tags = {}
    local owner = ownerName(step, snapshot)
    if owner ~= nil then tags[#tags + 1] = owner end
    if not travelForm and step.group then tags[#tags + 1] = "Group" end
    if f.card.ownerText ~= nil then
      f.card.ownerText:SetText(table.concat(tags, " · "))
    end

    local cardProgFrac = nil
    -- Fix pass 65: a block step has no top progress slot at
    -- all. Its progress lives on the member rows and in the
    -- bottom summary band; the slot (and the bar under it,
    -- which reads the picked objective's fraction) would
    -- crown one member as the step's progress.
    cardProgSlot = (not travelForm) and blockMembers == nil
      and step.stepKind ~= "Accept"
      and step.stepKind ~= "TurnIn"
    if travelForm then
      -- The headline says where this leg goes; the quest line
      -- names the quest the trip is for.
      local headline = nil
      if leg ~= nil and leg.kind == "hearth" then
        local hearthZoneId = nil
        local hearthName = nil
        if snapshot ~= nil then
          local hearthLoc = snapshot.hearthstoneLocation
          if hearthLoc == nil and snapshot.player ~= nil then
            hearthLoc = snapshot.player.hearthstoneLocation
          end
          if hearthLoc ~= nil then
            hearthZoneId = hearthLoc.zoneId
            if type(hearthLoc.name) == "string" and hearthLoc.name ~= "" then
              hearthName = hearthLoc.name
            end
          end
        end
        local dest = hearthName or areaName(hearthZoneId)
          or areaName(leg.toZoneId)
        if dest ~= nil then
          headline = "Hearth to " .. dest
        else
          headline = "Use your Hearthstone"
        end
      else
        local destination = (leg and areaName(leg.toZoneId))
          or areaName(step.zoneId) or step.targetName
        headline = (leg and leg.label)
          or (destination and ("Travel to " .. destination))
          or ("Travel for " .. qName)
        -- Partner-caster shortcut (Gemini pass C, G11): the
        -- leg is the partner's cast, so the headline names
        -- them as the caster instead of reading as this
        -- player's own instruction. No local button arms for
        -- it (publishActions), and the quest line's owner tag
        -- already names whose step it is.
        if leg ~= nil and leg.caster == "partner"
            and (leg.kind == "portal" or leg.kind == "teleport")
            and leg.label ~= nil then
          local partnerName = (snapshot and snapshot.partner
            and snapshot.partner.name) or "Partner"
          local spellName = string.match(leg.label, "^Cast (.+)$")
          if spellName ~= nil then
            headline = partnerName .. " casts " .. spellName
          else
            headline = partnerName .. ": " .. leg.label
          end
        end
      end
      f.card.kindText:SetText(headline)
      local finalZone = areaName(step.zoneId)
      f.card.titleText:SetText(finalZone and (qName .. " · " .. finalZone) or qName)
      -- Empty text, slot kept (fix pass 10): never Hide.
      f.card.progressText:SetText("")
      -- Route slot: leg position + total time on multi-leg routes;
      -- on single-leg trips etaText already displays the duration, so
      -- avoid printing a redundant "~1m" line underneath.
      local routeParts = {}
      local multiLeg = route ~= nil and route.legs ~= nil
        and #route.legs > 1
      if multiLeg then
        routeParts[#routeParts + 1] = string.format("Leg %d of %d",
          route.activeLegIndex or 1, #route.legs)
        local totalSecs = nil
        if type(route.totalSeconds) == "number" then
          totalSecs = route.totalSeconds
            - (route.penaltySeconds or 0)
        elseif leg ~= nil and type(leg.seconds) == "number" then
          totalSecs = leg.seconds - (leg.penaltySeconds or 0)
        end
        if totalSecs ~= nil then
          local tm = math.max(1, math.floor(totalSecs / 60 + 0.5))
          routeParts[#routeParts + 1] = string.format("~%dm total", tm)
        end
      end
      f.card.routeText:SetText(table.concat(routeParts, " · "))
      -- One ETA form everywhere (design pass 2): minutes, then
      -- the method word the player will use, never an internal
      -- method key.
      if route ~= nil and route.totalSeconds ~= nil then
        local em = math.max(1,
          math.floor((route.totalSeconds
            - (route.penaltySeconds or 0)) / 60 + 0.5))
        f.card.etaText:SetText(string.format("~%dm · %s", em, methodWord))
      else
        -- Fix pass 48 (Opus intake D5): name the active
        -- route's method when a route exists, not the held
        -- step's stale travelMethod.
        local etaMethod = step.travelMethod or "ground"
        if route ~= nil and route.method ~= nil then
          etaMethod = route.method
        end
        f.card.etaText:SetText(etaLabel(
          step.estimatedSeconds ~= nil
            and (step.estimatedSeconds
              - (step.penaltySeconds or 0)) or nil,
          travelMethodWord(etaMethod)))
      end
    else
    local kindTarget = step.targetName or step.targetNpcName or qName
    local objective = q and (q.objectives or {})[step.objectiveIndex or 1]
    -- The headline is the action (design pass 2): a verb and its
    -- target, so a glance answers what to do before which quest.
    -- Fix pass 65: a block step's headline is the together job
    -- instead. No member is the headline: the picked member's
    -- verb and name crowned it over its equals on the live
    -- card (Nov 26 playtest), so the block itself headlines
    -- and every member renders as an equal row below.
    if blockMembers ~= nil then
      f.card.kindText:SetText("Do these together here")
    else
      f.card.kindText:SetText(actionHeadline(step, objective,
        step.targetNpcName or kindTarget, snapshot))
    end
    -- Fix pass 48 (Opus intake D5): the ETA names the method of
    -- the route the player is about to follow. The held step's
    -- travelMethod can be a stale Planner decision (a hearth the
    -- publish layer stood down to a ground route); the active
    -- route outranks it when one exists.
    local etaMethod = step.travelMethod or "ground"
    if route ~= nil and route.method ~= nil then
      etaMethod = route.method
    end
    f.card.etaText:SetText(etaLabel(
      step.estimatedSeconds ~= nil
        and (step.estimatedSeconds
          - (step.penaltySeconds or 0)) or nil,
      travelMethodWord(etaMethod)))
    -- Quest line (fix pass 65): a single-quest block keeps
    -- the step's quest name and level. A mixed block names
    -- every quest it spans, and the level bracket comes off:
    -- it is the lead quest's level, and beside both names it
    -- would read as the block's own, crowning the lead.
    if blockMembers ~= nil and blockMixed then
      f.card.titleText:SetText(table.concat(blockQuestNames, " · "))
      if f.card.lvlText ~= nil then
        f.card.lvlText:SetText("")
        if type(f.card.lvlText.Hide) == "function" then
          f.card.lvlText:Hide()
        end
      end
    else
      f.card.titleText:SetText(qName)
    end
    -- Live objective progress (H1) for Kill and Collect steps.
    -- Fix pass 65: not read for a block step at all. Fix pass
    -- 64 left the slot carrying the picked member's counter
    -- alone, which still presented that member as the step's
    -- progress; the block's counters live on the member rows
    -- and in the bottom summary band, so the slot stays
    -- empty here and the layout chain collapses it.
    local progress = nil
    if blockMembers == nil then
      progress = progressTextFor(snapshot, step)
      local obj = stepObjective(snapshot, step)
      if obj ~= nil and type(obj.need) == "number" and obj.need > 0 then
        local have = type(obj.have) == "number" and obj.have or 0
        cardProgFrac = math.max(0, math.min(1, have / obj.need))
      end
    end
    if progress ~= nil then
      local suffix = partnerProgressSuffix(step)
      if suffix ~= nil then progress = progress .. suffix end
      f.card.progressText:SetText(progress)
      f.card.progressText:Show()
    else
      -- Empty text, slot kept (fix pass 10): never Hide.
      f.card.progressText:SetText("")
    end
    if blockMembers ~= nil then
      if step.x and step.y then
        local stopName = areaName(step.zoneId) or zoneLabel(step.zoneId)
        f.card.routeText:SetText(string.format("%s (map %.1f, %.1f)",
          stopName, step.x, step.y))
      else
        f.card.routeText:SetText("")
      end
    elseif route and route.reachable and route.summary and step.x and step.y then
      -- Fix pass 32 (lens 8 F19): the numbers are 0 to 100 map
      -- coordinates; say so on the line instead of printing them
      -- unexplained.
      f.card.routeText:SetText(string.format("Route: %s (final stop %.1f, %.1f on the map)",
        route.summary, step.x, step.y))
    elseif route and route.reachable and route.summary then
      -- Corrective pass 6 (DR5-13): a step whose representation
      -- is not a coordinate pair (principally a zone-drop step
      -- whose dungeon entrance route publishDerived solved)
      -- still prints the solved route summary; only the
      -- coordinate suffix is omitted. The branch order keeps
      -- the travel form and the unreachable-route help ahead of
      -- this line exactly as before.
      f.card.routeText:SetText(string.format("Route: %s",
        route.summary))
    elseif step.x and step.y then
      f.card.routeText:SetText(string.format("%s (map %.1f, %.1f)",
        zoneLabel(step.zoneId), step.x, step.y))
    else
      f.card.routeText:SetText("")
    end
    end
    -- Inline 3px progress bar right beneath progressText (non-block steps).
    if f.card.progBarBg ~= nil and f.card.progBarFill ~= nil then
      if cardProgFrac ~= nil then
        if type(f.card.progBarBg.Show) == "function" then f.card.progBarBg:Show() end
        if cardProgFrac > 0 then
          local barW = ((f.card.GetWidth and f.card:GetWidth()) or 344) - 22
          if barW < 80 then barW = 80 end
          local fillW = math.max(2, math.floor(barW * cardProgFrac + 0.5))
          if type(f.card.progBarFill.SetWidth) == "function" then
            f.card.progBarFill:SetWidth(fillW)
          end
          if type(f.card.progBarFill.SetColorTexture) == "function" then
            local bc = (cardProgFrac >= 1) and FG.Theme.Colors.Green or FG.Theme.Colors.Accent
            f.card.progBarFill:SetColorTexture(bc[1], bc[2], bc[3], 0.95)
          end
          if type(f.card.progBarFill.Show) == "function" then f.card.progBarFill:Show() end
        elseif type(f.card.progBarFill.Hide) == "function" then
          f.card.progBarFill:Hide()
        end
      else
        if type(f.card.progBarBg.Hide) == "function" then f.card.progBarBg:Hide() end
        if type(f.card.progBarFill.Hide) == "function" then f.card.progBarFill:Hide() end
      end
    end
    local why = step.why or (horizon and horizon.why) or ""
    -- On a block step the headline already says "Do these together here",
    -- so strip the redundant "Work on <target>." prefix while keeping pin
    -- stamps ("Pinned by ..."), duo notes, and warnings intact.
    if blockMembers ~= nil and not travelForm then
      why = why:gsub("^Work on .-%.", "", 1)
      why = why:gsub("^%s+", "")
    end
    -- Partial partner facts (fix pass 8): when the planner marked
    -- the horizon partial because the partner position is unknown,
    -- the note gets a visible home on the why line even when the
    -- step carries its own why.
    if horizon ~= nil and horizon.partnerFactsPartial
        and string.find(why, "Partner position unknown", 1, true) == nil then
      local note = "Partner position unknown: some duo steps may be missing from this plan."
      why = (why ~= "" and (why .. " ") or "") .. note
    end
    -- Pin origin (fix pass 62): the plan stamps the pinner's
    -- name identically on both clients (the stamp is a
    -- planHash input); on this client the local player's own
    -- name reads as "you", and a partner's name stays named,
    -- so whose pin a step is stays visible.
    if step.pinOwner ~= nil and snapshot ~= nil
        and snapshot.player ~= nil
        and step.pinOwner == snapshot.player.name then
      local escOwner = step.pinOwner:gsub("(%W)", "%%%1")
      why = why:gsub("^Pinned by " .. escOwner .. "%.",
        "Pinned by you.", 1)
    end
    local currentObjective = q and (q.objectives or {})[step.objectiveIndex or 1]
    -- These source directions describe a single field action.
    -- Keep them off pickups, hand-ins and shared block footnotes.
    local verb = currentObjective and currentObjective.verb
    if (verb == "assemble" or verb == "rescue" or verb == "report" or verb == "buy")
        and (blockMembers or step.stepKind == "Accept" or step.stepKind == "TurnIn") then
      currentObjective = nil
    end
    if currentObjective and verb == "buy" and currentObjective.target_npc_name and not travelForm then
      why = "Check stock and price with " .. currentObjective.target_npc_name .. "."
    elseif currentObjective and currentObjective.instruction and not travelForm then
      why = currentObjective.instruction
    end
    if step.pickupUnverified then
      -- Fix pass 32 (lens 8 F19): name the escape hatch (the
      -- step card's Skip button) instead of leaving the player
      -- to infer it.
      why = "Confirm this quest at the quest giver. If it is not offered, skip this step to keep leveling."
    end
    if step.pickupDanger then
      -- Fix pass 55: the pin is the player's override of the
      -- pickup sanity bound, and the override is never silent:
      -- the step says plainly that the pickup is far above the
      -- player's level and the ground around it is dangerous.
      -- After pickupUnverified so the danger wins when a pinned
      -- pickup is also unverified.
      -- Pin origin (fix pass 62): name the actual pinner when
      -- the dangerous pin is the partner's.
      local dangerPinner = "you"
      if step.pinOwner ~= nil and snapshot ~= nil
          and snapshot.player ~= nil
          and step.pinOwner ~= snapshot.player.name then
        dangerPinner = step.pinOwner
      end
      why = "Pinned by " .. dangerPinner
        .. ", but this quest is far above your level and the area around it is dangerous."
    end
    if step.zoneDrop then
      -- Zone-level drop (Council Pass 5 step 3): the data names
      -- the dropper and the instance but records no spawn point,
      -- so the card says exactly where the item comes from
      -- instead of pointing at a coordinate that does not exist.
      local item = step.targetName or "The item"
      if step.targetNpcName ~= nil and step.dropZoneName ~= nil then
        why = item .. " drops from " .. step.targetNpcName
          .. " in " .. step.dropZoneName .. "."
      elseif step.dropZoneName ~= nil then
        why = item .. " drops inside " .. step.dropZoneName .. "."
      end
      if step.travelMethod == "manual" then
        f.card.etaText:SetText("")
      end
    elseif step.travelMethod == "manual" then
      why = "Find the target inside the instance."
      f.card.etaText:SetText("")
    elseif route and route.reachable == false then
      local problem, nextAction = routeHelp(route.reason)
      f.card.routeText:SetText(problem)
      f.card.etaText:SetText("")
      if currentObjective and currentObjective.instruction then
        why = currentObjective.instruction .. "\n" .. nextAction
      else
        why = nextAction
      end
    end
    if blockMembers == nil and type(step.alsoHere) == "table"
        and #step.alsoHere > 0 and not travelForm then
      local names = {}
      for ai = 1, math.min(#step.alsoHere, 3) do
        local entry = step.alsoHere[ai]
        if entry and entry.name then
          names[#names + 1] = entry.name
        end
      end
      if #names > 0 then
        why = (why ~= "" and (why .. "\n") or "")
          .. "Also here: " .. table.concat(names, ", ")
      end
    end
    if horizon ~= nil and type(horizon.fpDetour) == "table"
        and type(horizon.fpDetour.name) == "string" then
      local fp = horizon.fpDetour
      why = (why ~= "" and (why .. "\n") or "")
        .. string.format("Nearby FP: Grab %s flight path (%d yd).",
          fp.name, fp.yards or 0)
      if fp.forecastSavings then
        why = why .. string.format(" Could save about %dm on upcoming trips.",
          math.max(1, math.floor(fp.forecastSavings/60 + 0.5)))
      end
    end
    if horizon ~= nil and type(horizon.grindAdvice) == "table"
        and type(horizon.grindAdvice.reason) == "string" then
      why = (why ~= "" and (why .. "\n") or "") .. horizon.grindAdvice.reason
      if horizon.dungeonOption then why = why .. "\n" .. horizon.dungeonOption.prompt end
    end
    f.card.whyText:SetText(why)
    if f.card.blockText ~= nil then
      f.card.blockText:SetText("")
      if type(f.card.blockText.Hide) == "function" then f.card.blockText:Hide() end
    end

    -- Unpin targeting (fix pass 62): the snapshot here is the
    -- local one, so its pin list holds only this client's
    -- pins; a partner's pin never offers an Unpin here. When
    -- the lead step itself is not pinned but a folded block
    -- member is, the button targets that member instead: its
    -- own step left the window in the fold, so this card is
    -- the only surface that can remove its pin.
    local currentPinned = false
    local unpinTarget = nil
    if snapshot ~= nil and snapshot.pinnedStops ~= nil then
      local localPins = {}
      for _, pq in ipairs(snapshot.pinnedStops) do
        localPins[pq] = true
      end
      if localPins[step.questId] then
        currentPinned = true
        unpinTarget = step.questId
      elseif blockMembers ~= nil then
        for mi = 2, #blockMembers do
          if localPins[blockMembers[mi].questId] then
            unpinTarget = blockMembers[mi].questId
            break
          end
        end
      end
    end
    if f.unpinBtn ~= nil then
      if unpinTarget ~= nil then
        f.unpinBtn.questId = unpinTarget
        f.unpinBtn:Show()
      else
        f.unpinBtn.questId = nil
        f.unpinBtn:Hide()
      end
    end
    if (currentPinned or unpinTarget ~= nil) and f.card.accentBar ~= nil
        and FG.Theme and FG.Theme.SetAccentBarColor then
      FG.Theme.SetAccentBarColor(f.card.accentBar, FG.Theme.Colors.PinOrange, 1.0)
    end

    f.skipBtn.questId = step.questId
    f.skipBtn:Show()
  else
    if f.card.kindIcon ~= nil and type(f.card.kindIcon.Hide) == "function" then
      f.card.kindIcon:Hide()
    end
    if f.card.progBarBg ~= nil and type(f.card.progBarBg.Hide) == "function" then
      f.card.progBarBg:Hide()
    end
    if f.card.progBarFill ~= nil and type(f.card.progBarFill.Hide) == "function" then
      f.card.progBarFill:Hide()
    end
    if f.card.accentBar ~= nil and FG.Theme and FG.Theme.SetAccentBarColor then
      FG.Theme.SetAccentBarColor(f.card.accentBar, FG.Theme.Colors.Border, 0.70)
    end
    if f.card.lvlText ~= nil then
      f.card.lvlText:SetText("")
      if type(f.card.lvlText.Hide) == "function" then f.card.lvlText:Hide() end
    end
    -- Idle (design pass 2): the problem is the headline and the
    -- next action sits right under it; the empty quest and
    -- progress lines are skipped instead of left blank.
    local title, nextAction = idleHelp(horizon, snapshot)
    f.card.kindText:SetText(title)
    f.card.etaText:SetText("")
    if f.card.ownerText ~= nil then f.card.ownerText:SetText("") end
    f.card.titleText:SetText("")
    f.card.progressText:SetText("")
    f.card.routeText:SetText(nextAction)
    if horizon and horizon.partnerFactsPartial then
      f.card.whyText:SetText("Your partner's location is unavailable. Ask them to check their map.")
    elseif horizon and horizon.dungeonOption then
      f.card.whyText:SetText(horizon.dungeonOption.prompt)
    else
      f.card.whyText:SetText("")
    end
    if f.card.blockText ~= nil then
      f.card.blockText:SetText("")
      if type(f.card.blockText.Hide) == "function" then f.card.blockText:Hide() end
    end
    if f.card.blockProgText ~= nil then
      f.card.blockProgText:SetText("")
      if type(f.card.blockProgText.Hide) == "function" then f.card.blockProgText:Hide() end
    end
    if f.unpinBtn ~= nil then
      f.unpinBtn.questId = nil
      f.unpinBtn:Hide()
    end
    f.skipBtn:Hide()
  end
  -- Undo affordance visibility (fix pass 59): evaluated on
  -- every Refresh, shown only while Init holds a fresh
  -- undoable pin/skip action (30 second freshness window).
  -- Runs before publishActions so the target button width
  -- accounts for a visible Undo button on the same row.
  if f.undoBtn ~= nil then
    local freshUndo = nil
    if FG.Init ~= nil and type(FG.Init.PeekUndo) == "function" then
      freshUndo = FG.Init.PeekUndo()
    end
    if freshUndo ~= nil then
      f.undoBtn:Show()
    else
      f.undoBtn:Hide()
    end
  end
  publishActions(f, step, route)

  -- Card text bands and layout. On block steps, ETA rides the top-right
  -- beside the short headline so the quest line gets the full card width
  -- (and wraps cleanly up to two lines on mixed blocks), followed by
  -- structured imperative checklist rows and a bottom 3px progress bar.
  local idle = step == nil
  local isBlock = (not idle) and activeBlockMembers ~= nil
  local cardW = (f.card.GetWidth and f.card:GetWidth()) or (frameW - 2 * L.PAD)
  local textW = cardW - 22
  local colors = (FG.Theme and FG.Theme.Colors) or {}
  local function colorOf(key, fallback)
    return colors[key] or colors.TextMain or fallback or { 1, 1, 1, 1 }
  end
  local function hasText(fs)
    if fs == nil or type(fs.GetText) ~= "function" then return false end
    local t = fs:GetText()
    return t ~= nil and t ~= ""
  end
  local function isShown(fr)
    return fr ~= nil and type(fr.IsShown) == "function" and fr:IsShown()
  end
  local function shownWidth(fs, gap)
    if fs == nil or type(fs.GetStringWidth) ~= "function" then return 0 end
    if type(fs.IsShown) == "function" and not fs:IsShown() then return 0 end
    local t = type(fs.GetText) == "function" and fs:GetText() or ""
    if t == nil or t == "" then return 0 end
    return (fs:GetStringWidth() or 0) + (gap or 0)
  end
  local function truncated(fs)
    return fs ~= nil and type(fs.IsTruncated) == "function"
      and fs:IsTruncated() == true
  end

  local etaShown = hasText(f.card.etaText)
  local ownerShown = hasText(f.card.ownerText)
  local iconShown = f.card.kindIcon ~= nil and isShown(f.card.kindIcon)
  local lvlShown = f.card.lvlText ~= nil and isShown(f.card.lvlText)
    and hasText(f.card.lvlText)

  -- Anchor headline and ETA.
  if type(f.card.etaText.ClearAllPoints) == "function" then
    f.card.etaText:ClearAllPoints()
  end
  if type(f.card.kindText.ClearAllPoints) == "function" then
    f.card.kindText:ClearAllPoints()
  end
  f.card.kindText:SetPoint("TOPLEFT", f.card, "TOPLEFT", CARD_TEXT_L, -11)
  if isBlock then
    f.card.etaText:SetPoint("TOPRIGHT", f.card, "TOPRIGHT", -CARD_TEXT_R, -13)
    if etaShown then
      f.card.kindText:SetPoint("RIGHT", f.card.etaText, "LEFT", -8, 0)
    else
      f.card.kindText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
    end
  else
    f.card.kindText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
    f.card.etaText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
    local lineAnchor = f.card.kindIcon or f.card.lvlText
    if lineAnchor ~= nil then
      f.card.etaText:SetPoint("TOP", lineAnchor, "TOP", 0, 0)
    end
  end

  -- Anchor owner tags and quest title cleanly with no empty-widget gaps.
  if f.card.ownerText ~= nil then
    if type(f.card.ownerText.ClearAllPoints) == "function" then
      f.card.ownerText:ClearAllPoints()
    end
    if isBlock then
      f.card.ownerText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
      f.card.ownerText:SetPoint("TOP", f.card.kindText, "BOTTOM", 0, -6)
    else
      if etaShown then
        f.card.ownerText:SetPoint("RIGHT", f.card.etaText, "LEFT", -8, 0)
      else
        f.card.ownerText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
      end
      local lineAnchor = f.card.kindIcon or f.card.lvlText
      if lineAnchor ~= nil then
        f.card.ownerText:SetPoint("TOP", lineAnchor, "TOP", 0, 0)
      end
    end
  end
  if type(f.card.titleText.ClearAllPoints) == "function" then
    f.card.titleText:ClearAllPoints()
  end
  if lvlShown then
    f.card.titleText:SetPoint("LEFT", f.card.lvlText, "RIGHT", 5, 0)
  elseif iconShown then
    f.card.titleText:SetPoint("LEFT", f.card.kindIcon, "RIGHT", 5, 0)
  else
    f.card.titleText:SetPoint("TOPLEFT", f.card.kindText, "BOTTOMLEFT", 0, -6)
  end
  if ownerShown then
    f.card.titleText:SetPoint("RIGHT", f.card.ownerText, "LEFT", -6, 0)
  elseif (not isBlock) and etaShown then
    f.card.titleText:SetPoint("RIGHT", f.card.etaText, "LEFT", -8, 0)
  else
    f.card.titleText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
  end
  local wrapBlockTitle = isBlock and activeBlockMixed
  if type(f.card.titleText.SetWordWrap) == "function" then
    f.card.titleText:SetWordWrap(wrapBlockTitle)
  end
  if wrapBlockTitle then
    maxLines(f.card.titleText, 2)
  end

  do
    local fullHead = f.card.kindText:GetText() or ""
    local fullQuest = f.card.titleText:GetText() or ""
    local headMaxW = (isBlock and etaShown)
      and math.max(80, textW - shownWidth(f.card.etaText, 8)) or textW
    if type(f.card.kindText.SetMaxLines) ~= "function" then
      ellipsizeFs(f.card.kindText, 2 * headMaxW - 24)
    end
    local leftUsed = (iconShown and 19 or 0)
      + (lvlShown and shownWidth(f.card.lvlText, 5) or 0)
    local rightUsed = (ownerShown and shownWidth(f.card.ownerText, 6) or 0)
      + ((not isBlock and etaShown) and shownWidth(f.card.etaText, 8) or 0)
    local lineW = textW - leftUsed - rightUsed
    if lineW < 60 then lineW = 60 end
    if wrapBlockTitle then
      if type(f.card.titleText.SetMaxLines) ~= "function" then
        ellipsizeFs(f.card.titleText, 2 * lineW - 24)
      end
    else
      ellipsizeFs(f.card.titleText, lineW)
    end
    local cut = f.card.kindText:GetText() ~= fullHead
      or f.card.titleText:GetText() ~= fullQuest
      or truncated(f.card.kindText) or truncated(f.card.titleText)
      or truncated(f.card.progressText)
    if cut then
      f.card._fgTip = { title = fullHead, lines = {
        fullQuest, f.card.progressText:GetText() or "" } }
    else
      f.card._fgTip = nil
    end
    if f.notice ~= nil then
      local full = f.notice._fgFullText
      if full ~= nil and (f.notice.body:GetText() ~= full
          or truncated(f.notice.body)) then
        f.notice._fgTip = { title = f.notice.title:GetText(), lines = { full } }
      else
        f.notice._fgTip = nil
      end
    end
  end

  -- Hairlines stay one physical pixel at the current UI scale,
  -- on every surface (the Settings section rules included).
  if FG.Theme.ResnapRules then FG.Theme.ResnapRules() end

  -- Vertical stack: computed strictly top-down from rendered content.
  local function anchorUnder(fs, prev, gap)
    if fs == nil or prev == nil then return end
    if type(fs.ClearAllPoints) == "function" then fs:ClearAllPoints() end
    fs:SetPoint("TOPLEFT", prev, "BOTTOMLEFT", 0, -gap)
    fs:SetPoint("RIGHT", f.card, "RIGHT", -10, 0)
  end
  local progSlot = (not idle) and cardProgSlot
  if f.card.progressText ~= nil then
    if progSlot then
      if type(f.card.progressText.Show) == "function" then f.card.progressText:Show() end
    elseif type(f.card.progressText.Hide) == "function" then
      f.card.progressText:Hide()
    end
  end

  local headH = wrappedTextHeight(f.card.kindText, 18)
  local cardH = 11 + headH

  if isBlock then
    local questH = 14
    if wrapBlockTitle then
      local th = wrappedTextHeight(f.card.titleText, 14.4)
      if th > 30 then th = 30 end
      questH = math.max(14, math.ceil(th))
    end
    cardH = cardH + 6 + questH

    -- Subtle 1px hairline between the quest header and checklist rows.
    if f.card.blockDivider ~= nil then
      if type(f.card.blockDivider.ClearAllPoints) == "function" then
        f.card.blockDivider:ClearAllPoints()
      end
      if type(f.card.blockDivider.SetPoint) == "function" then
        f.card.blockDivider:SetPoint("TOPLEFT", f.card, "TOPLEFT",
          CARD_TEXT_L, -(cardH + 6))
        f.card.blockDivider:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
      end
      if type(f.card.blockDivider.Show) == "function" then
        f.card.blockDivider:Show()
      end
      cardH = cardH + 6 + 1 + 5
    else
      cardH = cardH + 8
    end

    -- Structured checklist rows: icon + imperative instruction + right count.
    local totalHave, totalNeed = 0, 0
    local rowsList = f.card.blockRows or {}
    local cMain = colorOf("TextMain", { 0.93, 0.92, 0.91, 1 })
    local cSoft = colorOf("TextSoft", { 0.80, 0.79, 0.77, 1 })
    local cMuted = colorOf("TextMuted", { 0.67, 0.66, 0.64, 1 })
    local cGreen = colorOf("Green", { 0.42, 0.80, 0.46, 1 })
    local cAccent = colorOf("Accent", { 0.86, 0.65, 0.50, 1 })
    for mi = 1, #activeBlockMembers do
      local m = activeBlockMembers[mi]
      local objM = memberObjective(snapshot, m, step.assignee)
      local verbLine, countStr, isDone, mh, mn =
        blockMemberInstruction(m, objM, quests, snapshot)
      totalHave = totalHave + mh
      totalNeed = totalNeed + mn
      local row = (f.card._ensureBlockRow and f.card._ensureBlockRow(mi))
        or rowsList[mi]
      if row ~= nil then
        if row.icon ~= nil then
          local rowIcon = nil
          if FG.Theme and FG.Theme.StepStyle then
            local _
            _, rowIcon = FG.Theme.StepStyle(m.stepKind, false, nil)
          end
          if rowIcon ~= nil and type(row.icon.SetTexture) == "function" then
            row.icon:SetTexture(rowIcon)
          end
          if type(row.icon.SetAlpha) == "function" then
            row.icon:SetAlpha(isDone and 0.45 or 1.0)
          end
          if type(row.icon.Show) == "function" then row.icon:Show() end
        end
        if row.countText ~= nil then
          row.countText:SetText(countStr)
          local cc = isDone and cGreen or (mh > 0 and cMain or cSoft)
          row.countText:SetTextColor(cc[1], cc[2], cc[3], cc[4] or 1)
        end
        local countW = 0
        if countStr ~= "" and row.countText ~= nil then
          countW = (type(row.countText.GetStringWidth) == "function"
            and row.countText:GetStringWidth()) or (#countStr * 6)
        end
        if row.text ~= nil then
          row.text:SetText(verbLine)
          local tc = isDone and cMuted or cMain
          row.text:SetTextColor(tc[1], tc[2], tc[3], tc[4] or 1)
          if type(row.text.ClearAllPoints) == "function" then
            row.text:ClearAllPoints()
          end
          row.text:SetPoint("TOPLEFT", row, "TOPLEFT", 18, -2)
          row.text:SetPoint("RIGHT", row, "RIGHT",
            -(countW > 0 and (math.ceil(countW) + 10) or 0), 0)
        end
        local availW = math.max(80, textW - 18
          - (countW > 0 and (math.ceil(countW) + 10) or 0))
        local textH = row.text ~= nil and wrappedTextHeight(row.text, 14.4) or 14.4
        if row.text ~= nil and type(row.text.GetStringWidth) == "function" then
          local sw = row.text:GetStringWidth() or 0
          if sw > availW then
            local estH = math.ceil(sw / availW) * 14.4
            if estH > textH then textH = estH end
          end
        end
        local rowH = math.max(18, math.ceil(textH + 4))
        row:SetHeight(rowH)
        if type(row.ClearAllPoints) == "function" then row:ClearAllPoints() end
        row:SetPoint("TOPLEFT", f.card, "TOPLEFT", CARD_TEXT_L, -cardH)
        row:SetPoint("TOPRIGHT", f.card, "TOPRIGHT", -CARD_TEXT_R, -cardH)
        row:Show()
        cardH = cardH + rowH + 2
      end
    end
    for mi = #activeBlockMembers + 1, #rowsList do
      if rowsList[mi] ~= nil then rowsList[mi]:Hide() end
    end

    -- Optional rationale / pin stamp / warning line (empty for standard solo blocks).
    if hasText(f.card.whyText) then
      cardH = cardH + 4
      if type(f.card.whyText.ClearAllPoints) == "function" then
        f.card.whyText:ClearAllPoints()
      end
      f.card.whyText:SetPoint("TOPLEFT", f.card, "TOPLEFT", CARD_TEXT_L, -cardH)
      f.card.whyText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
      cardH = cardH + math.ceil(wrappedTextHeight(f.card.whyText, 13.2)) + 2
    end

    -- Bottom combined progress caption + coordinates + 3px visual progress bar.
    local blockFrac = (totalNeed > 0)
      and math.max(0, math.min(1, totalHave / totalNeed)) or 0
    local blockPct = math.floor(blockFrac * 100 + 0.5)
    local progLabel = string.format("%d/%d · %d%%", totalHave, totalNeed, blockPct)
    cardH = cardH + 5
    if f.card.blockProgText ~= nil then
      f.card.blockProgText:SetText(progLabel)
      local pc = (blockFrac >= 1) and cGreen or cSoft
      f.card.blockProgText:SetTextColor(pc[1], pc[2], pc[3], pc[4] or 1)
      if type(f.card.blockProgText.Show) == "function" then
        f.card.blockProgText:Show()
      end
    end
    local progW = (f.card.blockProgText ~= nil
      and type(f.card.blockProgText.GetStringWidth) == "function"
      and f.card.blockProgText:GetStringWidth()) or (#progLabel * 6)
    local routeHas = hasText(f.card.routeText)
    local routeW = routeHas and ((type(f.card.routeText.GetStringWidth) == "function"
      and f.card.routeText:GetStringWidth()) or (#f.card.routeText:GetText() * 6)) or 0
    if routeHas and (routeW + progW + 12 <= textW) then
      if type(f.card.routeText.ClearAllPoints) == "function" then
        f.card.routeText:ClearAllPoints()
      end
      f.card.routeText:SetPoint("TOPLEFT", f.card, "TOPLEFT", CARD_TEXT_L, -cardH)
      if f.card.blockProgText ~= nil then
        f.card.routeText:SetPoint("RIGHT", f.card.blockProgText, "LEFT", -10, 0)
        if type(f.card.blockProgText.ClearAllPoints) == "function" then
          f.card.blockProgText:ClearAllPoints()
        end
        f.card.blockProgText:SetPoint("TOPRIGHT", f.card, "TOPRIGHT", -CARD_TEXT_R, -cardH)
      else
        f.card.routeText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
      end
      cardH = cardH + 14
    else
      if routeHas then
        if type(f.card.routeText.ClearAllPoints) == "function" then
          f.card.routeText:ClearAllPoints()
        end
        f.card.routeText:SetPoint("TOPLEFT", f.card, "TOPLEFT", CARD_TEXT_L, -cardH)
        f.card.routeText:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
        cardH = cardH + math.ceil(wrappedTextHeight(f.card.routeText, 13.2)) + 4
      end
      if f.card.blockProgText ~= nil then
        if type(f.card.blockProgText.ClearAllPoints) == "function" then
          f.card.blockProgText:ClearAllPoints()
        end
        f.card.blockProgText:SetPoint("TOPRIGHT", f.card, "TOPRIGHT", -CARD_TEXT_R, -cardH)
        cardH = cardH + 14
      end
    end

    if f.card.blockProgBarBg ~= nil and f.card.blockProgBarFill ~= nil then
      cardH = cardH + 4
      if type(f.card.blockProgBarBg.ClearAllPoints) == "function" then
        f.card.blockProgBarBg:ClearAllPoints()
      end
      if type(f.card.blockProgBarBg.SetPoint) == "function" then
        f.card.blockProgBarBg:SetPoint("TOPLEFT", f.card, "TOPLEFT", CARD_TEXT_L, -cardH)
        f.card.blockProgBarBg:SetPoint("RIGHT", f.card, "RIGHT", -CARD_TEXT_R, 0)
      end
      if type(f.card.blockProgBarBg.Show) == "function" then
        f.card.blockProgBarBg:Show()
      end
      if blockFrac > 0 then
        local barW = math.max(80, textW)
        local fillW = math.max(2, math.floor(barW * blockFrac + 0.5))
        if type(f.card.blockProgBarFill.SetWidth) == "function" then
          f.card.blockProgBarFill:SetWidth(fillW)
        end
        if type(f.card.blockProgBarFill.SetColorTexture) == "function" then
          local bc = (blockFrac >= 1) and cGreen or cAccent
          f.card.blockProgBarFill:SetColorTexture(bc[1], bc[2], bc[3], 0.95)
        end
        if type(f.card.blockProgBarFill.Show) == "function" then
          f.card.blockProgBarFill:Show()
        end
      elseif type(f.card.blockProgBarFill.Hide) == "function" then
        f.card.blockProgBarFill:Hide()
      end
      cardH = cardH + 3
    end
  else
    if f.card.blockDivider ~= nil and type(f.card.blockDivider.Hide) == "function" then
      f.card.blockDivider:Hide()
    end
    for _, row in ipairs(f.card.blockRows or {}) do
      if row ~= nil and type(row.Hide) == "function" then row:Hide() end
    end
    if f.card.blockProgText ~= nil then
      f.card.blockProgText:SetText("")
      if type(f.card.blockProgText.Hide) == "function" then
        f.card.blockProgText:Hide()
      end
    end
    if f.card.blockProgBarBg ~= nil and type(f.card.blockProgBarBg.Hide) == "function" then
      f.card.blockProgBarBg:Hide()
    end
    if f.card.blockProgBarFill ~= nil and type(f.card.blockProgBarFill.Hide) == "function" then
      f.card.blockProgBarFill:Hide()
    end

    local prev, gap = f.card.kindText, 8
    if not idle then
      cardH = cardH + 6 + 14
      prev = f.card.kindIcon or f.card.lvlText
      gap = 8
      if progSlot then
        cardH = cardH + 7 + 14
        prev, gap = f.card.progressText, 9
      end
    end
    for _, fs in ipairs({ f.card.routeText, f.card.whyText }) do
      if fs ~= nil then
        anchorUnder(fs, prev, gap)
        if hasText(fs) then
          cardH = cardH + gap + wrappedTextHeight(fs, 13.2)
          prev, gap = fs, 5
        end
      end
    end
  end

  -- Action band: one or two rows of 24px buttons (publishActions
  -- decides), reserved only when an action button is showing.
  local anyAction = isShown(f.targetBtn) or isShown(f.hearthBtn)
    or isShown(f.spellBtn)
    or isShown(f.itemBtn) or isShown(f.skipBtn)
    or isShown(f.unpinBtn) or isShown(f.undoBtn)
  if anyAction then
    local rows = f._fgActionRows or 1
    cardH = cardH + 8 + rows * L.BTN_H + (rows - 1) * 6 + 10
  else
    cardH = cardH + 10
  end
  if cardH < L.CARD_MIN_H then cardH = L.CARD_MIN_H end
  cardH = math.ceil(cardH)
  f.card:SetHeight(cardH)

  -- The proposal sits under the card, the upcoming rows under both.
  local rowsTop = stackY + cardH + 6
  if noticeH > 0 then
    f.notice:ClearAllPoints()
    f.notice:SetPoint("TOPLEFT", f, "TOPLEFT", L.PAD, -rowsTop)
    f.notice:SetPoint("TOPRIGHT", f, "TOPRIGHT", -L.PAD, -rowsTop)
    rowsTop = rowsTop + noticeH + 6
  end
  local nextSteps = (not f.compact and horizon and horizon.nextSteps) or {}
  local shownCount = math.min(#nextSteps, upcomingCap())
  local rowW = frameW - 2 * L.PAD
  for i = 1, MAX_NEXT_POOL do
    local r = f.nextRows[i]
    local s = nextSteps[i]
    if s ~= nil and not f.compact and i <= shownCount then
      local rowY = rowsTop + (i - 1) * L.ROW_H
      r:ClearAllPoints()
      r:SetPoint("TOPLEFT", f, "TOPLEFT", L.PAD, -rowY)
      r:SetPoint("TOPRIGHT", f, "TOPRIGHT", -L.PAD, -rowY)
      local q = quests[s.questId]
      local qLvl = q and (q.quest_level or q.level) or nil
      local qName = (q and q.name) or s.targetName or ""
      local owner = ownerName(s, snapshot)

      local rowIconPath = nil
      if FG.Theme and FG.Theme.StepStyle then
        local _
        _, rowIconPath = FG.Theme.StepStyle(
          s.stepKind, s.stepKind == "Travel", s.travelMethod)
      end
      if r.icon ~= nil and rowIconPath ~= nil and type(r.icon.SetTexture) == "function" then
        r.icon:SetTexture(rowIconPath)
      end

      if r.lvlText ~= nil then
        if type(qLvl) == "number" then
          r.lvlText:SetText(string.format("[%d]", qLvl))
          local dc = FG.Theme.DifficultyColor
            and FG.Theme.DifficultyColor(qLvl, playerLevel)
            or FG.Theme.Colors.TextMuted
          r.lvlText:SetTextColor(dc[1], dc[2], dc[3], dc[4] or 1)
        else
          r.lvlText:SetText("")
        end
      end

      local progress = progressTextFor(snapshot, s)
      local progressSuffix = ""
      local progFrac = nil
      local metaLabel = ""
      if progress ~= nil then
        local obj = stepObjective(snapshot, s)
        local have = obj and obj.have or 0
        local need = obj and obj.need or 0
        progressSuffix = string.format(" (%d/%d)", have, need)
        if need > 0 and have > 0 then
          progFrac = math.max(0, math.min(1, have / need))
        end
      end
      if type(s.estimatedSeconds) == "number" and s.estimatedSeconds > 0 then
        local em = math.max(1, math.floor(
          (s.estimatedSeconds - (s.penaltySeconds or 0)) / 60 + 0.5))
        metaLabel = string.format("~%dm", em)
      end
      if r.metaText ~= nil then
        r.metaText:SetText(metaLabel)
      end
      local isPinned = false
      if snapshot and snapshot.pinnedStops then
        for _, pq in ipairs(snapshot.pinnedStops) do
          if pq == s.questId then isPinned = true break end
        end
      end
      if r.ownerText ~= nil then
        local tags = {}
        if owner ~= nil then tags[#tags + 1] = owner end
        -- Pin tag (fix pass 62 pin origin): this client's own pin
        -- reads "Pinned"; a partner's pin names the pinner. The row
        -- button still acts on this client's pins only.
        local myName = snapshot and snapshot.player and snapshot.player.name
        local pinTag = nil
        if isPinned then
          pinTag = "Pinned"
        elseif s.pinOwner ~= nil and myName ~= nil and s.pinOwner ~= myName then
          pinTag = "Pinned by " .. s.pinOwner
        end
        if pinTag ~= nil then
          local pc = FG.Theme.Colors.PinLabel or FG.Theme.Colors.PinOrange
          tags[#tags + 1] = string.format("|cff%02x%02x%02x%s|r",
            math.floor(pc[1] * 255 + 0.5), math.floor(pc[2] * 255 + 0.5),
            math.floor(pc[3] * 255 + 0.5), pinTag)
        end
        r.ownerText:SetText(table.concat(tags, " · "))
      end
      if r.progTint ~= nil then
        if progFrac ~= nil and progFrac > 0 then
          local fillW = math.max(4, math.floor((rowW - 2) * progFrac + 0.5))
          if type(r.progTint.SetWidth) == "function" then r.progTint:SetWidth(fillW) end
          if type(r.progTint.Show) == "function" then r.progTint:Show() end
        elseif type(r.progTint.Hide) == "function" then
          r.progTint:Hide()
        end
      end
      if r.divider ~= nil then
        if i < shownCount and type(r.divider.Show) == "function" then
          r.divider:Show()
        elseif type(r.divider.Hide) == "function" then
          r.divider:Hide()
        end
      end

      -- The step icon leads the row, so the row text is the quest
      -- name and its live count. Whose step it is, and a Pinned
      -- tag, sit in their own right-aligned label that is never
      -- cut (design pass 2). The name's band is sized for the
      -- hovered layout, where the 40px Pin and 22px Skip buttons
      -- replace the ETA, so hovering never makes the tags overlap.
      r.text:SetText(string.format("%d. %s%s", i + 1, qName, progressSuffix))
      local ownerW = 0
      if r.ownerText ~= nil and r.ownerText:GetText() ~= ""
          and type(r.ownerText.GetStringWidth) == "function" then
        ownerW = (r.ownerText:GetStringWidth() or 0) + 6
      end
      local bandW = (rowW - 141) - ownerW
      if bandW < 40 then bandW = 40 end
      ellipsizeFs(r.text, bandW)

      local setPinActive = FG.Theme.SetPinActive
        or FG.Theme.SetButtonActive
      setPinActive(r.pinBtn, isPinned)
      if r.pinBtn.label ~= nil then
        r.pinBtn.label:SetText(isPinned and "Unpin" or "Pin")
      end
      if FG.Theme.AttachTooltip then
        if isPinned then
          FG.Theme.AttachTooltip(r.pinBtn, "Unpin",
            "Release this pin and return the step to automatic route order.")
        else
          FG.Theme.AttachTooltip(r.pinBtn, "Pin",
            "Keep this step in your route even if the planner would drop it. Pinned steps survive replans.")
        end
      end
      r._isPinned = isPinned
      r._baseBg = (i % 2 == 0)
        and (FG.Theme.Colors.BgRowAlt or FG.Theme.Colors.BgCard)
        or FG.Theme.Colors.BgDark
      r._baseBd = FG.Theme.Colors.BorderNone or FG.Theme.Colors.BorderSubtle
      r.questId = s.questId
      r.pinBtn.questId = s.questId
      r.skipBtn.questId = s.questId
      if type(r._setHovered) == "function" then
        r._setHovered(r, r._fgHovered == true)
      else
        FG.Theme.ApplyBackdrop(r, r._baseBg, r._baseBd, false, true)
      end

      if FG.Theme.AttachTooltip then
        local tipTitle = (type(qLvl) == "number" and string.format("[Lv %d] %s", qLvl, qName)) or qName
        local zName = s.zoneId and zoneLabel(s.zoneId) or nil
        local tipBody = (owner and (owner .. "'s step · ") or "")
          .. (zName and (zName .. " · ") or "")
          .. (metaLabel ~= "" and (metaLabel .. " · ") or "")
          .. (isPinned and "Pinned · Left-click to unpin" or "Left-click to pin this step")
          .. " · Right-click to skip."
        FG.Theme.AttachTooltip(r, tipTitle, tipBody)
      end

      r:Show()
    else
      r.questId = nil
      r._fgHovered = false
      r:Hide()
    end
  end

  -- Partner footer: shown only when paired in duo.
  local session = FG.Init.partySession
  local partnerShown = false
  if f.partnerLine ~= nil and session ~= nil
      and session.status ~= nil and session.status ~= "solo"
      and session.partnerState ~= nil
      and session.partnerState.name ~= nil then
    partnerShown = true
    local ps = session.partnerState
    local left = tostring(ps.name)
    if ps.level ~= nil then
      left = left .. " · Lv " .. tostring(ps.level)
    end
    if ps.class ~= nil then
      left = left .. " " .. tostring(ps.class)
    end
    f.partnerLeft:SetText(left)
    local segs = {}
    -- Fix pass 48 (Opus intake V2): hearthAvailable is bag
    -- presence (ApiCompat.GetPlayerState), not readiness, so
    -- the old first branch claimed "Hearthstone ready" for a
    -- partner whose stone was deep into its cooldown, and the
    -- minutes form below it was unreachable (its guard needed
    -- hearthAvailable == false). The states are: on cooldown
    -- (minutes), ready (a known 0), unknown (presence only,
    -- no claim), and no stone (down, or its own minutes if a
    -- cooldown somehow reads against no stone).
    if ps.hearthAvailable == true then
      if type(ps.hearthCooldownSeconds) == "number"
          and ps.hearthCooldownSeconds > 0 then
        segs[#segs + 1] = string.format("Hearthstone %dm",
          math.ceil(ps.hearthCooldownSeconds / 60))
      elseif ps.hearthCooldownSeconds == 0 then
        segs[#segs + 1] = "Hearthstone ready"
      else
        segs[#segs + 1] = "Hearthstone"
      end
    elseif ps.hearthAvailable == false then
      if type(ps.hearthCooldownSeconds) == "number"
          and ps.hearthCooldownSeconds > 0 then
        segs[#segs + 1] = string.format("Hearthstone %dm",
          math.ceil(ps.hearthCooldownSeconds / 60))
      else
        segs[#segs + 1] = "Hearthstone down"
      end
    end
    -- No distance segment while stale (fix pass 42, lens B7):
    -- Init strips the stale position for the planner, so the UI
    -- must not present that same position as a live distance.
    if snapshot ~= nil and snapshot.player ~= nil
        and session.status ~= "stale"
        and ps.zoneId ~= nil and ps.x ~= nil and ps.y ~= nil
        and FG.ApiCompat ~= nil
        and FG.ApiCompat.GetWorldDistanceAndVector ~= nil then
      local yards = FG.ApiCompat.GetWorldDistanceAndVector(
        snapshot.player.zoneId, snapshot.player.x, snapshot.player.y,
        ps.zoneId, ps.x, ps.y)
      if type(yards) == "number" then
        segs[#segs + 1] = string.format("%d yd",
          math.floor(yards + 0.5))
      end
    end
    f.partnerRight:SetText(table.concat(segs, " · "))
    f.partnerLine:Show()
  elseif f.partnerLine ~= nil then
    f.partnerLine:Hide()
  end

  -- Cold-start flight hint: single line, never wraps.
  local hintShown = false
  if f.coldHint ~= nil and snapshot ~= nil
      and snapshot.player ~= nil
      and (snapshot.player.level or 0) >= 10
      and not (type(ForeverGuideCharDB) == "table"
        and ForeverGuideCharDB.flightHintDismissed == true) then
    local knownPaths = 0
    for _ in pairs(snapshot.flightPaths or {}) do
      knownPaths = knownPaths + 1
      break
    end
    hintShown = knownPaths == 0
  end
  if f.coldHint ~= nil then
    if hintShown then
      f.coldHint:ClearAllPoints()
      local hintY = partnerShown and 28 or 6
      f.coldHint:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 6, hintY)
      f.coldHint:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -6, hintY)
      f.coldHint.label:SetText("Tip: Open any flight master map to learn flight paths.")
      ellipsizeFs(f.coldHint.label, 304)
      f.coldHint:Show()
    else
      f.coldHint:Hide()
    end
  end

  -- Pet suggestion stack (up to 3 rows for Hunters).
  local petCount = 0
  if f.petRows ~= nil then
    local suggestions = FG.Init.petSuggestions or {}
    local petBaseY = 6 + (partnerShown and 22 or 0)
      + (hintShown and 24 or 0)
    for i = 1, 3 do
      local row = f.petRows[i]
      local s = suggestions[i]
      if s ~= nil then
        petCount = petCount + 1
        row.title:SetText(s.title or "")
        row.basis:SetText(s.basis or "")
        ellipsizeFs(row.title, 308)
        ellipsizeFs(row.basis, 308)
        row.dismissBtn.suggestionKey = s.key
        if FG.Theme.AttachTooltip and row._petTipKey ~= s.key then
          row._petTipKey = s.key
          FG.Theme.AttachTooltip(row, s.title or "", s.basis or "")
        end
        row:ClearAllPoints()
        local rowY = petBaseY + (i - 1) * 34
        row:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 6, rowY)
        row:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -6, rowY)
        row:Show()
      else
        row:Hide()
      end
    end
  end

  local bottomExtraH = (partnerShown and 22 or 0)
    + (hintShown and 24 or 0)
    + petCount * 34
  if f.footer ~= nil then
    f.footer:ClearAllPoints()
    local footerY = (bottomExtraH > 0) and (6 + bottomExtraH) or 1
    f.footer:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 1, footerY)
    f.footer:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, footerY)
  end

  f.minBtn.label:SetText(f.compact and "+" or "_")
  f.verText:SetText((FG.Data and FG.Data.manifest and FG.Data.manifest.band) or "1-60")

  -- Footer left pace/XP readout + razor-thin 2px level XP progress bar.
  local xpFrac = nil
  local rested = false
  if snapshot ~= nil and snapshot.player ~= nil then
    local p = snapshot.player
    if type(p.xpPercent) == "number" then
      xpFrac = math.max(0, math.min(1, p.xpPercent / 100))
    elseif type(p.xp) == "number" and type(p.xpMax) == "number" and p.xpMax > 0 then
      xpFrac = math.max(0, math.min(1, p.xp / p.xpMax))
    end
    rested = type(p.restedXp) == "number" and p.restedXp > 0
  end
  if f.paceText ~= nil then
    local paceOut = ""
    if xpLine ~= nil then
      paceOut = xpLine:gsub(" %(session pace%)", "")
    elseif xpFrac ~= nil and type(playerLevel) == "number" then
      local pct = math.floor(xpFrac * 100 + 0.5)
      paceOut = rested
        and string.format("%d%% to Lv %d · Rested", pct, playerLevel + 1)
        or string.format("%d%% to Lv %d", pct, playerLevel + 1)
    end
    f.paceText:SetText(paceOut)
    ellipsizeFs(f.paceText, 276)
  end
  if f.xpBarFill ~= nil then
    if xpFrac ~= nil and xpFrac > 0 then
      local footW = ((f.footer and f.footer.GetWidth and f.footer:GetWidth()) or 354)
      if footW < 80 then footW = 80 end
      local fillW = math.max(2, math.floor(footW * xpFrac + 0.5))
      if type(f.xpBarFill.SetWidth) == "function" then f.xpBarFill:SetWidth(fillW) end
      if type(f.xpBarFill.SetColorTexture) == "function" then
        local xc = rested
          and (FG.Theme.Colors.XpBarRested or FG.Theme.Colors.Blue)
          or (FG.Theme.Colors.XpBarGold or FG.Theme.Colors.Gold)
        f.xpBarFill:SetColorTexture(xc[1], xc[2], xc[3], xc[4] or 0.90)
      end
      if type(f.xpBarFill.Show) == "function" then f.xpBarFill:Show() end
    elseif type(f.xpBarFill.Hide) == "function" then
      f.xpBarFill:Hide()
    end
  end

  -- Panel height: the stacked content, a gap, the footer band,
  -- and whatever sits under the footer (partner line, hint, pets).
  local contentBottom = rowsTop - 6
  if shownCount > 0 then
    contentBottom = rowsTop + shownCount * L.ROW_H
  end
  local footerY = (bottomExtraH > 0) and (L.PAD + bottomExtraH) or 1
  f:SetHeight(math.ceil(contentBottom + L.PAD + L.FOOTER_H + footerY))
end

if type(FG) == "table" then
  FG.Viewer = Viewer
end

return Viewer
