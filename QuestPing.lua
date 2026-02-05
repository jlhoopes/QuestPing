-- QuestPing
-- Copyright (C) 2026 in4mium
--
-- This program is free software; you can redistribute it and/or modify
-- it under the terms of the GNU General Public License as published by
-- the Free Software Foundation; either version 2 of the License, or
-- (at your option) any later version.
--
-- This program is distributed in the hope that it will be useful,
-- but WITHOUT ANY WARRANTY; without even the implied warranty of
-- MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
-- GNU General Public License for more details.
--
-- You should have received a copy of the GNU General Public License
-- along with this program; if not, write to the Free Software
-- Foundation, Inc., 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

-- QuestPing
-- Automatically routes your *currently supertracked selection* to TomTom (lazy-loaded)
-- Retail 12.0.0+ (Interface: 120000)
--
-- Selection rules:
--  - If a quest is supertracked: route quest (NextWaypoint/POI via TravelSmart)
--  - Else if user waypoint is supertracked: route user pin
--  - Else if a supertracked map pin exists: route that pin
--  - Else: clear
--
-- Includes:
--  - Lazy TomTom load + one-time "not installed" warning
--  - /qp status|popup|debug|clear
--  - Retry logic when GetNextWaypoint() returns nil (quests only)
--  - Zone refresh events
--  - POI fallback (searches current map, quest POI map, and parent maps; unambiguous only)
--  - TRAVEL-SMART MODE for quest routing
--  - World-space conversion with correct 12.x GetMapPosFromWorldPos signature handling
--  - Copyable status popup
--  - Diagnostics for NW/POI/UserWaypoint/SuperTrackedPin conversions
--  - Updates instantly on SUPER_TRACKING_CHANGED and USER_WAYPOINT_UPDATED
--
-- Party Share + Panel (2026):
--  - Share your resolved destination with party/instance group (addon comms)
--  - On-screen Party Panel listing party members’ shared destinations
--  - Click a party member to track THEIR destination with TomTom arrow
--  - Panel behavior:
--      * Hidden when solo
--      * Maximized when in party
--      * Minimized when in raid
--      * Minimize button shows "-" when maximized and "+" when minimized
--  - /qp toggle:
--      * Layout mode: forces panel visible (even solo) so you can move/position it
--      * While in layout mode, panel defaults to maximized (you can still minimize)

local f = CreateFrame("Frame")

local state = {
  questID = 0,

  waypoint = nil,
  lastMapID = nil,
  lastX = nil,
  lastY = nil,

  pending = nil,
  debug = false,
  tomtomMissingWarned = false,

  retryCount = 0,
  retryTimerActive = false,

  lastSource = nil,
  lastPOIMapUsed = nil,
  lastMode = "TravelSmart",

  lastStatusText = nil,
  lastError = nil,

  -- decision/debug fields
  lastDecision = nil,

  lastNWConvertFailed = nil,
  lastNWRejected = nil,
  lastNWConvertedX = nil,
  lastNWConvertedY = nil,

  -- POI conversion diagnostics
  lastPOIOffMap = nil,
  lastPOIConvertibleToPlayer = nil,
  lastPOIConvertedX = nil,
  lastPOIConvertedY = nil,
  lastPOIConvertedTarget = nil, -- mapID
  lastPOIRejectReason = nil,

  -- NW conversion diagnostics
  lastNWOffMap = nil,
  lastNWConvertibleToPlayer = nil,
  lastNWConvertedTarget = nil, -- mapID

  -- user waypoint diagnostics
  lastUWOffMap = nil,
  lastUWConvertibleToPlayer = nil,
  lastUWConvertedTarget = nil,
  lastUWConvertedX = nil,
  lastUWConvertedY = nil,
  lastUWRejectReason = nil,

  -- supertracked pin diagnostics
  lastSTPinOffMap = nil,
  lastSTPinConvertibleToPlayer = nil,
  lastSTPinConvertedTarget = nil,
  lastSTPinConvertedX = nil,
  lastSTPinConvertedY = nil,
  lastSTPinRejectReason = nil,

  -- Party share state
  partyShareEnabled = true,
  partyPanelVisible = true,
  partyPanelMinimized = false,
  partyPanelLayoutMode = false, -- /qp toggle forces visible so you can place it

  partyData = {},          -- [sender] = { sender, questID, title, mapID, x, y, ts }
  partySelected = nil,     -- sender string
  externalTarget = nil,    -- { sender, questID, title, mapID, x, y, ts }

  -- internal: dry-run resolution without setting TomTom
  _dryRun = false,
  _dryRunResult = nil,

  partyLastSendAt = 0,
}

local PREFIX = "|cFF4AA3FFQuestPing:|r"

-- Addon comms prefix (keep short)
local COMM_PREFIX = "QP_S1"

-- Fallback version (kept in sync with QuestPing.toc)
local ADDON_VERSION = "0.1.0"

-- Broadcast throttling + staleness window
local PARTY_SEND_THROTTLE = 2.0
local PARTY_STALE_AFTER = 20

local function dprint(...)
  if state.debug then
    print(PREFIX, ...)
  end
end

-- ------------------------------------------------------------
-- Safe execution helpers (so /qp status never blocks submission)
-- ------------------------------------------------------------

local function ErrString(e)
  if e == nil then return "nil" end
  return tostring(e)
end

local function Traceback(err)
  if debugstack then
    return ErrString(err) .. "\n\n" .. debugstack(2, 40, 40)
  end
  if debug and debug.traceback then
    return debug.traceback(ErrString(err), 2)
  end
  return ErrString(err)
end

local StatusPopup

local function EnsureStatusPopup()
  if StatusPopup then return end

  local frame = CreateFrame("Frame", "QuestPingStatusPopup", UIParent, "BackdropTemplate")
  frame:SetSize(680, 320)
  frame:SetPoint("CENTER")
  frame:SetFrameStrata("DIALOG")
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", frame.StopMovingOrSizing)

  frame:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 }
  })
  frame:SetBackdropColor(0, 0, 0, 0.9)

  local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 12, -10)
  title:SetText("QuestPing — /qp status (copy/paste)")

  local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", -4, -4)

  local hint = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  hint:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
  hint:SetText("Click inside, Ctrl/Cmd+A then Ctrl/Cmd+C. Esc closes. Enter clears focus.")

  local scroll = CreateFrame("ScrollFrame", nil, frame, "UIPanelScrollFrameTemplate")
  scroll:SetPoint("TOPLEFT", 12, -60)
  scroll:SetPoint("BOTTOMRIGHT", -32, 12)

  local edit = CreateFrame("EditBox", nil, scroll)
  edit:SetMultiLine(true)
  edit:SetAutoFocus(false)
  edit:SetFontObject("ChatFontNormal")
  edit:SetWidth(620)

  edit:SetScript("OnEscapePressed", function() frame:Hide() end)
  edit:SetScript("OnMouseDown", function(self) self:SetFocus(); self:HighlightText() end)
  edit:SetScript("OnEnterPressed", function(self) self:ClearFocus() end)

  scroll:SetScrollChild(edit)
  frame.editBox = edit

  frame:HookScript("OnHide", function()
    if frame.editBox then
      frame.editBox:ClearFocus()
      frame.editBox:HighlightText(0, 0)
    end
  end)

  frame:Hide()
  StatusPopup = frame
end

local function ShowStatusPopup(text)
  EnsureStatusPopup()
  StatusPopup.editBox:SetText(text or "")
  StatusPopup:Show()
  StatusPopup.editBox:HighlightText(0, 0)
end

local function RunSafely(label, fn)
  local function handler(err)
    local msg = ("%s: %s"):format(label or "error", Traceback(err))
    state.lastError = msg
    print(PREFIX .. " ERROR: " .. (label or "error") .. " (see popup)")
    return msg
  end
  local ok, res = xpcall(fn, handler)
  if not ok then
    ShowStatusPopup("QuestPing encountered an error.\n\n" .. ErrString(res))
  end
  return ok, res
end

-- ------------------------------------------------------------
-- Map helpers
-- ------------------------------------------------------------

local function GetMapInfoSafe(mapID)
  if not mapID then return nil end
  if not (C_Map and C_Map.GetMapInfo) then return nil end
  return C_Map.GetMapInfo(mapID)
end

local function MapInfoLine(mapID)
  if not mapID then return "(nil)" end
  local info = GetMapInfoSafe(mapID)
  if not info then return ("map=%d (no mapinfo)"):format(mapID) end
  return ("map=%d name=%s type=%s parent=%d continent=%d"):format(
    mapID,
    tostring(info.name or "?"),
    tostring(info.mapType),
    tonumber(info.parentMapID or 0),
    tonumber(info.continentID or 0)
  )
end

local function IsInstanceLikeMap(mapID)
  local info = GetMapInfoSafe(mapID)
  if not info then return false end
  local t = info.mapType
  return t == Enum.UIMapType.Dungeon
      or t == Enum.UIMapType.Raid
      or t == Enum.UIMapType.Scenario
      or t == Enum.UIMapType.MicroDungeon
end

local function IsAncestorMap(ancestorMapID, childMapID, maxDepth)
  if not (ancestorMapID and childMapID) then return false end
  if ancestorMapID == childMapID then return true end
  local cur = childMapID
  local depth = 0
  while cur and depth < (maxDepth or 10) do
    local info = GetMapInfoSafe(cur)
    if not info or not info.parentMapID or info.parentMapID == 0 then
      return false
    end
    if info.parentMapID == ancestorMapID then
      return true
    end
    cur = info.parentMapID
    depth = depth + 1
  end
  return false
end

local function GetParentChainIncludingSelf(mapID, maxDepth)
  local chain = {}
  local cur = mapID
  local depth = 0
  while cur and depth < (maxDepth or 10) do
    table.insert(chain, cur)
    local info = GetMapInfoSafe(cur)
    if not info or not info.parentMapID or info.parentMapID == 0 then
      break
    end
    cur = info.parentMapID
    depth = depth + 1
  end
  return chain
end

local function IsInPlayerAncestryChain(candidateMapID, playerMapID)
  return candidateMapID and playerMapID and (candidateMapID == playerMapID or IsAncestorMap(candidateMapID, playerMapID, 10))
end

local function FormatChain(chain)
  if not chain or #chain == 0 then return "(empty)" end
  local parts = {}
  for i, id in ipairs(chain) do
    parts[#parts+1] = tostring(id)
    if i >= 10 then break end
  end
  return table.concat(parts, " -> ")
end

local function IsAbstractMap(mapID)
  local info = GetMapInfoSafe(mapID)
  if not info then return false end
  local t = info.mapType
  return t == Enum.UIMapType.World or t == Enum.UIMapType.Continent
end

-- Forward declaration; ConvertMapPos is defined later.
function ConvertMapPos(fromMapID, fromX, fromY, toMapID) return nil end

local function FirstConvertibleTargetInPlayerChain(fromMapID, fromX, fromY, playerMapID)
  if not (fromMapID and fromX and fromY and playerMapID) then return nil end
  local chain = GetParentChainIncludingSelf(playerMapID, 10)
  for _, targetMap in ipairs(chain) do
    local cx, cy = ConvertMapPos(fromMapID, fromX, fromY, targetMap)
    if cx and cy then
      return targetMap, cx, cy
    end
  end
  return nil
end

-- ------------------------------------------------------------
-- TomTom helpers
-- ------------------------------------------------------------

local function TomTomAvailable()
  return TomTom and TomTom.AddWaypoint
end

local function WarnTomTomMissingOnce()
  if state.tomtomMissingWarned then return end
  state.tomtomMissingWarned = true
  print(PREFIX .. " TomTom is not installed. Install it to enable quest waypoints.")
end

local function IsTomTomInstalled()
  if C_AddOns and C_AddOns.GetAddOnInfo then
    return C_AddOns.GetAddOnInfo("TomTom") ~= nil
  elseif GetAddOnInfo then
    return GetAddOnInfo("TomTom") ~= nil
  end
  return false
end

local function RemoveWaypoint()
  if TomTomAvailable() and state.waypoint and TomTom.RemoveWaypoint then
    TomTom:RemoveWaypoint(state.waypoint)
  end
  state.waypoint = nil
  state.lastMapID, state.lastX, state.lastY = nil, nil, nil
  state.lastSource = nil
  state.lastPOIMapUsed = nil
end

local function ClearTrackingState()
  state.pending = nil
  state.retryCount = 0
  state.retryTimerActive = false
  state.lastDecision = nil

  state.lastNWConvertFailed = nil
  state.lastNWRejected = nil
  state.lastNWConvertedX, state.lastNWConvertedY = nil, nil
  state.lastNWOffMap = nil
  state.lastNWConvertibleToPlayer = nil
  state.lastNWConvertedTarget = nil

  state.lastPOIOffMap = nil
  state.lastPOIConvertibleToPlayer = nil
  state.lastPOIConvertedX, state.lastPOIConvertedY = nil, nil
  state.lastPOIConvertedTarget = nil
  state.lastPOIRejectReason = nil

  state.lastUWOffMap = nil
  state.lastUWConvertibleToPlayer = nil
  state.lastUWConvertedTarget = nil
  state.lastUWConvertedX, state.lastUWConvertedY = nil, nil
  state.lastUWRejectReason = nil

  state.lastSTPinOffMap = nil
  state.lastSTPinConvertibleToPlayer = nil
  state.lastSTPinConvertedTarget = nil
  state.lastSTPinConvertedX, state.lastSTPinConvertedY = nil, nil
  state.lastSTPinRejectReason = nil

  state.externalTarget = nil
  state.partySelected = nil

  RemoveWaypoint()
end

-- ------------------------------------------------------------
-- Quest helpers
-- ------------------------------------------------------------

local function GetQuestTitle(questID)
  return (C_QuestLog and C_QuestLog.GetTitleForQuestID and C_QuestLog.GetTitleForQuestID(questID))
    or ("Quest " .. tostring(questID))
end

local function GetQuestWaypoint(questID)
  if not questID or questID == 0 then return nil end
  if C_QuestLog and C_QuestLog.GetNextWaypoint then
    local mapID, x, y = C_QuestLog.GetNextWaypoint(questID)
    if mapID and x and y then
      return mapID, x, y
    end
  end
  return nil
end

-- ------------------------------------------------------------
-- POI fallback helpers
-- ------------------------------------------------------------

local function GetQuestsOnMapSafe(uiMapID)
  if not uiMapID then return nil end
  if not (C_QuestLog and C_QuestLog.GetQuestsOnMap) then return nil end
  return C_QuestLog.GetQuestsOnMap(uiMapID)
end

local function FindSinglePOIForQuestOnMap(questID, uiMapID)
  local list = GetQuestsOnMapSafe(uiMapID)
  if not list then return nil end

  local foundX, foundY
  local count = 0
  for _, info in ipairs(list) do
    if info and info.questID == questID and info.x and info.y then
      count = count + 1
      foundX, foundY = info.x, info.y
      if count > 1 then
        return nil
      end
    end
  end

  if count == 1 and foundX and foundY then
    return uiMapID, foundX, foundY
  end
  return nil
end

local function GetParentMapChain(uiMapID, maxDepth)
  local out = {}
  local cur = uiMapID
  local depth = 0
  while cur and depth < (maxDepth or 4) do
    local info = GetMapInfoSafe(cur)
    if not info or not info.parentMapID or info.parentMapID == 0 then
      break
    end
    table.insert(out, info.parentMapID)
    cur = info.parentMapID
    depth = depth + 1
  end
  return out
end

local function GetQuestPOIWaypointBestEffort(questID)
  if not questID or questID == 0 then return nil end
  if not (C_Map and C_Map.GetBestMapForUnit) then return nil end

  local tried = {}
  local function tryMap(mapID)
    if not mapID or tried[mapID] then return nil end
    tried[mapID] = true
    local m,x,y = FindSinglePOIForQuestOnMap(questID, mapID)
    if m and x and y then return m,x,y end
    return nil
  end

  local playerMap = C_Map.GetBestMapForUnit("player")
  local questPOIMap = (C_QuestLog and C_QuestLog.GetMapForQuestPOIs and C_QuestLog.GetMapForQuestPOIs()) or nil

  local m,x,y = tryMap(playerMap)
  if m then return m,x,y end

  m,x,y = tryMap(questPOIMap)
  if m then return m,x,y end

  if playerMap then
    for _, pm in ipairs(GetParentMapChain(playerMap, 4)) do
      m,x,y = tryMap(pm)
      if m then return m,x,y end
    end
  end

  if questPOIMap then
    for _, pm in ipairs(GetParentMapChain(questPOIMap, 4)) do
      m,x,y = tryMap(pm)
      if m then return m,x,y end
    end
  end

  return nil
end

-- ------------------------------------------------------------
-- World-space conversion (handles 12.x signature)
-- ------------------------------------------------------------

local function GetWorldFromMapPos(fromMapID, fromX, fromY)
  if not (C_Map and C_Map.GetWorldPosFromMapPos) then return nil end
  if not (fromMapID and fromX and fromY) then return nil end

  local fromPos = CreateVector2D(fromX, fromY)
  local a, b = C_Map.GetWorldPosFromMapPos(fromMapID, fromPos)
  if b ~= nil then
    return a, b
  end
  return nil, a
end

function ConvertMapPos(fromMapID, fromX, fromY, toMapID)
  if not (C_Map and C_Map.GetWorldPosFromMapPos and C_Map.GetMapPosFromWorldPos) then
    return nil
  end
  if not (fromMapID and fromX and fromY and toMapID) then
    return nil
  end

  local continentID, worldPos = GetWorldFromMapPos(fromMapID, fromX, fromY)
  if not worldPos then return nil end

  if not continentID then
    local info = GetMapInfoSafe(toMapID)
    if info and info.continentID and info.continentID ~= 0 then
      continentID = info.continentID
    end
  end
  if not continentID then return nil end

  local uiMapID, mapPos = C_Map.GetMapPosFromWorldPos(continentID, worldPos, toMapID)
  if mapPos and mapPos.x and mapPos.y then
    return mapPos.x, mapPos.y
  end
  if type(uiMapID) == "table" and uiMapID.x and uiMapID.y then
    return uiMapID.x, uiMapID.y
  end
  return nil
end

-- ------------------------------------------------------------
-- Waypoint application
-- ------------------------------------------------------------

local function ApplyPendingIfPossible()
  if not state.pending then return end
  if not TomTomAvailable() then return end

  local p = state.pending
  state.pending = nil

  if state.lastMapID == p.mapID and state.lastX == p.x and state.lastY == p.y then
    return
  end

  RemoveWaypoint()
  state.lastSource = p.source
  state.lastPOIMapUsed = p.poiMapUsed

  state.waypoint = TomTom:AddWaypoint(p.mapID, p.x, p.y, {
    title = p.title,
    persistent = false,
    minimap = true,
    world = true,
  })

  state.lastMapID, state.lastX, state.lastY = p.mapID, p.x, p.y

  if TomTom.SetCrazyArrow then
    TomTom:SetCrazyArrow(state.waypoint, 0, p.title)
  end
end

local function RequestWaypoint(mapID, x, y, questID, source, poiMapUsed)
  local title = GetQuestTitle(questID)

  -- DRY RUN: used for party sharing to compute "best destination" without placing a waypoint
  if state._dryRun then
    state._dryRunResult = {
      mapID = mapID, x = x, y = y,
      questID = questID, title = title,
      source = source, poiMapUsed = poiMapUsed,
    }
    return
  end

  state.pending = {
    mapID = mapID, x = x, y = y, questID = questID,
    title = title, source = source, poiMapUsed = poiMapUsed
  }

  if TomTomAvailable() then
    ApplyPendingIfPossible()
    return
  end

  local loaded
  if C_AddOns and C_AddOns.LoadAddOn then
    loaded = C_AddOns.LoadAddOn("TomTom")
  elseif LoadAddOn then
    loaded = LoadAddOn("TomTom")
  end

  if not loaded then
    if not IsTomTomInstalled() then
      WarnTomTomMissingOnce()
    else
      if not state.tomtomMissingWarned then
        state.tomtomMissingWarned = true
        print(PREFIX .. " TomTom is installed but could not be loaded (disabled or incompatible).")
      end
    end
  else
    ApplyPendingIfPossible()
  end
end

local function RequestWaypointCustom(mapID, x, y, title, source, poiMapUsed)
  title = title or "Waypoint"

  if state._dryRun then
    state._dryRunResult = {
      mapID = mapID, x = x, y = y,
      questID = 0, title = title,
      source = source, poiMapUsed = poiMapUsed,
    }
    return
  end

  state.pending = {
    mapID = mapID, x = x, y = y,
    questID = 0,
    title = title,
    source = source,
    poiMapUsed = poiMapUsed,
  }

  if TomTomAvailable() then
    ApplyPendingIfPossible()
    return
  end

  local loaded
  if C_AddOns and C_AddOns.LoadAddOn then
    loaded = C_AddOns.LoadAddOn("TomTom")
  elseif LoadAddOn then
    loaded = LoadAddOn("TomTom")
  end

  if not loaded then
    if not IsTomTomInstalled() then
      WarnTomTomMissingOnce()
    else
      if not state.tomtomMissingWarned then
        state.tomtomMissingWarned = true
        print(PREFIX .. " TomTom is installed but could not be loaded (disabled or incompatible).")
      end
    end
  else
    ApplyPendingIfPossible()
  end
end

-- ------------------------------------------------------------
-- Travel-smart resolution logic
-- ------------------------------------------------------------

local function ResetTravelDecisionDiagnostics()
  state.lastNWConvertFailed = nil
  state.lastNWRejected = nil
  state.lastNWConvertedX, state.lastNWConvertedY = nil, nil
  state.lastNWOffMap = nil
  state.lastNWConvertibleToPlayer = nil
  state.lastNWConvertedTarget = nil

  state.lastPOIOffMap = nil
  state.lastPOIConvertibleToPlayer = nil
  state.lastPOIConvertedX, state.lastPOIConvertedY = nil, nil
  state.lastPOIConvertedTarget = nil
  state.lastPOIRejectReason = nil

  state.lastUWOffMap = nil
  state.lastUWConvertibleToPlayer = nil
  state.lastUWConvertedTarget = nil
  state.lastUWConvertedX, state.lastUWConvertedY = nil, nil
  state.lastUWRejectReason = nil

  state.lastSTPinOffMap = nil
  state.lastSTPinConvertibleToPlayer = nil
  state.lastSTPinConvertedTarget = nil
  state.lastSTPinConvertedX, state.lastSTPinConvertedY = nil, nil
  state.lastSTPinRejectReason = nil
end

local function ComputePOIDiagnostics(playerMap, pm, px, py)
  if not (playerMap and pm and px and py) then
    state.lastPOIOffMap = nil
    state.lastPOIConvertibleToPlayer = nil
    return
  end
  state.lastPOIOffMap = (pm ~= playerMap) and "yes" or "no"

  local tgt, cx, cy = FirstConvertibleTargetInPlayerChain(pm, px, py, playerMap)
  if tgt and cx and cy then
    state.lastPOIConvertibleToPlayer = "yes"
    state.lastPOIConvertedTarget = tgt
    state.lastPOIConvertedX, state.lastPOIConvertedY = cx, cy
  else
    state.lastPOIConvertibleToPlayer = "no"
  end
end

local function ComputeNWDiagnostics(playerMap, nm, nx, ny)
  if not (playerMap and nm and nx and ny) then
    state.lastNWOffMap = nil
    state.lastNWConvertibleToPlayer = nil
    return
  end
  state.lastNWOffMap = (nm ~= playerMap) and "yes" or "no"

  local tgt, cx, cy = FirstConvertibleTargetInPlayerChain(nm, nx, ny, playerMap)
  if tgt and cx and cy then
    state.lastNWConvertibleToPlayer = "yes"
    state.lastNWConvertedTarget = tgt
    state.lastNWConvertedX, state.lastNWConvertedY = cx, cy
  else
    state.lastNWConvertibleToPlayer = "no"
  end
end

-- ------------------------------------------------------------
-- User Waypoint helpers
-- ------------------------------------------------------------

local function GetUserWaypointSafe()
  if not (C_Map and C_Map.HasUserWaypoint and C_Map.GetUserWaypoint) then return nil end
  if not C_Map.HasUserWaypoint() then return nil end

  local uwp = C_Map.GetUserWaypoint()
  if not uwp or type(uwp) ~= "table" then return nil end
  if not uwp.uiMapID then return nil end
  if not uwp.position or not uwp.position.x or not uwp.position.y then return nil end

  return uwp.uiMapID, uwp.position.x, uwp.position.y
end

local function ComputeUWDiagnostics(playerMap, um, ux, uy)
  if not (playerMap and um and ux and uy) then
    state.lastUWOffMap = nil
    state.lastUWConvertibleToPlayer = nil
    return
  end
  state.lastUWOffMap = (um ~= playerMap) and "yes" or "no"

  local tgt, cx, cy = FirstConvertibleTargetInPlayerChain(um, ux, uy, playerMap)
  if tgt and cx and cy then
    state.lastUWConvertibleToPlayer = "yes"
    state.lastUWConvertedTarget = tgt
    state.lastUWConvertedX, state.lastUWConvertedY = cx, cy
  else
    state.lastUWConvertibleToPlayer = "no"
  end
end

-- ------------------------------------------------------------
-- Supertracked pin helpers
-- ------------------------------------------------------------

local function ComputeSTPinDiagnostics(playerMap, pm, px, py)
  if not (playerMap and pm and px and py) then
    state.lastSTPinOffMap = nil
    state.lastSTPinConvertibleToPlayer = nil
    return
  end
  state.lastSTPinOffMap = (pm ~= playerMap) and "yes" or "no"

  local tgt, cx, cy = FirstConvertibleTargetInPlayerChain(pm, px, py, playerMap)
  if tgt and cx and cy then
    state.lastSTPinConvertibleToPlayer = "yes"
    state.lastSTPinConvertedTarget = tgt
    state.lastSTPinConvertedX, state.lastSTPinConvertedY = cx, cy
  else
    state.lastSTPinConvertibleToPlayer = "no"
  end
end

local function UseNextWaypoint(playerMap, questID, nm, nx, ny)
  if playerMap and nm ~= playerMap then
    if state.lastNWConvertibleToPlayer == "yes" and state.lastNWConvertedTarget and state.lastNWConvertedX and state.lastNWConvertedY then
      state.lastDecision = ("Using NextWaypoint (converted -> player chain %d)"):format(state.lastNWConvertedTarget)
      RequestWaypoint(state.lastNWConvertedTarget, state.lastNWConvertedX, state.lastNWConvertedY, questID, "NextWaypointConverted")
      return true
    end

    state.lastNWConvertFailed = "NextWaypoint not convertible to player chain"

    if IsInPlayerAncestryChain(nm, playerMap) and (not IsInstanceLikeMap(nm)) then
      state.lastDecision = "Using NextWaypoint (ancestor-layer)"
      RequestWaypoint(nm, nx, ny, questID, "NextWaypointAncestor")
      return true
    end

    state.lastDecision = "NextWaypoint off-map; rejected (not in player ancestry chain)"
    state.lastNWRejected = "NW map not in player ancestry chain"
    return false
  end

  state.lastDecision = "Using NextWaypoint"
  RequestWaypoint(nm, nx, ny, questID, "NextWaypoint")
  return true
end

local function UsePOI(playerMap, questID, pm, px, py)
  if playerMap and pm ~= playerMap then
    if state.lastPOIConvertibleToPlayer == "yes" and state.lastPOIConvertedTarget and state.lastPOIConvertedX and state.lastPOIConvertedY then
      state.lastDecision = ("NextWaypoint nil/unsuitable; using POI (converted -> player chain %d)"):format(state.lastPOIConvertedTarget)
      RequestWaypoint(state.lastPOIConvertedTarget, state.lastPOIConvertedX, state.lastPOIConvertedY, questID, "POIConverted", pm)
      return true
    end
    if IsAncestorMap(pm, playerMap, 10) and (not IsInstanceLikeMap(pm)) and (not IsInstanceLikeMap(playerMap)) then
      state.lastDecision = "NextWaypoint nil/unsuitable; using POI (ancestor-layer)"
      RequestWaypoint(pm, px, py, questID, "POIAncestor", pm)
      return true
    end
    state.lastPOIRejectReason = "POI not convertible to player chain and not safe ancestor"
    return false
  end

  state.lastDecision = "NextWaypoint nil/unsuitable; using POI"
  RequestWaypoint(pm, px, py, questID, "POI", pm)
  return true
end

local function UseUserWaypoint(playerMap, um, ux, uy)
  if playerMap and um ~= playerMap then
    if state.lastUWConvertibleToPlayer == "yes"
      and state.lastUWConvertedTarget
      and state.lastUWConvertedX and state.lastUWConvertedY
    then
      state.lastDecision = ("Using UserWaypoint (converted -> player chain %d)"):format(state.lastUWConvertedTarget)
      RequestWaypointCustom(state.lastUWConvertedTarget, state.lastUWConvertedX, state.lastUWConvertedY, "Map Pin", "UserWaypointConverted")
      return true
    end

    if IsInPlayerAncestryChain(um, playerMap) and (not IsInstanceLikeMap(um)) then
      state.lastDecision = "Using UserWaypoint (ancestor-layer)"
      RequestWaypointCustom(um, ux, uy, "Map Pin", "UserWaypointAncestor")
      return true
    end

    state.lastUWRejectReason = "UserWaypoint off-map; not convertible to player chain and not safe ancestor"
    return false
  end

  state.lastDecision = "Using UserWaypoint"
  RequestWaypointCustom(um, ux, uy, "Map Pin", "UserWaypoint")
  return true
end

local function ExtractXY(pos)
  if not pos then return nil end
  if type(pos) == "table" then
    if pos.x and pos.y then return pos.x, pos.y end
    if pos[1] and pos[2] then return pos[1], pos[2] end
  end
  return nil
end

local function GetSuperTrackedPinPosBestEffort()
  if not (C_SuperTrack and C_SuperTrack.GetSuperTrackedMapPin) then return nil end
  local pin = C_SuperTrack.GetSuperTrackedMapPin()
  if type(pin) ~= "table" then return nil end

  local mapID = pin.uiMapID or pin.mapID

  local x, y
  x, y = ExtractXY(pin.position)
  if not x then x, y = ExtractXY(pin.normalizedPosition) end

  if (not x) and type(pin.GetPosition) == "function" then
    local ok, p = pcall(function() return pin:GetPosition() end)
    if ok then
      x, y = ExtractXY(p)
    end
  end

  if (not mapID) and type(pin.GetMap) == "function" then
    local ok, m = pcall(function() return pin:GetMap() end)
    if ok then mapID = m end
  end

  if mapID and x and y then
    return mapID, x, y
  end
  return nil
end

local function UseSuperTrackedPin(playerMap, pm, px, py)
  if playerMap and pm ~= playerMap then
    if state.lastSTPinConvertibleToPlayer == "yes"
      and state.lastSTPinConvertedTarget
      and state.lastSTPinConvertedX and state.lastSTPinConvertedY
    then
      state.lastDecision = ("Using SuperTrackedPin (converted -> player chain %d)"):format(state.lastSTPinConvertedTarget)
      RequestWaypointCustom(state.lastSTPinConvertedTarget, state.lastSTPinConvertedX, state.lastSTPinConvertedY, "SuperTracked Pin", "SuperTrackedPinConverted")
      return true
    end

    if IsInPlayerAncestryChain(pm, playerMap) and (not IsInstanceLikeMap(pm)) then
      state.lastDecision = "Using SuperTrackedPin (ancestor-layer)"
      RequestWaypointCustom(pm, px, py, "SuperTracked Pin", "SuperTrackedPinAncestor")
      return true
    end

    state.lastSTPinRejectReason = "SuperTrackedPin off-map; not convertible to player chain and not safe ancestor"
    return false
  end

  state.lastDecision = "Using SuperTrackedPin"
  RequestWaypointCustom(pm, px, py, "SuperTracked Pin", "SuperTrackedPin")
  return true
end

-- ------------------------------------------------------------
-- Selection resolution (the important part)
-- ------------------------------------------------------------

local function GetSuperTrackingSelection()
  local qid = (C_SuperTrack and C_SuperTrack.GetSuperTrackedQuestID and C_SuperTrack.GetSuperTrackedQuestID()) or 0
  if qid and qid ~= 0 then
    return "quest", qid
  end

  if C_SuperTrack and C_SuperTrack.IsSuperTrackingUserWaypoint and C_SuperTrack.IsSuperTrackingUserWaypoint() then
    local um, ux, uy = GetUserWaypointSafe()
    if um and ux and uy then
      return "userwaypoint", um, ux, uy
    end
  end

  local pm, px, py = GetSuperTrackedPinPosBestEffort()
  if pm and px and py then
    return "mapPin", pm, px, py
  end

  return nil
end

-- ------------------------------------------------------------
-- Quest resolution (TravelSmart)
-- ------------------------------------------------------------

local function TryResolveAndSendWaypoint(questID)
  ResetTravelDecisionDiagnostics()

  local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
  local nm,nx,ny = GetQuestWaypoint(questID)
  local pm,px,py = GetQuestPOIWaypointBestEffort(questID)

  if playerMap and nm and nx and ny then
    ComputeNWDiagnostics(playerMap, nm, nx, ny)
  end
  if playerMap and pm and px and py then
    ComputePOIDiagnostics(playerMap, pm, px, py)
  end

  if nm and nx and ny then
    local nwOffMap = playerMap and (nm ~= playerMap)
    local nwConvertible = (state.lastNWConvertibleToPlayer == "yes")
    local poiExists = (pm and px and py) ~= nil

    if nwOffMap and poiExists then
      local poiConvertible = (state.lastPOIConvertibleToPlayer == "yes")

      local nwConvertedTarget = state.lastNWConvertedTarget
      local nwConvertsToAbstractOnly = false
      if nwConvertible and nwConvertedTarget then
        nwConvertsToAbstractOnly = IsAbstractMap(nwConvertedTarget)
      else
        nwConvertsToAbstractOnly = true
      end

      local poiConvertedTarget = state.lastPOIConvertedTarget
      local poiIsClearlyMoreLocal =
        poiConvertible and poiConvertedTarget and (not IsAbstractMap(poiConvertedTarget)) and nwConvertsToAbstractOnly

      local shouldPreferPOI =
        ((not nwConvertible) or nwConvertsToAbstractOnly)
        and
        (poiConvertible or (playerMap and IsAncestorMap(pm, playerMap, 10) and (not IsInstanceLikeMap(pm)) and (not IsInstanceLikeMap(playerMap))))
        and
        (poiIsClearlyMoreLocal or (not nwConvertible) or nwConvertsToAbstractOnly)

      if shouldPreferPOI then
        state.lastDecision = "TravelSmart: Prefer POI over NextWaypoint (NW not locally usable)"
        if UsePOI(playerMap, questID, pm, px, py) then
          return true
        end
        state.lastDecision = "TravelSmart: POI preferred but unusable; falling back to NextWaypoint"
      end
    end

    return UseNextWaypoint(playerMap, questID, nm, nx, ny)
  end

  if pm and px and py then
    return UsePOI(playerMap, questID, pm, px, py)
  end

  state.lastDecision = "NextWaypoint nil; POI missing/ambiguous"
  return false
end

-- ------------------------------------------------------------
-- Retry logic (quests only)
-- ------------------------------------------------------------

local function ScheduleRetry()
  if state.retryTimerActive then return end
  state.retryTimerActive = true

  C_Timer.After(0.75, function()
    state.retryTimerActive = false
    if not state.questID or state.questID == 0 then
      state.retryCount = 0
      return
    end
    if TryResolveAndSendWaypoint(state.questID) then
      state.retryCount = 0
      return
    end
    state.retryCount = (state.retryCount or 0) + 1
    if state.retryCount <= 8 then
      ScheduleRetry()
    else
      state.retryCount = 0
      dprint("Retries exhausted; no exposed waypoint (and POI was missing/ambiguous/unsafe).")
    end
  end)
end

-- ------------------------------------------------------------
-- Party sharing: helpers + UI
-- ------------------------------------------------------------

local function PlayerFullName()
  local n, r = UnitName("player")
  if r and r ~= "" then return n .. "-" .. r end
  return n
end

local function InPartyChannel()
  if IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then return "INSTANCE_CHAT" end
  return "PARTY"
end

local function CommRegister()
  if C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix then
    C_ChatInfo.RegisterAddonMessagePrefix(COMM_PREFIX)
  end
end

local function Pack(fields)
  return table.concat(fields, "|")
end

local function UnpackMsg(msg)
  local t = {}
  for part in string.gmatch(msg or "", "([^|]+)") do
    t[#t+1] = part
  end
  return t
end

local function DryRunResolveCurrentSelection()
  state._dryRun = true
  state._dryRunResult = nil

  local mode, a, b, c = GetSuperTrackingSelection()
  if mode == "quest" then
    TryResolveAndSendWaypoint(a)
  elseif mode == "userwaypoint" then
    local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
    if playerMap then ComputeUWDiagnostics(playerMap, a, b, c) end
    UseUserWaypoint(playerMap, a, b, c)
  elseif mode == "mapPin" then
    local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
    if playerMap then ComputeSTPinDiagnostics(playerMap, a, b, c) end
    UseSuperTrackedPin(playerMap, a, b, c)
  end

  state._dryRun = false
  return state._dryRunResult
end

local function PartySendMyStatus(force)
  if not state.partyShareEnabled then return end
  if not IsInGroup() then return end
  if not (C_ChatInfo and C_ChatInfo.SendAddonMessage) then return end

  local now = GetTime()
  if not force and (now - (state.partyLastSendAt or 0)) < PARTY_SEND_THROTTLE then
    return
  end
  state.partyLastSendAt = now

  local r = DryRunResolveCurrentSelection()
  if not r or not r.mapID or not r.x or not r.y then
    local payload = Pack({ "Q", "0", "NONE", "0", "0", "0", tostring(now) })
    C_ChatInfo.SendAddonMessage(COMM_PREFIX, payload, InPartyChannel())
    return
  end

  local qid = r.questID or 0
  local title = (r.title or "")
  title = title:gsub("|", "/")

  local payload = Pack({
    "Q",
    tostring(qid),
    title,
    tostring(r.mapID or 0),
    tostring(r.x or 0),
    tostring(r.y or 0),
    tostring(now),
  })

  C_ChatInfo.SendAddonMessage(COMM_PREFIX, payload, InPartyChannel())
end

-- -------------------------
-- Party Panel UI
-- -------------------------

local PartyPanel
local function PartyPanel_Refresh() end
local function PartyPanel_MaybeShow() end

local function PartyPanel_SetMinimized(minimized)
  if not PartyPanel then return end
  state.partyPanelMinimized = minimized and true or false

  if PartyPanel.minBtn and PartyPanel.minBtn.text then
    PartyPanel.minBtn.text:SetText(state.partyPanelMinimized and "+" or "-")
  end

  if state.partyPanelMinimized then
    PartyPanel:SetSize(34, 34)

    if PartyPanel.title then PartyPanel.title:Hide() end
    if PartyPanel.hint then PartyPanel.hint:Hide() end
    if PartyPanel.content then PartyPanel.content:Hide() end

    if PartyPanel.rows then
      for _, r in ipairs(PartyPanel.rows) do
        r:Hide()
      end
    end
  else
    PartyPanel:SetSize(360, 230)

    if PartyPanel.title then PartyPanel.title:Show() end
    if PartyPanel.hint then PartyPanel.hint:Show() end
    if PartyPanel.content then PartyPanel.content:Show() end
  end

  PartyPanel_Refresh()
end

local function PartyPanel_ApplyGroupRule()
  if not IsInGroup() then
    if PartyPanel then PartyPanel:Hide() end
    return
  end
  if IsInRaid() then
    PartyPanel_SetMinimized(true)
  else
    PartyPanel_SetMinimized(false)
  end
end

local function PartyPanel_Create()
  if PartyPanel then return end

  local frame = CreateFrame("Frame", "QuestPingPartyPanel", UIParent, "BackdropTemplate")
  frame:SetSize(360, 230)
  frame:SetPoint("CENTER", UIParent, "CENTER", 420, 0)
  frame:SetFrameStrata("DIALOG")
  frame:SetMovable(true)
  frame:EnableMouse(true)
  frame:RegisterForDrag("LeftButton")
  frame:SetScript("OnDragStart", frame.StartMoving)
  frame:SetScript("OnDragStop", frame.StopMovingOrSizing)

  frame:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 16,
    insets = { left = 4, right = 4, top = 4, bottom = 4 }
  })
  frame:SetBackdropColor(0, 0, 0, 0.85)

  local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", 12, -10)
  title:SetText("QuestPing — Party Quests")
  frame.title = title

  local hint = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  hint:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -4)
  hint:SetText("Click a member to track their destination. /qp party clear to return.")
  frame.hint = hint

  local minBtn = CreateFrame("Button", nil, frame, "BackdropTemplate")
  minBtn:SetSize(18, 18)
  minBtn:SetPoint("TOPRIGHT", -6, -4)
  minBtn:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 12,
    insets = { left = 2, right = 2, top = 2, bottom = 2 }
  })
  minBtn:SetBackdropColor(0, 0, 0, 0.6)

  local t = minBtn:CreateFontString(nil, "OVERLAY", "GameFontNormal")
  t:SetPoint("CENTER", 0, 0)
  t:SetText("-")
  minBtn.text = t
  minBtn:SetScript("OnClick", function()
    PartyPanel_SetMinimized(not state.partyPanelMinimized)
  end)
  frame.minBtn = minBtn

  local content = CreateFrame("Frame", nil, frame)
  content:SetPoint("TOPLEFT", 12, -58)
  content:SetPoint("BOTTOMRIGHT", -12, 12)
  frame.content = content

  frame.rows = {}

  frame:Hide()
  PartyPanel = frame
end

local function PartyPanel_GetOrCreateRow(i)
  local rows = PartyPanel.rows
  if rows[i] then return rows[i] end

  local row = CreateFrame("Button", nil, PartyPanel.content, "BackdropTemplate")
  row:SetHeight(30)
  row:SetPoint("TOPLEFT", 0, -(i-1)*32)
  row:SetPoint("TOPRIGHT", 0, -(i-1)*32)

  row:SetBackdrop({
    bgFile = "Interface/Tooltips/UI-Tooltip-Background",
    edgeFile = "Interface/Tooltips/UI-Tooltip-Border",
    tile = true, tileSize = 16, edgeSize = 12,
    insets = { left = 3, right = 3, top = 3, bottom = 3 }
  })
  row:SetBackdropColor(0.12, 0.12, 0.12, 0.35)

  row.text = row:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  row.text:SetPoint("LEFT", 8, 0)
  row.text:SetJustifyH("LEFT")

  row.status = row:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  row.status:SetPoint("RIGHT", -8, 0)
  row.status:SetJustifyH("RIGHT")

  row:SetScript("OnClick", function()
    if not row.data then return end
    if row.data.questID == 0 or row.data.mapID == 0 or row.data.x == 0 or row.data.y == 0 then return end

    state.partySelected = row.data.sender
    state.externalTarget = {
      sender = row.data.sender,
      questID = row.data.questID,
      title = row.data.title,
      mapID = row.data.mapID,
      x = row.data.x,
      y = row.data.y,
      ts = row.data.ts,
    }

    RunSafely("TrackPartyMember", function()
      RefreshForCurrentSelection()
    end)

    PartyPanel_Refresh()
  end)

  rows[i] = row
  return row
end

function PartyPanel_Refresh()
  if not PartyPanel then return end
  if not state.partyPanelVisible then PartyPanel:Hide(); return end

  -- In layout mode: always show (even solo)
  if state.partyPanelLayoutMode then
    PartyPanel:Show()
  else
    if not IsInGroup() then PartyPanel:Hide(); return end
    PartyPanel:Show()
  end

  -- If minimized, don't render rows; just show the button
  if state.partyPanelMinimized then
    if PartyPanel.rows then
      for _, r in ipairs(PartyPanel.rows) do r:Hide() end
    end
    return
  end

  local now = GetTime()
  local list = {}
  for _, data in pairs(state.partyData) do
    list[#list+1] = data
  end
  table.sort(list, function(a,b) return (a.sender or "") < (b.sender or "") end)

  for _, r in ipairs(PartyPanel.rows) do r:Hide() end

  local maxRows = 6
  for i = 1, math.min(#list, maxRows) do
    local data = list[i]
    local row = PartyPanel_GetOrCreateRow(i)
    row.data = data

    local stale = (now - (data.ts or 0)) > PARTY_STALE_AFTER
    local sel = (state.partySelected == data.sender)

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
    row:SetBackdropColor(sel and 0.20 or 0.12, sel and 0.20 or 0.12, sel and 0.20 or 0.12, sel and 0.65 or 0.35)
    row:Show()
  end
end

local function PartyPanel_ForceShowForLayout()
  PartyPanel_Create()
  PartyPanel:ClearAllPoints()
  PartyPanel:SetPoint("CENTER", UIParent, "CENTER", 0, 0) -- snap center so it's never "lost"
  PartyPanel:Show()
  PartyPanel_SetMinimized(false)
  PartyPanel_Refresh()
end

function PartyPanel_MaybeShow()
  if not state.partyPanelVisible then
    if PartyPanel then PartyPanel:Hide() end
    return
  end

  PartyPanel_Create()

  -- Layout mode: force show so you can move it even solo
  if state.partyPanelLayoutMode then
    PartyPanel:Show()
    if state.partyPanelMinimized == nil then
      state.partyPanelMinimized = false
    end
    PartyPanel_Refresh()
    return
  end

  -- Normal behavior: only show when grouped
  if not IsInGroup() then
    if PartyPanel then PartyPanel:Hide() end
    return
  end

  PartyPanel:Show()
  PartyPanel_ApplyGroupRule()
  PartyPanel_Refresh()
end

local function PartyOnAddonMessage(prefix, msg, channel, sender)
  if prefix ~= COMM_PREFIX then return end
  if not sender or sender == "" then return end
  sender = tostring(sender)

  if sender == PlayerFullName() then return end

  local parts = UnpackMsg(msg)
  if parts[1] ~= "Q" then return end

  local questID = tonumber(parts[2] or "0") or 0
  local title = parts[3] or ""
  local mapID = tonumber(parts[4] or "0") or 0
  local x = tonumber(parts[5] or "0") or 0
  local y = tonumber(parts[6] or "0") or 0
  local ts = tonumber(parts[7] or tostring(GetTime())) or GetTime()

  state.partyData[sender] = {
    sender = sender,
    questID = questID,
    title = title,
    mapID = mapID,
    x = x,
    y = y,
    ts = ts,
  }

  PartyPanel_MaybeShow()
end

-- ------------------------------------------------------------
-- Status building + output
-- ------------------------------------------------------------

local function BuildStatusText_Unsafe()
  local lines = {}
  local function add(s) table.insert(lines, s) end

  add("QuestPing Status")
  if state.lastDecision then add(("Decision: %s"):format(state.lastDecision)) end
  add(("PartyPanelVisible: %s | LayoutMode: %s | Minimized: %s"):format(
    tostring(state.partyPanelVisible),
    tostring(state.partyPanelLayoutMode),
    tostring(state.partyPanelMinimized)
  ))

  return table.concat(lines, "\n")
end

local function BuildStatusText()
  local ok, out = xpcall(BuildStatusText_Unsafe, function(err)
    local msg = "BuildStatusText: " .. Traceback(err)
    state.lastError = msg
    return msg
  end)
  if ok then return out end
  return "QuestPing Status\n\nERROR building status:\n" .. ErrString(out)
end

local function PrintStatus()
  local text = BuildStatusText()
  state.lastStatusText = text

  print(PREFIX .. " Status:")
  for line in string.gmatch(text, "([^\n]+)") do
    print(PREFIX .. " " .. line)
  end
  ShowStatusPopup(text)
end

-- ------------------------------------------------------------
-- Core logic (selection-driven)
-- ------------------------------------------------------------

function RefreshForCurrentSelection()
  ResetTravelDecisionDiagnostics()

  -- PARTY OVERRIDE takes priority
  if state.externalTarget and state.externalTarget.mapID and state.externalTarget.x and state.externalTarget.y then
    state.questID = 0
    state.retryCount = 0
    state.retryTimerActive = false

    local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
    local em, ex, ey = state.externalTarget.mapID, state.externalTarget.x, state.externalTarget.y

    if playerMap and em ~= playerMap then
      local tgt, cx, cy = FirstConvertibleTargetInPlayerChain(em, ex, ey, playerMap)
      if tgt and cx and cy then
        state.lastDecision = ("PartyOverride: Tracking %s (converted -> player chain %d)"):format(tostring(state.externalTarget.sender or "?"), tgt)
        RequestWaypointCustom(tgt, cx, cy,
          ("Party: %s — %s"):format(tostring(state.externalTarget.sender or "?"), tostring(state.externalTarget.title or "")),
          "PartyMemberConverted"
        )
        PartySendMyStatus(false)
        return
      end
    end

    state.lastDecision = ("PartyOverride: Tracking %s"):format(tostring(state.externalTarget.sender or "?"))
    RequestWaypointCustom(em, ex, ey,
      ("Party: %s — %s"):format(tostring(state.externalTarget.sender or "?"), tostring(state.externalTarget.title or "")),
      "PartyMember"
    )
    PartySendMyStatus(false)
    return
  end

  local mode, a, b, c = GetSuperTrackingSelection()

  if mode == "quest" then
    state.questID = a
    if TryResolveAndSendWaypoint(a) then
      state.retryCount = 0
      PartySendMyStatus(false)
      return
    end
    ScheduleRetry()
    PartySendMyStatus(false)
    return
  end

  state.questID = 0
  state.retryCount = 0
  state.retryTimerActive = false

  if mode == "userwaypoint" then
    local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
    if playerMap then ComputeUWDiagnostics(playerMap, a, b, c) end
    if UseUserWaypoint(playerMap, a, b, c) then
      PartySendMyStatus(false)
      return
    end
    RemoveWaypoint()
    PartySendMyStatus(false)
    return
  end

  if mode == "mapPin" then
    local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
    if playerMap then ComputeSTPinDiagnostics(playerMap, a, b, c) end
    if UseSuperTrackedPin(playerMap, a, b, c) then
      PartySendMyStatus(false)
      return
    end
    RemoveWaypoint()
    PartySendMyStatus(false)
    return
  end

  RemoveWaypoint()
  PartySendMyStatus(false)
end

local function OnSuperTrackingChanged()
  RefreshForCurrentSelection()
end

-- ------------------------------------------------------------
-- Events
-- ------------------------------------------------------------

f:RegisterEvent("PLAYER_LOGIN")
f:RegisterEvent("ADDON_LOADED")
f:RegisterEvent("SUPER_TRACKING_CHANGED")
f:RegisterEvent("QUEST_LOG_UPDATE")
f:RegisterEvent("QUEST_WATCH_LIST_CHANGED")
f:RegisterEvent("PLAYER_ENTERING_WORLD")
f:RegisterEvent("ZONE_CHANGED_NEW_AREA")
f:RegisterEvent("USER_WAYPOINT_UPDATED")

f:RegisterEvent("CHAT_MSG_ADDON")
f:RegisterEvent("GROUP_ROSTER_UPDATE")

f:SetScript("OnEvent", function(_, event, arg1, arg2, arg3, arg4)
  if event == "PLAYER_LOGIN" then
    CommRegister()
    PartyPanel_MaybeShow()
    RefreshForCurrentSelection()
    ApplyPendingIfPossible()
    PartySendMyStatus(true)
    -- Announce addon and version on login
  local ver = (GetAddOnMetadata and GetAddOnMetadata("QuestPing", "Version")) or ADDON_VERSION or "?"
  print(PREFIX .. " v" .. tostring(ver) .. " loaded")

  elseif event == "ADDON_LOADED" then
    if arg1 == "TomTom" then
      ApplyPendingIfPossible()
    end

  elseif event == "CHAT_MSG_ADDON" then
    local prefix, msg, channel, sender = arg1, arg2, arg3, arg4
    RunSafely("CHAT_MSG_ADDON", function()
      PartyOnAddonMessage(prefix, msg, channel, sender)
    end)

  elseif event == "GROUP_ROSTER_UPDATE" then
    PartyPanel_MaybeShow()
    PartySendMyStatus(true)

  elseif event == "SUPER_TRACKING_CHANGED" then
    OnSuperTrackingChanged()

  elseif event == "USER_WAYPOINT_UPDATED" then
    RefreshForCurrentSelection()

  elseif event == "QUEST_LOG_UPDATE" or event == "QUEST_WATCH_LIST_CHANGED" then
    RefreshForCurrentSelection()

  elseif event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
    PartyPanel_MaybeShow()
    RefreshForCurrentSelection()
    PartySendMyStatus(true)
  end
end)

-- ------------------------------------------------------------
-- Slash commands
-- ------------------------------------------------------------

SLASH_QUESTPING1 = "/qp"
SLASH_QUESTPING2 = "/questping"

SlashCmdList["QUESTPING"] = function(msg)
  RunSafely("SlashCmd", function()
    msg = (msg or ""):lower()

    if msg == "status" then
      RunSafely("status", PrintStatus)
      return
    end

    if msg == "popup" then
      ShowStatusPopup(state.lastStatusText or "QuestPing Status\n(no status captured yet)\nUse /qp status first.")
      return
    end

    if msg == "debug" then
      state.debug = not state.debug
      print(PREFIX .. " Debug " .. (state.debug and "ON" or "OFF"))
      return
    end

    if msg == "clear" then
      ClearTrackingState()
      print(PREFIX .. " Waypoint cleared.")
      return
    end

    -- NEW: /qp toggle (layout mode)
    if msg == "toggle" then
      state.partyPanelLayoutMode = not state.partyPanelLayoutMode
      state.partyPanelVisible = true

      if state.partyPanelLayoutMode then
        print(PREFIX .. " Layout mode ON: party panel forced visible for positioning.")
        PartyPanel_ForceShowForLayout()
      else
        print(PREFIX .. " Layout mode OFF: party panel follows group/raid rules.")
        PartyPanel_MaybeShow()
      end
      return
    end

    if msg == "party show" then
      state.partyPanelVisible = true
      PartyPanel_MaybeShow()
      print(PREFIX .. " Party panel shown")
      return
    end

    if msg == "party hide" then
      state.partyPanelVisible = false
      if PartyPanel then PartyPanel:Hide() end
      print(PREFIX .. " Party panel hidden")
      return
    end

    if msg == "party clear" then
      state.externalTarget = nil
      state.partySelected = nil
      print(PREFIX .. " Party override cleared (back to your tracking).")
      RefreshForCurrentSelection()
      PartyPanel_Refresh()
      return
    end

    print(PREFIX .. " Commands:")
    print("  /qp status         - Show status (chat + copyable popup)")
    print("  /qp popup          - Reopen last status popup")
    print("  /qp debug          - Toggle debug output")
    print("  /qp clear          - Remove current waypoint")
    print("  /qp toggle         - Toggle layout mode (force show party panel so you can move it)")
    print("  /qp party show|hide - Show/hide party panel")
    print("  /qp party clear    - Stop tracking a party member and return to your own tracking")
  end)
end
