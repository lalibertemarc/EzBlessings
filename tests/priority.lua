-- Checks Priority.lua (your blessing order per class) outside the game (Lua 5.1, also in CI): lua tests/priority.lua
local ns = {}
GetBuildInfo = function() return "1.60.1", "0", "", 16001 end
for _, file in ipairs({ "Data.lua", "Priority.lua" }) do
    assert(loadfile(file))("EzBlessings", ns)
end

local failures = 0
local function Check(ok, msg)
    if not ok then
        failures = failures + 1
        print("FAIL: " .. msg)
    end
end
local function Text(list) return table.concat(list or {}, ",") end
local function Is(list, want, msg) Check(Text(list) == want, msg .. ": got " .. Text(list) .. ", want " .. want) end

local saved = {}
local list, own = ns.Priority(saved, "DRUID", false)
Is(list, "KINGS,WISDOM,SALVATION,LIGHT,MIGHT", "druid default")
Check(not own, "default is not yours")
Is((ns.Priority(saved, "MAGE", "TANK")), Text(ns.PRIORITY.MAGE), "a class with no tank order uses its own")
Is((ns.Priority(saved, nil, false)), Text(ns.PRIORITY.WARRIOR), "unknown class falls back to warrior")

-- Druid healers want Wisdom first.
Is(ns.MovePriority(saved, "DRUID", false, "WISDOM", -1), "WISDOM,KINGS,SALVATION,LIGHT,MIGHT", "move up")
list, own = ns.Priority(saved, "DRUID", false)
Check(own and saved.DRUID ~= nil, "moved order is saved as yours")
Is((ns.Priority(saved, "DRUID", "TANK")), Text(ns.TANK_PRIORITY.DRUID), "tank order untouched")
Check(ns.MovePriority(saved, "DRUID", false, "WISDOM", -1) == nil, "can't move past the top")
Check(ns.MovePriority(saved, "DRUID", false, "MIGHT", 1) == nil, "can't move past the bottom")
ns.MovePriority(saved, "DRUID", false, "WISDOM", 1)
Check(saved.DRUID == nil, "back to the default order drops the entry")

-- Leaving out and putting back.
Is(ns.UsePriority(saved, "DRUID", false, "MIGHT", false), "KINGS,WISDOM,SALVATION,LIGHT", "leave Might out")
Is(ns.UsePriority(saved, "DRUID", false, "MIGHT", true), "KINGS,WISDOM,SALVATION,LIGHT,MIGHT", "put back at the end")
Check(saved.DRUID == nil, "putting it back where it was is the default again")
ns.SetPriority(saved, "WARRIOR", false, { "KINGS" })
local none, why = ns.UsePriority(saved, "WARRIOR", false, "KINGS", false)
Check(none == nil and why, "the last blessing can't be left out")
local rows = ns.PriorityRows(saved, "WARRIOR", false)
Check(#rows == #ns.BLESSING_ORDER, "every blessing has a row")
Check(rows[1].key == "KINGS" and rows[1].used and not rows[2].used, "used rows first")

-- Whole orders.
Is(ns.SetPriority(saved, "PRIEST", false, { "WISDOM", "KINGS" }), "WISDOM,KINGS", "set an order")
none, why = ns.SetPriority(saved, "PRIEST", false, { "WISDOM", "WISDOM" })
Check(none == nil and why, "a repeat is refused")
none, why = ns.SetPriority(saved, "PRIEST", false, { "SANCTUARY" })
Check(none == nil and why, "Sanctuary doesn't exist in Forever")
Is((ns.Priority(saved, "PRIEST", false)), "WISDOM,KINGS", "a refused change leaves the order")
ns.SetPriority(saved, "WARRIOR", "TANK", { "MIGHT", "KINGS" })
Check(saved["TANK:WARRIOR"] ~= nil, "tank order saved apart")
ns.ResetPriority(saved, "WARRIOR", "TANK")
Check(saved["TANK:WARRIOR"] == nil, "tank order reset")
ns.SetPriority(saved, "MAGE", "TANK", { "MIGHT" })
Check(saved["TANK:MAGE"] == nil and saved.MAGE ~= nil, "no tank order for mages: their own order is set")

-- Healers: druids, paladins, priests and shamans have a healer order; druids and paladins have all three.
Is((ns.Priority(saved, "DRUID", "HEALER")), Text(ns.HEALER_PRIORITY.DRUID), "druid healer default")
Check(ns.HEALER_PRIORITY.DRUID[1] == "WISDOM", "healers want Wisdom first")
Check(ns.OrderRole("PALADIN", "TANK") and ns.OrderRole("PALADIN", "HEALER"), "paladins have three orders")
Check(ns.OrderRole("ROGUE", "HEALER") == nil, "no healer order for rogues")
Is((ns.Priority(saved, "ROGUE", "HEALER")), Text(ns.PRIORITY.ROGUE), "a rogue marked healer uses the class order")
Is(ns.MovePriority(saved, "DRUID", "HEALER", "SALVATION", -1), "WISDOM,SALVATION,KINGS,LIGHT,MIGHT", "move a healer's")
Check(saved["HEALER:DRUID"] ~= nil and saved.DRUID == nil and saved["TANK:DRUID"] == nil, "healer order saved apart")
ns.ResetPriority(saved, "DRUID", "HEALER")
Check(saved["HEALER:DRUID"] == nil, "healer order reset")
Check(ns.ParseRole("Healer") == "HEALER" and ns.ParseRole("heal") == "HEALER" and ns.ParseRole("tank") == "TANK",
    "roles by name")
Check(ns.ParseRole("dps") == nil and ns.ParseRole(nil) == nil, "no other roles")

-- Login cleanup.
local dirty = {
    DRUID = { "WISDOM", "SANCTUARY", "WISDOM", "KINGS" },
    ["TANK:ROGUE"] = { "MIGHT" },
    ["HEALER:WARRIOR"] = { "MIGHT" },
    ["HEALER:SHAMAN"] = { "KINGS", "WISDOM" },
    ["HEALER:PRIEST"] = { "WISDOM", "KINGS", "SALVATION", "LIGHT", "MIGHT" },
    ["DPS:DRUID"] = { "MIGHT" },
    [7] = { "MIGHT" },
    MONK = { "KINGS" },
    HUNTER = {},
    ROGUE = { "MIGHT", "KINGS", "SALVATION", "LIGHT" },
    SHAMAN = "nonsense",
}
ns.CleanPriorities(dirty)
Is(dirty.DRUID, "WISDOM,KINGS", "unknown and repeated keys dropped")
Check(dirty["TANK:ROGUE"] == nil and dirty.MONK == nil, "unknown classes dropped")
Check(dirty["HEALER:WARRIOR"] == nil and dirty["DPS:DRUID"] == nil and dirty[7] == nil, "unknown roles dropped")
Is(dirty["HEALER:SHAMAN"], "KINGS,WISDOM", "a healer order kept")
Check(dirty["HEALER:PRIEST"] == nil, "a healer order equal to the default dropped")
Check(dirty.HUNTER == nil and dirty.SHAMAN == nil, "empty or broken lists dropped")
Check(dirty.ROGUE == nil, "a list equal to the default dropped")

-- Typed names.
local names = { KINGS = "Kings", MIGHT = "Might", WISDOM = "Wisdom", SALVATION = "Salvation", LIGHT = "Light" }
Check(ns.ParseBlessing("Wisdom", names) == "WISDOM", "blessing by name")
Check(ns.ParseBlessing("sal", names) == "SALVATION", "blessing by start")
Check(ns.ParseBlessing("x", names) == nil, "unknown blessing")
Check(ns.ParseBlessing("sanctuary", names) == nil, "no Sanctuary in Forever")
Check(ns.ParseClass("Druid") == "DRUID", "class by English name")
Check(ns.ParseClass("druide", { druide = "DRUID" }) == "DRUID", "class by client name")
Check(ns.ParseClass("monk") == nil, "unknown class")

-- Classic Era: Sanctuary exists, and "sa" is two blessings.
local era = {}
GetBuildInfo = function() return "1.15.9", "0", "", 11509 end
for _, file in ipairs({ "Data.lua", "Priority.lua" }) do
    assert(loadfile(file))("EzBlessings", era)
end
Check(era.ParseBlessing("sanc") == "SANCTUARY", "Era: Sanctuary")
Check(era.ParseBlessing("sa") == nil, "Era: ambiguous start")
Check(#era.BLESSING_ORDER == 6, "Era: six blessings")

if failures > 0 then
    print(failures .. " failure(s)")
    os.exit(1)
end
print("priority: all good")
