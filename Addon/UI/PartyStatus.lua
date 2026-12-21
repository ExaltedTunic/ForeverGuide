-- PartyStatus: renders Duo Sync progress strip, version mismatch banner,
-- and scoped 25-yard missing-pickup warning inside the Viewer.

local _, FG = ...
local PartyStatus = {}

PartyStatus.HEIGHT = 52
PartyStatus.HEIGHT_RECON = 68

-- True when the player behind a record (a snapshot or a partner
-- record, both carry completedQuests and questLog) has completed
-- the quest: in their completed set, ready to turn in, or with
-- every objective in their log entry complete. Objective
-- completeness uses the planner's rule exactly (fix pass 39,
-- R07): an objective is complete iff its finished flag is true
-- OR it has a positive need and have >= need. An objective with
-- need 0 or nil and no finished flag (an unfinished exploration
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

-- The contracted duo counts (plan 1.7 party display): total is the
-- number of horizon steps assigned to this player (assignee is the
-- player or Both); completed is how many of those steps' quests
-- this player has completed by their own record.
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
    if s.assignee == name or s.assignee == "Both" then
      total = total + 1
      if playerQuestDone(record, s.questId) then
        done = done + 1
      end
    end
  end
  return done, total
end

-- The sync status word (plan 1.7): Synced, Partner not answering,
-- Partner timed out, Version mismatch, or Solo.
local function statusWord(session)
  if session == nil then return "Solo" end
  local st = session.status
  if st == "synced" then return "Synced" end
  if st == "connecting" then return "Connecting" end
  if st == "stale" then return "Partner not answering" end
  if st == "stale_fallback" then return "Partner timed out" end
  if st == "version_mismatch" then return "Version mismatch" end
  -- The protocol warning IS the status line (fix pass 16): it
  -- names who is outdated and that sync is paused, unlike the
  -- data mismatch whose detail stays in the session record.
  if st == "protocol_mismatch" then return session.statusMessage or "Version mismatch" end
  if st == "solo" then return "Solo" end
  return session.statusMessage or "Solo"
end

-- Theme colour by name with a plain fallback, so a stub theme in
-- the test harness (which carries only a few colours) cannot break
-- the status line. The fallbacks equal the Theme token values
-- (fix pass 18, ui F-13: TextMuted is {0.72, 0.68, 0.60} in Theme,
-- not the slate grey this file used to fall back to).
local function themeColor(name, r, g, b, a)
  local c = FG.Theme and FG.Theme.Colors and FG.Theme.Colors[name]
  if c ~= nil then return c[1], c[2], c[3], c[4] or 1 end
  return r, g, b, a
end

-- The status line colour is driven by the status WORD in both
-- branches (fix pass 8, design review H2): stale and Version
-- mismatch are red and Synced is the single Theme green, whether
-- or not partner data is present. The old partner branch painted
-- every word green, so a duo with a sync problem looked healthy.
local function statusColor(session)
  local word = statusWord(session)
  -- Fix pass 32: the red branch keys on the session status, not
  -- the word, since the stale words no longer read "Stale".
  local st = session ~= nil and session.status or nil
  if st == "stale" or st == "stale_fallback"
      or st == "version_mismatch" or st == "protocol_mismatch" then
    return themeColor("Red", 1.0, 0.35, 0.37, 1)
  elseif word == "Synced" then
    return themeColor("Green", 0.30, 0.85, 0.39, 1)
  elseif word == "Connecting" then
    return themeColor("Blue", 0.38, 0.72, 1.00, 1)
  end
  return themeColor("TextMuted", 0.72, 0.68, 0.60, 1)
end

-- No-wrap discipline (fix pass 18, ui F-08): the strip's bands are
-- fixed-height single lines, so every FontString refuses to wrap;
-- the full text of a long line stays available through its
-- tooltip (attachFullTextTooltip below) instead of spilling past
-- the band.
local function noWrap(fs)
  if fs ~= nil and type(fs.SetWordWrap) == "function" then
    fs:SetWordWrap(false)
  end
end

-- Attach the full text of a long line as its tooltip, once per
-- distinct text, so a line clipped by its fixed band can still be
-- read in full. Never attach to the FontString itself (fix pass
-- 19, item 8): FontStrings are Regions with no SetScript in the
-- real client, so Theme.AttachTooltip's guard made the fp18
-- tooltips a silent no-op in game. The tooltip lives on a
-- mouse-enabled overlay frame created lazily once per
-- FontString, parented to the FontString's parent and covering
-- it exactly; repeat calls with new text reuse the overlay and
-- update its stored tooltip fields (AttachTooltip item 9
-- semantics). The strip's texts sit over no clickable control
-- (the Sync button is beside the status band, and the warn and
-- recon bands carry no controls), so the overlays swallow no
-- clicks meant for anything else.
local function attachFullTextTooltip(fs, title, text)
  if fs == nil then return end
  if text == nil or #text < 40 then
    fs._fgFullTextTooltip = nil
    if fs._fgFullTextOverlay ~= nil
        and type(fs._fgFullTextOverlay.Hide) == "function" then
      fs._fgFullTextOverlay:Hide()
    end
    return
  end
  if FG.Theme == nil or FG.Theme.AttachTooltip == nil then return end
  if fs._fgFullTextTooltip == text then
    if fs._fgFullTextOverlay ~= nil
        and type(fs._fgFullTextOverlay.Show) == "function" then
      fs._fgFullTextOverlay:Show()
    end
    return
  end
  fs._fgFullTextTooltip = text
  local overlay = fs._fgFullTextOverlay
  if overlay == nil then
    if type(CreateFrame) ~= "function" then return end
    local parent = nil
    if type(fs.GetParent) == "function" then
      parent = fs:GetParent()
    end
    if parent == nil then parent = PartyStatus.frame end
    overlay = CreateFrame("Frame", nil, parent)
    if overlay == nil then return end
    if type(overlay.SetAllPoints) == "function" then
      overlay:SetAllPoints(fs)
    end
    if type(overlay.EnableMouse) == "function" then
      overlay:EnableMouse(true)
    end
    fs._fgFullTextOverlay = overlay
  elseif type(overlay.Show) == "function" then
    overlay:Show()
  end
  FG.Theme.AttachTooltip(overlay, title, text)
end

function PartyStatus.Create(parent)
  local Theme = FG.Theme
  local strip = CreateFrame("Frame", nil, parent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  -- Design pass 2: 52px (68 with the reconciliation line) so the
  -- Sync and Share buttons are 24px targets beside their lines.
  -- The Viewer stacks the sections under the strip from
  -- strip._fgHeight.
  strip:SetHeight(PartyStatus.HEIGHT)
  strip._fgHeight = PartyStatus.HEIGHT
  Theme.ApplyBackdrop(strip, Theme.Colors.BgCard, Theme.Colors.BorderSubtle)

  strip.statusText = Theme.CreateLabel(strip, 12, Theme.Colors.Blue, "LEFT")
  noWrap(strip.statusText)
  strip.statusText:SetPoint("TOPLEFT", strip, "TOPLEFT", 10, -8)
  -- The RIGHT anchor is set after the sync button exists, below.

  -- Type floor (fix pass 32, lens 7): 11pt here reads as
  -- 11 x 0.80 = 8.8pt at the 0.80 scale floor, up from
  -- 10 x 0.80 = 8.0pt.
  strip.warnText = Theme.CreateLabel(strip, 11, Theme.Colors.Red, "LEFT")
  noWrap(strip.warnText)
  strip.warnText:SetPoint("BOTTOMLEFT", strip, "BOTTOMLEFT", 10, 8)
  strip.warnText:SetPoint("RIGHT", strip, "RIGHT", -10, 0)

  -- A6 reconciliation line (fix pass 8): the differing completed
  -- quest ids/names recorded on regroup, shown only when the
  -- record exists. The strip grows by one line while it is shown;
  -- Viewer.Refresh reads strip._reconShown to size itself.
  -- Separate bands (fix pass 10): warn keeps the bottom band and
  -- recon gets its own band directly above it, anchored to
  -- warn's TOP, so the two lines can never share a pixel row.
  -- The old anchor put recon's block at the strip's bottom too,
  -- overlapping warn's band by about 10px. Strip height already
  -- accounts for both lines at once: the 36px base carries the
  -- status and warn bands, and showing recon grows it to 52.
  strip.reconText = Theme.CreateLabel(strip, 11, Theme.Colors.TextMuted, "LEFT")
  noWrap(strip.reconText)
  strip.reconText:SetPoint("BOTTOMLEFT", strip.warnText, "TOPLEFT", 0, 2)
  strip.reconText:SetPoint("RIGHT", strip, "RIGHT", -10, 0)
  strip.reconText:Hide()
  strip._reconShown = false

  strip.syncBtn = Theme.CreateButton(strip, 50, 24, "Sync")
  strip.syncBtn:SetPoint("TOPRIGHT", strip, "TOPRIGHT", -4, -2)
  -- Status text ends at the sync button's left edge (fix pass
  -- 10): the old RIGHT -60 anchor let the status region run 74px
  -- under the button while it was widened to 128px for a
  -- pairing offer. Anchored to the button, the regions can
  -- never overlap in any state.
  strip.statusText:SetPoint("RIGHT", strip.syncBtn, "LEFT", -6, 0)
  strip.syncBtn:SetScript("OnClick", function()
    if FG.Init and FG.Init.ManualSync then
      FG.Init.ManualSync()
    end
  end)
  if Theme.AttachTooltip then
    Theme.AttachTooltip(strip.syncBtn, "Sync",
      "Send your progress to your partner again and ask for theirs.")
  end

  -- Share button (fix pass 20, item 3): one click shares the
  -- local player's quest named by the missing-pickup warning
  -- with the partner. It lives in the warn band at the bottom
  -- right, starts hidden, and Update decides per warning
  -- whether it shows, and whether it is enabled. Its tooltip
  -- text is set in Update; the creation attach installs the
  -- handler and the default body.
  strip.shareBtn = Theme.CreateButton(strip, 54, 24, "Share")
  strip.shareBtn:SetPoint("BOTTOMRIGHT", strip, "BOTTOMRIGHT", -4, 2)
  strip.shareBtn:SetScript("OnClick", function()
    if strip._shareQuestId ~= nil
        and FG.ApiCompat ~= nil
        and type(FG.ApiCompat.PushQuest) == "function" then
      FG.ApiCompat.PushQuest(strip._shareQuestId)
    end
  end)
  if Theme.AttachTooltip then
    Theme.AttachTooltip(strip.shareBtn, "Share",
      "Share this quest with your partner.")
  end
  strip.shareBtn:Hide()
  strip._shareQuestId = nil

  strip:Hide()
  PartyStatus.frame = strip
  return strip
end

-- Set a Theme button's text: real Theme buttons carry their text
-- in a label fontstring, while simpler button shapes take SetText
-- directly. Either shape may be absent in a test harness, so both
-- writes are guarded.
local function setButtonText(btn, text)
  if btn == nil then return end
  if btn.label ~= nil and type(btn.label.SetText) == "function" then
    btn.label:SetText(text)
  elseif type(btn.SetText) == "function" then
    btn:SetText(text)
  end
end

-- Share button state for one Update (fix pass 20, item 3).
-- The button is considered only when the warning names a
-- quest and the shareability reader exists: with no reader
-- the button stays hidden, an honest absence rather than a
-- dead control. A false read shows the button disabled, so
-- the player can see sharing was considered and refused by
-- the game; true or unknown (nil) shows it enabled. While
-- the button is shown the warn band ends at its left edge;
-- while hidden the band reclaims the full strip width.
local function refreshShareButton(strip, warning)
  local btn = strip.shareBtn
  if btn == nil then return end
  local Theme = FG.Theme
  local canShare = nil
  local usable = warning ~= nil and warning.questId ~= nil
    and FG.ApiCompat ~= nil
    and type(FG.ApiCompat.CanShareQuest) == "function"
  if usable then
    local ok, result = pcall(FG.ApiCompat.CanShareQuest,
      warning.questId)
    if ok then canShare = result end
  end
  if not usable then
    strip._shareQuestId = nil
    if type(btn.Hide) == "function" then btn:Hide() end
    strip.warnText:SetPoint("RIGHT", strip, "RIGHT", -10, 0)
    return
  end
  strip._shareQuestId = warning.questId
  if canShare == false then
    if type(btn.Disable) == "function" then btn:Disable() end
    if Theme ~= nil and type(Theme.SetButtonActive) == "function" then
      Theme.SetButtonActive(btn, false)
    end
    if Theme ~= nil and type(Theme.AttachTooltip) == "function" then
      Theme.AttachTooltip(btn, "Share", "This quest can't be shared.")
    end
  else
    if type(btn.Enable) == "function" then btn:Enable() end
    if Theme ~= nil and type(Theme.SetButtonActive) == "function" then
      Theme.SetButtonActive(btn, true)
    end
    if Theme ~= nil and type(Theme.AttachTooltip) == "function" then
      Theme.AttachTooltip(btn, "Share",
        "Share this quest with your partner.")
    end
  end
  if type(btn.Show) == "function" then btn:Show() end
  strip.warnText:SetPoint("RIGHT", btn, "LEFT", -6, 0)
end

-- Geometry hold (design pass 2): the Viewer stacks its sections
-- from the strip's height, and Viewer.Refresh defers itself in
-- combat, so showing, hiding, or growing the strip mid-combat would
-- overlap the step card until combat ends. In combat those changes
-- wait: the latest Update replays out of combat and refreshes the
-- Viewer. Text inside the current geometry keeps updating live.
local function inCombat()
  local api = FG and FG.ApiCompat
  return api ~= nil and type(api.IsInCombatLockdown) == "function"
    and api.IsInCombatLockdown() == true
end

local function deferGeometry(...)
  local api = FG and FG.ApiCompat
  if api == nil or type(api.RunOutOfCombat) ~= "function" then return end
  local args = { ... }
  api.RunOutOfCombat("party_strip_geometry", function()
    PartyStatus.Update(args[1], args[2], args[3], args[4])
    if FG.Viewer and FG.Viewer.Refresh then FG.Viewer.Refresh() end
  end)
end

function PartyStatus.Update(partySession, snapshot, horizon, warning)
  local strip = PartyStatus.frame
  if strip == nil then return end
  local hold = inCombat()
  -- In combat the latest Update always replays after combat, so a
  -- held show, hide, or grow is replaced by whatever came later
  -- (a reconnect after a queued hide must not hide the live strip).
  if hold then deferGeometry(partySession, snapshot, horizon, warning) end
  -- Pairing offer (fix pass 9 Wave C, F08): in Solo with no
  -- configured partner, a group of exactly two is offered the
  -- pairing. The strip shows in Solo for the offer, with the Sync
  -- control naming the offered player; clicking it calls
  -- Init.ManualSync, which pairs AND persists. Plain Solo (no
  -- group, or a partner already configured) keeps the strip
  -- hidden, as before.
  local offerName = nil
  if partySession ~= nil and partySession.status == "solo" then
    local o = partySession.offerPartnerName
    if o ~= nil and o ~= "" then offerName = o end
  end
  if partySession == nil
      or (partySession.status == "solo" and warning == nil
        and offerName == nil) then
    if hold and strip:IsShown() then return end
    strip:Hide()
    return
  end
  if hold and not strip:IsShown() then return end
  strip:Show()

  if offerName ~= nil then
    setButtonText(strip.syncBtn, "Sync with " .. offerName)
    if type(strip.syncBtn.SetWidth) == "function" then
      strip.syncBtn:SetWidth(128)
    end
  else
    setButtonText(strip.syncBtn, "Sync")
    if type(strip.syncBtn.SetWidth) == "function" then
      strip.syncBtn:SetWidth(50)
    end
  end

  -- The local player's name comes from the snapshot's player
  -- record, the way the Viewer derives it, then the session
  -- record (fix pass 8, design review M8). The old fallback was a
  -- fixed name that could invert the two players' labels.
  local myName = (snapshot and snapshot.player and snapshot.player.name)
    or partySession.myName or "You"
  local partnerState = partySession.partnerState
  if partnerState ~= nil then
    -- One compact duo line (plan 1.7): local counts, a separator,
    -- partner counts, and the sync status word, visible whenever
    -- grouped (party-sync F11: the old line showed per-step
    -- objective progress instead and no status word at all).
    local pName = partnerState.name or "Partner"
    local myDone, myTotal = horizonCounts(horizon, snapshot, myName)
    local pDone, pTotal = horizonCounts(horizon, partnerState, pName)
    strip.statusText:SetText(string.format("%s %d/%d | %s %d/%d - %s",
      myName, myDone, myTotal, pName, pDone, pTotal,
      statusWord(partySession)))
  elseif offerName ~= nil then
    strip.statusText:SetText("Solo - not synced with " .. offerName)
  else
    strip.statusText:SetText(statusWord(partySession))
  end
  strip.statusText:SetTextColor(statusColor(partySession))
  local statusLineText = nil
  if type(strip.statusText.GetText) == "function" then
    statusLineText = strip.statusText:GetText()
  end
  attachFullTextTooltip(strip.statusText, "Sync status",
    statusLineText)

  -- A6 reconciliation display: when PartySync recorded differing
  -- completed quests on regroup, name them (quest names where the
  -- shipped data has them, ids otherwise), never counts only.
  local recon = partySession.lastReconciliation
  local reconIds = recon and recon.differingQuestIds
  if reconIds ~= nil and #reconIds > 0 then
    local quests = (FG.Data and FG.Data.quests) or {}
    local parts = {}
    for i = 1, math.min(#reconIds, 4) do
      local q = quests[reconIds[i]]
      parts[#parts + 1] = (q and q.name) or ("Quest " .. tostring(reconIds[i]))
    end
    local text = "Completed quests differ: " .. table.concat(parts, ", ")
    if #reconIds > #parts then
      text = text .. string.format(" (+%d more)", #reconIds - #parts)
    end
    strip.reconText:SetText(text)
    attachFullTextTooltip(strip.reconText, "Reconciliation", text)
    if hold and not strip._reconShown then
      strip.reconText:Hide()
    else
      strip.reconText:Show()
      strip._reconShown = true
      strip:SetHeight(PartyStatus.HEIGHT_RECON)
      strip._fgHeight = PartyStatus.HEIGHT_RECON
    end
  else
    strip.reconText:SetText("")
    strip.reconText:Hide()
    if not (hold and strip._reconShown) then
      strip._reconShown = false
      strip:SetHeight(PartyStatus.HEIGHT)
      strip._fgHeight = PartyStatus.HEIGHT
    end
  end

  if warning ~= nil and warning.message ~= nil then
    -- The A11 warning is one quiet line naming the quest and giver,
    -- in the normal text colour: no ALERT prefix, no red.
    strip.warnText:SetText(warning.message)
    attachFullTextTooltip(strip.warnText, "Warning", warning.message)
    -- Fallback equals the Theme TextMain token {0.96, 0.94, 0.90}
    -- (fix pass 18, ui F-13).
    local main = FG.Theme and FG.Theme.Colors
      and FG.Theme.Colors.TextMain or { 0.96, 0.94, 0.90, 1 }
    strip.warnText:SetTextColor(main[1], main[2], main[3], main[4] or 1)
    strip.warnText:Show()
    refreshShareButton(strip, warning)
  else
    strip.warnText:SetText("")
    strip.warnText:Hide()
    refreshShareButton(strip, nil)
  end
end

if type(FG) == "table" then
  FG.PartyStatus = PartyStatus
end

return PartyStatus
