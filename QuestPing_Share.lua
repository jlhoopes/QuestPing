-- QuestPing_Share.lua
-- Party sharing of "my super-tracked quest next waypoint" + UI list
-- Designed as a drop-in module for QuestPing.

local ADDON, QP = ...

QP.Share = QP.Share or {}
local S = QP.Share

-- Change if you already use a prefix
S.PREFIX = "QP_S1"

-- How often to broadcast at most (seconds)
S.THROTTLE = 2.0

-- How long before data is considered stale in UI (seconds)
S.STALE_AFTER = 20

-- Storage: by sender (name-realm)
S.party = S.party or {}
S.lastSendAt = 0
S.enabled = true

-- =====================================================================
-- Utils
-- =====================================================================

local function Now()
  return GetTime()
end

local function PlayerName()
  local n, r = UnitName("player")
  if r and r ~= "" then return n .. "-" .. r end
  return n
end

local function NormalizeSender(sender)
  -- Sender might come in as Name-Realm already; ensure consistent format
  -- In same-realm groups you may get just Name; this is fine for display.
  return sender
end

local function Pack(fields)
  -- Simple | delimited payload
  -- Keep it short; addon messages have size limits.
  return table.concat(fields, "|")
end

local function Unpack(msg)
  local t = {}
  for part in string.gmatch(msg, "([^|]+)") do
    t[#t+1] = part
  end
  return t
end

local function SafeToNumber(v)
  local n = tonumber(v)
  return n
end

-- =====================================================================
-- Waypoint extraction (you likely already have better logic)
-- =====================================================================

function S:GetMySuperTrackedWaypoint()
  local questID = C_SuperTrack.GetSuperTrackedQuestID()
  if not questID or questID == 0 then
    return nil
  end

  -- Prefer Blizzard "next waypoint" helper when available
  local wp = C_QuestLog.GetNextWaypoint(questID)
  -- wp may be nil, or contain uiMapID/x/y
  if wp and wp.uiMapID and wp.x and wp.y then
    return {
      questID = questID,
      title  = C_QuestLog.GetTitleForQuestID(questID) or ("Quest " .. questID),
      mapID  = wp.uiMapID,
      x      = wp.x,
      y      = wp.y,
    }
  end

  -- Fallback: If you already compute POI conversion in QuestPing,
  -- you should replace this fallback with your own "best waypoint" function.
  return {
    questID = questID,
    title  = C_QuestLog.GetTitleForQuestID(questID) or ("Quest " .. questID),
    mapID  = C_Map.GetBestMapForUnit("player"),
    x      = nil,
    y      = nil,
  }
end

-- =====================================================================
-- Sending
-- =====================================================================

function S:SendMyStatus(force)
  if not self.enabled then return end
  if not IsInGroup() then return end

  local t = Now()
  if not force and (t - self.lastSendAt) < self.THROTTLE then
    return
  end
  self.lastSendAt = t

  local data = self:GetMySuperTrackedWaypoint()
  if not data then
    -- "NONE" message
    local payload = Pack({ "Q", "0", "NONE", "0", "0", "0", tostring(t) })
    C_ChatInfo.SendAddonMessage(self.PREFIX, payload, IsInGroup(LE_PARTY_CATEGORY_INSTANCE) and "INSTANCE_CHAT" or "PARTY")
    return
  end

  local questID = data.questID or 0
  local title = data.title or ""
  title = title:gsub("|", "/") -- don't break delimiter

  local mapID = data.mapID or 0
  local x = data.x or 0
  local y = data.y or 0

  -- Type "Q" = quest waypoint
  local payload = Pack({ "Q", tostring(questID), title, tostring(mapID), tostring(x), tostring(y), tostring(t) })
  C_ChatInfo.SendAddonMessage(self.PREFIX, payload, IsInGroup(LE_PARTY_CATEGORY_INSTANCE) and "INSTANCE_CHAT" or "PARTY")
end

-- =====================================================================
-- Receiving
-- =====================================================================

function S:OnAddonMessage(prefix, msg, channel, sender)
  if prefix ~= self.PREFIX then return end
  sender = NormalizeSender(sender)
  if sender == PlayerName() then return end

  local parts = Unpack(msg)
  -- parts: [1]=type, [2]=questID, [3]=title, [4]=mapID, [5]=x, [6]=y, [7]=time
  if parts[1] ~= "Q" then return end

  local questID = SafeToNumber(parts[2]) or 0
  local title   = parts[3] or ""
  local mapID   = SafeToNumber(parts[4]) or 0
  local x       = SafeToNumber(parts[5]) or 0
  local y       = SafeToNumber(parts[6]) or 0
  local ts      = SafeToNumber(parts[7]) or Now()

  self.party[sender] = {
    sender = sender,
    questID = questID,
    title = title,
    mapID = mapID,
    x = x,
    y = y,
    ts = ts,
  }

  if self.UI and self.UI.Refresh then
    self.UI:Refresh()
  end
end

-- =====================================================================
-- UI Panel
-- =====================================================================

S.UI = S.UI or {}
local UI = S.UI

function UI:Create()
  if self.frame then return end

  local f = CreateFrame("Frame", "QuestPingPartyPanel", UIParent, "BackdropTemplate")
  f:SetSize(320, 220)
  f:SetPoint("CENTER", UIParent, "CENTER", 350, 0)
  f:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 },
  })
  f:SetBackdropColor(0, 0, 0, 0.75)
  f:SetMovable(true)
  f:EnableMouse(true)
  f:RegisterForDrag("LeftButton")
  f:SetScript("OnDragStart", f.StartMoving)
  f:SetScript("OnDragStop", f.StopMovingOrSizing)

  local title = f:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 10, -10)
  title:SetText("QuestPing Party Quests")

  local subtitle = f:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  subtitle:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
  subtitle:SetText("Click a player to track their quest destination")

  local content = CreateFrame("Frame", nil, f)
  content:SetPoint("TOPLEFT", 10, -52)
  content:SetPoint("BOTTOMRIGHT", -10, 10)

  self.frame = f
  self.content = content
  self.rows = {}
  self.selectedSender = nil

  self:Refresh()
end

function UI:ClearRows()
  for _, r in ipairs(self.rows) do
    r:Hide()
  end
end

function UI:GetOrCreateRow(i)
  if self.rows[i] then return self.rows[i] end

  local parent = self.content
  local row = CreateFrame("Button", nil, parent, "BackdropTemplate")
  row:SetHeight(28)
  row:SetPoint("TOPLEFT", 0, -(i-1)*30)
  row:SetPoint("TOPRIGHT", 0, -(i-1)*30)
  row:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 },
  })
  row:SetBackdropColor(0.1, 0.1, 0.1, 0.35)

  row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  row.text:SetPoint("LEFT", 8, 0)
  row.text:SetJustifyH("LEFT")

  row.status = row:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  row.status:SetPoint("RIGHT", -8, 0)
  row.status:SetJustifyH("RIGHT")

  row:SetScript("OnClick", function()
    if not row.data then return end
    -- Only track if coords are usable
    if row.data.questID == 0 or row.data.mapID == 0 or row.data.x == 0 or row.data.y == 0 then
      return
    end
    self.selectedSender = row.data.sender

    -- Hand off to QuestPing core tracking/arrow logic:
    -- You implement this in your main addon file.
    if QP.SetExternalTarget then
      QP:SetExternalTarget(row.data.sender, row.data.questID, row.data.mapID, row.data.x, row.data.y, row.data.title)
    end

    self:Refresh()
  end)

  self.rows[i] = row
  return row
end

function UI:Refresh()
  if not self.frame then return end
  self:ClearRows()

  local list = {}
  for sender, data in pairs(S.party) do
    list[#list+1] = data
  end
  table.sort(list, function(a,b) return a.sender < b.sender end)

  local now = Now()
  for i, data in ipairs(list) do
    if i > 6 then break end -- fits panel
    local row = self:GetOrCreateRow(i)
    row.data = data

    local stale = (now - (data.ts or 0)) > S.STALE_AFTER
    local sel = (self.selectedSender == data.sender)

    local name = data.sender or "?"
    local qtxt
    if data.questID == 0 then
      qtxt = "No shared quest"
    elseif data.title and data.title ~= "" then
      qtxt = data.title
    else
      qtxt = "Quest " .. tostring(data.questID)
    end

    row.text:SetText((sel and "➤ " or "") .. name .. " — " .. qtxt)
    row.status:SetText(stale and "stale" or "")

    row:SetBackdropColor(sel and 0.2 or 0.1, sel and 0.2 or 0.1, sel and 0.2 or 0.1, sel and 0.6 or 0.35)
    row:Show()
  end
end

-- =====================================================================
-- Init / Event wiring
-- =====================================================================

function S:Init()
  if self.inited then return end
  self.inited = true

  C_ChatInfo.RegisterAddonMessagePrefix(self.PREFIX)

  local ef = CreateFrame("Frame")
  ef:RegisterEvent("CHAT_MSG_ADDON")
  ef:RegisterEvent("GROUP_ROSTER_UPDATE")
  ef:RegisterEvent("PLAYER_ENTERING_WORLD")

  -- SuperTrack changes are not always a single clean event, so we also
  -- send when quests update.
  ef:RegisterEvent("SUPER_TRACKING_CHANGED")
  ef:RegisterEvent("QUEST_LOG_UPDATE")

  ef:SetScript("OnEvent", function(_, event, ...)
    if event == "CHAT_MSG_ADDON" then
      local prefix, msg, channel, sender = ...
      S:OnAddonMessage(prefix, msg, channel, sender)
      return
    end

    if event == "PLAYER_ENTERING_WORLD" or event == "GROUP_ROSTER_UPDATE" then
      -- When group changes, broadcast status
      S:SendMyStatus(true)
      if IsInGroup() then
        S.UI:Create()
      elseif S.UI.frame then
        S.UI.frame:Hide()
      end
      return
    end

    if event == "SUPER_TRACKING_CHANGED" or event == "QUEST_LOG_UPDATE" then
      S:SendMyStatus(false)
      return
    end
  end)

  -- Create UI immediately if already grouped
  if IsInGroup() then
    self.UI:Create()
  end
end

-- Call S:Init() from your main QuestPing.lua after QP is created