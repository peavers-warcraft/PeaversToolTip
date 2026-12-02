--------------------------------------------------------------------------------
-- Spec
--
-- One line on a player's tooltip saying what they specialize in. Retail and
-- Mists name the spec ("Fire"). Forever has one spec per class, named after the
-- class, so there the line is the talent points per tree instead ("3/3/33",
-- left tree to right, as the talent window draws them).
--
-- Your own the client knows. Anyone else's needs an inspect: the first hover
-- sends one, the line is appended when INSPECT_READY answers (if the tooltip is
-- still on them), and the answer is cached by GUID for every hover after.
-- Inspects are kept polite: one in flight, one a second at most, none while the
-- inspect window is open (NotifyInspect is one shared slot), and answers to
-- other addons' inspects are reused. Era and Anniversary have neither, and the
-- module stays off there.
--------------------------------------------------------------------------------

local addonName, PTT = ...

local Spec = {}
PTT.Spec = Spec

local Registry = PTT.Registry
local Secret = PTT.Secret

local Safe, SafeBool, Readable = Secret.Safe, Secret.SafeBool, Secret.Readable

local LABEL = "|cff949494%s|r"
local ICON = "|T%s:0|t %s"

local STALE_AFTER = 300     -- seconds before a cached answer is re-requested
local PENDING_TIMEOUT = 3   -- an unanswered request stops blocking after this
local REQUEST_GAP = 1

local cache = {}        -- guid -> { text, at }
local cacheSize = 0
local pending           -- { guid, unit, at }
local lastRequest = -REQUEST_GAP
local shown = setmetatable({}, { __mode = "k" })      -- tooltip -> line record
-- Tooltip -> the player it describes, from the hover. Asking GetUnit later fails:
-- a world unit's tooltip stops naming its unit while the player is still up.
local describing = setmetatable({}, { __mode = "k" })

local function Now()
    return Safe(_G.GetTime) or 0
end

local function ReadGUID(unit)
    local guid = Readable(Safe(UnitGUID, unit))
    if type(guid) ~= "string" then return nil end
    return guid
end

--------------------------------------------------------------------------------
-- Specializations (retail, Mists)
--------------------------------------------------------------------------------

-- Moved into C_SpecializationInfo in 12.1; the global remains everywhere.
local function InspectSpecAPI()
    local ns = _G.C_SpecializationInfo
    return (ns and ns.GetInspectSpecialization) or _G.GetInspectSpecialization
end

local function SpecText(name, icon)
    name, icon = Readable(name), Readable(icon)
    if type(name) ~= "string" or name == "" then return nil end
    return icon and ICON:format(icon, name) or name
end

local SpecMode = { label = "Spec" }

function SpecMode.Own()
    local index = Readable(Safe(_G.GetSpecialization))
    if type(index) ~= "number" or index <= 0 then return nil end
    local _, name, _, icon = Safe(_G.GetSpecializationInfo, index)
    return SpecText(name, icon)
end

function SpecMode.Inspected(unit)
    if not unit then return nil end
    local specID = Readable(Safe(InspectSpecAPI(), unit))
    if type(specID) ~= "number" or specID <= 0 then return nil end
    local _, name, _, icon = Safe(_G.GetSpecializationInfoByID, specID)
    return SpecText(name, icon)
end

--------------------------------------------------------------------------------
-- Talent split (Forever)
--
-- Forever stores all three vanilla trees in one C_Traits tree per class, with
-- nothing naming a talent's tree, and position is unreliable (Priest has a
-- hidden duplicate Holy Specialization far off the tree). Node groups do it:
-- each talent sits in one group spanning exactly its tree, plus tier-gate
-- groups nested inside it. So the trees are the largest groups that share no
-- talent, ordered left to right by position. Worked out once per class.
--------------------------------------------------------------------------------

local partitions = {}   -- treeID -> { nodes, treeOf, count } or false

local function NodeInfo(configID, nodeID)
    local info = Safe(_G.C_Traits.GetNodeInfo, configID, nodeID)
    return type(info) == "table" and info or nil
end

local function BuildPartition(configID, treeID)
    local nodes = Safe(_G.C_Traits.GetTreeNodes, treeID)
    if type(nodes) ~= "table" or #nodes == 0 then return nil end

    local members, posX, groups = {}, {}, {}
    for _, nodeID in ipairs(nodes) do
        local info = NodeInfo(configID, nodeID)
        if info then
            posX[nodeID] = Readable(info.posX) or 0
            for _, groupID in ipairs(info.groupIDs or {}) do
                if not members[groupID] then
                    members[groupID] = {}
                    groups[#groups + 1] = groupID
                end
                table.insert(members[groupID], nodeID)
            end
        end
    end

    table.sort(groups, function(a, b)
        local na, nb = #members[a], #members[b]
        if na ~= nb then return na > nb end
        return a < b
    end)

    -- A group holding most of the class is not a tree, whatever else it is.
    local ceiling = #nodes * 0.6
    local owned, order = {}, {}
    for _, groupID in ipairs(groups) do
        local list = members[groupID]
        local free = #list >= 2 and #list <= ceiling
        for _, nodeID in ipairs(list) do
            if owned[nodeID] then free = false break end
        end
        if free then
            local xs = {}
            for i, nodeID in ipairs(list) do
                owned[nodeID] = true
                xs[i] = posX[nodeID]
            end
            table.sort(xs)
            order[#order + 1] = { list = list, x = xs[math.floor((#xs + 1) / 2)] }
        end
    end

    -- Vanilla has three. Anything far from that means the groups are not what
    -- this assumes, and no line beats a wrong one.
    if #order < 2 or #order > 4 then return nil end
    table.sort(order, function(a, b) return a.x < b.x end)

    local treeOf = {}
    for index, tree in ipairs(order) do
        for _, nodeID in ipairs(tree.list) do treeOf[nodeID] = index end
    end
    return { nodes = nodes, treeOf = treeOf, count = #order }
end

local function TalentSplit(configID)
    if not configID then return nil end
    local config = Safe(_G.C_Traits.GetConfigInfo, configID)
    local treeID = type(config) == "table" and type(config.treeIDs) == "table"
        and Readable(config.treeIDs[1])
    if not treeID then return nil end

    local partition = partitions[treeID]
    if partition == nil then
        partition = BuildPartition(configID, treeID) or false
        partitions[treeID] = partition
    end
    if not partition then return nil end

    local counts, total = {}, 0
    for index = 1, partition.count do counts[index] = 0 end
    for _, nodeID in ipairs(partition.nodes) do
        local index = partition.treeOf[nodeID]
        local info = index and NodeInfo(configID, nodeID)
        local ranks = info and Readable(info.ranksPurchased)
        if type(ranks) == "number" and ranks > 0 then
            counts[index] = counts[index] + ranks
            total = total + ranks
        end
    end

    -- Below level ten there is nothing to spend, and "0/0/0" is noise.
    if total == 0 then return nil end
    return table.concat(counts, "/")
end

local TalentMode = { label = "Talents" }

function TalentMode.Own()
    return TalentSplit(Readable(Safe(_G.C_ClassTalents.GetActiveConfigID)))
end

-- The inspect config is whoever INSPECT_READY just named; no unit needed.
function TalentMode.Inspected()
    local consts = _G.Constants and _G.Constants.TraitConsts
    return TalentSplit(consts and consts.INSPECT_TRAIT_CONFIG_ID)
end

--------------------------------------------------------------------------------
-- The line
--------------------------------------------------------------------------------

-- A unit tooltip is rebuilt in place while it is up, not always through
-- OnTooltipCleared, so a line counts as present only if its row still reads it.
local function LineStillThere(tooltip, record)
    if not record.row then return true end
    local name = tooltip.GetName and tooltip:GetName()
    local left = name and _G[name .. "TextLeft" .. record.row]
    if not (left and left.GetText) then return true end
    return Readable(Safe(left.GetText, left)) == record.label
end

local function AddLine(tooltip, unit, guid, text)
    local record = shown[tooltip]
    if record and record.guid == guid and LineStillThere(tooltip, record) then
        return false
    end

    local label = LABEL:format(Spec.mode.label)
    local color = Secret.GetUnitColor(unit) or { r = 1, g = 1, b = 1 }
    tooltip:AddDoubleLine(label, text, nil, nil, nil, color.r, color.g, color.b)

    record = record or {}
    record.guid, record.label = guid, label
    record.row = Readable(Safe(tooltip.NumLines, tooltip))
    shown[tooltip] = record
    return true
end

local function Remember(guid, text)
    local entry = cache[guid]
    if not entry then
        entry = {}
        cache[guid] = entry
        cacheSize = cacheSize + 1
        -- Bounded without a timer: every so often, drop long-dead answers.
        if cacheSize % 256 == 0 then
            local cutoff = Now() - STALE_AFTER * 6
            for key, old in pairs(cache) do
                if old.at < cutoff then
                    cache[key] = nil
                    cacheSize = cacheSize - 1
                end
            end
        end
    end
    entry.text, entry.at = text, Now()
end

--------------------------------------------------------------------------------
-- Asking
--------------------------------------------------------------------------------

local function Request(unit, guid)
    local now = Now()

    if pending then
        if pending.guid == guid or now - pending.at < PENDING_TIMEOUT then return end
        pending = nil
    end
    if now - lastRequest < REQUEST_GAP then return end

    local window = _G.InspectFrame
    if window and window.IsShown and window:IsShown() then return end

    if not SafeBool(CanInspect, unit) then return end
    -- Inspect reaches about a hundred yards; past that it never answers.
    if SafeBool(UnitIsVisible, unit) == false then return end
    if SafeBool(UnitIsConnected, unit) == false then return end

    if type(NotifyInspect) ~= "function" or not pcall(NotifyInspect, unit) then return end
    pending = { guid = guid, unit = unit, at = now }
    lastRequest = now
end

--------------------------------------------------------------------------------
-- Hover
--------------------------------------------------------------------------------

-- A group frame's tooltip can hand back a restricted unit token, or none, while
-- the tooltip data still carries a readable GUID. So the GUID decides, and a
-- token is rebuilt from it when the tooltip's own is unusable.
local function Identify(unit, data)
    unit = Readable(unit)
    local guid = unit and ReadGUID(unit)
    if not guid and type(data) == "table" then
        guid = Readable(data.guid)
        if type(guid) ~= "string" then guid = nil end
    end
    if not guid then return nil end

    if not unit or ReadGUID(unit) ~= guid then
        unit = Readable(Safe(_G.UnitTokenFromGUID, guid))
    end
    return guid, unit
end

-- From Content's unit post-call, between the colours and the target line.
function Spec:OnUnit(tooltip, unit, data)
    if not self.mode then return end

    local guid
    guid, unit = Identify(unit, data)
    -- Players, and only players, carry this prefix.
    if not guid or guid:sub(1, 7) ~= "Player-" then return end
    describing[tooltip] = { guid = guid, unit = unit }

    if guid == ReadGUID("player") then
        local text = self.mode.Own()
        if text then AddLine(tooltip, unit, guid, text) end
        return
    end

    local entry = cache[guid]
    if entry then
        AddLine(tooltip, unit, guid, entry.text)
        if Now() - entry.at < STALE_AFTER then return end
    end

    if unit then Request(unit, guid) end
end

--------------------------------------------------------------------------------
-- Answer
--------------------------------------------------------------------------------

-- Tokens that can stand for the answered player, ours first; the rest catch
-- answers to somebody else's request.
local CANDIDATES = { "mouseover", "target", "focus" }

local function UnitFor(guid)
    if pending and pending.guid == guid and ReadGUID(pending.unit) == guid then
        return pending.unit
    end
    for _, unit in ipairs(CANDIDATES) do
        if ReadGUID(unit) == guid then return unit end
    end
    local current = _G.GameTooltip and describing[_G.GameTooltip]
    return current and current.guid == guid and current.unit or nil
end

function Spec:OnInspectReady(guid)
    guid = Readable(guid)
    if type(guid) ~= "string" then return end

    local unit = UnitFor(guid)
    if pending and pending.guid == guid then pending = nil end

    local text = self.mode.Inspected(unit)
    if not text then return end
    Remember(guid, text)

    if not (PTT.Config.enabled and PTT.Config.showSpec) then return end

    -- Still up and on this player: add it now. Show makes the tooltip grow to
    -- fit a line added after it was laid out.
    local tooltip = _G.GameTooltip
    if not tooltip or not Registry.adopted[tooltip] or not tooltip:IsShown() then return end
    local current = describing[tooltip]
    if current and current.guid == guid and AddLine(tooltip, current.unit, guid, text) then
        tooltip:Show()
    end
end

--------------------------------------------------------------------------------
-- Wiring
--------------------------------------------------------------------------------

-- Capabilities, not client names: more than one spec per class means name the
-- spec; otherwise a readable modern talent tree means show the split. Era and
-- Anniversary carry some spec functions as stubs and no trait ones.
local function DetectMode()
    local ns = _G.C_SpecializationInfo
    local count = Readable(Safe((ns and ns.GetNumSpecializationsForClassID)
        or _G.GetNumSpecializationsForClassID, 1))
    if type(count) == "number" and count > 1
        and type(_G.GetSpecializationInfoByID) == "function"
        and type(InspectSpecAPI()) == "function" then
        return SpecMode
    end

    local traits, talents = _G.C_Traits, _G.C_ClassTalents
    local consts = _G.Constants and _G.Constants.TraitConsts
    if type(traits) == "table" and type(talents) == "table"
        and type(traits.GetConfigInfo) == "function"
        and type(traits.GetTreeNodes) == "function"
        and type(traits.GetNodeInfo) == "function"
        and type(talents.GetActiveConfigID) == "function"
        and consts and consts.INSPECT_TRAIT_CONFIG_ID ~= nil then
        return TalentMode
    end
    return nil
end

function Spec:Initialize()
    if self.initialized then return end
    self.initialized = true

    self.mode = DetectMode()
    self.supported = self.mode ~= nil
    if not self.supported then return end

    Registry:OnCleared(function(tooltip)
        shown[tooltip] = nil
        describing[tooltip] = nil
    end)

    local frame = CreateFrame("Frame")
    frame:RegisterEvent("INSPECT_READY")
    frame:SetScript("OnEvent", function(_, _, guid) Spec:OnInspectReady(guid) end)
    self.frame = frame
end

return Spec
