-- EzBlessings: recommends the Paladin blessing your friendly target needs.
local _, ns = ...

-- Key bindings (Bindings.xml) click the button, so they work with the UI hidden (e.g. EzCinematic).
BINDING_HEADER_EZBLESSINGS = "EzBlessings"
_G["BINDING_NAME_CLICK EzBlessingsButton:LeftButton"] = "Cast recommended blessing"
_G["BINDING_NAME_CLICK EzBlessingsButton:RightButton"] = "Cast recommended Greater blessing"

if select(2, UnitClass("player")) ~= "PALADIN" then return end

---------------------------------------------------------------------------
-- API compat (old classic globals vs. modern C_ namespaces)
---------------------------------------------------------------------------
local function SpellInfo(id)
    if C_Spell and C_Spell.GetSpellInfo then
        local info = C_Spell.GetSpellInfo(id)
        if info then return info.name, info.iconID end
    elseif GetSpellInfo then
        local name, _, icon = GetSpellInfo(id)
        return name, icon
    end
end

local function SpellSubtext(id)
    if C_Spell and C_Spell.GetSpellSubtext then return C_Spell.GetSpellSubtext(id) end
    return GetSpellSubtext and GetSpellSubtext(id)
end

local function IsKnown(id)
    if C_SpellBook and C_SpellBook.IsSpellKnown then return C_SpellBook.IsSpellKnown(id) end
    return IsSpellKnown(id)
end

-- "Name(Rank N)" makes the secure button cast that exact rank instead of the highest one.
local function CastName(id)
    local name = SpellInfo(id)
    local rank = SpellSubtext(id)
    return (rank and rank ~= "") and format("%s(%s)", name, rank) or name
end

-- Forever's client hides aura data from addons in some situations (e.g. combat) as "secret" values.
local issecret = issecretvalue or function() return false end

-- true / false, or nil when range doesn't apply or can't be read.
local function InRange(id, unit)
    local r
    if C_Spell and C_Spell.IsSpellInRange then
        r = C_Spell.IsSpellInRange(id, unit)
    elseif IsSpellInRange then
        r = IsSpellInRange(SpellInfo(id), unit) -- 1, 0 or nil
    end
    if r == nil or issecret(r) then return nil end
    return r == true or r == 1
end

-- Seconds left on the unit's aura of that spell (0 if it never expires), hidden ones like the camp objects'
-- included; nil without it or while it can't be read.
local function AuraLeft(unit, spellId)
    local get = C_UnitAuras and C_UnitAuras.GetUnitAuraBySpellID
    local ok, a
    if get then
        ok, a = pcall(get, unit, spellId)
    elseif C_UnitAuras and C_UnitAuras.GetPlayerAuraBySpellID and UnitIsUnit(unit, "player") then
        ok, a = pcall(C_UnitAuras.GetPlayerAuraBySpellID, spellId)
    end
    if not ok or not a or issecret(a) or issecret(a.expirationTime) then return nil end
    return a.expirationTime > 0 and a.expirationTime - GetTime() or 0
end

local function AurasHidden()
    return C_Secrets and C_Secrets.ShouldAurasBeSecret and C_Secrets.ShouldAurasBeSecret()
end

-- True while the spell (or the global cooldown) is cooling down; false when unknown.
local function OnCooldown(id)
    local start, duration
    if C_Spell and C_Spell.GetSpellCooldown then
        local cd = C_Spell.GetSpellCooldown(id)
        if cd then start, duration = cd.startTime, cd.duration end
    elseif GetSpellCooldown then
        start, duration = GetSpellCooldown(id)
    end
    if not (start and duration) or issecret(start) or issecret(duration) then return false end
    return start > 0 and duration > 0 and start + duration > GetTime()
end

-- False when the game says the spell can't be cast right now (e.g. out of mana); true when unknown.
local function Usable(id)
    local usable
    if C_Spell and C_Spell.IsSpellUsable then
        usable = C_Spell.IsSpellUsable(id)
    elseif IsUsableSpell then
        usable = IsUsableSpell(id)
    end
    if usable == nil or issecret(usable) then return true end
    return usable and true or false
end

-- chatType: "SAY", or "WHISPER" with target.
local function SendChat(msg, chatType, target)
    if C_ChatInfo and C_ChatInfo.SendChatMessage then
        C_ChatInfo.SendChatMessage(msg, chatType, nil, target)
    else
        SendChatMessage(msg, chatType, nil, target)
    end
end

-- Encounters and similar lock addon chat (C_ChatInfo.InChatMessagingLockdown); sending then is blocked.
local function ChatLocked()
    return C_ChatInfo and C_ChatInfo.InChatMessagingLockdown and C_ChatInfo.InChatMessagingLockdown()
end

-- Returns name, sourceUnit, expirationTime, spellId of the i-th buff; nil past the end; false if auras are hidden.
local function BuffAt(unit, i)
    if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex then
        -- Index access throws while auras are secret, so never call it bare.
        local ok, a = pcall(C_UnitAuras.GetAuraDataByIndex, unit, i, "HELPFUL")
        if not ok or issecret(a) then return false end
        if a then return a.name, a.sourceUnit, a.expirationTime, a.spellId end
    else
        local name, _, _, _, _, expires, source, _, _, spellId = UnitBuff(unit, i)
        return name, source, expires, spellId
    end
end

---------------------------------------------------------------------------
-- Spell data
---------------------------------------------------------------------------
local blessing = ns.BLESSINGS -- key -> { ranks, greater } from Data.lua, plus name, short, icon added below
local nameToKey = {}          -- localized buff name (normal or greater) -> key
local greaterName = {}        -- localized Greater buff name -> true

-- How strong each rank is, to tell when a cast would bounce off "A more powerful spell is already active".
-- A normal rank is its index; a Greater rank gives what the highest normal rank learned at its level gives
-- (Greater Might 1 at 52 = Might 6) and wins ties, so a normal blessing never replaces an equal Greater one.
local power = {}               -- spellId -> power
local greaterTop = {}          -- key -> power of its highest Greater rank, for an aura whose spellId can't be read
for key, b in pairs(blessing) do
    for i, r in ipairs(b.ranks) do power[r[1]] = i end
    for _, g in ipairs(b.greater) do
        local equal = 1
        for i, r in ipairs(b.ranks) do
            if r[2] <= g[2] then equal = i end
        end
        power[g[1]] = equal + 0.5
        greaterTop[key] = equal + 0.5
    end
end

-- Whole words shared by every blessing name ("Blessing of ", "Bénédiction de ", ...).
local function SharedPrefix()
    local prefix
    for _, b in pairs(blessing) do
        if not prefix then
            prefix = b.name
        else
            local i = 1
            while i <= #prefix and prefix:byte(i) == b.name:byte(i) do i = i + 1 end
            prefix = prefix:sub(1, i - 1)
        end
    end
    return prefix and prefix:match("^(.* )") or ""
end

local function RefreshSpells()
    wipe(nameToKey)
    wipe(greaterName)
    for key, b in pairs(blessing) do
        local name, icon = SpellInfo(b.ranks[1][1])
        local gName = SpellInfo(b.greater[1][1])
        b.name, b.icon = name or key, icon or 134400
        if name then nameToKey[name] = key end
        if gName then nameToKey[gName], greaterName[gName] = key, true end
    end

    -- Button label shows only the part that differs ("Might", "Kings") in any client language.
    local prefix = SharedPrefix()
    for _, b in pairs(blessing) do
        b.short = b.name:sub(#prefix + 1)
    end
end

-- Highest known rank castable on a target of this level (nil if none); second value: any rank known at all.
local function BestRank(ranks, level)
    local best, anyKnown = nil, false
    for _, r in ipairs(ranks) do
        if IsKnown(r[1]) then
            anyKnown = true
            if r[2] - ns.RANK_LEVEL_GAP <= level then best = r[1] end
        end
    end
    return best, anyKnown
end

---------------------------------------------------------------------------
-- Evaluation
---------------------------------------------------------------------------
local function UnitKey(unit)
    local name = UnitName(unit)
    return name and name:lower()
end

-- The role you marked a player with (lowercase name): "TANK" (/ezb tank), "HEALER" (/ezb healer) or nil.
function ns.RoleOf(key)
    if not key then return nil end
    if EzBlessingsDB.tanks[key] then return "TANK" end
    if EzBlessingsDB.healers[key] then return "HEALER" end
end

-- "First Surname"; Forever's UnitName returns the surname where Classic Era returns the realm ("Name-Realm").
-- Whispers need the full name.
local function FullName(unit)
    local name, surname = UnitName(unit)
    if not name or issecret(name) then return nil end
    if surname and not issecret(surname) and surname ~= "" then return name .. (ns.ERA and "-" or " ") .. surname end
    return name
end

local function ValidTarget(unit)
    return UnitExists(unit) and UnitIsPlayer(unit) and UnitIsFriend("player", unit)
        and not UnitIsDeadOrGhost(unit)
end

-- "<GUID>:<key>" -> expirationTime of another paladin's blessing your cast bounced off ("A more powerful spell
-- is already active"), so that blessing counts as stronger until it's recast or drops, whatever its rank says.
local bounced = {}
-- "<GUID>:<key>" -> GetTime() deadline: your cast of that blessing bounced off them with nothing of that kind in
-- sight (Camp Benefits can do that with no camp object aura showing), so it counts as blocked until then.
local unseen = {}

local function UnitId(unit)
    local guid = UnitGUID(unit)
    return guid and not issecret(guid) and guid or nil
end

-- Returns key -> { mine, source, remaining, expires, power, camp, bounced } for blessings on the unit, or nil
-- if auras are hidden. power is nil when the rank can't be told (see power above). camp = a camp object gives
-- it (ns.CAMP), so no paladin's blessing of that kind lands until it drops. bounced = see bounced above.
local function ScanBlessings(unit)
    if AurasHidden() then return nil end
    local found, now, guid = {}, GetTime(), UnitId(unit)
    for i = 1, 40 do
        local name, source, expires, spellId = BuffAt(unit, i)
        if name == false then return nil end
        if not name then break end
        local key = not (issecret(name) or issecret(source) or issecret(expires)) and nameToKey[name]
        if key then
            local p = spellId and not issecret(spellId) and power[spellId]
            if not p and greaterName[name] then p = greaterTop[key] end
            found[key] = {
                mine = source ~= nil and UnitIsUnit(source, "player"),
                source = source and UnitName(source),
                remaining = (expires and expires > 0) and (expires - now) or nil,
                expires = expires,
                power = p or nil,
                bounced = guid ~= nil and expires ~= nil and bounced[guid .. ":" .. key] == expires,
            }
        end
    end
    for key, spellId in pairs(ns.CAMP) do
        local left = not found[key] and AuraLeft(unit, spellId)
        if left then found[key] = { camp = true, remaining = left > 0 and left or nil } end
    end
    if guid then
        for key in pairs(blessing) do
            local id = guid .. ":" .. key
            local deadline = unseen[id]
            if deadline and (found[key] or deadline <= now) then
                unseen[id] = nil
            elseif deadline then
                found[key] = { unseen = true, remaining = deadline - now }
            end
        end
    end
    return found
end

-- True when casting spellId over f (the blessing of that kind on the unit) would fail with "A more powerful
-- spell is already active": a camp's blessing, one a cast already bounced off, a stronger rank of your own, or
-- another paladin's unless spellId is surely stronger (Forever bounced equal ranks, and an unreadable rank
-- can't be compared).
local function Outranked(f, spellId)
    if not f then return false end
    if f.camp or f.bounced or f.unseen then return true end
    local theirs, mine = f.power, power[spellId]
    if f.mine then return theirs ~= nil and mine ~= nil and theirs > mine end
    return not (theirs and mine and mine > theirs)
end

-- OlympusMute's saved lists, when that addon is loaded, so both addons agree on who's unworthy.
local function MuteLists()
    local om = OlympusMuteDB
    if type(om) ~= "table" then return nil end
    for _, k in ipairs({ "keywords", "guildAllow", "names", "manual", "allow", "guids", "nameWords" }) do
        if type(om[k]) ~= "table" then return nil end
    end
    return om
end

-- Same key OlympusMute uses: "name-realm", lowercase, realm without spaces or hyphens.
local function MuteKey(unit, om)
    local guid = UnitGUID(unit)
    local key = guid and not issecret(guid) and om.guids[guid]
    if type(key) == "string" then return key end
    local full = GetUnitName(unit, true)
    if issecret(full) or type(full) ~= "string" or full == "" then return nil end
    local name, realm = full:match("^([^%-]+)%-(.+)$")
    if not name then
        name, realm = full, (GetNormalizedRealmName and GetNormalizedRealmName()) or GetRealmName() or ""
    end
    return (name .. "-" .. realm:gsub("[%s%-]", "")):lower()
end

-- True if lowercase text contains any of the words (and isn't on the exact-name whitelist).
local function ContainsAny(text, words, whitelist)
    if whitelist and whitelist[text] then return false end
    for _, w in ipairs(words) do
        if type(w) == "string" and w ~= "" and text:find(w, 1, true) then return true end
    end
    return false
end

-- Why the unit gets no blessing ("<Guild>" or "On your OlympusMute list"), or nil.
-- With OlympusMute: its guild names and guild whitelist, players it learned or you added,
-- its never-mute list and character-name keywords. Without it: ns.UNWORTHY_GUILDS.
local function Unworthy(unit)
    if not EzBlessingsDB.skipUnworthy or UnitIsUnit(unit, "player") then return nil end
    local guild = GetGuildInfo(unit)
    if issecret(guild) or type(guild) ~= "string" or guild == "" then guild = nil end
    local om = MuteLists()
    local key = om and MuteKey(unit, om)
    if key and om.allow[key] then return nil end
    -- Guild info can take a moment to load after targeting: fall back to the guild OlympusMute saw.
    if not guild and key and not om.manual[key] and type(om.names[key]) == "string" then guild = om.names[key] end
    if guild and ContainsAny(guild:lower(), om and om.keywords or ns.UNWORTHY_GUILDS, om and om.guildAllow) then
        return "<" .. guild .. ">"
    end
    if key and (om.manual[key] or ContainsAny(key:match("^[^%-]+"), om.nameWords)) then
        return "On your OlympusMute list"
    end
end

local function InGroup(unit)
    return UnitIsUnit(unit, "player") or UnitInParty(unit) or UnitInRaid(unit) ~= nil
end

-- The role unit has in your group (dungeon finder, or set from the raid/party frames' role menu): "TANK", "HEALER",
-- "DAMAGER", or nil when none is set, it's not in your group or EzBlessingsDB.groupRoles is off.
local function GroupRole(unit)
    if not UnitGroupRolesAssigned or not EzBlessingsDB.groupRoles or not InGroup(unit) then return nil end
    local ok, role = pcall(UnitGroupRolesAssigned, unit)
    if not ok or issecret(role) or (role ~= "TANK" and role ~= "HEALER" and role ~= "DAMAGER") then return nil end
    return role
end

-- The role whose order unit gets: its group role when one is set (damage = class order, even over your mark), else
-- your mark (ns.RoleOf). Second value: the group role it came from, or nil when it came from your mark.
function ns.UnitRole(unit)
    local group = GroupRole(unit)
    if group then return group ~= "DAMAGER" and group or nil, group end
    return ns.RoleOf(UnitKey(unit)), nil
end

-- Entry states: "missing", "expiring" (yours, about to drop), "mine", "other" (another paladin's),
-- "camp" (a camp object gives it; nothing lands over it, never refreshed),
-- "unseen" (your cast bounced off it lately with nothing of that kind in sight, see unseen),
-- "unknown" (not learned), "lowlevel" (no rank you know fits the target's level),
-- "nogroup" (group-only blessing, target not in your group).
-- Entry: { key, state, spellId (rank to cast), source, remaining }
-- Result: { name, class, className, role + groupRole (ns.UnitRole), ownOrder (your order for the class, not Data.lua's), grouped, hidden,
--           unworthy, list = {entries}, done = bool,
--           rec = entry to cast or nil, spell / greater = button cast strings for rec, refresh = bool,
--           casts = mouse button -> { id, name, key, refresh, renewOther, source } of the spell it casts:
--           refresh = renewing your own fading blessing, renewOther = renewing source's (see refresh) }
-- hidden = auras couldn't be read, so the result is class priority only.
-- unworthy = why the target gets no blessing (see Unworthy); nothing is recommended.
-- refresh = every slot is covered by other paladins, so rec recasts the most wanted of theirs.
local function Evaluate(unit)
    local className, class = UnitClass(unit)
    local r = { name = UnitName(unit), class = class, className = className, list = {}, done = false }
    r.role, r.groupRole = ns.UnitRole(unit)
    r.grouped = InGroup(unit)
    r.unworthy = Unworthy(unit)
    local level = UnitLevel(unit)
    level = (level and level > 0) and level or math.huge -- -1 means far above you

    local prio
    prio, r.ownOrder = ns.Priority(EzBlessingsDB.priority, class, r.role)
    local found = ScanBlessings(unit)
    r.hidden = found == nil
    found = found or {}

    -- Greater blessings only reach party/raid members.
    local function GreaterId(key)
        return r.grouped and BestRank(blessing[key].greater, level) or nil
    end
    -- Some mouse button can still land this blessing over what's on the target.
    local function Landable(key, spellId, f)
        if not Outranked(f, spellId) then return true end
        local g = GreaterId(key)
        return g ~= nil and not Outranked(f, g)
    end

    for _, key in ipairs(prio) do
        local f = found[key]
        local spellId, anyKnown = BestRank(blessing[key].ranks, level)
        local state
        if f and f.mine then
            state = (spellId and f.remaining and f.remaining <= ns.REFRESH_THRESHOLD and Landable(key, spellId, f))
                and "expiring" or "mine"
        elseif f and f.camp then
            state = "camp"
        elseif f and f.unseen then
            state = "unseen"
        elseif f then
            state = "other"
        elseif not anyKnown then
            state = "unknown"
        elseif not spellId then
            state = "lowlevel"
        elseif ns.GROUP_ONLY[key] and not r.grouped then
            state = "nogroup"
        else
            state = "missing"
        end
        local e = { key = key, state = state, spellId = spellId, source = f and f.source, remaining = f and f.remaining,
            aura = f }
        r.list[#r.list + 1] = e

        -- One blessing per paladin per target: the first slot not covered by someone else decides.
        if not (r.rec or r.done or r.unworthy) then
            if state == "mine" then
                r.done = true
            elseif state == "missing" or state == "expiring" then
                r.rec = e
            end
        end
    end

    -- Everything is covered by other paladins: refresh the most wanted one you can cast rather than give nothing.
    if not (r.rec or r.done or r.unworthy) then
        for _, e in ipairs(r.list) do
            if e.state == "other" and e.spellId and not (ns.GROUP_ONLY[e.key] and not r.grouped)
                and Landable(e.key, e.spellId, e.aura) then
                r.rec, r.refresh = e, true
                break
            end
        end
    end

    if r.rec then
        r.spell = CastName(r.rec.spellId)
        local greaterId = GreaterId(r.rec.key)
        r.greater = greaterId and CastName(greaterId)
        -- What each mouse button casts, for /ezb announce. blocked = a stronger one is on them, the cast will bounce.
        local function Cast(id, name)
            return { id = id, name = name, key = r.rec.key, refresh = r.rec.state == "expiring",
                renewOther = r.refresh, source = r.rec.source, blocked = Outranked(r.rec.aura, id) }
        end
        local normal = Cast(r.rec.spellId, blessing[r.rec.key].name)
        r.casts = { LeftButton = normal, RightButton = greaterId and Cast(greaterId, SpellInfo(greaterId)) or normal }
    end
    return r
end

---------------------------------------------------------------------------
-- Button
---------------------------------------------------------------------------
local btn = CreateFrame("Button", "EzBlessingsButton", UIParent, "SecureActionButtonTemplate")
btn:SetSize(40, 40)
btn:SetFrameStrata("MEDIUM")
btn:SetMovable(true)
btn:SetClampedToScreen(true)
btn:RegisterForDrag("LeftButton")
-- Every click casts on its release (mouse, key binding, /click): useOnKeyDown false overrides the
-- ActionButtonUseKeyDown CVar, which SecureActionButton_OnClick applies to an addon button's mouse clicks too (it can't
-- tell them from key presses). Casting on the press made a Shift-drag to move the icon bless and announce, and a line
-- said on the other half than the cast found the blessing already landed, so its whisper never went (2026-11-18).
-- Both halves registered: key bindings send both, /click only the release. A drag empties the spell until its
-- release has passed.
btn:RegisterForClicks("AnyDown", "AnyUp")
btn:SetAttribute("useOnKeyDown", false)
for _, suffix in ipairs({ "", "2" }) do
    btn:SetAttribute("type" .. suffix, "spell")
    btn:SetAttribute("unit" .. suffix, "target")
end
btn:SetAlpha(0)
btn:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")

btn.border = btn:CreateTexture(nil, "BACKGROUND")
btn.border:SetPoint("TOPLEFT", -2, 2)
btn.border:SetPoint("BOTTOMRIGHT", 2, -2)

btn.icon = btn:CreateTexture(nil, "ARTWORK")
btn.icon:SetAllPoints()
btn.icon:SetTexCoord(0.07, 0.93, 0.07, 0.93)

btn.check = btn:CreateTexture(nil, "OVERLAY")
btn.check:SetSize(22, 22)
btn.check:SetPoint("BOTTOMRIGHT", 4, -4)
btn.check:SetTexture("Interface\\RaidFrame\\ReadyCheck-Ready")

btn.label = btn:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
btn.label:SetPoint("LEFT", btn, "RIGHT", 6, 0)

local BORDER = {
    normal   = { 0, 0, 0 },
    expiring = { 1, 0.8, 0 },
    stale    = { 0.8, 0.1, 0.1 },
}

local function ApplyPosition()
    local p = EzBlessingsDB.pos
    btn:ClearAllPoints()
    if p then
        btn:SetPoint(p[1], UIParent, p[2], p[3], p[4])
    else
        btn:SetPoint("LEFT", TargetFrame, "RIGHT", -10, 10)
    end
end

-- Whether this click is the half that casts (the release, see useOnKeyDown above), and not the release ending a drag.
local function Clicked(b, _, down)
    if down then
        b.dragged = false
        return false
    end
    return not b.dragged
end

local Update -- defined below; puts the spell back once a drag's release has passed

btn:SetScript("OnDragStart", function(self)
    if InCombatLockdown() or (EzBlessingsDB.locked and not IsShiftKeyDown()) then return end
    -- The release ending the drag still reaches the secure click: no spell, nothing cast. Update leaves it empty
    -- while holding; out of combat here, so the attributes can change.
    self.dragged, self.holding = true, true
    self:SetAttribute("spell", nil)
    self:SetAttribute("spell2", nil)
    self.casts = nil
    self:StartMoving()
    self.moving = true
end)
-- Also fires after a drag that never started (locked): saving then would store the default anchor without TargetFrame.
btn:SetScript("OnDragStop", function(self)
    if not self.moving then return end
    self.moving = false
    self:StopMovingOrSizing()
    local point, _, relPoint, x, y = self:GetPoint()
    EzBlessingsDB.pos = { point, relPoint, x, y }
    -- Next frame: the release click comes with this frame's mouse up. In combat by then, PLAYER_REGEN_ENABLED's
    -- Update puts the spell back.
    C_Timer.After(0, function()
        self.holding, self.dragged = false, false
        Update()
    end)
end)

local current -- last Evaluate() result for the target, nil when no valid target

---------------------------------------------------------------------------
-- Announce (/ezb announce, /ezb message)
---------------------------------------------------------------------------
local ANNOUNCE_TEXT = { say = "in /say", whisper = "by whisper" }

-- Lines that fit this cast, from Lines.lua: the renewal ones for your own fading blessing or another
-- paladin's, the "useless" ones for Might on a caster, else the general ones plus the blessing's and the target
-- class's own. Your lines (/ezb message add) are mixed
-- in, or used alone with /ezb message mine.
local function Pool(name, key)
    local lines = ns[name]
    if key ~= nil then lines = lines[key] end
    return lines
end

local function Lines(cast, class)
    local mine = EzBlessingsDB.messages
    if EzBlessingsDB.onlyMine and #mine > 0 then return mine end
    local lines = {}
    local function Add(t)
        for _, line in ipairs(t or {}) do lines[#lines + 1] = line end
    end
    if cast.refresh then
        Add(Pool("REFRESH_LINES"))
    elseif cast.renewOther then
        Add(Pool("RENEW_OTHER_LINES"))
    elseif cast.key == "MIGHT" and ns.CASTER_CLASSES[class] then
        Add(Pool("MIGHT_ON_CASTER_LINES"))
    else
        Add(Pool("LINES"))
        Add(Pool("BLESSING_LINES", cast.key))
        Add(Pool("CLASS_LINES", class))
    end
    Add(mine)
    return lines
end

local lastLine -- said last time, so the same line never comes twice in a row

local function PickLine(lines)
    local i = math.random(#lines)
    if #lines > 1 and lines[i] == lastLine then i = i % #lines + 1 end
    lastLine = lines[i]
    return lines[i]
end

-- True when the unit is a woman (false when its sex is unknown or hidden): she hears "lass", not "lad".
local function Female(unit)
    local sex = UnitSex(unit)
    return sex ~= nil and not issecret(sex) and sex == 3
end

-- The game refuses chat messages past 255 bytes.
local MAX_MESSAGE = 255

-- This character's accent choice (ns.ACCENT), "race" included.
local function AccentKey()
    local a = EzBlessingsCharDB and EzBlessingsCharDB.accent
    return ns.ACCENT[a] and a or ns.DEFAULT_ACCENT
end
ns.AccentKey = AccentKey

-- The accent that choice speaks in, nil for plain.
local function ChosenAccent()
    local a = AccentKey()
    if a == "race" then return ns.RACE_ACCENT[select(2, UnitRace("player"))] end
    if a ~= "none" then return a end
end

-- A thicker accent (EzBlessingsCharDB.thick): heavier dialect, and for the undead no jaw at all.
local function Thick()
    return EzBlessingsCharDB and EzBlessingsCharDB.thick or false
end

-- "Orc", "Dwarf (thick)", "Undead (jawless)", nil for plain.
local function AccentLabel()
    local a = ChosenAccent()
    if not a then return end
    return ns.ACCENT[a].label .. (Thick() and (a == "undead" and " (jawless)" or " (thick)") or "")
end

-- A woman hears the accent's "lad" and "bruddah" as "lass" and "sistah" (ns.TO_HER), only where the accent put
-- them in: words the plain line already has are left alone.
local function HasWord(s, w)
    return s:lower():find("%f[%a]" .. w .. "%f[%A]") ~= nil
end

local function Cap(s) return s:sub(1, 1):upper() .. s:sub(2) end

-- EzAccent's /acc mouth, read as each line is made: "bite" or "stuffed" while your mouth is full there, else nil.
local function Mouth()
    return EzAccentAPI and EzAccentAPI.GetMouth and EzAccentAPI.GetMouth() or nil
end

local function ToHer(said, text)
    for _, w in ipairs(ns.TO_HER) do
        local typed = false
        for _, t in ipairs(w.typed) do typed = typed or HasWord(text, t) end
        if not typed then
            if HasWord(said, w.she) then said = said:gsub(", " .. w.he .. "%f[%A]", "") end
            said = said:gsub("%f[%a]" .. w.he .. "%f[%A]", w.she):gsub("%f[%a]" .. Cap(w.he) .. "%f[%A]", Cap(w.she))
        end
    end
    return said
end

-- The line with %t (target), %b (blessing) and %p (paladin whose blessing you renew) filled in.
local function Fill(line, name, spellName, source)
    return (line
        :gsub("%%t", function() return name end)
        :gsub("%%b", function() return spellName end)
        :gsub("%%p", function() return source or "another paladin" end))
end

-- The line as it goes out: in your accent (Accent.lua), cut to chat's 255-byte limit. The accent works on the line
-- before Fill, so names and the blessing are never respelled (your chat links the target's name), and it's left
-- plain when the accent would run past the limit. female: the target is a woman ("lass").
local function FormatMessage(line, name, spellName, source, female)
    local msg = Fill(line, name, spellName, source)
    local accent, mouth = ChosenAccent(), Mouth()
    if accent or mouth then
        local max = MAX_MESSAGE - (#msg - #line)
        local text = ns.Speak(accent, line, Thick(), max, mouth)
        if female then text = ToHer(text, line) end
        if #text <= max then msg = Fill(text, name, spellName, source) end
    end
    if #msg > MAX_MESSAGE then
        msg = msg:sub(1, MAX_MESSAGE):gsub("[\192-\255][\128-\191]*$", "") -- don't leave half a UTF-8 character
    end
    return msg
end

-- The server won't take player links in sent chat, so the target's name goes out as plain text and
-- is turned into a link when your own line comes back. Only you see the link; clicking it works like
-- any player link (whisper, EzMark's Alt+click...).
local said = {} -- your last few lines, newest last: { msg, name, class }

local function Remember(msg, name, class)
    said[#said + 1] = { msg = msg, name = name, class = class }
    if #said > 5 then table.remove(said, 1) end
end

-- Class-colored link on the full name, "First Surname" like Blizzard's own chat links: whispers
-- need the surname.
local function NameLink(name, class)
    local c = RAID_CLASS_COLORS[class]
    local link = format("|Hplayer:%s|h%s|h", name, name)
    return c and c.colorStr and format("|c%s%s|r", c.colorStr, link) or link
end

-- CHAT_MSG_SAY / CHAT_MSG_WHISPER_INFORM filter: returning false keeps the line; the message, if any,
-- replaces it.
local function LinkTarget(_, _, msg, ...)
    if issecret(msg) then return false end
    for _, entry in ipairs(said) do
        if entry.msg == msg then
            local link = NameLink(entry.name, entry.class)
            local pattern = entry.name:gsub("%p", "%%%0")
            return false, (msg:gsub(pattern, function() return link end)), ...
        end
    end
    return false
end

-- Runs inside the click or key press, before the secure cast: addons can only send chat then.
-- Skipped when the cast would fail anyway (range, mounted, cooldown, mana, a stronger one already on them),
-- so a spammed press says it once.
local lastRefusal = -math.huge -- GetTime() of your last line to an unworthy target

-- A stronger rank of the cast's blessing is on the target right now. Read live: the button's casts can't
-- change in combat, while the target's buffs can.
local function Bounces(cast)
    local found = ScanBlessings("target")
    if not found then return cast.blocked == true end -- buffs hidden: trust the last reading
    return Outranked(found[cast.key], cast.id)
end

-- The line for this press, or nil to stay quiet: a blessing line when the cast can land, a refusal
-- (ns.UNWORTHY_LINES) when the target is unworthy and nothing is cast.
local function LineFor(cast, class)
    if cast then
        if IsMounted() or InRange(cast.id, "target") == false or OnCooldown(cast.id) or not Usable(cast.id)
            or Bounces(cast) then
            return nil
        end
        return PickLine(Lines(cast, class))
    elseif current and current.unworthy then
        local now = GetTime()
        if now - lastRefusal < ns.REFUSAL_COOLDOWN then return nil end
        lastRefusal = now
        return PickLine(Pool("UNWORTHY_LINES"))
    end
end

-- The cast this press makes, so a "more powerful spell" error right after can be pinned on its blessing.
local lastCast -- { key, guid, t }
local waiting  -- whisper waiting for its blessing to land: { msg, name, class, guid, key, t, before }

btn:SetScript("PreClick", function(self, button, down)
    if not Clicked(self, button, down) then return end
    local cast = self.casts and self.casts[button]
    -- A waiting whisper is only replaced by this press's own line: a second tap inside the global cooldown says
    -- nothing, and clearing it here dropped the first press's whisper before its blessing landed.
    lastCast = cast and { key = cast.key, guid = UnitId("target"), t = GetTime() } or nil
    local channel = EzBlessingsDB.announce
    if not (channel == "say" or channel == "whisper") or ChatLocked() then return end
    if not ValidTarget("target") or UnitIsUnit("target", "player") then return end
    local name = FullName("target")
    if not name then return end
    local _, class = UnitClass("target")
    local line = LineFor(cast, class)
    if not line then return end
    local msg = FormatMessage(line, name, cast and cast.name, cast and cast.source, Female("target"))
    -- A whisper about a blessing waits until it's really on them: nothing visible tells a bounce apart beforehand
    -- (Might bounced off one of five players at the same camp, 2026-11-12). /say needs the press, so it goes now.
    -- While auras are hidden (combat) a landing can't be seen, so the whisper goes on the press then too.
    waiting = nil
    local found = channel == "whisper" and cast and ScanBlessings("target")
    if found and lastCast.guid and not EzBlessingsDB.whisperOnPress then
        local f = found[cast.key]
        waiting = { msg = msg, name = name, class = class, guid = lastCast.guid, key = cast.key, t = GetTime(),
            before = f and f.mine and f.expires or nil }
        return
    end
    Remember(msg, name, class)
    if channel == "whisper" then
        SendChat(msg, "WHISPER", name)
    else
        SendChat(msg, "SAY")
    end
end)

-- Sends the waiting whisper once the blessing shows up on them from you (new, or a refresh with a later end).
-- Dropped after ns.LAND_WAIT seconds, a bounce or another press with a line of its own. If the game blocks a whisper sent from an event
-- (ADDON_ACTION_BLOCKED right after), EzBlessingsDB.whisperOnPress goes back to whispering on the press.
local lateSentAt = -math.huge
local watcher = CreateFrame("Frame")
watcher:RegisterEvent("UNIT_AURA")
watcher:RegisterEvent("ADDON_ACTION_BLOCKED")
watcher:RegisterEvent("ADDON_ACTION_FORBIDDEN")
watcher:SetScript("OnEvent", function(_, event, unit)
    if event ~= "UNIT_AURA" then
        if unit == "EzBlessings" and GetTime() - lateSentAt < 1 and not EzBlessingsDB.whisperOnPress then
            EzBlessingsDB.whisperOnPress = true
            DEFAULT_CHAT_FRAME:AddMessage("|cfff58cbaEzBlessings|r: the game blocked a whisper sent after the cast, "
                .. "so whispers go out on the press again.")
        end
        return
    end
    local w = waiting
    if not w then return end
    if GetTime() - w.t > ns.LAND_WAIT then waiting = nil return end
    if UnitId(unit) ~= w.guid then return end
    local found = ScanBlessings(unit)
    local f = found and found[w.key]
    -- Auras hidden since the press (combat began): their aura change is the best sign left that it landed.
    if found and not (f and f.mine and f.expires and (not w.before or f.expires > w.before + 1)) then return end
    waiting = nil
    if ChatLocked() then return end
    Remember(w.msg, w.name, w.class)
    lateSentAt = GetTime()
    SendChat(w.msg, "WHISPER", w.name)
end)

---------------------------------------------------------------------------
-- Tooltip
---------------------------------------------------------------------------
local STATE_TEXT = {
    missing  = "|cffff4040missing|r",
    expiring = "|cffffd000yours, expiring|r",
    mine     = "|cff40ff40yours|r",
    other    = "|cff40ff40from %s|r",
    camp     = "|cff40ff40from camp|r",
    unseen   = "|cffffd000blocked (bounced)|r",
    unknown  = "|cff808080not learned|r",
    lowlevel = "|cff808080target too low|r",
    nogroup  = "|cff808080group only|r",
}

local function FormatTime(sec)
    if not sec then return "" end
    return sec >= 60 and format(" (%dm)", floor(sec / 60)) or format(" (%ds)", floor(sec))
end

local function ShowTooltip()
    if not current then return GameTooltip:Hide() end
    local c = RAID_CLASS_COLORS[current.class] or NORMAL_FONT_COLOR
    GameTooltip:SetOwner(btn, "ANCHOR_RIGHT")
    GameTooltip:AddLine(current.name, c.r, c.g, c.b)
    local role = current.role == "TANK" and "Tank" or current.role == "HEALER" and "Healer"
        or current.groupRole and "DPS" or ns.HEALER_CLASSES[current.class] and "DPS/Healer" or "DPS"
    GameTooltip:AddLine(format("%s - %s%s%s", current.className or "?", role, current.groupRole and " (group role)" or "",
        current.ownOrder and ", your order" or ""), 0.8, 0.8, 0.8)
    if not current.role and not current.groupRole then
        local tank, heal = ns.OrderRole(current.class, "TANK"), ns.OrderRole(current.class, "HEALER")
        local hint = tank and heal and "Tanking or healing? /ezb tank, /ezb healer"
            or tank and "Tanking? /ezb tank" or heal and "Healing? /ezb healer"
        if hint then GameTooltip:AddLine(hint, 0.6, 0.6, 0.6) end
    end
    if current.unworthy then
        GameTooltip:AddLine(current.unworthy .. ": unworthy of the Light.", 1, 0.25, 0.25)
        if EzBlessingsDB.announce then
            GameTooltip:AddLine("Click to tell them so, " .. ANNOUNCE_TEXT[EzBlessingsDB.announce] .. ".", 0.6, 0.6, 0.6)
        end
        GameTooltip:AddLine("Toggle with /ezb olympus", 0.6, 0.6, 0.6)
    end
    if current.hidden then
        GameTooltip:AddLine("Buffs hidden by the game right now.", 1, 0.5, 0.1)
        GameTooltip:AddLine(current.stale and "Showing what was read before." or "Showing class priority only.", 1, 0.5, 0.1)
    end
    GameTooltip:AddLine(" ")
    for i, e in ipairs(current.list) do
        local text = format(STATE_TEXT[e.state], e.source or "another paladin") .. FormatTime(e.remaining)
        GameTooltip:AddDoubleLine(format("%d. %s", i, blessing[e.key].name), text, 1, 1, 1)
    end
    GameTooltip:AddLine(" ")
    if current.spell then
        GameTooltip:AddLine("Casts " .. current.spell, 1, 0.82, 0)
        if EzBlessingsDB.announce then
            GameTooltip:AddLine("and announces it " .. ANNOUNCE_TEXT[EzBlessingsDB.announce], 0.6, 0.6, 0.6)
        end
    end
    if current.refresh then
        GameTooltip:AddLine(format("All covered: refreshes %s's blessing.", current.rec.source or "another paladin"), 0.6, 0.6, 0.6)
    end
    if current.casts and current.casts.LeftButton.blocked then
        GameTooltip:AddLine("A stronger one is on them: only the Greater blessing can replace it.", 1, 0.5, 0.1)
    end
    GameTooltip:AddLine("Left-click: cast blessing   Right-click: Greater", 0.6, 0.6, 0.6)
    GameTooltip:AddLine("Options and announce lines: /ezb", 0.6, 0.6, 0.6)
    GameTooltip:AddLine("Key bindings: Options > Keybindings > EzBlessings", 0.6, 0.6, 0.6)
    GameTooltip:AddLine(EzBlessingsDB.locked and "Shift-drag to move" or "Drag to move", 0.6, 0.6, 0.6)
    GameTooltip:Show()
end

btn:SetScript("OnEnter", function(self) self.hover = true; ShowTooltip() end)
btn:SetScript("OnLeave", function(self) self.hover = false; GameTooltip:Hide() end)

---------------------------------------------------------------------------
-- Update
---------------------------------------------------------------------------
-- Forever hides buffs for the whole of a dungeon or raid, so the button can't tell anything useful there.
-- Classic Era shows them, so the button stays.
local function InHiddenInstance()
    if ns.ERA or not EzBlessingsDB.hideInInstances then return false end
    local _, kind = IsInInstance()
    return kind == "party" or kind == "raid"
end

-- Red icon, like action bars, while the recommended blessing can't be cast: target out of range or you're mounted.
local function UpdateRange()
    local rec = current and current.rec
    if rec and (IsMounted() or InRange(rec.spellId, "target") == false) then
        btn.icon:SetVertexColor(1, 0.25, 0.25)
    else
        btn.icon:SetVertexColor(1, 1, 1)
    end
end

function Update()
    local inCombat = InCombatLockdown()
    local r = not InHiddenInstance() and ValidTarget("target") and Evaluate("target") or nil
    local hasRealResult = current and (current.stale or not current.hidden)
    if r and r.hidden and hasRealResult then
        -- Can't read buffs now: keep the last real result for this target (cleared on target change).
        current.hidden, current.stale = true, true
    else
        current = r
    end

    if not current then
        btn:SetAlpha(0)
        -- Clear the spell too, so the key binding can't cast on nothing.
        if not inCombat then
            btn:EnableMouse(false)
            btn:SetAttribute("spell", nil)
            btn:SetAttribute("spell2", nil)
            btn.casts = nil
        end
    else
        local rec = current.rec
        local b = rec and blessing[rec.key]
        local spell = current.spell

        -- Secure attributes can't change in combat; the button keeps its old spell until combat ends.
        -- While a drag's release is still to come (holding) the spell stays empty.
        if not inCombat and not btn.holding then
            btn:EnableMouse(true)
            btn:SetAttribute("spell", spell)
            btn:SetAttribute("spell2", current.greater or spell)
            btn.casts = current.casts -- kept in step with the attributes, so announces name what's really cast
        end
        local stale = inCombat and btn:GetAttribute("spell") ~= spell

        btn:SetAlpha(1)
        btn.check:SetShown(current.done)
        btn.icon:SetTexture(b and b.icon or blessing.KINGS.icon)
        btn.icon:SetDesaturated(not b or stale)
        if b then
            btn.label:SetText(current.refresh and b.short .. " |cff808080(refresh)|r" or b.short)
        else
            btn.label:SetText((current.unworthy and "|cffff4040Unworthy|r")
                or (current.done and "|cff40ff40Done|r") or "|cff808080Nothing|r")
        end
        local border = (stale and "stale") or (rec and rec.state == "expiring" and "expiring") or "normal"
        btn.border:SetColorTexture(unpack(BORDER[border]))
        UpdateRange()
    end

    if btn.hover then ShowTooltip() end
end
ns.Update = Update

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
local function Print(msg)
    DEFAULT_CHAT_FRAME:AddMessage("|cfff58cbaEzBlessings|r: " .. msg)
end

-- Marks a player (name typed, else your target) as role ("TANK", "HEALER"), or unmarks them (nil). One role each.
local function SetRole(arg, role)
    local name = (arg ~= "" and arg:lower()) or (UnitIsPlayer("target") and UnitKey("target"))
    if not name then return Print("give a name or target a player") end
    EzBlessingsDB.tanks[name] = role == "TANK" or nil
    EzBlessingsDB.healers[name] = role == "HEALER" or nil
    Print(name .. (role == "TANK" and " marked as tank." or role == "HEALER" and " marked as healer."
        or " is no longer marked (class order)."))
end

local function ListMarked(label, marks)
    local names = {}
    for name in pairs(marks) do names[#names + 1] = name end
    table.sort(names)
    Print(label .. ": " .. (#names > 0 and table.concat(names, ", ") or "none"))
end

function ns.ResetPosition()
    if InCombatLockdown() then return Print("Can't move in combat.") end
    EzBlessingsDB.pos = nil
    ApplyPosition()
    Print("Position reset.")
end

local HELP = {
    "/ezb - open the options",
    "/ezb tank [name] - mark player (or target) as tank",
    "/ezb healer [name] - mark player (or target) as healer",
    "/ezb unmark [name] - back to the class order (also /ezb untank)",
    "/ezb roles - list marked tanks and healers",
    "/ezb grouproles [on | off] - follow the roles players have in your group (on by default)",
    "/ezb priority [class [tank | healer] [blessings... | reset]] - show or set a class's blessing order",
    "/ezb priority reset all - every class back to the default order",
    "/ezb lock | unlock - lock button position (shift-drag always moves)",
    "/ezb reset - reset button position",
    "/ezb instances - toggle hiding the button in dungeons and raids (Forever only)",
    "/ezb olympus - toggle skipping Olympus guilds (and your OlympusMute list)",
    "/ezb announce off | say | whisper - say or whisper a line to the target when you bless them",
    "/ezb message - list your own lines (mixed in with the built-in ones)",
    "/ezb message add <text> | remove <n> | clear - edit them; %t = target, %b = blessing",
    "/ezb message mine - toggle using only your lines",
    "/ezb message test - show a line as it could go out now",
    "/ezb accent [race | none | orc | troll | dwarf | undead] - show or change this character's accent",
    "/ezb thick [on | off] - thicker accent (undead: jawless)",
}

-- A line as it could go out on your target (or a stand-in) now. Doesn't count as said.
local function Example()
    local valid = ValidTarget("target")
    local name = valid and FullName("target") or "Anduin Lothar"
    local class = valid and select(2, UnitClass("target"))
    local cast = current and current.casts and current.casts.LeftButton or { name = blessing.KINGS.name, key = "KINGS" }
    local lines = (valid and current and current.unworthy) and Pool("UNWORTHY_LINES") or Lines(cast, class)
    return FormatMessage(lines[math.random(#lines)], name, cast.name, cast.source, valid and Female("target"))
end

-- Adds one of your own lines; returns its number, or nil when there's nothing to add.
function ns.AddLine(text)
    text = strtrim((text:gsub("|", ""))) -- "|" starts chat escape codes, which the server rejects
    if text == "" then return nil end
    local mine = EzBlessingsDB.messages
    mine[#mine + 1] = text
    return #mine, text
end

-- Removes your line number i; returns its text, or nil when there's no such line.
function ns.RemoveLine(i)
    local mine = EzBlessingsDB.messages
    if not (i and mine[i]) then return nil end
    return table.remove(mine, i)
end

ns.Example = Example

-- Options page "Preview": a few lines as they could go out now, only to you.
function ns.Preview()
    Print("Speaking " .. (AccentLabel() or "plainly") .. ", e.g.:")
    for _ = 1, 3 do DEFAULT_CHAT_FRAME:AddMessage("  " .. Example()) end
end

local function AnnounceHint()
    if not EzBlessingsDB.announce then Print("Lines go out once you turn on /ezb announce say | whisper") end
end

-- "race, none, orc, ..." from ns.ACCENTS.
local function AccentKeys(sep)
    local keys = {}
    for i, a in ipairs(ns.ACCENTS) do keys[i] = a.key end
    return table.concat(keys, sep)
end

-- What this character speaks now, with a sample said only to you.
local function ShowAccent()
    local a = ns.ACCENT[AccentKey()]
    Print("Accent: " .. a.label .. ". " .. a.desc .. " (speaking: " .. (AccentLabel() or "plainly") .. ")")
    if ChosenAccent() then
        Print("Sample: " .. FormatMessage(ns.ACCENT_SAMPLE, "Anduin Lothar", blessing.KINGS.name))
    end
end

-- 1.12's undead choices: "locked" (locked jaw) is undead, "jawless" undead with thick on.
local OLD_ACCENTS = { locked = false, jawless = true }

-- /ezb accent [key]: shows or sets this character's accent, heard on the next line.
local function SetAccent(arg)
    arg = arg:lower()
    if OLD_ACCENTS[arg] ~= nil then
        EzBlessingsCharDB.accent, EzBlessingsCharDB.thick = "undead", OLD_ACCENTS[arg]
    elseif arg ~= "" then
        if not ns.ACCENT[arg] then return Print("Unknown accent. Pick one of: " .. AccentKeys(", ") .. ".") end
        EzBlessingsCharDB.accent = arg
    end
    ShowAccent()
    if arg == "" then Print("Change it with /ezb accent <" .. AccentKeys(" | ") .. ">, /ezb thick on | off.") end
end

-- /ezb thick [on | off]: a thicker accent, or jawless for the undead. Alone, it switches.
local function SetThick(arg)
    arg = arg:lower()
    if arg == "" or arg == "on" then
        EzBlessingsCharDB.thick = arg == "on" or not EzBlessingsCharDB.thick
    elseif arg == "off" then
        EzBlessingsCharDB.thick = false
    else
        return Print("Use /ezb thick on, or /ezb thick off.")
    end
    Print("Thick accent " .. (EzBlessingsCharDB.thick and "on" or "off") .. ".")
    ShowAccent()
end

-- EzAccent's accent changed (EzAccentAPI): the same accent and thickness here. A "race" choice that already speaks
-- that accent is kept. Returns what it set for EzAccent's "Also set ..." line, nil when nothing changed.
local function FromEzAccent(accent, thick)
    local db = EzBlessingsCharDB
    local key = ns.ACCENT[accent] and accent ~= "race" and accent or "none"
    thick = thick and true or false
    local same = ChosenAccent() == (key ~= "none" and key or nil)
    if same and (key == "none" or db.thick == thick) then return end
    if not same then db.accent = key end
    if key ~= "none" then db.thick = thick end
    return "EzBlessings to " .. (AccentLabel() or "plain")
end

-- Blessing orders (Priority.lua) -------------------------------------------

-- "Kings > Wisdom > Might".
local function OrderText(list)
    local names = {}
    for i, key in ipairs(list) do names[i] = blessing[key].short or key end
    return table.concat(names, " > ")
end

-- "Druid", "Warrior (tank)" or "Druid (healer)", in the client's language.
function ns.PriorityLabel(class, role)
    local name = (LOCALIZED_CLASS_NAMES_MALE and LOCALIZED_CLASS_NAMES_MALE[class]) or class
    return role == "TANK" and name .. " (tank)" or role == "HEALER" and name .. " (healer)" or name
end

-- Every class name this client shows, lowercase, for /ezb priority.
local function LocalizedClasses()
    local map = {}
    for _, names in ipairs({ LOCALIZED_CLASS_NAMES_MALE or {}, LOCALIZED_CLASS_NAMES_FEMALE or {} }) do
        for class, name in pairs(names) do map[name:lower()] = class end
    end
    return map
end

local function ShowPriority(class, role)
    local list, own = ns.Priority(EzBlessingsDB.priority, class, role)
    Print(format("%s: %s%s", ns.PriorityLabel(class, role), OrderText(list), own and " (your order)" or ""))
end

-- /ezb priority [class [tank | healer] [blessings... | reset]] | reset all. The slash handler updates the button
-- after.
local function SetPriorityCommand(arg)
    local saved = EzBlessingsDB.priority
    local words = {}
    for w in arg:gmatch("%S+") do words[#words + 1] = w end
    if #words == 0 then
        for _, class in ipairs(ns.PRIORITY_CLASSES) do
            ShowPriority(class)
            for _, role in ipairs(ns.ROLES) do
                if ns.OrderRole(class, role) then ShowPriority(class, role) end
            end
        end
        return Print("Change one with /ezb priority <class> [tank | healer] <blessings, most wanted first>, or on the "
            .. "Priorities page (/ezb, then Priorities).")
    end
    if words[1]:lower() == "reset" and (words[2] or ""):lower() == "all" then
        wipe(saved)
        return Print("Every class is back to the default order.")
    end
    local class = ns.ParseClass(table.remove(words, 1), LocalizedClasses())
    if not class then return Print("Unknown class. Pick one of: " .. table.concat(ns.PRIORITY_CLASSES, ", "):lower() .. ".") end
    local role = ns.ParseRole(words[1])
    if role then
        table.remove(words, 1)
        if not ns.OrderRole(class, role) then
            return Print(format("%s has no %s order.", ns.PriorityLabel(class), role:lower()))
        end
    end
    if #words == 0 then return ShowPriority(class, role) end
    if #words == 1 and words[1]:lower() == "reset" then
        ns.ResetPriority(saved, class, role)
        return ShowPriority(class, role)
    end
    local names, keys = {}, {}
    for key, b in pairs(blessing) do names[key] = b.short end
    for i, w in ipairs(words) do
        keys[i] = ns.ParseBlessing(w, names)
        if not keys[i] then return Print("Unknown blessing: " .. w .. ". Use: " .. OrderText(ns.BLESSING_ORDER):lower() .. ".") end
    end
    local _, why = ns.SetPriority(saved, class, role, keys)
    if why then return Print("Not changed: " .. why .. ".") end
    ShowPriority(class, role)
end

-- /ezb message subcommands.
local MESSAGE = {
    list = function()
        local mine = EzBlessingsDB.messages
        Print(format("Your lines (%d), %s:", #mine,
            EzBlessingsDB.onlyMine and "used alone" or "mixed in with the built-in ones"))
        for i, line in ipairs(mine) do Print(format("%d. %s", i, line)) end
        if #mine == 0 then Print("None yet. /ezb message add <text>; %t = target, %b = blessing") end
        AnnounceHint()
    end,
    add = function(text)
        local i, line = ns.AddLine(text)
        if not i then return Print("/ezb message add <text>; %t = target, %b = blessing") end
        Print(format("Line %d added: %s", i, line))
        AnnounceHint()
    end,
    remove = function(arg)
        local line = ns.RemoveLine(tonumber(arg))
        if not line then return Print("/ezb message remove <number>, from /ezb message") end
        Print("Removed: " .. line)
    end,
    clear = function()
        wipe(EzBlessingsDB.messages)
        Print("Your lines are cleared. The built-in ones remain.")
    end,
    mine = function()
        EzBlessingsDB.onlyMine = not EzBlessingsDB.onlyMine
        Print(EzBlessingsDB.onlyMine and "Only your lines are used (the built-in ones while you have none)."
            or "Your lines are mixed in with the built-in ones.")
    end,
    test = function() Print("Example: " .. Example()) end,
}
MESSAGE.del, MESSAGE.reset = MESSAGE.remove, MESSAGE.clear

local COMMANDS = {
    tank   = function(arg) SetRole(arg, "TANK") end,
    healer = function(arg) SetRole(arg, "HEALER") end,
    unmark = function(arg) SetRole(arg, nil) end,
    roles  = function()
        ListMarked("Tanks", EzBlessingsDB.tanks)
        ListMarked("Healers", EzBlessingsDB.healers)
        Print(EzBlessingsDB.groupRoles and "Group roles come first when set (/ezb grouproles to ignore them)."
            or "Group roles are ignored (/ezb grouproles to follow them).")
    end,
    grouproles = function(arg)
        arg = arg:lower()
        if arg == "on" or arg == "off" then
            EzBlessingsDB.groupRoles = arg == "on"
        else
            EzBlessingsDB.groupRoles = not EzBlessingsDB.groupRoles
        end
        Print(EzBlessingsDB.groupRoles and "Players get the order of the role their group gives them, when it has one."
            or "Group roles are ignored: only your marks count.")
    end,
    lock   = function() EzBlessingsDB.locked = true; Print("Locked.") end,
    unlock = function() EzBlessingsDB.locked = false; Print("Unlocked.") end,
    reset  = function() ns.ResetPosition() end,
    instances = function()
        if ns.ERA then return Print("Classic Era doesn't hide buffs in dungeons and raids, so the button stays.") end
        EzBlessingsDB.hideInInstances = not EzBlessingsDB.hideInInstances
        Print(EzBlessingsDB.hideInInstances and "Hidden in dungeons and raids." or "Shown in dungeons and raids.")
    end,
    olympus = function()
        EzBlessingsDB.skipUnworthy = not EzBlessingsDB.skipUnworthy
        Print(EzBlessingsDB.skipUnworthy and "The unworthy get no blessing." or "The unworthy are blessed again.")
    end,
    announce = function(arg)
        arg = arg:lower()
        if arg == "off" then
            EzBlessingsDB.announce = nil
        elseif ANNOUNCE_TEXT[arg] then
            EzBlessingsDB.announce = arg
        elseif arg ~= "" then
            return Print("/ezb announce off | say | whisper")
        end
        local a = EzBlessingsDB.announce
        Print(a and format("Blessings announced %s, e.g.: %s", ANNOUNCE_TEXT[a], Example()) or "Blessings are cast in silence.")
    end,
    message = function(arg)
        local sub, rest = arg:match("^(%S*)%s*(.-)$")
        local fn = MESSAGE[sub:lower()] or (sub == "" and MESSAGE.list)
        if fn then return fn(rest) end
        Print("/ezb message [add <text> | remove <n> | clear | mine | test]")
    end,
    accent = SetAccent,
    thick = SetThick,
    priority = SetPriorityCommand,
}
COMMANDS.prio, COMMANDS.order = COMMANDS.priority, COMMANDS.priority
COMMANDS.heal = COMMANDS.healer
COMMANDS.untank, COMMANDS.unhealer, COMMANDS.dps = COMMANDS.unmark, COMMANDS.unmark, COMMANDS.unmark
COMMANDS.tanks, COMMANDS.healers = COMMANDS.roles, COMMANDS.roles

SLASH_EZBLESSINGS1 = "/ezb"
SLASH_EZBLESSINGS2 = "/ezblessings"
SlashCmdList.EZBLESSINGS = function(msg)
    local cmd, arg = msg:match("^(%S*)%s*(.-)%s*$")
    local fn = COMMANDS[cmd:lower()]
    if fn then
        fn(arg)
        Update()
    elseif cmd == "" then
        ns.OpenSettings()
    else
        for _, line in ipairs(HELP) do Print(line) end
    end
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local ev = CreateFrame("Frame")
ev:RegisterEvent("PLAYER_LOGIN")
ev:SetScript("OnEvent", function(self, event, unit, message)
    if event == "UI_ERROR_MESSAGE" then
        local isBounce = not issecret(message) and message == SPELL_FAILED_AURA_BOUNCED
        -- Your cast bounced off a blessing the rank check thought it could replace: remember that one.
        if not isBounce or not (lastCast and lastCast.guid) or GetTime() - lastCast.t > 1
            or UnitId("target") ~= lastCast.guid then
            return
        end
        waiting = nil
        local found = ScanBlessings("target")
        local f = found and found[lastCast.key]
        local id = lastCast.guid .. ":" .. lastCast.key
        if found and not f then
            -- Nothing of that kind in sight (Camp Benefits can do this): blocked until their Camp Benefits drops.
            local left = AuraLeft("target", ns.CAMP_BENEFITS)
            unseen[id] = GetTime() + (left and left > 0 and left or ns.UNSEEN_KEEP)
        elseif f and f.expires and not (f.mine or f.camp) then
            bounced[id] = f.expires
        else
            return
        end
        lastCast = nil
    end
    if event == "UNIT_AURA" and unit ~= "target" then return end
    if event == "PLAYER_TARGET_CHANGED" then current = nil end
    if event == "PLAYER_LOGIN" then
        -- Saved variables are loaded by now; only start listening once they exist.
        EzBlessingsDB = EzBlessingsDB or {}
        EzBlessingsDB.tanks = EzBlessingsDB.tanks or {}
        EzBlessingsDB.healers = EzBlessingsDB.healers or {}
        EzBlessingsDB.messages = EzBlessingsDB.messages or {}
        if type(EzBlessingsDB.priority) ~= "table" then EzBlessingsDB.priority = {} end
        ns.CleanPriorities(EzBlessingsDB.priority)
        EzBlessingsDB.campDebug, EzBlessingsDB.debugLog = nil, nil -- left by removed debug code (camp bounces)
        -- Before random lines, /ezb message kept a single line here.
        if type(EzBlessingsDB.message) == "string" then
            table.insert(EzBlessingsDB.messages, EzBlessingsDB.message)
            EzBlessingsDB.message = nil
        end
        if EzBlessingsDB.locked == nil then EzBlessingsDB.locked = true end
        if EzBlessingsDB.hideInInstances == nil then EzBlessingsDB.hideInInstances = true end
        if EzBlessingsDB.groupRoles == nil then EzBlessingsDB.groupRoles = true end
        EzBlessingsCharDB = EzBlessingsCharDB or {}
        local db = EzBlessingsCharDB
        -- 1.12 only had undead accents, and saved "none" for every character it saw: once, "none" becomes the race
        -- default (dwarves kept their dwarf lines then) and "locked"/"jawless" become undead (jawless = thick).
        if not db.accents2 then
            if db.accent == "none" then db.accent = nil end
            if OLD_ACCENTS[db.accent] ~= nil then db.accent, db.thick = "undead", OLD_ACCENTS[db.accent] end
            db.accents2 = true
        end
        if not ns.ACCENT[db.accent] then db.accent = ns.DEFAULT_ACCENT end
        db.thick = db.thick or false
        if EzAccentAPI then EzAccentAPI.OnAccentChanged(FromEzAccent) end
        -- Older versions could save the default anchor without TargetFrame, putting the button off-screen.
        local p = EzBlessingsDB.pos
        if p and p[1] == "LEFT" and p[2] == "RIGHT" and p[3] == -10 and p[4] == 10 then EzBlessingsDB.pos = nil end
        ApplyPosition()
        ns.BuildSettings()
        local AddFilter = (ChatFrameUtil and ChatFrameUtil.AddMessageEventFilter) or ChatFrame_AddMessageEventFilter
        if AddFilter then
            AddFilter("CHAT_MSG_SAY", LinkTarget)
            AddFilter("CHAT_MSG_WHISPER_INFORM", LinkTarget)
        end
        for _, e in ipairs({ "PLAYER_TARGET_CHANGED", "UNIT_AURA", "SPELLS_CHANGED", "PLAYER_REGEN_ENABLED", "PLAYER_ENTERING_WORLD",
            "UI_ERROR_MESSAGE" }) do
            self:RegisterEvent(e)
        end
        C_Timer.NewTicker(1, Update)
        -- Range has no event, so poll it faster than the full update.
        C_Timer.NewTicker(0.2, UpdateRange)
    end
    if event == "PLAYER_LOGIN" or event == "SPELLS_CHANGED" then
        RefreshSpells()
    end
    Update()
end)
