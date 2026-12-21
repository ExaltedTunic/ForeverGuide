-- MerchantAssist: opt-in merchant automation (fix pass 36,
-- cluster B). When the player opens a merchant, this module
-- can sell gray (quality 0) bag items and repair all gear,
-- each behind its own ForeverGuideDB flag, both default off.
-- It owns its own event frame in the TaxiHighlight pattern
-- (MERCHANT_SHOW only); Init's dispatcher is not touched.
-- Every ApiCompat call is guarded: a missing function means
-- that half silently does nothing.

local _, FG = ...
local MerchantAssist = {}

-- Chat feedback in Init's printMsg format exactly.
local function printMsg(msg)
  if DEFAULT_CHAT_FRAME and DEFAULT_CHAT_FRAME.AddMessage then
    DEFAULT_CHAT_FRAME:AddMessage("|cffff6100[ForeverGuide]|r " .. tostring(msg))
  end
end

-- Copper -> "1g 23s 45c", omitting zero units except that a
-- copper-only (or zero) amount still prints its copper.
local function formatCopper(total)
  if type(total) ~= "number" then return "0c" end
  total = math.floor(total)
  local gold = math.floor(total / 10000)
  local silver = math.floor((total % 10000) / 100)
  local copper = total % 100
  local parts = {}
  if gold > 0 then parts[#parts + 1] = tostring(gold) .. "g" end
  if silver > 0 then parts[#parts + 1] = tostring(silver) .. "s" end
  if copper > 0 or #parts == 0 then
    parts[#parts + 1] = tostring(copper) .. "c"
  end
  return table.concat(parts, " ")
end
MerchantAssist.FormatCopper = formatCopper

local function apiFn(name)
  local api = type(FG) == "table" and FG.ApiCompat or nil
  if api == nil or type(api[name]) ~= "function" then return nil end
  return api[name]
end

function MerchantAssist.OnMerchantShow()
  if type(ForeverGuideDB) == "table"
      and ForeverGuideDB.autoDisabled == true then
    return
  end
  -- Shift held pauses this automation, like every sibling
  -- automation (fix pass 37).
  local isShiftPaused = apiFn("IsShiftPaused")
  if isShiftPaused ~= nil and isShiftPaused() == true then
    return
  end
  local db = type(ForeverGuideDB) == "table" and ForeverGuideDB or {}

  local soldCount, soldCopper = 0, 0
  if db.autoSellGrayItems == true then
    local getItems = apiFn("GetBagItemsDetailed")
    local sellItem = apiFn("SellBagItem")
    if getItems ~= nil and sellItem ~= nil then
      local items = getItems()
      if type(items) == "table" then
        for _, entry in ipairs(items) do
          if type(entry) == "table" and entry.quality == 0
              and entry.isLocked ~= true
              and entry.hasNoValue ~= true
              and type(entry.sellPrice) == "number"
              and entry.sellPrice > 0
              and entry.bag ~= nil and entry.slot ~= nil then
            if sellItem(entry.bag, entry.slot) == true then
              soldCount = soldCount + 1
              soldCopper = soldCopper
                + entry.sellPrice * (entry.count or 1)
            end
          end
        end
      end
    end
  end

  local repaired, repairCost = false, 0
  local repairedViaPersonalFallback = false
  if db.autoRepairAtMerchants == true then
    local canRepairNow = apiFn("CanMerchantRepairNow")
    if canRepairNow ~= nil and canRepairNow() == true then
      local getCost = apiFn("GetRepairAllCost")
      local repairAll = apiFn("RepairAllItems")
      if getCost ~= nil and repairAll ~= nil then
        local cost, canRepair = getCost()
        if canRepair and type(cost) == "number" and cost > 0 then
          -- Guild funds are used only when the guild bank
          -- actually allows repairs and can cover the cost
          -- (fix pass 37, extended by fix pass 38): a negative
          -- withdraw allowance is the API's unlimited value
          -- (Guild Masters and unlimited ranks), not a short
          -- allowance, and the bank's actual copper gates
          -- beside the allowance, because the allowance is a
          -- daily limit rather than a balance. A bank surface
          -- that reads nil simply drops out of the gate. When
          -- the guild path is unavailable, insufficient, or
          -- its repair call fails, the personal funds check is
          -- the fallback. The repaired report below is printed
          -- only when a repair call on a validated path
          -- succeeded; when neither path can pay, this half
          -- stays silent, like every other no-action case in
          -- this module.
          local ran = false
          if db.autoRepairGuildFunds == true then
            local canGuild = apiFn("CanGuildBankRepair")
            local guildOk = canGuild ~= nil and canGuild() == true
            if guildOk then
              local getWithdraw = apiFn("GetGuildBankWithdrawMoney")
              local allowance =
                getWithdraw ~= nil and getWithdraw() or nil
              if type(allowance) == "number" and allowance >= 0
                  and allowance < cost then
                guildOk = false
              end
            end
            if guildOk then
              local getBankMoney = apiFn("GetGuildBankMoney")
              local bankMoney =
                getBankMoney ~= nil and getBankMoney() or nil
              if type(bankMoney) == "number" and bankMoney < cost then
                guildOk = false
              end
            end
            if guildOk then
              ran = repairAll(true) == true
            end
          end
          if not ran then
            local getMoney = apiFn("GetPlayerMoney")
            local money = getMoney ~= nil and getMoney() or nil
            if type(money) == "number" and money >= cost then
              ran = repairAll(false) == true
              if ran and db.autoRepairGuildFunds == true then
                repairedViaPersonalFallback = true
              end
            end
          end
          if ran then
            repaired, repairCost = true, cost
          end
        end
      end
    end
  end

  if repaired then
    -- The town card reads durability live, so this refresh is
    -- immediacy, not correctness: without it the card could
    -- keep showing the pre-repair durability until its next
    -- scheduled refresh.
    local panel = type(FG) == "table" and FG.TownStopPanel or nil
    if panel ~= nil and type(panel.Refresh) == "function" then
      panel.Refresh(true)
    end
  end

  local itemWord = soldCount == 1 and "item" or "items"
  local repairNote = repairedViaPersonalFallback
    and " using personal funds because guild repair could not cover it"
    or ""
  if soldCount > 0 and repaired then
    printMsg("Sold " .. tostring(soldCount) .. " gray " .. itemWord
      .. " for " .. formatCopper(soldCopper)
      .. ". Repaired all gear for " .. formatCopper(repairCost)
      .. repairNote .. ".")
  elseif soldCount > 0 then
    printMsg("Sold " .. tostring(soldCount) .. " gray " .. itemWord
      .. " for " .. formatCopper(soldCopper) .. ".")
  elseif repaired then
    printMsg("Repaired all gear for " .. formatCopper(repairCost)
      .. repairNote .. ".")
  end
end

-- The module's own event frame, in the TaxiHighlight pattern:
-- created at load when the frame factory is there, registers
-- MERCHANT_SHOW only.
local function ensureFrame()
  if MerchantAssist.frame ~= nil then return MerchantAssist.frame end
  if type(CreateFrame) ~= "function" then return nil end
  local frame = CreateFrame("Frame", "ForeverGuideMerchantAssistFrame")
  if frame == nil then return nil end
  if type(frame.RegisterEvent) == "function" then
    frame:RegisterEvent("MERCHANT_SHOW")
  end
  if type(frame.SetScript) == "function" then
    frame:SetScript("OnEvent", function(_, event)
      if event == "MERCHANT_SHOW" then
        MerchantAssist.OnMerchantShow()
      end
    end)
  end
  MerchantAssist.frame = frame
  return frame
end

ensureFrame()

if type(FG) == "table" then
  FG.MerchantAssist = MerchantAssist
end

return MerchantAssist
