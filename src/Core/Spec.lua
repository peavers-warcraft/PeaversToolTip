--------------------------------------------------------------------------------
-- Spec
--
-- What a player has specialized in, as one line on their tooltip.
--
-- That question has two different answers depending on the client:
--
--   * Retail and Mists have specializations. The line is the spec's icon and
--     name - "Fire".
--   * Forever has one specialization per class, named after the class, which
--     says nothing the tooltip does not already say. What a Forever player has
--     chosen is where their talent points went across the three vanilla trees,
--     so the line is that split - "3/3/33", left tree to right tree, in the
--     order the talent window draws them.
--
-- Either way, your own answer the client simply knows. Anybody else's it only
-- learns through an inspect: NotifyInspect asks the server, INSPECT_READY
-- answers some time later, and only then can the answer be read. So the first
-- hover of a stranger sends the request and shows nothing, and the line is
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
-- Clients with neither (Classic Era, Anniversary) never get this far: the
-- capability check at Initialize leaves the module switched off, and no inspect
-- is ever sent on them.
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

local cache = {}        -- guid -> { text, at }
local cacheSize = 0
local pending           -- { guid, unit, at }
local lastRequest = -REQUEST_GAP
-- Which player's line a tooltip already carries, since it was last cleared, so
-- a late answer never appends a second copy.
local shown = setmetatable({}, { __mode = "k" })
-- Which player each tooltip is describing, set on hover and dropped on clear.
-- Asking the tooltip later does not work: on a world unit, GetUnit answers nil
-- or a secret within a fraction of a second while the same player is still up.
local describing = setmetatable({}, { __mode = "k" })

local function Now()
    return Safe(_G.GetTime) or 0
end

-- Diagnostics. Spec.trace is nil unless something has asked to watch, so in
-- normal play each of these is one table read.
local function Trace(...)
    local sink = Spec.trace
    if sink then pcall(sink, ...) end
end

--------------------------------------------------------------------------------
-- Specializations (retail, Mists)
--------------------------------------------------------------------------------

-- GetInspectSpecialization moved into C_SpecializationInfo in 12.1; the global
-- is still there on every client the TOC declares, so either will do.
local function InspectSpecAPI()
    local ns = _G.C_SpecializationInfo
    return (ns and ns.GetInspectSpecialization) or _G.GetInspectSpecialization
end

local function SpecText(name, icon)
    name, icon = Readable(name), Readable(icon)
    if type(name) ~= "string" or name == "" then return nil end
    return icon and ICON:format(icon, name) or name
end

local function SpecForID(specID)
    specID = Readable(specID)
    if type(specID) ~= "number" or specID <= 0 then return nil end
    local _, name, _, icon = Safe(_G.GetSpecializationInfoByID, specID)
    return SpecText(name, icon)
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
    return SpecForID(Safe(InspectSpecAPI(), unit))
end

--------------------------------------------------------------------------------
-- Talent split (Forever)
--
-- Forever keeps vanilla's three trees, but stores them the modern way: one
-- C_Traits tree per class, holding every talent of all three. Nothing in it is
-- labelled with the tree a talent belongs to, and its position on screen is not
-- reliable either - Priest carries a hidden second Holy Specialization far off
-- the bottom of the tree.
--
-- What does identify a tree is its node group. Every talent is in several
-- groups (one per tier gate it sits behind), and exactly one of those groups
-- holds the whole of its tree and nothing else. So the trees are found as the
-- largest groups that do not overlap: take groups biggest first, keep each one
-- that shares no talent with a group already kept. That gives three groups on
-- every class probed, and they are then ordered by where their talents sit, left
-- to right, to match the talent window.
--
-- The split depends only on the class's tree, not on the player, so it is
-- worked out once per tree and reused. Counting a player is then one read per
-- talent.
--------------------------------------------------------------------------------

local partitions = {}   -- treeID -> { nodes, treeOf, count } or false

local function NodeInfo(configID, nodeID)
    local info = Safe(_G.C_Traits.GetNodeInfo, configID, nodeID)
    if type(info) ~= "table" then return nil end
    return info
end

local function Median(values)
    table.sort(values)
    return values[math.floor((#values + 1) / 2)] or 0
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
                local list = members[groupID]
                list[#list + 1] = nodeID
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
    local owner, picked = {}, {}
    for _, groupID in ipairs(groups) do
        local list = members[groupID]
        if #list >= 2 and #list <= ceiling then
            local free = true
            for _, nodeID in ipairs(list) do
                if owner[nodeID] then free = false break end
            end
            if free then
                picked[#picked + 1] = list
                for _, nodeID in ipairs(list) do owner[nodeID] = list end
            end
        end
    end

    -- Vanilla has three trees. Two or four still reads sensibly; anything else
    -- means the groups are not what this assumes, and no line beats a wrong one.
    Trace("partition", treeID, "nodes", #nodes, "groups", #groups, "trees", #picked)
    if #picked < 2 or #picked > 4 then return nil end

    local order = {}
    for _, list in ipairs(picked) do
        local xs = {}
        for i, nodeID in ipairs(list) do xs[i] = posX[nodeID] end
        order[#order + 1] = { list = list, x = Median(xs) }
    end
    table.sort(order, function(a, b) return a.x < b.x end)

    local treeOf = {}
    for index, tree in ipairs(order) do
        for _, nodeID in ipairs(tree.list) do treeOf[nodeID] = index end
    end

    return { nodes = nodes, treeOf = treeOf, count = #order }
end

local function Partition(configID, treeID)
    local partition = partitions[treeID]
    if partition == nil then
        partition = BuildPartition(configID, treeID) or false
        partitions[treeID] = partition
    end
    return partition or nil
end

local function TalentSplit(configID)
    if not configID then Trace("split: no config id") return nil end
    local config = Safe(_G.C_Traits.GetConfigInfo, configID)
    if type(config) ~= "table" or type(config.treeIDs) ~= "table" then
        Trace("split: no config info", configID)
        return nil
    end
    local treeID = Readable(config.treeIDs[1])
    if not treeID then Trace("split: no tree", configID) return nil end

    local partition = Partition(configID, treeID)
    if not partition then Trace("split: no partition", configID, treeID) return nil end

    local counts, total = {}, 0
    for index = 1, partition.count do counts[index] = 0 end
    for _, nodeID in ipairs(partition.nodes) do
        local index = partition.treeOf[nodeID]
        if index then
            local info = NodeInfo(configID, nodeID)
            local ranks = info and Readable(info.ranksPurchased)
            if type(ranks) == "number" and ranks > 0 then
                counts[index] = counts[index] + ranks
                total = total + ranks
            end
        end
    end

    -- Below level ten nobody has a point to spend, and "0/0/0" is noise.
    Trace("split", configID, treeID, table.concat(counts, "/"), "total", total)
    if total == 0 then return nil end
    return table.concat(counts, "/")
end

local TalentMode = { label = "Talents" }

function TalentMode.Own()
    return TalentSplit(Readable(Safe(_G.C_ClassTalents.GetActiveConfigID)))
end

-- The inspect config is whoever was inspected last, which is exactly the player
-- INSPECT_READY just named, so the unit token is not needed to read it.
function TalentMode.Inspected()
    local consts = _G.Constants and _G.Constants.TraitConsts
    return TalentSplit(consts and consts.INSPECT_TRAIT_CONFIG_ID)
end

--------------------------------------------------------------------------------
-- The line
--------------------------------------------------------------------------------

-- Whether the line this tooltip was last given is still on it. A unit tooltip
-- is rebuilt in place while it is up (health, auras, target changes), and that
-- rebuild does not always pass through OnTooltipCleared, so remembering that a
-- line was added is not enough: the line itself is checked, by reading back the
-- left-hand text at the row it went into.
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
        Trace("line already present", guid)
        return false
    end

    local label = LABEL:format(Spec.mode.label)
    local color = Secret.GetUnitColor(unit) or { r = 1, g = 1, b = 1 }
    tooltip:AddDoubleLine(label, text, nil, nil, nil, color.r, color.g, color.b)

    record = record or {}
    record.guid, record.label = guid, label
    record.row = Readable(Safe(tooltip.NumLines, tooltip))
    shown[tooltip] = record
    Trace("line added", guid, text, "row", record.row, tooltip.GetName and tooltip:GetName())
    return true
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

local function Remember(guid, text)
    local entry = cache[guid]
    if not entry then
        entry = {}
        cache[guid] = entry
        cacheSize = cacheSize + 1
        if cacheSize % 256 == 0 then Prune() end
    end
    entry.text, entry.at = text, Now()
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
        if pending.guid == guid then Trace("request: already pending", guid) return end
        if now - pending.at < PENDING_TIMEOUT then Trace("request: other pending", pending.guid) return end
        pending = nil
    end
    if now - lastRequest < REQUEST_GAP then Trace("request: too soon") return end
    if InspectWindowOpen() then Trace("request: inspect window open") return end

    if not SafeBool(CanInspect, unit) then Trace("request: CanInspect no", unit) return end
    -- Inspect only reaches about a hundred yards. A request past that is never
    -- answered and would hold the slot until it timed out.
    if SafeBool(UnitIsVisible, unit) == false then Trace("request: not visible", unit) return end
    if SafeBool(UnitIsConnected, unit) == false then Trace("request: offline", unit) return end

    if type(NotifyInspect) ~= "function" then Trace("request: no NotifyInspect") return end
    local ok, err = pcall(NotifyInspect, unit)
    if not ok then Trace("request: NotifyInspect error", err) return end
    Trace("request: sent", unit, guid)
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

-- Who a unit tooltip is about. The unit token is the obvious source, but a
-- tooltip opened from a group frame can hand back a restricted token, or none,
-- while the tooltip data still carries a readable GUID. So the GUID decides,
-- and a usable token is rebuilt from it when the tooltip's own is not one.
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

-- Called from Content's unit post-call, after the colours and before the target
-- line, so the two extra lines always sit in the same order.
function Spec:OnUnit(tooltip, unit, data)
    if not self.mode then return end

    local guid
    guid, unit = Identify(unit, data)
    if not guid then Trace("hover: no guid") return end
    -- Players, and only players, carry this prefix; it needs no unit token.
    if guid:sub(1, 7) ~= "Player-" then return end
    describing[tooltip] = { guid = guid, unit = unit }

    if guid == ReadGUID("player") then
        local text = self.mode.Own()
        Trace("hover self", unit, text)
        if text then AddLine(tooltip, unit, guid, text) end
        return
    end

    local entry = cache[guid]
    Trace("hover", unit, guid, entry and entry.text or "not cached")
    if entry then
        AddLine(tooltip, unit, guid, entry.text)
        if Now() - entry.at < STALE_AFTER then return end
    end

    -- Without a token there is nobody to address the request to; the answer
    -- may still arrive through somebody else's inspect.
    if not unit then Trace("request: no unit token", guid) return end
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
    local tooltip = _G.GameTooltip
    if tooltip then
        local _, unit = Safe(tooltip.GetUnit, tooltip)
        if unit and ReadGUID(unit) == guid then return unit end
    end
    return nil
end

-- A tooltip that is up and still describing this player gets the line now. Show
-- is what makes the tooltip grow to fit a line added after it was laid out.
local function Refresh(guid, text)
    local tooltip = _G.GameTooltip
    if not tooltip or not Registry.adopted[tooltip] then return end
    if not tooltip:IsShown() then Trace("refresh: tooltip hidden") return end

    local current = describing[tooltip]
    if not current or current.guid ~= guid then
        Trace("refresh: tooltip moved on", current and current.guid)
        return
    end

    if AddLine(tooltip, current.unit, guid, text) then
        tooltip:Show()
    end
end

function Spec:OnInspectReady(guid)
    guid = Readable(guid)
    if type(guid) ~= "string" then return end

    local unit = UnitFor(guid)
    local ours = pending and pending.guid == guid
    if ours then pending = nil end

    local text = self.mode.Inspected(unit)
    Trace("INSPECT_READY", guid, ours and "ours" or "not ours", unit, text)
    if not text then return end

    Remember(guid, text)

    if PTT.Config.enabled and PTT.Config.showSpec then
        Refresh(guid, text)
    end
end

--------------------------------------------------------------------------------
-- Wiring
--------------------------------------------------------------------------------

local function SpecCount()
    local ns = _G.C_SpecializationInfo
    local fn = (ns and ns.GetNumSpecializationsForClassID) or _G.GetNumSpecializationsForClassID
    local count = Readable(Safe(fn, 1))
    return type(count) == "number" and count or 0
end

-- Capabilities, not client names. More than one specialization per class means
-- specs are worth naming; otherwise a modern talent tree that can be read for an
-- inspected player means the split is. Era and Anniversary carry some of the
-- spec functions as stubs and none of the trait ones, so they get neither.
local function DetectMode()
    if SpecCount() > 1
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
        if tooltip == _G.GameTooltip then Trace("cleared") end
        shown[tooltip] = nil
        describing[tooltip] = nil
    end)

    local frame = CreateFrame("Frame")
    frame:RegisterEvent("INSPECT_READY")
    frame:SetScript("OnEvent", function(_, _, guid) Spec:OnInspectReady(guid) end)
    self.frame = frame
end

return Spec
