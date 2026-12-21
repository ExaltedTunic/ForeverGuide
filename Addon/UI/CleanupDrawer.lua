-- CleanupDrawer: collapsible drawer showing low-XP quests in the log
-- that unlock nothing further. Every entry shows the planner's cleanup
-- reason (plan 1.5: cleanup entries carry reasons, not bare quest IDs).
-- Player must click Abandon explicitly; the addon NEVER auto-abandons
-- quests. Since fix pass 59 the Abandon button is arm/confirm: the
-- first click arms it and names the quest in the reason line, and
-- only a second click inside 5 seconds abandons. The list is
-- paginated: PAGE_SIZE entries per page with an
-- honest "X-Y of N" label and Prev/Next buttons, so no candidate is
-- ever silently truncated away (fix pass 7 Wave E).
--
-- The same list also carries the player's skipped quests, each with
-- an individual Restore button wired to Init.ToggleSkip (fix pass 9,
-- design judgment D3): a skipped quest never renders as a plan step,
-- so its toggle was unreachable, and the only recovery was Clear
-- Pins+Skips, which erases every pin and skip at once. Restoring one
-- skip here touches nothing else; the bulk clear stays in the Viewer
-- footer.
--
-- Since fix pass 62 the list also carries pins that are not placed
-- in the committed plan, each with an Unpin button wired to
-- Init.TogglePin: a pin on a quest outside the plan window had no
-- surface anywhere, so it could neither be seen nor removed short
-- of the same bulk clear.

local _, FG = ...
local CleanupDrawer = {}

local PAGE_SIZE = 6

-- Pagination disabled state (design review L6): a disabled page
-- button is flagged so its OnClick is a no-op, and its label is
-- dimmed to the muted text colour.
local function setPageButtonState(btn, enabled)
  if btn == nil then return end
  btn._disabled = not enabled
  if btn.label ~= nil and FG.Theme ~= nil and FG.Theme.Colors ~= nil then
    local c = enabled and FG.Theme.Colors.TextMain
      or FG.Theme.Colors.TextMuted
    if c ~= nil then btn.label:SetTextColor(c[1], c[2], c[3], c[4] or 1) end
  end
end

-- Disarm one row's Abandon button (fix pass 59): restores the
-- button's resting label through the Theme arm/confirm helper
-- and the reason line to the text it carried before arming.
local function disarmRow(row)
  if row == nil then return end
  if FG.Theme and FG.Theme.DisarmConfirm then
    FG.Theme.DisarmConfirm(row.abandonBtn)
  end
  if row._fgArmSavedReason ~= nil and row.reason ~= nil then
    row.reason:SetText(row._fgArmSavedReason)
  end
  row._fgArmSavedReason = nil
end

local function disarmAllRows(f, exceptRow)
  if f == nil or f.rows == nil then return end
  for i = 1, #f.rows do
    if f.rows[i] ~= exceptRow then disarmRow(f.rows[i]) end
  end
end

-- Measured height of a wrapping label, with a single-line
-- fallback when it reports none (fix pass 18, F-12).
local function textHeight(fs, fallback)
  if fs ~= nil and type(fs.GetHeight) == "function" then
    local h = fs:GetHeight()
    if type(h) == "number" and h > 0 then return h end
  end
  return fallback
end

function CleanupDrawer.Create()
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideCleanupDrawer", UIParent,
    BackdropTemplateMixin and "BackdropTemplate" or nil)
  f:SetSize(330, 320)
  f:SetPoint("CENTER", UIParent, "CENTER", 200, -40)
  f:SetFrameStrata("DIALOG")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  -- Position persistence (fix pass 11), following the
  -- DungeonPanel pattern: save on drag stop, restore below at
  -- creation from the same ForeverGuideDB.frames store. The
  -- drawer was the only draggable surface that did not persist.
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("cleanupDrawer", self)
    end
  end)
  local savedPos = ForeverGuideDB and ForeverGuideDB.frames
    and ForeverGuideDB.frames["cleanupDrawer"]
  if savedPos ~= nil and savedPos.point ~= nil then
    f:ClearAllPoints()
    f:SetPoint(savedPos.point, UIParent, savedPos.relPoint or savedPos.point,
      savedPos.x or 0, savedPos.y or 0)
  end
  Theme.ApplyBackdrop(f, Theme.Colors.BgDark, Theme.Colors.BorderPanel or Theme.Colors.Border)
  if type(f.SetToplevel) == "function" then f:SetToplevel(true) end
  -- ESC closes the drawer, like every other game panel (fix pass
  -- 8, design review M5).
  if type(UISpecialFrames) == "table" then
    UISpecialFrames[#UISpecialFrames + 1] = "ForeverGuideCleanupDrawer"
  end

  local title = Theme.CreateLabel(f, 13, Theme.Colors.TextMain, "LEFT")
  title:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -7)
  title:SetText("Quest Cleanup")

  -- What Clean means, in player language (design review M4/M7):
  -- no planner vocabulary like "leaf" on the surface.
  local infoText = Theme.CreateLabel(f, 11, Theme.Colors.TextMuted, "LEFT")
  infoText:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -24)
  infoText:SetPoint("TOPRIGHT", f, "TOPRIGHT", -10, -24)
  -- Width and wrap (fix pass 10): the 117-character line had
  -- neither, so it drew hundreds of pixels past the frame edge.
  infoText:SetWidth(310)
  if type(infoText.SetWordWrap) == "function" then
    infoText:SetWordWrap(true)
  end
  infoText:SetText("Quests that give little XP and unlock nothing further. Skipped quests are listed here too, each with its own Restore. Pins that are not in the current plan are listed with an Unpin.")
  f.infoText = infoText

  local closeBtn = Theme.CreateButton(f, 24, 24, "X")
  closeBtn:SetPoint("TOPRIGHT", f, "TOPRIGHT", -5, -5)
  closeBtn:SetScript("OnClick", function() f:Hide() end)
  -- Icon-only buttons carry tooltips (fix pass 18, F-14).
  if Theme.AttachTooltip then
    Theme.AttachTooltip(closeBtn, "Close",
      "Hide the cleanup drawer. Open it again from Settings (Cleanup List) or with /fg cleanup.")
  end

  f.emptyText = Theme.CreateLabel(f, 11, Theme.Colors.TextMuted, "CENTER")
  f.emptyText:SetPoint("CENTER", f, "CENTER", 0, 0)
  f.emptyText:SetText("No quests to clean up right now.")

  -- Rows start at -62 (fix pass 11): the wrapped two-line
  -- infoText above reaches about -48, and the old -44 start
  -- painted row 1's backdrop over its second line. The frame
  -- grew to 320 tall to keep the pagination bar clear.
  f.rows = {}
  for i = 1, PAGE_SIZE do
    local row = CreateFrame("Frame", nil, f, BackdropTemplateMixin and "BackdropTemplate" or nil)
    row:SetSize(310, 36)
    row:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -62 - (i - 1) * 38)
    Theme.ApplyBackdrop(row, Theme.Colors.BgCard, Theme.Colors.BorderSubtle)

    row.title = Theme.CreateLabel(row, 11, Theme.Colors.TextMain, "LEFT")
    row.title:SetPoint("TOPLEFT", row, "TOPLEFT", 8, -4)
    row.title:SetWidth(215)
    -- Wrap discipline (fix pass 18, F-12): title and reason
    -- were the only labels in the drawer with no wrap flag
    -- at all (only infoText had one). Both wrap at their
    -- 215px width, and Refresh derives the row height from
    -- the measured text heights, so a wrapped title pushes
    -- its reason down inside a taller row instead of past
    -- the row's bottom edge.
    if type(row.title.SetWordWrap) == "function" then
      row.title:SetWordWrap(true)
    end

    row.reason = Theme.CreateLabel(row, 11, Theme.Colors.TextMuted, "LEFT")
    row.reason:SetPoint("TOPLEFT", row.title, "BOTTOMLEFT", 0, -2)
    row.reason:SetWidth(215)
    if type(row.reason.SetWordWrap) == "function" then
      row.reason:SetWordWrap(true)
    end

    -- The danger background comes from the Theme token, not a
    -- one-off literal (fix pass 8, design review L2). Abandon
    -- rows use this red button. Restore rows use their OWN
    -- neutral button below (fix pass 10): the old code relabelled
    -- this red button "Restore", so restoring a skip looked like
    -- a destructive action and still carried the "Abandon"
    -- tooltip.
    row.abandonBtn = Theme.CreateButton(row, 70, 24, "Abandon", Theme.Colors.RedBg)
    row.abandonBtn:SetPoint("RIGHT", row, "RIGHT", -6, 0)
    if Theme.Colors.RedLabel ~= nil then
      local rl = Theme.Colors.RedLabel
      row.abandonBtn.label:SetTextColor(rl[1], rl[2], rl[3], rl[4] or 1)
    end
    if Theme.AttachTooltip then
      Theme.AttachTooltip(row.abandonBtn, "Abandon",
        "Abandon this quest. The first click arms the button and names the quest; click Confirm? within 5 seconds to abandon it. The guide never abandons quests for you.")
    end
    row.restoreBtn = Theme.CreateButton(row, 70, 24, "Restore", Theme.Colors.BgCard)
    row.restoreBtn:SetPoint("RIGHT", row, "RIGHT", -6, 0)
    if Theme.AttachTooltip then
      Theme.AttachTooltip(row.restoreBtn, "Restore",
        "Stop skipping this quest, so the guide plans it again. Only this quest changes; your other skips and pins stay as they are.")
    end
    row.restoreBtn:Hide()
    -- Unpin rows (fix pass 62) get their own neutral button
    -- too: removing a pin is not destructive, so it never
    -- borrows the red Abandon button either.
    row.unpinBtn = Theme.CreateButton(row, 70, 24, "Unpin", Theme.Colors.BgCard)
    row.unpinBtn:SetPoint("RIGHT", row, "RIGHT", -6, 0)
    if Theme.AttachTooltip then
      Theme.AttachTooltip(row.unpinBtn, "Unpin",
        "Remove this pin. The quest itself is untouched; the guide just stops forcing it into the plan. Only this pin changes; your other pins and skips stay as they are.")
    end
    row.unpinBtn:Hide()
    -- The row's currently visible action button; Refresh points
    -- it at restoreBtn on restore rows and unpinBtn on unpin
    -- rows.
    row.actionBtn = row.abandonBtn
    f.rows[i] = row
  end

  -- Pagination bar at bottom, same shape as the DungeonPanel's.
  f.offset = 0
  local prevBtn = Theme.CreateButton(f, 64, 24, "< Prev")
  prevBtn:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 10, 8)
  local nextBtn = Theme.CreateButton(f, 64, 24, "Next >")
  nextBtn:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -10, 8)
  f.pageLabel = Theme.CreateLabel(f, 11, Theme.Colors.TextMuted, "CENTER")
  f.pageLabel:SetPoint("BOTTOM", f, "BOTTOM", 0, 13)
  f.prevBtn = prevBtn
  f.nextBtn = nextBtn

  prevBtn:SetScript("OnClick", function()
    if prevBtn._disabled then return end
    f.offset = math.max(0, f.offset - PAGE_SIZE)
    CleanupDrawer.Refresh()
  end)
  nextBtn:SetScript("OnClick", function()
    if nextBtn._disabled then return end
    f.offset = f.offset + PAGE_SIZE
    CleanupDrawer.Refresh()
  end)

  -- Closing the drawer disarms any armed Abandon button
  -- (fix pass 59), so an arm left behind can never be
  -- confirmed by a stray later click.
  f:SetScript("OnHide", function()
    disarmAllRows(f, nil)
  end)

  f:Hide()
  CleanupDrawer.frame = f
  return f
end

function CleanupDrawer.Toggle()
  if CleanupDrawer.frame == nil then CleanupDrawer.Create() end
  if CleanupDrawer.frame:IsShown() then
    CleanupDrawer.frame:Hide()
  else
    CleanupDrawer.Refresh()
    CleanupDrawer.frame:Show()
  end
end

function CleanupDrawer.Refresh()
  local f = CleanupDrawer.frame
  if f == nil then return end
  -- Every refresh (paging, a Restore click, reopening)
  -- disarms all Abandon buttons before rows are rebound
  -- (fix pass 59): an arm never survives into a row that now
  -- names a different quest.
  disarmAllRows(f, nil)
  local horizon = FG.Init and FG.Init.committedHorizon
  local quests = (FG.Data and FG.Data.quests) or {}

  -- One paginated list: cleanup candidates first (Abandon), then
  -- skipped quests (Restore), so neither kind can push the other
  -- past the page size into invisibility.
  local list = {}
  for _, cand in ipairs((horizon and horizon.cleanupCandidates) or {}) do
    list[#list + 1] = { questId = cand.questId, reason = cand.reason,
      action = "abandon" }
  end
  local skipped = nil
  if FG.Init and FG.Init.lastSnapshot then
    skipped = FG.Init.lastSnapshot.skippedStops
  end
  if skipped == nil and ForeverGuideCharDB then
    skipped = ForeverGuideCharDB.skippedStops
  end
  local skippedIds = {}
  for qid, on in pairs(skipped or {}) do
    if on then skippedIds[#skippedIds + 1] = qid end
  end
  table.sort(skippedIds)
  for _, qid in ipairs(skippedIds) do
    list[#list + 1] = { questId = qid,
      reason = "Skipped by you. Restore it to plan it again.",
      action = "restore" }
  end

  -- Unplaced pins (fix pass 62): a pin on a quest that is not
  -- in the committed plan (out of the window, gated, or not
  -- picked up yet) has no step anywhere, so before this it had
  -- no surface that could show or remove it. The drawer lists
  -- each one with an Unpin wired to Init.TogglePin, the same
  -- toggle the card's Unpin button uses. Placed means the
  -- quest has a step in the committed horizon, including as a
  -- folded block member on the lead step. The pin list here is
  -- the local snapshot's, so a partner's pins are never listed
  -- or removable on this client.
  local pinList = nil
  if FG.Init and FG.Init.lastSnapshot then
    pinList = FG.Init.lastSnapshot.pinnedStops
  end
  if pinList == nil and ForeverGuideCharDB then
    pinList = ForeverGuideCharDB.pinnedStops
  end
  local placedPins = {}
  local function markPlaced(step)
    if step == nil then return end
    if step.questId ~= nil then placedPins[step.questId] = true end
    if type(step.block) == "table"
        and type(step.block.members) == "table" then
      for _, member in ipairs(step.block.members) do
        if member.questId ~= nil then
          placedPins[member.questId] = true
        end
      end
    end
  end
  if horizon ~= nil then
    markPlaced(horizon.currentStep)
    for _, step in ipairs(horizon.nextSteps or {}) do
      markPlaced(step)
    end
  end
  local unplacedPinIds = {}
  for _, qid in ipairs(pinList or {}) do
    if not placedPins[qid] then
      unplacedPinIds[#unplacedPinIds + 1] = qid
    end
  end
  table.sort(unplacedPinIds)
  for _, qid in ipairs(unplacedPinIds) do
    list[#list + 1] = { questId = qid,
      reason = "Pinned by you, but not in the current plan. It is listed here so you can unpin it.",
      action = "unpin" }
  end

  if #list == 0 then
    f.emptyText:Show()
  else
    f.emptyText:Hide()
  end

  -- Page anchoring (fix pass 48, Opus intake addition): a
  -- data-driven refresh (a Restore click, a recompute landing)
  -- must not snap the page. The old rule jumped the offset
  -- back a full page whenever the list shrank past it, so
  -- every visible row changed between the click and its
  -- consequence. When the offset has not moved since the last
  -- render (no paging click in between), re-anchor on the
  -- previously first visible row: if it is still listed it
  -- keeps its slot; if it was the row just removed, the clamp
  -- below only moves the offset far enough to keep the page
  -- non-empty, so the neighbouring row slides into the slot.
  if f.offset == nil then f.offset = 0 end
  if f._lastList ~= nil and f.offset == f._lastOffset then
    local prevFirst = f._lastList[f._lastOffset + 1]
    if prevFirst ~= nil then
      for idx = 1, #list do
        if list[idx].questId == prevFirst.questId
            and list[idx].action == prevFirst.action then
          f.offset = idx - 1
          break
        end
      end
    end
  end
  if f.offset > 0 and f.offset >= #list then
    f.offset = math.max(0, #list - 1)
  end
  if #list == 0 then f.offset = 0 end
  if #list == 0 then
    f.pageLabel:SetText("0 of 0")
  else
    f.pageLabel:SetText(string.format("%d-%d of %d",
      f.offset + 1, math.min(#list, f.offset + PAGE_SIZE), #list))
  end
  setPageButtonState(f.prevBtn, f.offset > 0)
  setPageButtonState(f.nextBtn, f.offset + PAGE_SIZE < #list)

  -- Rows are laid out cumulatively (fix pass 18, F-12): each
  -- shown row's height comes from its measured title and
  -- reason heights, and the frame grows past 320 when a page
  -- of wrapped rows needs it, so the pagination bar at the
  -- bottom is never overdrawn.
  local rowY = -62
  for i = 1, PAGE_SIZE do
    local row = f.rows[i]
    local item = list[f.offset + i]
    if item == nil then
      row:Hide()
    else
      row:Show()
      local q = quests[item.questId]
      -- The quest name leads the row; no raw quest id (fix pass
      -- 8, design review M7).
      row.title:SetText((q and q.name) or "Unknown quest")
      row.reason:SetText(item.reason or "No reason recorded.")
      local rowH = 4 + textHeight(row.title, 13.2) + 2
        + textHeight(row.reason, 12) + 4
      if rowH < 36 then rowH = 36 end
      row:SetHeight(rowH)
      row:ClearAllPoints()
      row:SetPoint("TOPLEFT", f, "TOPLEFT", 10, rowY)
      rowY = rowY - rowH - 2
      if item.action == "restore" then
        row.actionBtn = row.restoreBtn
        row.abandonBtn:Hide()
        row.unpinBtn:Hide()
        row.restoreBtn:Show()
        row.restoreBtn:SetScript("OnClick", function()
          -- Per-quest restore through the existing toggle (fix
          -- pass 9, D3): only this quest's skip changes; pins
          -- and other skips are untouched.
          if FG.Init and FG.Init.ToggleSkip then
            FG.Init.ToggleSkip(item.questId)
          end
          CleanupDrawer.Refresh()
        end)
      elseif item.action == "unpin" then
        row.actionBtn = row.unpinBtn
        row.abandonBtn:Hide()
        row.restoreBtn:Hide()
        row.unpinBtn:Show()
        row.unpinBtn:SetScript("OnClick", function()
          -- Per-quest unpin through the same toggle the card's
          -- Unpin button uses (fix pass 62): only this pin
          -- changes; other pins and skips are untouched.
          if FG.Init and FG.Init.TogglePin then
            FG.Init.TogglePin(item.questId)
          end
          CleanupDrawer.Refresh()
        end)
      else
        row.actionBtn = row.abandonBtn
        row.restoreBtn:Hide()
        row.unpinBtn:Hide()
        row.abandonBtn:Show()
        row.abandonBtn:SetScript("OnClick", function()
          -- Safe Abandon (fix pass 59): the first click arms
          -- this row's button (label becomes "Confirm?") and
          -- names the quest in the reason line; only a second
          -- click inside the 5 second arm window abandons,
          -- exactly once. Arming this row disarms every other
          -- row, and Refresh, paging, a Restore click, or
          -- closing the drawer disarms as well, so the API is
          -- unreachable from a single click and an abandoned
          -- arm can never fire later.
          local Theme = FG.Theme
          if Theme == nil or Theme.ConfirmClick == nil then
            return
          end
          disarmAllRows(f, row)
          if Theme.ConfirmClick(row.abandonBtn,
              "abandon:" .. tostring(item.questId), "Confirm?") then
            if row._fgArmSavedReason ~= nil then
              row.reason:SetText(row._fgArmSavedReason)
              row._fgArmSavedReason = nil
            end
            if FG.ApiCompat then
              FG.ApiCompat.AbandonQuest(item.questId)
            end
          elseif row._fgArmSavedReason == nil then
            row._fgArmSavedReason = row.reason:GetText()
            local qName = (quests[item.questId]
              and quests[item.questId].name) or "Unknown quest"
            row.reason:SetText("Abandon " .. qName
              .. "? Click Confirm? within 5 seconds."
              .. " This cannot be undone.")
          end
        end)
      end
    end
  end
  local neededH = (-rowY - 2) + 32
  if neededH < 320 then neededH = 320 end
  f:SetHeight(neededH)
  -- The render the next refresh anchors against (fix pass 48).
  f._lastList = list
  f._lastOffset = f.offset
end

if type(FG) == "table" then
  FG.CleanupDrawer = CleanupDrawer
end

return CleanupDrawer
