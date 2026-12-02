--------------------------------------------------------------------------------
-- Content
--
-- What the tooltip says, and what colour its border ends up.
--
-- Everything here goes through TooltipDataProcessor, the post-call system the
-- client has used since 10.0. Two properties of it shape this file:
--
--   * A post-call runs after the tooltip's contents are set but before it is
--     shown, which is exactly when a border colour can be chosen from what the
--     tooltip is actually describing.
--   * An error thrown inside a post-call takes the whole tooltip down, not just
--     one line. So every game API called from here goes through Secret.Safe,
--     and every value that might be restricted is checked before it is compared.
--
-- Classic Era is the exception. Anniversary and Mists of Pandaria Classic ship
-- TooltipDataProcessor, but Era 1.15 does not, and there the same moment is
-- announced the old way: the OnTooltipSetUnit / OnTooltipSetItem /
-- OnTooltipSetSpell scripts, which fire at the same point in the build. The
-- fallback at the bottom of the file hooks those and turns what the tooltip can
-- tell us about itself back into the arguments a post-call would have received,
-- so both routes end in the same three functions. Exactly one route is installed
-- per client - on a client that has both, installing both would append every
-- line twice.
--
-- The addon only ever *adds*. It does not remove or rewrite Blizzard's lines.
-- That is a deliberate limit rather than an oversight: a tooltip line cannot be
-- deleted once added, only blanked, and a blanked line leaves an empty row where
-- the text used to be. Addons that offer to hide the PvP line are either leaving
-- that gap behind or rebuilding the entire tooltip from scratch, which breaks
-- embedded widgets and every other addon's additions. Recolouring and appending
-- are the operations that stay correct.
--------------------------------------------------------------------------------

local addonName, PTT = ...

local Content = {}
PTT.Content = Content

local Registry = PTT.Registry
local Secret = PTT.Secret
local Skin = PTT.Skin

local Safe, SafeBool, Present = Secret.Safe, Secret.SafeBool, Secret.Present

-- C_Item carries all three on every interface version the TOC declares; the
-- legacy globals are deprecated.
local GetItemInfo = C_Item.GetItemInfo
local GetItemQualityColor = C_Item.GetItemQualityColor
local GetItemQualityByID = C_Item.GetItemQualityByID

local LABEL = "|cff949494%s|r"

--------------------------------------------------------------------------------
-- The icon
--
-- Built lazily, once per tooltip, and only if somebody turns it on. A holder
-- frame rather than a bare texture so the icon gets the same hairline box as the
-- tooltip it hangs off.
--------------------------------------------------------------------------------

local ICON_SIZE = 32

local function EnsureIcon(tooltip)
    if tooltip.peaversIcon then return tooltip.peaversIcon end

    local holder = CreateFrame("Frame", nil, tooltip)
    holder:SetSize(ICON_SIZE, ICON_SIZE)
    holder:SetPoint("TOPRIGHT", tooltip, "TOPLEFT", -6, 0)

    Skin:EnsureBox(holder, 1)
    Skin:PaintBox(holder,
        { r = 0.086, g = 0.086, b = 0.086, a = 0.94 },
        { r = 0.176, g = 0.176, b = 0.176, a = 1 })

    local texture = holder:CreateTexture(nil, "ARTWORK")
    texture:SetAllPoints(holder)
    -- Trims the baked-in border off Blizzard's icon art so it sits flush inside
    -- the hairline instead of inside two borders.
    texture:SetTexCoord(0.08, 0.92, 0.08, 0.92)
    holder.texture = texture

    holder:Hide()
    tooltip.peaversIcon = holder
    return holder
end

local function ShowIcon(tooltip, texturePath)
    if not PTT.Config.showIcon then return end
    if not Present(texturePath) then return end

    local holder = EnsureIcon(tooltip)
    holder.texture:SetTexture(texturePath)
    holder:Show()
end

local function HideIcon(tooltip)
    local holder = tooltip.peaversIcon
    if holder and holder:IsShown() then holder:Hide() end
end

--------------------------------------------------------------------------------
-- Units
--------------------------------------------------------------------------------

-- Recolouring the title is always safe, even when the name itself is secret:
-- SetTextColor does not look at the text. Only the *choice* of colour needs the
-- unit to be readable, and GetUnitColor returns nil rather than grey when it is
-- not - so a restricted target keeps Blizzard's colour instead of being painted
-- over with "unknown".
local function ColorTitle(tooltip, color)
    local name = tooltip.GetName and tooltip:GetName()
    if not name then return end

    local line = _G[name .. "TextLeft1"]
    if line and line.SetTextColor then
        line:SetTextColor(color.r, color.g, color.b)
    end
end

local function AddTargetLine(tooltip, unit)
    local target = unit .. "target"
    if SafeBool(UnitExists, target) == false then return end

    if SafeBool(UnitIsUnit, target, "player") then
        tooltip:AddDoubleLine(LABEL:format("Target"), "|cfff87171You|r")
        return
    end

    local targetName = Secret.GetUnitName(target)
    if not targetName then return end

    local color = Secret.GetUnitColor(target) or { r = 1, g = 1, b = 1 }
    -- AddDoubleLine ends in SetText, which accepts a secret. Wrapped anyway:
    -- this is the one call in the file handing restricted data to a Blizzard
    -- function whose internals we do not control.
    Safe(function()
        tooltip:AddDoubleLine(LABEL:format("Target"), targetName, nil, nil, nil,
            color.r, color.g, color.b)
    end)
end

-- `data` is the post-call's tooltip data, nil on the script route. The spec
-- line reads the GUID out of it when the tooltip will not name its unit, which
-- is what a group frame's tooltip does on a client with restricted unit data.
function Content:OnUnit(tooltip, data)
    if not Registry.adopted[tooltip] then return end
    if not PTT.Config.enabled then return end

    local _, unit = Safe(tooltip.GetUnit, tooltip)
    if not unit then
        if PTT.Config.showSpec and PTT.Spec then
            PTT.Spec:OnUnit(tooltip, nil, data)
        end
        return
    end

    if PTT.Anchor:ShouldHide(true) then
        tooltip:Hide()
        return
    end

    local color = Secret.GetUnitColor(unit)

    if color and PTT.Config.classColorNames then
        ColorTitle(tooltip, color)
    end

    if color and PTT.Config.borderByReaction then
        Skin:SetBorderColor(tooltip, color.r, color.g, color.b)
    end

    if PTT.Config.showSpec and PTT.Spec then
        PTT.Spec:OnUnit(tooltip, unit, data)
    end

    if PTT.Config.showTarget then
        AddTargetLine(tooltip, unit)
    end

    if tooltip == _G.GameTooltip then
        PTT.HealthBar:OnUnit(unit)
    end
end

--------------------------------------------------------------------------------
-- Items
--
-- Item level is deliberately absent: the client has printed it on every
-- equippable tooltip since Legion, and a second copy of a number that is
-- already there is exactly the kind of thing that turns a tooltip addon into a
-- wall of text.
--------------------------------------------------------------------------------

local function ItemQuality(data)
    local link = data and (data.hyperlink or data.id)
    if not link then return nil end

    local quality = Safe(function() return select(3, GetItemInfo(link)) end)
    if quality == nil and data.id then
        quality = Safe(GetItemQualityByID, data.id)
    end

    -- A quality is a table key and a comparison target, so it has to be
    -- genuinely readable, not merely present.
    return Secret.Readable(quality)
end

function Content:OnItem(tooltip, data)
    if not Registry.adopted[tooltip] then return end
    if not PTT.Config.enabled then return end

    if PTT.Config.borderByQuality then
        local quality = ItemQuality(data)
        if quality then
            local r, g, b = Safe(GetItemQualityColor, quality)
            if r then Skin:SetBorderColor(tooltip, r, g, b) end
        end
    end

    if PTT.Config.showIcon and data and data.id then
        local icon = Safe(function() return select(10, GetItemInfo(data.hyperlink or data.id)) end)
        ShowIcon(tooltip, icon)
    end

    if PTT.Config.showItemID and data and data.id then
        tooltip:AddDoubleLine(LABEL:format("Item ID"), tostring(data.id))
    end
end

--------------------------------------------------------------------------------
-- Spells and auras
--------------------------------------------------------------------------------

function Content:OnSpell(tooltip, data)
    if not Registry.adopted[tooltip] then return end
    if not PTT.Config.enabled then return end
    if not data or not data.id then return end

    if PTT.Config.showIcon then
        local info = Safe(function() return _G.C_Spell.GetSpellInfo(data.id) end)
        if type(info) == "table" and info.iconID then
            ShowIcon(tooltip, info.iconID)
        end
    end

    if PTT.Config.showSpellID then
        tooltip:AddDoubleLine(LABEL:format("Spell ID"), tostring(data.id))
    end
end

--------------------------------------------------------------------------------
-- The script fallback (Classic Era)
--
-- A post-call is handed a data table; a classic script is handed nothing but the
-- tooltip. So each hook below asks the tooltip what it is describing and packs
-- the answer into the two fields the handlers above actually read, `id` and
-- `hyperlink`. One scratch table is reused for that rather than a fresh one per
-- hover: the handlers read it and let go of it before returning.
--
-- The old scripts are less disciplined than post-calls about firing once.
-- OnTooltipSetItem in particular is known to fire a second time for the same
-- item without the tooltip being cleared in between, and on a route whose whole
-- job is appending lines that would print the item ID twice. So each tooltip
-- remembers what kind of content it has already been given since it was last
-- cleared, and a repeat is ignored.
--------------------------------------------------------------------------------

local scratch = {}

-- Weak-keyed so a tooltip nobody references any more is not kept alive by us.
local hooked = setmetatable({}, { __mode = "k" })
local filled = setmetatable({}, { __mode = "k" })

local function FirstFill(tooltip, kind)
    if filled[tooltip] == kind then return false end
    filled[tooltip] = kind
    return true
end

local function ItemIDFromLink(link)
    if type(link) ~= "string" then return nil end
    local id = link:match("item:(%d+)")
    return id and tonumber(id)
end

local function OnScriptUnit(tooltip)
    if not FirstFill(tooltip, "unit") then return end
    -- OnUnit already asks the tooltip for its unit, exactly as it does on the
    -- post-call route, so there is nothing to translate.
    Content:OnUnit(tooltip)
end

local function OnScriptItem(tooltip)
    if not FirstFill(tooltip, "item") then return end

    local _, link = Safe(tooltip.GetItem, tooltip)
    link = Secret.Readable(link)
    local id = ItemIDFromLink(link)
    if not id then return end

    scratch.id, scratch.hyperlink = id, link
    Content:OnItem(tooltip, scratch)
    scratch.id, scratch.hyperlink = nil, nil
end

local function ShowSpellID(tooltip, id)
    if type(id) ~= "number" then return end
    if not FirstFill(tooltip, "spell") then return end

    scratch.id, scratch.hyperlink = id, nil
    Content:OnSpell(tooltip, scratch)
    scratch.id = nil
end

-- GetSpell's shape differs by client: retail returns (name, spellID), Classic
-- Era returns (name, rank, spellID) with the rank as a string. Taking the third
-- value when it is a number and the second otherwise reads both correctly.
local function OnScriptSpell(tooltip)
    local _, second, third = Safe(tooltip.GetSpell, tooltip)
    second, third = Secret.Readable(second), Secret.Readable(third)
    ShowSpellID(tooltip, (type(third) == "number" and third) or second)
end

-- Auras are the one kind of tooltip that does not reliably announce itself
-- through OnTooltipSetSpell on the old clients; the post-call route has a
-- UnitAura type of its own for the same reason. The Set* methods are hooked
-- instead and the spell is looked up from the same unit, index and filter the
-- tooltip was just given. If the script does fire as well, FirstFill makes the
-- second arrival a no-op.
local function AuraSpellID(unit, index, filter)
    local getAura = _G.C_UnitAuras and _G.C_UnitAuras.GetAuraDataByIndex
    if getAura then
        local aura = Safe(getAura, unit, index, filter)
        if type(aura) == "table" then return Secret.Readable(aura.spellId) end
    end
    if type(_G.UnitAura) == "function" then
        return Secret.Readable(Safe(function() return select(10, _G.UnitAura(unit, index, filter)) end))
    end
    return nil
end

local AURA_METHODS = {
    { method = "SetUnitAura" },
    { method = "SetUnitBuff", filter = "HELPFUL" },
    { method = "SetUnitDebuff", filter = "HARMFUL" },
}

local SCRIPTS = {
    { script = "OnTooltipSetUnit", handler = OnScriptUnit },
    { script = "OnTooltipSetItem", handler = OnScriptItem },
    { script = "OnTooltipSetSpell", handler = OnScriptSpell },
}

local function HookScripts(tooltip)
    if hooked[tooltip] then return end
    hooked[tooltip] = true

    if type(tooltip.HookScript) ~= "function" or type(tooltip.HasScript) ~= "function" then
        return
    end

    for _, entry in ipairs(SCRIPTS) do
        local ok, has = pcall(tooltip.HasScript, tooltip, entry.script)
        if ok and has then
            pcall(tooltip.HookScript, tooltip, entry.script, entry.handler)
        end
    end

    for _, entry in ipairs(AURA_METHODS) do
        if type(tooltip[entry.method]) == "function" then
            local defaultFilter = entry.filter
            hooksecurefunc(tooltip, entry.method, function(self_, unit, index, filter)
                if not Registry.adopted[self_] or not PTT.Config.enabled then return end
                -- SetUnitBuff/SetUnitDebuff accept an extra filter such as
                -- "PLAYER" that narrows rather than replaces the helpful/harmful
                -- side, so the side is prefixed rather than overridden.
                local combined = filter
                if defaultFilter then
                    combined = filter and (defaultFilter .. "|" .. filter) or defaultFilter
                end
                ShowSpellID(self_, AuraSpellID(unit, index, combined))
            end)
        end
    end
end

--------------------------------------------------------------------------------
-- Wiring
--------------------------------------------------------------------------------

function Content:Initialize()
    if self.initialized then return end
    self.initialized = true

    Registry:OnCleared(function(tooltip)
        HideIcon(tooltip)
        filled[tooltip] = nil
        if tooltip == _G.GameTooltip then tooltip.peaversUnit = nil end
    end)

    local processor = _G.TooltipDataProcessor
    local types = _G.Enum and _G.Enum.TooltipDataType

    -- The capability, not the client flavour, picks the route. Anniversary and
    -- Mists report themselves as Classic but have the processor, and they get
    -- the same route retail does.
    if processor and type(processor.AddTooltipPostCall) == "function"
        and types and types.Unit ~= nil then
        self.route = "postcall"

        local function Register(dataType, handler)
            if dataType == nil then return end
            processor.AddTooltipPostCall(dataType, handler)
        end

        Register(types.Unit, function(tooltip, data) Content:OnUnit(tooltip, data) end)
        Register(types.Item, function(tooltip, data) Content:OnItem(tooltip, data) end)
        Register(types.Spell, function(tooltip, data) Content:OnSpell(tooltip, data) end)
        Register(types.UnitAura, function(tooltip, data) Content:OnSpell(tooltip, data) end)
        return
    end

    -- No processor. OnAdopt replays every tooltip adopted so far and then runs
    -- for each one adopted later through the SharedTooltip_SetBackdropStyle
    -- hook, so a load-on-demand tooltip gets its scripts hooked the first time
    -- it shows, by the same code that hooked GameTooltip at login. HookScripts
    -- remembers what it has hooked, so neither route can hook a tooltip twice.
    self.route = "scripts"
    Registry:OnAdopt(HookScripts)
end

return Content
