--------------------------------------------------------------------------------
-- Spec
--
-- The specialization line on a player's tooltip.
--
-- Your own spec the client simply knows. Anybody else's it only learns through
-- an inspect: NotifyInspect asks the server, INSPECT_READY answers some time
-- later, and only then does GetInspectSpecialization say anything. So the first
-- hover of a stranger sends the request and shows no spec, and the line is
-- appended to the tooltip when the answer lands - while it is still up, if the
-- mouse has not moved on. The answer is remembered by GUID, so every hover after
-- that is a table lookup and the line is there from the start.
--
-- Three rules keep the inspect traffic polite:
--
--   * One request in flight, and at most one a second. The server quietly drops
--     inspects sent faster than it likes, and a dropped request is worse than a
--     late one because it never answers.
--   * Nothing is requested while the inspect window is open. NotifyInspect is a
--     single shared slot: asking about the player under the mouse would swap
--     the window you are reading over to them.
--   * Every INSPECT_READY is read, not only our own. Blizzard's inspect window,
--     and any other addon that inspects the group, answer the same question as a
--     side effect, and taking that answer costs nothing.
--
-- Clients without specializations (Classic Era, Anniversary) never get this far:
-- the capability check at Initialize leaves the module switched off, and no
-- inspect is ever sent on them.
--------------------------------------------------------------------------------

local addonName, PTT = ...

local Spec = {}
PTT.Spec = Spec

local Registry = PTT.Registry
local Secret = PTT.Secret

local Safe, SafeBool, Readable = Secret.Safe, Secret.SafeBool, Secret.Readable

local LABEL = "|cff949494%s|r"
local ICON = "|T%s:0|t %s"

-- A spec rarely changes, but it does change - a raider swaps for a fight. Old
-- answers are still shown, and refreshed with a new request when there is room.
local STALE_AFTER = 300
-- Long enough that a pending request which was never going to be answered
-- (the player walked out of range) stops blocking the next one.
local PENDING_TIMEOUT = 3
local REQUEST_GAP = 1

-- GetInspectSpecialization moved into C_SpecializationInfo in 12.1; the global
-- is still there on every client the TOC declares, so either will do.
local function InspectSpecAPI()
    local ns = _G.C_SpecializationInfo
    return (ns and ns.GetInspectSpecialization) or _G.GetInspectSpecialization
end

local cache = {}        -- guid -> { name, icon, at }
local cacheSize = 0
local pending           -- { guid, unit, at }
local lastRequest = -REQUEST_GAP
-- Which player's spec line a tooltip already carries, since it was last
-- cleared, so a late answer never appends a second copy.
local shown = setmetatable({}, { __mode = "k" })

local function Now()
    return Safe(_G.GetTime) or 0
end

--------------------------------------------------------------------------------
-- Reading a spec
--------------------------------------------------------------------------------

local function InfoForSpecID(specID)
    specID = Readable(specID)
    if type(specID) ~= "number" or specID <= 0 then return nil end
    local _, name, _, icon = Safe(_G.GetSpecializationInfoByID, specID)
    name, icon = Readable(name), Readable(icon)
    if type(name) ~= "string" or name == "" then return nil end
    return name, icon
end

local function OwnSpec()
    local index = Readable(Safe(_G.GetSpecialization))
    if type(index) ~= "number" or index <= 0 then return nil end
    local _, name, _, icon = Safe(_G.GetSpecializationInfo, index)
    name, icon = Readable(name), Readable(icon)
    if type(name) ~= "string" or name == "" then return nil end
    return name, icon
end

-- Drops every answer that is not merely stale but useless. Run every so often
-- rather than on a timer, so a session spent hovering a busy city does not grow
-- the table without bound and an idle one costs nothing.
local function Prune()
    local cutoff = Now() - STALE_AFTER * 6
    for guid, entry in pairs(cache) do
        if entry.at < cutoff then
            cache[guid] = nil
            cacheSize = cacheSize - 1
        end
    end
end

local function Remember(guid, name, icon)
    local entry = cache[guid]
    if not entry then
        entry = {}
        cache[guid] = entry
        cacheSize = cacheSize + 1
        if cacheSize % 256 == 0 then Prune() end
    end
    entry.name, entry.icon, entry.at = name, icon, Now()
end

--------------------------------------------------------------------------------
-- The line
--------------------------------------------------------------------------------

local function AddLine(tooltip, unit, guid, name, icon)
    if shown[tooltip] == guid then return false end
    shown[tooltip] = guid

    local text = icon and ICON:format(icon, name) or name
    local color = Secret.GetUnitColor(unit) or { r = 1, g = 1, b = 1 }
    tooltip:AddDoubleLine(LABEL:format("Spec"), text, nil, nil, nil,
        color.r, color.g, color.b)
    return true
end

--------------------------------------------------------------------------------
-- Asking
--------------------------------------------------------------------------------

local function InspectWindowOpen()
    local frame = _G.InspectFrame
    return frame and frame.IsShown and frame:IsShown() or false
end

local function Request(unit, guid)
    local now = Now()

    if pending then
        if pending.guid == guid then return end
        if now - pending.at < PENDING_TIMEOUT then return end
        pending = nil
    end
    if now - lastRequest < REQUEST_GAP then return end
    if InspectWindowOpen() then return end

    if not SafeBool(CanInspect, unit) then return end
    -- Inspect only reaches about a hundred yards. A request past that is never
    -- answered and would hold the slot until it timed out.
    if SafeBool(UnitIsVisible, unit) == false then return end
    if SafeBool(UnitIsConnected, unit) == false then return end

    if type(NotifyInspect) ~= "function" then return end
    if not pcall(NotifyInspect, unit) then return end
    pending = { guid = guid, unit = unit, at = now }
    lastRequest = now
end

--------------------------------------------------------------------------------
-- Hover
--------------------------------------------------------------------------------

local function ReadGUID(unit)
    local guid = Readable(Safe(UnitGUID, unit))
    if type(guid) ~= "string" then return nil end
    return guid
end

-- Called from Content's unit post-call, after the colours and before the target
-- line, so the two extra lines always sit in the same order.
function Spec:OnUnit(tooltip, unit)
    if not self.supported then return end
    if not SafeBool(UnitIsPlayer, unit) then return end

    local guid = ReadGUID(unit)
    if not guid then return end

    if SafeBool(UnitIsUnit, unit, "player") then
        local name, icon = OwnSpec()
        if name then AddLine(tooltip, unit, guid, name, icon) end
        return
    end

    local entry = cache[guid]
    if entry then
        AddLine(tooltip, unit, guid, entry.name, entry.icon)
        if Now() - entry.at < STALE_AFTER then return end
    end

    Request(unit, guid)
end

--------------------------------------------------------------------------------
-- Answer
--------------------------------------------------------------------------------

-- The unit tokens that can stand for the player an answer is about. Ours first;
-- the others catch answers to somebody else's request.
local CANDIDATES = { "mouseover", "target", "focus" }

local function UnitFor(guid)
    if pending and pending.guid == guid and ReadGUID(pending.unit) == guid then
        return pending.unit
    end
    for _, unit in ipairs(CANDIDATES) do
        if ReadGUID(unit) == guid then return unit end
    end
    local _, unit = Safe(_G.GameTooltip.GetUnit, _G.GameTooltip)
    if unit and ReadGUID(unit) == guid then return unit end
    return nil
end

-- A tooltip that is up and still describing this player gets the line now. Show
-- is what makes the tooltip grow to fit a line added after it was laid out.
local function Refresh(guid, entry)
    local tooltip = _G.GameTooltip
    if not tooltip or not Registry.adopted[tooltip] then return end
    if not tooltip:IsShown() then return end

    local _, unit = Safe(tooltip.GetUnit, tooltip)
    if not unit or ReadGUID(unit) ~= guid then return end

    if AddLine(tooltip, unit, guid, entry.name, entry.icon) then
        tooltip:Show()
    end
end

function Spec:OnInspectReady(guid)
    guid = Readable(guid)
    if type(guid) ~= "string" then return end

    local unit = UnitFor(guid)
    if pending and pending.guid == guid then pending = nil end
    if not unit then return end

    local name, icon = InfoForSpecID(Safe(InspectSpecAPI(), unit))
    if not name then return end

    Remember(guid, name, icon)

    if PTT.Config.enabled and PTT.Config.showSpec then
        Refresh(guid, cache[guid])
    end
end

--------------------------------------------------------------------------------
-- Wiring
--------------------------------------------------------------------------------

-- Specializations exist where the client says a warrior has more than none.
-- Era and Anniversary carry some of the functions as stubs, so their presence
-- alone proves nothing.
local function DetectSupport()
    if type(_G.GetSpecializationInfoByID) ~= "function" then return false end
    if type(InspectSpecAPI()) ~= "function" then return false end
    local count = Readable(Safe(_G.GetNumSpecializationsForClassID, 1))
    return type(count) == "number" and count > 0
end

function Spec:Initialize()
    if self.initialized then return end
    self.initialized = true

    self.supported = DetectSupport()
    if not self.supported then return end

    Registry:OnCleared(function(tooltip) shown[tooltip] = nil end)

    local frame = CreateFrame("Frame")
    frame:RegisterEvent("INSPECT_READY")
    frame:SetScript("OnEvent", function(_, _, guid) Spec:OnInspectReady(guid) end)
    self.frame = frame
end

return Spec
