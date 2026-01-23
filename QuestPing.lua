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
-- Automatically sends your supertracked quest location to TomTom (lazy-loaded)
-- Retail 12.0.0+ (Interface: 120000)
--
-- Drop-in version with:
--  - Lazy TomTom load + one-time "not installed" warning
--  - /qp status|popup|debug|clear
--  - Retry logic when GetNextWaypoint() returns nil
--  - Zone refresh events
--  - POI fallback (searches current map, quest POI map, and parent maps; unambiguous only)
--  - Clears arrow immediately when supertracked quest changes
--  - TRAVEL-SMART MODE:
--      * If NextWaypoint off-map: convert to player map when possible; else allow ancestor-layer; else reject
--      * If NextWaypoint nil: use POI only when safe (convertible or ancestor-layer)
--      * NEW: When both exist and off-map, prefer POI only when NW is not locally usable OR POI is clearly more local
--  - World-space conversion with correct 12.x GetMapPosFromWorldPos signature handling
--  - Copyable status popup (EditBox you can select/copy)
--  - EXTRA DEBUG (new): parent chains, quest POI map, supertracked pin info, objectives (best-effort)
--  - NEW DEBUG: POI conversion diagnostics (off-map + convertible + converted coords)
--  - Correctness-first: will refuse to set a waypoint when both signals are unsafe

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

  lastSource = nil,        -- "NextWaypoint" | "NextWaypointConverted" | "NextWaypointAncestor"
                           -- | "POI" | "POIConverted" | "POIAncestor" | nil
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

  -- NW conversion diagnostics (more explicit)
  lastNWOffMap = nil,
  lastNWConvertibleToPlayer = nil,
  lastNWConvertedTarget = nil, -- mapID
}

local PREFIX = "|cFF4AA3FFQuestPing:|r"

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
  -- "abstract" maps are world/continent where an arrow is usually not helpful unless it's all we have
  local info = GetMapInfoSafe(mapID)
  if not info then return false end
  local t = info.mapType
  return t == Enum.UIMapType.World or t == Enum.UIMapType.Continent
end

local function FirstConvertibleTargetInPlayerChain(fromMapID, fromX, fromY, playerMapID)
  -- Try converting into playerMap first, then up its ancestry chain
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
    return a, b -- continentID, worldPos
  end
  return nil, a -- sometimes returns only worldPos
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

-- ------------------------------------------------------------
-- Travel-smart resolution logic (refined)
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
end

local function ComputePOIDiagnostics(playerMap, pm, px, py)
  if not (playerMap and pm and px and py) then
    state.lastPOIOffMap = nil
    state.lastPOIConvertibleToPlayer = nil
    return
  end
  state.lastPOIOffMap = (pm ~= playerMap) and "yes" or "no"

  -- Try converting into playerMap (and its chain for stability)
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

local function TryResolveAndSendWaypoint(questID)
  ResetTravelDecisionDiagnostics()

  local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
  local nm,nx,ny = GetQuestWaypoint(questID)
  local pm,px,py = GetQuestPOIWaypointBestEffort(questID)

  -- Precompute diagnostics for status + decision logic
  if playerMap and nm and nx and ny then
    ComputeNWDiagnostics(playerMap, nm, nx, ny)
  end
  if playerMap and pm and px and py then
    ComputePOIDiagnostics(playerMap, pm, px, py)
  end

  -- ----------------------------------------------------------
  -- Decision rule (exact conservative rule set)
  --
  -- Prefer POI over NextWaypoint ONLY IF:
  --   1) NW is off-map AND (NW not convertible to player chain OR NW converts only to abstract maps),
  --   2) POI is unambiguous (already enforced),
  --   3) POI is convertible to player chain OR safe ancestor-layer,
  -- Otherwise:
  --   - Prefer NW (converted if possible, else ancestor-layer if safe).
  -- ----------------------------------------------------------

  if nm and nx and ny then
    local nwOffMap = playerMap and (nm ~= playerMap)
    local nwConvertible = (state.lastNWConvertibleToPlayer == "yes")
    local poiExists = (pm and px and py) ~= nil

    if nwOffMap and poiExists then
      local poiConvertible = (state.lastPOIConvertibleToPlayer == "yes")

      -- Determine if NW conversion target is "abstract" (world/continent)
      local nwConvertedTarget = state.lastNWConvertedTarget
      local nwConvertsToAbstractOnly = false
      if nwConvertible and nwConvertedTarget then
        -- If the conversion target is world/continent, that's usually less actionable than a zone-level POI conversion.
        nwConvertsToAbstractOnly = IsAbstractMap(nwConvertedTarget)
      else
        nwConvertsToAbstractOnly = true -- treat as not locally usable
      end

      -- POI is "more local" if it converts and the target is not abstract (ideally zone/area)
      local poiConvertedTarget = state.lastPOIConvertedTarget
      local poiIsClearlyMoreLocal =
        poiConvertible and poiConvertedTarget and (not IsAbstractMap(poiConvertedTarget)) and nwConvertsToAbstractOnly

      local shouldPreferPOI =
        -- NW not locally usable OR NW conversion is too abstract
        ((not nwConvertible) or nwConvertsToAbstractOnly)
        and
        -- POI provides a usable local target or at least a safe ancestor fallback
        (poiConvertible or (playerMap and IsAncestorMap(pm, playerMap, 10) and (not IsInstanceLikeMap(pm)) and (not IsInstanceLikeMap(playerMap))))
        and
        -- If NW is convertible and non-abstract, we do NOT prefer POI
        (poiIsClearlyMoreLocal or (not nwConvertible) or nwConvertsToAbstractOnly)

      if shouldPreferPOI then
        state.lastDecision = "TravelSmart: Prefer POI over NextWaypoint (NW not locally usable)"
        if UsePOI(playerMap, questID, pm, px, py) then
          return true
        end
        -- If POI fails unexpectedly, fall through to NW
        state.lastDecision = "TravelSmart: POI preferred but unusable; falling back to NextWaypoint"
      end
    end

    -- Default: use NextWaypoint
    return UseNextWaypoint(playerMap, questID, nm, nx, ny)
  end

  -- NextWaypoint is nil: POI fallback only when safe
  if pm and px and py then
    return UsePOI(playerMap, questID, pm, px, py)
  end

  state.lastDecision = "NextWaypoint nil; POI missing/ambiguous"
  return false
end

-- ------------------------------------------------------------
-- Retry logic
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
-- Extra debug probes (best-effort, never fatal)
-- ------------------------------------------------------------

local function SafeCall(label, fn)
  local ok, res = pcall(fn)
  if not ok then
    return nil, ("(%s error: %s)"):format(label, tostring(res))
  end
  return res, nil
end

-- ------------------------------------------------------------
-- Status building + output
-- ------------------------------------------------------------

local function BuildStatusText_Unsafe()
  local lines = {}
  local function add(s) table.insert(lines, s) end

  add("QuestPing Status")
  add(("Mode: %s"):format(state.lastMode or "TravelSmart"))
  if state.lastDecision then add(("Decision: %s"):format(state.lastDecision)) end

  local playerMap = (C_Map and C_Map.GetBestMapForUnit) and C_Map.GetBestMapForUnit("player") or nil
  if playerMap then
    add(("PlayerMap: %d"):format(playerMap))
    add(("PlayerMapInfo: %s"):format(MapInfoLine(playerMap)))
    local pos = (C_Map and C_Map.GetPlayerMapPosition) and C_Map.GetPlayerMapPosition(playerMap, "player") or nil
    if pos then add(("PlayerPos: %.4f, %.4f"):format(pos.x, pos.y)) else add("PlayerPos: (unavailable)") end
    add(("PlayerParentChain: %s"):format(FormatChain(GetParentChainIncludingSelf(playerMap, 10))))
  else
    add("PlayerMap: (unavailable)")
  end

  local questID = state.questID
  if not questID or questID == 0 then
    add("SuperTrackedQuest: none")
    add(("TomTom: %s"):format(TomTomAvailable() and "loaded" or (IsTomTomInstalled() and "installed-not-loaded" or "not-installed")))
    add(("Retry: %s (%d/8)"):format(state.retryTimerActive and "active" or "idle", state.retryCount or 0))
    return table.concat(lines, "\n")
  end

  add(("SuperTrackedQuestID: %d"):format(questID))
  add(("QuestTitle: %s"):format(GetQuestTitle(questID)))

  local qpm = (C_QuestLog and C_QuestLog.GetMapForQuestPOIs and C_QuestLog.GetMapForQuestPOIs()) or nil
  add(("QuestPOIMap: %s"):format(qpm and tostring(qpm) or "(nil)"))
  if qpm then add(("QuestPOIMapInfo: %s"):format(MapInfoLine(qpm))) end

  local nm,nx,ny = GetQuestWaypoint(questID)
  if nm and nx and ny then
    add(("NextWaypoint: map=%d x=%.4f y=%.4f"):format(nm, nx, ny))
    if playerMap and nm ~= playerMap then
      add(("NextWaypointOffMap: yes (playerMap=%d)"):format(playerMap))
      add(("NextWaypointConvertibleToPlayer: %s"):format(state.lastNWConvertibleToPlayer or "unknown"))
      if state.lastNWConvertedTarget and state.lastNWConvertedX and state.lastNWConvertedY then
        add(("NextWaypointConverted: map=%d x=%.4f y=%.4f"):format(state.lastNWConvertedTarget, state.lastNWConvertedX, state.lastNWConvertedY))
        add(("NextWaypointConvertedTargetInfo: %s"):format(MapInfoLine(state.lastNWConvertedTarget)))
      end
    end
  else
    add("NextWaypoint: nil nil nil")
  end
  if state.lastNWConvertFailed then add(("NextWaypointConvert: %s"):format(state.lastNWConvertFailed)) end
  if state.lastNWRejected then add(("NextWaypointRejected: %s"):format(state.lastNWRejected)) end

  local pm,px,py = GetQuestPOIWaypointBestEffort(questID)
  if pm and px and py then
    add(("POI: map=%d x=%.4f y=%.4f"):format(pm, px, py))
    add(("POIMapInfo: %s"):format(MapInfoLine(pm)))
    add(("POIParentChain: %s"):format(FormatChain(GetParentChainIncludingSelf(pm, 10))))

    if playerMap then
      add(("POIOffMap: %s"):format((pm ~= playerMap) and "yes" or "no"))
      add(("POIConvertibleToPlayer: %s"):format(state.lastPOIConvertibleToPlayer or "unknown"))
      if state.lastPOIConvertedTarget and state.lastPOIConvertedX and state.lastPOIConvertedY then
        add(("POIConverted: map=%d x=%.4f y=%.4f (from %d)"):format(state.lastPOIConvertedTarget, state.lastPOIConvertedX, state.lastPOIConvertedY, pm))
        add(("POIConvertedTargetInfo: %s"):format(MapInfoLine(state.lastPOIConvertedTarget)))
      end
      if state.lastPOIRejectReason then
        add(("POIRejectReason: %s"):format(state.lastPOIRejectReason))
      end
    end
  else
    add("POI: none (missing or ambiguous)")
  end

  if C_SuperTrack and C_SuperTrack.GetSuperTrackedMapPin then
    local pin, pinErr = SafeCall("GetSuperTrackedMapPin", function()
      return C_SuperTrack.GetSuperTrackedMapPin()
    end)
    if pinErr then
      add(("SuperTrackedMapPin: %s"):format(pinErr))
    elseif pin == nil then
      add("SuperTrackedMapPin: nil")
    else
      add(("SuperTrackedMapPin: %s"):format(type(pin) == "table" and "table" or tostring(pin)))
      if type(pin) == "table" then
        local fields = {}
        for k,v in pairs(pin) do
          fields[#fields+1] = tostring(k) .. "=" .. tostring(v)
        end
        table.sort(fields)
        add(("SuperTrackedMapPinFields: %s"):format(table.concat(fields, ", ")))
      end
    end
  else
    add("SuperTrackedMapPin: (API unavailable)")
  end

  if C_Map and C_Map.GetUserWaypoint then
    local uwp, uwpErr = SafeCall("GetUserWaypoint", function() return C_Map.GetUserWaypoint() end)
    if uwpErr then
      add(("UserWaypoint: %s"):format(uwpErr))
    elseif uwp then
      add(("UserWaypoint: %s"):format(type(uwp) == "table" and "table" or tostring(uwp)))
      if type(uwp) == "table" then
        if uwp.uiMapID then add(("UserWaypoint.uiMapID: %s"):format(tostring(uwp.uiMapID))) end
        if uwp.position and uwp.position.x and uwp.position.y then
          add(("UserWaypoint.pos: %.4f, %.4f"):format(uwp.position.x, uwp.position.y))
        end
      end
    else
      add("UserWaypoint: nil")
    end
  end

  if C_QuestLog and C_QuestLog.GetLogIndexForQuestID then
    local idx = C_QuestLog.GetLogIndexForQuestID(questID)
    add(("QuestLogIndex: %s"):format(idx and tostring(idx) or "(nil)"))
  end
  if C_QuestLog and C_QuestLog.GetQuestObjectives then
    local objs = C_QuestLog.GetQuestObjectives(questID)
    if type(objs) == "table" and #objs > 0 then
      local first = objs[1]
      if first and first.text then
        add(("Objective[1]: %s"):format(tostring(first.text)))
      end
    else
      add("Objectives: (none/unknown)")
    end
  end

  add(("TomTom: %s"):format(TomTomAvailable() and "loaded" or (IsTomTomInstalled() and "installed-not-loaded" or "not-installed")))

  if state.waypoint then
    add(("ActiveWaypoint: yes (%s)"):format(tostring(state.lastSource or "?")))
    if state.lastMapID and state.lastX and state.lastY then
      add(("ActiveCoords: map=%d x=%.4f y=%.4f"):format(state.lastMapID, state.lastX, state.lastY))
    end
    if state.lastPOIMapUsed then add(("POIMapUsed: %d"):format(state.lastPOIMapUsed)) end
  else
    add("ActiveWaypoint: no")
  end

  add(("Retry: %s (%d/8)"):format(state.retryTimerActive and "active" or "idle", state.retryCount or 0))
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
-- Core logic
-- ------------------------------------------------------------

local function RefreshForCurrentQuest()
  local questID = state.questID
  if not questID or questID == 0 then
    ClearTrackingState()
    return
  end

  if TryResolveAndSendWaypoint(questID) then
    state.retryCount = 0
    return
  end

  dprint("No exposed waypoint yet; scheduling retries. Quest:", questID)
  ScheduleRetry()
end

local function OnSuperTrackingChanged()
  local newQuestID =
    (C_SuperTrack and C_SuperTrack.GetSuperTrackedQuestID and
     C_SuperTrack.GetSuperTrackedQuestID()) or 0

  if newQuestID == state.questID then return end

  ClearTrackingState()
  state.questID = newQuestID
  RefreshForCurrentQuest()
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

f:SetScript("OnEvent", function(_, event, arg1)
  if event == "PLAYER_LOGIN" then
    OnSuperTrackingChanged()
    ApplyPendingIfPossible()

  elseif event == "ADDON_LOADED" then
    if arg1 == "TomTom" then
      dprint("TomTom loaded")
      ApplyPendingIfPossible()
    end

  elseif event == "SUPER_TRACKING_CHANGED" then
    OnSuperTrackingChanged()

  elseif event == "QUEST_LOG_UPDATE" or event == "QUEST_WATCH_LIST_CHANGED" then
    if state.questID and state.questID ~= 0 then
      RefreshForCurrentQuest()
    end

  elseif event == "PLAYER_ENTERING_WORLD" or event == "ZONE_CHANGED_NEW_AREA" then
    if state.questID and state.questID ~= 0 then
      dprint("Zone/instance transition:", event, "- refreshing quest waypoint")
      RefreshForCurrentQuest()
    end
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

    print(PREFIX .. " Commands:")
    print("  /qp status - Show status (chat + copyable popup)")
    print("  /qp popup  - Reopen last status popup")
    print("  /qp debug  - Toggle debug output")
    print("  /qp clear  - Remove current waypoint")
  end)
end
