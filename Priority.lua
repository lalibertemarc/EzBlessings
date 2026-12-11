-- Your own blessing order per class (options subpage "Priorities", /ezb priority). No game API: tests/priority.lua
-- runs it outside the game. Saved account-wide in EzBlessingsDB.priority[id] = { blessing keys, most wanted first },
-- id = class file ("DRUID"), or role .. ":" .. class for players marked with a role: "TANK:DRUID" (only classes in
-- ns.TANK_PRIORITY), "HEALER:DRUID" (only classes in ns.HEALER_PRIORITY). role = nil (class order), "TANK", "HEALER".
-- A class without an entry uses Data.lua's order; a change that lands back on that order drops the entry, so
-- default changes in later versions still reach it. Every function here keeps the saved lists valid (known keys,
-- no repeats, at least one), so Core can use them as they are.
local _, ns = ...

-- Classes in the editor's and /ezb priority's order.
ns.PRIORITY_CLASSES = { "WARRIOR", "ROGUE", "HUNTER", "MAGE", "WARLOCK", "PRIEST", "DRUID", "PALADIN", "SHAMAN" }

-- Every blessing in a fixed order, for the ones left out of a list (only those this client has).
ns.BLESSING_ORDER = {}
for _, key in ipairs({ "KINGS", "MIGHT", "WISDOM", "SALVATION", "LIGHT", "SANCTUARY" }) do
    if ns.BLESSINGS[key] then ns.BLESSING_ORDER[#ns.BLESSING_ORDER + 1] = key end
end

-- Roles with orders of their own, in the editor's order, and their default orders per class.
ns.ROLES = { "TANK", "HEALER" }
ns.ROLE_PRIORITY = { TANK = ns.TANK_PRIORITY, HEALER = ns.HEALER_PRIORITY }

-- The role whose order class uses: role if the class has an order for it (a mage marked as tank uses the mage
-- order), else nil.
function ns.OrderRole(class, role)
    local orders = role and ns.ROLE_PRIORITY[role]
    return orders and class and orders[class] and role or nil
end
local OrderRole = ns.OrderRole

local function Id(class, role)
    return role and role .. ":" .. class or class
end

function ns.DefaultPriority(class, role)
    role = OrderRole(class, role)
    return (role and ns.ROLE_PRIORITY[role][class]) or ns.PRIORITY[class] or ns.PRIORITY.WARRIOR
end

-- The order to use: yours if you set one, else the default. Second value: true when it's yours.
function ns.Priority(saved, class, role)
    role = OrderRole(class, role)
    local own = saved and class and saved[Id(class, role)]
    if own then return own, true end
    return ns.DefaultPriority(class, role), false
end

local function Same(a, b)
    if #a ~= #b then return false end
    for i = 1, #a do
        if a[i] ~= b[i] then return false end
    end
    return true
end

-- Known keys only, each once. Returns a new list.
local function Clean(list)
    local out, seen = {}, {}
    for _, key in ipairs(type(list) == "table" and list or {}) do
        if ns.BLESSINGS[key] and not seen[key] then
            out[#out + 1], seen[key] = key, true
        end
    end
    return out
end

-- Stores list as the order for class (cleaned), or drops the entry when it's empty or the default.
-- Returns the order now in use.
local function Store(saved, class, role, list)
    role = OrderRole(class, role)
    list = Clean(list)
    if #list == 0 or Same(list, ns.DefaultPriority(class, role)) then
        saved[Id(class, role)] = nil
    else
        saved[Id(class, role)] = list
    end
    return ns.Priority(saved, class, role)
end

-- At login: drops unknown classes and blessings (a Sanctuary from Classic Era, an old key), repeats, empty lists
-- and lists that are the default anyway.
function ns.CleanPriorities(saved)
    local ids = {}
    for id in pairs(saved) do ids[#ids + 1] = id end
    for _, id in ipairs(ids) do
        local list = saved[id]
        saved[id] = nil
        local role, class = tostring(id):match("^(%u+):(.+)$")
        class = class or id
        if ns.PRIORITY[class] and (not role or OrderRole(class, role)) then Store(saved, class, role, list) end
    end
end

-- The editor's rows: the order in use, then every blessing left out. { key, used } each.
function ns.PriorityRows(saved, class, role)
    local list, own = ns.Priority(saved, class, role)
    local rows, used = {}, {}
    for _, key in ipairs(list) do
        rows[#rows + 1] = { key = key, used = true }
        used[key] = true
    end
    for _, key in ipairs(ns.BLESSING_ORDER) do
        if not used[key] then rows[#rows + 1] = { key = key, used = false } end
    end
    return rows, own
end

-- Sets the whole order. Returns it, or nil and why.
function ns.SetPriority(saved, class, role, keys)
    local list = Clean(keys)
    if #list == 0 then return nil, "no blessing named" end
    if #list < #keys then return nil, "a blessing is named twice or unknown" end
    return Store(saved, class, role, list)
end

-- Moves key one place up (dir -1) or down (+1) among the blessings in use. Returns the order, or nil.
function ns.MovePriority(saved, class, role, key, dir)
    local list = { unpack((ns.Priority(saved, class, role))) }
    for i, k in ipairs(list) do
        if k == key then
            local j = i + dir
            if j < 1 or j > #list then return nil end
            list[i], list[j] = list[j], list[i]
            return Store(saved, class, role, list)
        end
    end
end

-- Puts key at the end of the order (on), or leaves it out (off). The last one can't be left out.
-- Returns the order, or nil and why.
function ns.UsePriority(saved, class, role, key, on)
    if not ns.BLESSINGS[key] then return nil, "unknown blessing" end
    local list = { unpack((ns.Priority(saved, class, role))) }
    for i, k in ipairs(list) do
        if k == key then
            if on then return list end
            if #list == 1 then return nil, "at least one blessing is needed" end
            table.remove(list, i)
            return Store(saved, class, role, list)
        end
    end
    if not on then return list end
    list[#list + 1] = key
    return Store(saved, class, role, list)
end

function ns.ResetPriority(saved, class, role)
    saved[Id(class, OrderRole(class, role))] = nil
end

-- A role typed by the player ("tank", "healer", "heal"), or nil.
function ns.ParseRole(word)
    word = word and word:lower()
    if word == "tank" then return "TANK" end
    if word == "healer" or word == "heal" then return "HEALER" end
end

-- A blessing typed by the player: its key, a word of its name in this client ("might", "wisdom") or a start of
-- either that fits only one ("sal", "sanc"). names = key -> name shown, may be nil.
function ns.ParseBlessing(word, names)
    word = word:lower()
    local found
    for _, key in ipairs(ns.BLESSING_ORDER) do
        local short = names and names[key] and names[key]:lower()
        if word == key:lower() or word == short then return key end
        if #word >= 2 and (key:lower():sub(1, #word) == word or (short and short:sub(1, #word) == word)) then
            if found then return nil end
            found = key
        end
    end
    return found
end

-- A class typed by the player: its English name or the one this client shows (localized = lowercase name -> class).
function ns.ParseClass(word, localized)
    word = word:lower()
    for _, class in ipairs(ns.PRIORITY_CLASSES) do
        if word == class:lower() then return class end
    end
    return localized and localized[word]
end
