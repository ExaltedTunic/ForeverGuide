-- ShareOfferPrompt: partner quest-share offer prompt (fix
-- pass 36, cluster B).
--
-- Why this prompt exists: the client gives addons no reliable
-- way to learn who shared the quest that is currently open in
-- the quest detail frame. Init can prove the open quest sits
-- in the duo partner's log and is not one the guide would
-- auto-accept on its own, but it cannot prove the partner is
-- the one who shared it. So for quests outside the plan, even
-- with the autoAcceptPartnerShares setting on, a share is
-- never accepted without the player's click: this prompt names
-- the quest, notes that the partner has it too, and lets the
-- player decide. It does not name a sender, because the client
-- never supplies one. Quests in the plan never reach this
-- prompt (the fix pass 37 gate): the normal path accepts them
-- as it would an NPC offer, and with no NPC dialog open a
-- share is indistinguishable from one (fix pass 40, intake
-- R06: the copy promises only what the code does).
--
-- No secure template is used, deliberately: AcceptQuest and
-- DeclineQuest are ordinary (non-protected) API calls, so the
-- buttons need no secure action machinery, no combat guard,
-- and no hardware-event arming. The frame is a plain
-- dismissible prompt in the StarterAlert visual pattern
-- (Theme backdrop, a label, Theme buttons).

local _, FG = ...
local ShareOfferPrompt = {}

local shownQuestId = nil

-- Click-time binding (corrective pass 6, DR-R5-12): the
-- accept and decline calls act on whatever quest is active in
-- the detail frame at click time, and the client offers no
-- quest-targeted form, so the click is verified against the
-- offered quest before either call fires. A mismatch means
-- the detail frame moved on after the offer was shown: the
-- click then calls nothing, and the prompt hides either way.
-- When the getter surface is absent (a partial harness; the
-- shipped ApiCompat always carries it) the click proceeds as
-- it always has.
local function activeQuestMatches()
  if shownQuestId == nil then return false end
  local api = type(FG) == "table" and FG.ApiCompat or nil
  if api == nil or type(api.GetActiveQuestId) ~= "function" then
    return true
  end
  return api.GetActiveQuestId() == shownQuestId
end

function ShareOfferPrompt.Create()
  if ShareOfferPrompt.frame ~= nil then
    return ShareOfferPrompt.frame
  end
  local Theme = FG.Theme
  local f = CreateFrame("Frame", "ForeverGuideShareOfferPrompt",
    UIParent, BackdropTemplateMixin and "BackdropTemplate" or nil)
  -- Anchor and height (fix pass 37, intake D): the Arrow
  -- spans TOP -110 to -202, the ActionPrompt under it spans
  -- about -204 to -242, and the StarterAlert below that
  -- spans -244 to -282, so this prompt sits at -284, clear
  -- of all three. The height grew from 64 to 86 for the
  -- taller label box below: 8px top, the 44px label, a gap,
  -- the 20px buttons, and 8px at the bottom.
  f:SetSize(320, 86)
  f:SetPoint("TOP", UIParent, "TOP", 0, -284)
  f:SetFrameStrata("MEDIUM")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  f:SetMovable(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", function(self)
    self:StartMoving()
  end)
  f:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    if FG.Init and FG.Init.SaveFramePos then
      FG.Init.SaveFramePos("shareOfferPrompt", self)
    end
  end)
  Theme.ApplyBackdrop(f, Theme.Colors.BgCard, Theme.Colors.BorderPanel or Theme.Colors.Border)
  if Theme.AttachAccentBar then
    f.accentBar = Theme.AttachAccentBar(f, 1)
  end
  if Theme.AttachTooltip then
    Theme.AttachTooltip(f, "Quest Shared With You",
      "This quest was offered to you, and your duo partner has it in their log. The game does not tell addons who shared an open quest, so no sender is named. Accept takes the quest; Not now declines the offer. Quests in your plan are accepted without this prompt.")
  end

  local label = Theme.CreateLabel(f, 12, Theme.Colors.TextMain, "CENTER")
  label:SetPoint("TOPLEFT", f, "TOPLEFT", 10, -8)
  label:SetPoint("TOPRIGHT", f, "TOPRIGHT", -10, -8)
  -- 44px fits three wrapped lines at 12pt (fix pass 37,
  -- intake D); the old 26px box held under two lines while
  -- the built string routinely wraps to three at this width.
  -- Guarded like the SetWordWrap below (fix pass 38): Create
  -- now runs at load time, where a minimal environment may
  -- not offer every FontString method.
  if type(label.SetHeight) == "function" then
    label:SetHeight(44)
  end
  if type(label.SetWordWrap) == "function" then
    label:SetWordWrap(true)
  end
  f.label = label
  ShareOfferPrompt.label = label

  local acceptBtn = Theme.CreateButton(f, 110, 24, "Accept")
  acceptBtn:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 10, 8)
  if Theme.SetButtonActive then Theme.SetButtonActive(acceptBtn, true) end
  acceptBtn:SetScript("OnClick", function()
    local api = type(FG) == "table" and FG.ApiCompat or nil
    if activeQuestMatches() and api ~= nil
        and type(api.AcceptActiveQuest) == "function" then
      api.AcceptActiveQuest()
    end
    ShareOfferPrompt.Hide()
  end)
  f.acceptBtn = acceptBtn
  ShareOfferPrompt.acceptButton = acceptBtn

  local declineBtn = Theme.CreateButton(f, 110, 24, "Not now")
  declineBtn:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -10, 8)
  declineBtn:SetScript("OnClick", function()
    local api = type(FG) == "table" and FG.ApiCompat or nil
    if activeQuestMatches() and api ~= nil
        and type(api.DeclineActiveQuest) == "function" then
      api.DeclineActiveQuest()
    end
    ShareOfferPrompt.Hide()
  end)
  f.declineBtn = declineBtn
  ShareOfferPrompt.declineButton = declineBtn

  f:Hide()
  ShareOfferPrompt.frame = f
  return f
end

-- No combat pause (fix pass 38, Gemini intake claim 2,
-- reversing the fix pass 37 display pause): this prompt is
-- deliberately guard-free, as the header documents, because
-- AcceptQuest and DeclineQuest are non-protected calls. The
-- cosmetic pause bought nothing here: it never blocked a
-- click, and its label state could stick on "Paused" past
-- the combat that set it. The prompt simply works the same
-- in and out of combat, and Init does not pause-wire it.

function ShareOfferPrompt.Show(questId, questName, partnerName)
  local f = ShareOfferPrompt.frame or ShareOfferPrompt.Create()
  if f == nil then return end
  shownQuestId = questId
  if f.label ~= nil and type(f.label.SetText) == "function" then
    local text = "A quest was shared with you: "
      .. tostring(questName or ("Quest " .. tostring(questId)))
      .. ". " .. tostring(partnerName or "Your partner")
      .. " has this quest too. Accept it?"
    f.label:SetText(text)
    -- Measured sizing (fix pass 45, intake P3.4): the quest
    -- and partner names are unbounded, so the fixed 44px
    -- label clipped any offer wrapping past three lines.
    -- Measure the set text the way SettingsPanel measures
    -- its descriptions (unbounded width over the label
    -- region, 300px here: the 320px frame minus its 10px
    -- insets), derive the wrapped line count at the 12pt
    -- line height (14.4px, the metric behind the 44px box
    -- fitting three lines), and grow the label and the
    -- frame to hold every line. The shipped sizes stay as
    -- the minimum, and a shorter offer shrinks back to them.
    local textW = nil
    if type(f.label.GetUnboundedStringWidth) == "function" then
      textW = f.label:GetUnboundedStringWidth()
    elseif type(f.label.GetStringWidth) == "function" then
      textW = f.label:GetStringWidth()
    end
    if type(textW) ~= "number" then textW = #text * 6 end
    local lines = math.ceil(textW / 300)
    if lines < 1 then lines = 1 end
    local labelH = math.ceil(lines * 14.4)
    if labelH < 44 then labelH = 44 end
    if type(f.label.SetHeight) == "function" then
      f.label:SetHeight(labelH)
    end
    -- The frame is the label plus 42px: 8px at the top, a
    -- 2px gap, the 24px buttons (design pass 2) and 8px at the
    -- bottom.
    if type(f.SetHeight) == "function" then
      f:SetHeight(labelH + 42)
    elseif type(f.SetSize) == "function" then
      f:SetSize(320, labelH + 42)
    end
  end
  if type(f.Show) == "function" then f:Show() end
end

function ShareOfferPrompt.Hide()
  shownQuestId = nil
  local f = ShareOfferPrompt.frame
  if f ~= nil and type(f.Hide) == "function" then f:Hide() end
end

-- Hide when the standing offer names a different quest
-- (corrective pass 6, DR-R5-12): a detail frame for another
-- quest supersedes the offer's context even when the new
-- quest does not itself pass the share gate.
function ShareOfferPrompt.HideIfNotFor(questId)
  if shownQuestId ~= nil and shownQuestId ~= questId then
    ShareOfferPrompt.Hide()
  end
end

function ShareOfferPrompt.IsShownFor(questId)
  if shownQuestId == nil or questId == nil then return false end
  if shownQuestId ~= questId then return false end
  local f = ShareOfferPrompt.frame
  if f == nil then return false end
  if type(f.IsShown) == "function" then
    return f:IsShown() == true
  end
  return true
end

if type(FG) == "table" then
  FG.ShareOfferPrompt = ShareOfferPrompt
end

return ShareOfferPrompt
