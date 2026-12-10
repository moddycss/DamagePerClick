-- DamagePerClick - created with the help of AI (Claude). MIT licensed.
-- Shows expected spell numbers (damage, healing, mana, DPS ...) on your action
-- bar buttons and in their mouseover tooltip. Every number can be switched on
-- or off separately for the button and for the tooltip in the settings window.
-- Damage = tooltip base damage + spell power * coefficient, reduced by the
-- target's level-based resistance.

local ADDON = ...
local DB

local DEFAULTS = {
    enabled           = true,   -- master switch: numbers on action buttons
    tooltipEnabled    = true,   -- master switch: tooltip section
    useResist         = false,  -- average partial resists vs higher-level mobs (off: show a normal hit)
    useArmor          = true,   -- reduce physical damage by estimated target armor
    tooltipIncludesSP = true,   -- modern tooltips show damage incl. spell power and talents
    fontSize          = 12,
    thickOutline      = true,   -- thick black border around the numbers
    cdm               = true,   -- also show numbers on Cooldown Manager icons
    showKill          = true,   -- skull on the button if the next cast kills the target
    dotAboveIcons     = true,   -- damage left on your DoT, above its button / Cooldown Manager icon
    colors            = {},     -- custom text colour per number: [key] = { r, g, b }
    pos               = {},     -- custom spot on the button per number: [key] = "TOPLEFT" ...
    -- Spell lists: spells you have unticked (by lower-case name; every spell is on by default)
    hideBar           = {},     -- no numbers on the action bar for these
    hideCDM           = {},     -- no numbers on the Cooldown Manager for these
    seenNames         = {},     -- spells/items seen on your bars or Cooldown Manager: [lower] = "Name"
    -- which numbers are shown on the action buttons
    bar = {
        dmgInstant = true,  dmgTotal = true,  dps = false, dmgPerRes = false, spBonus = false,
        healInstant = true, healTotal = true, hps = false, healPerRes = false, hpBonus = false,
        mana = true, selfCost = true, manaDrain = true,
    },
    -- which numbers are shown in the mouseover tooltip
    tip = {
        dmgInstant = true,  dmgTotal = true,  dps = true,  dmgPerRes = true,  spBonus = true,
        healInstant = true, healTotal = true, hps = true,  healPerRes = true,  hpBonus = true,
        mana = true, selfCost = true, manaDrain = true,
    },
}

---------------------------------------------------------------------------
-- Optional exact coefficients per spell name (overrides the formula).
-- Example:  ["Shadow Word: Pain"] = { dot = 1.10 },
--           ["Flame Shock"]       = { direct = 0.15, dot = 0.52 },
---------------------------------------------------------------------------
local OVERRIDES = {
}

local SCHOOLS = { holy = 2, fire = 3, nature = 4, frost = 5, shadow = 6, arcane = 7 }

local BAR_PREFIXES = {
    "ActionButton",
    "MultiBarBottomLeftButton",
    "MultiBarBottomRightButton",
    "MultiBarRightButton",
    "MultiBarLeftButton",
    "MultiBar5Button",
    "MultiBar6Button",
    "MultiBar7Button",
}

local buttons = {}

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------
local function Print(msg)
    print("|cff33ff99DamagePerClick|r: " .. tostring(msg))
end

-- Midnight-era "secret values" can't be used in addon math during combat.
local function Safe(v)
    if v ~= nil and issecretvalue and issecretvalue(v) then return nil end
    return v
end

-- Small in-memory log shown in the debug window
local logLines = {}
local function Log(msg)
    table.insert(logLines, date("%H:%M:%S") .. "  " .. tostring(msg))
    if #logLines > 60 then table.remove(logLines, 1) end
end

-- Your own stats (weapon damage, spell power, mana regen ...) are also hidden
-- from addons during combat in Forever. Stat() remembers the last values that
-- were readable (before the fight) and uses those while they are hidden.
local statCache = {}
local ForEachTargetDebuffFrame   -- defined in the DoT section
local lastAuraScanMethod = "none"
local dotsByName = {}       -- DoT tracking: [spell name] = { start, duration, total, interval, guid, serial }
local usingCachedStats = false
local function Stat(key, ...)
    local n = select("#", ...)
    local vals = { ... }
    for i = 1, n do
        if issecretvalue and issecretvalue(vals[i]) then
            local c = statCache[key]
            if c then
                usingCachedStats = true
                return unpack(c, 1, c.n)
            end
            return nil
        end
    end
    vals.n = n
    statCache[key] = vals
    return ...
end

local function Round(x)
    return math.floor(x + 0.5)
end

---------------------------------------------------------------------------
-- Tooltip parsing
---------------------------------------------------------------------------
local function Blank(text, s, e)
    return text:sub(1, s - 1) .. string.rep("#", e - s + 1) .. text:sub(e + 1)
end

-- True if the mana amount at position s is taken from an enemy (Mana Burn etc.)
local function IsManaLoss(text, s)
    local before = text:sub(math.max(1, s - 14), s - 1)
    if before:find("destroy") or before:find("burn") or before:find("drain") then return true end
    local after = text:sub(s):match("^%d+ mana(%s*%a*)")
    return after and after:find("per") ~= nil
end

local function MaxMana()
    return Safe(Stat("maxMana", UnitPowerMax("player", 0))) or 0
end

local function BaseManaRegen()
    if not GetManaRegen then return 0 end
    local base = Safe(Stat("manaRegen", GetManaRegen()))
    return base or 0
end

-- Mana the player gains from one use of the spell/item (0 if none)
local function ParseMana(text)
    local s, e, a, b, c

    -- Evocation (classic): "1500% of your normal mana regeneration ... lasts 8 sec"
    s, e, a = text:find("(%d+)%% of your normal mana regeneration")
    if s then
        local dur = text:match("lasts (%d+%.?%d*) sec") or text:match("for (%d+%.?%d*) sec")
        if dur then return tonumber(a) / 100 * BaseManaRegen() * tonumber(dur) end
    end

    -- Evocation (Forever): "your mana regeneration is active and increased by 1500%. Lasts 8 sec."
    s, e, a = text:find("mana regeneration[%a%s]-increased by (%d+)%%")
    if s then
        local dur = text:match("lasts (%d+%.?%d*) sec") or text:match("for (%d+%.?%d*) sec")
        if dur then return (1 + tonumber(a) / 100) * BaseManaRegen() * tonumber(dur) end
    end

    -- "15% of your total mana every 2 sec for 8 sec" / Cannibalize "7% of total mana every 2 sec for 10 sec"
    s, e, a, b, c = text:find("(%d+)%% of [%a%s]-mana every (%d+%.?%d*) sec.-for (%d+%.?%d*) sec")
    if s then return tonumber(a) / 100 * MaxMana() * tonumber(c) / tonumber(b) end

    -- "restores 60% of your maximum mana"
    s, e, a = text:find("(%d+)%% of your [%a%s]-mana")
    if s and not IsManaLoss(text, s) then return tonumber(a) / 100 * MaxMana() end

    -- Drain Mana / totems: "50 mana every 1 sec ... lasts 5 sec"
    s, e, a, b = text:find("(%d+) mana every (%d+%.?%d*) sec")
    if s and not IsManaLoss(text, s) then
        local rest = text:sub(e + 1)
        local dur = rest:match("for (%d+%.?%d*) sec") or rest:match("lasts (%d+%.?%d*) sec")
        if dur then return tonumber(a) * tonumber(dur) / tonumber(b) end
    end

    -- Mana gems / potions: "restores 375 to 425 mana"
    s, e, a, b = text:find("(%d+) to (%d+) mana")
    if s and not IsManaLoss(text, s) then return (tonumber(a) + tonumber(b)) / 2 end

    -- Life Tap etc.: "converts 38 health into 38 mana" / "restores 50 mana"
    s, e, a = text:find("(%d+) mana")
    if s and not IsManaLoss(text, s) then return tonumber(a) end

    return 0
end

-- Healing. Returns { direct, dot, duration } and the text with heal parts blanked
local function ParseHeal(text)
    local h = { direct = 0, dot = 0, duration = 0 }
    if not (text:find("heal") or text:find("restore") or text:find("regenerat")
            or text:find("absorb")) then return h, text end
    local s, e, a, b, c

    -- Shields count as healing: "absorbing 44 damage", "absorbs 165 fire damage"
    s, e, a = text:find("absorb%a*%s+(%d+)%s+%a*%s*damage")
    if s then
        h.direct, h.absorb = tonumber(a), true
        return h, Blank(text, s, e)
    end

    -- Percentage of your health (Cannibalize: "7% of total health every 2 sec for 10 sec")
    local maxHP = Safe(Stat("maxHP", UnitHealthMax("player"))) or 0
    s, e, a, b, c = text:find("(%d+)%% of [%a%s]-health[^.]-every (%d+%.?%d*) sec.-for (%d+%.?%d*) sec")
    if s then
        h.dot = tonumber(a) / 100 * maxHP * tonumber(c) / tonumber(b)
        h.duration, h.noScale = tonumber(c), true
        return h, Blank(text, s, e)
    end
    s, e, a, b = text:find("(%d+)%% of [%a%s]-health over (%d+%.?%d*) sec")
    if s then
        h.dot, h.duration, h.noScale = tonumber(a) / 100 * maxHP, tonumber(b), true
        return h, Blank(text, s, e)
    end
    s, e, a = text:find("(%d+)%% of [%a%s]-health")
    if s and (text:find("heal") or text:find("restore")) then
        h.direct, h.noScale = tonumber(a) / 100 * maxHP, true
        return h, Blank(text, s, e)
    end

    -- Heal over time
    s, e, a, b = text:find("heals? the target of (%d+) damage over (%d+%.?%d*) sec")  -- Renew
    if not s then s, e, a, b = text:find("another (%d+) over (%d+%.?%d*) sec") end      -- Regrowth
    if not s then s, e, a, b = text:find("heals?[%a%s]-for (%d+) over (%d+%.?%d*) sec") end -- Rejuvenation
    if not s then s, e, a, b = text:find("restores? (%d+) health over (%d+%.?%d*) sec") end -- bandage
    if s then
        h.dot, h.duration = tonumber(a), tonumber(b)
        text = Blank(text, s, e)
    end

    -- Direct heal, range
    s, e, a, b = text:find("restores? (%d+) to (%d+) health")                         -- potions
    if not s and text:find("heal") then
        local pos = 1
        while true do
            local s2, e2, a2, b2 = text:find("for (%d+) to (%d+)", pos)               -- "heals ... for 47 to 58"
            if not s2 then break end
            if not text:sub(e2 + 1, e2 + 25):match("^%s*%a*%s*damage") then
                s, e, a, b = s2, e2, a2, b2
                break
            end
            pos = e2 + 1
        end
    end
    if s then
        h.direct = (tonumber(a) + tonumber(b)) / 2
        text = Blank(text, s, e)
    else
        -- Direct heal, single value
        s, e, a = text:find("restores? (%d+) life")                                     -- healthstone
        if not s then s, e, a = text:find("restores? (%d+) health") end
        if not s then
            s, e, a = text:find("heals?[%a%s]-for (%d+)")
            if s then
                local nxt = text:sub(e + 1, e + 20)
                if nxt:match("^ to") or nxt:match("^ over") or nxt:match("^%%")
                   or nxt:match("^%s*%a*%s*damage") then s = nil end
            end
        end
        if s then
            h.direct = tonumber(a)
            text = Blank(text, s, e)
        end
    end
    return h, text
end

---------------------------------------------------------------------------
-- Weapon-based abilities (Sinister Strike, Heroic Strike, Backstab, Multi-Shot,
-- Mortal Strike, Execute, Bloodthirst ...). Uses the average hit from the
-- character sheet, which already includes attack power.
---------------------------------------------------------------------------
local function WeaponAvg(which)
    if which == "ranged" then
        if not UnitRangedDamage then return 0 end
        local _, mn, mx = Stat("ranged", UnitRangedDamage("player"))
        mn, mx = Safe(mn), Safe(mx)
        return (mn and mx) and (mn + mx) / 2 or 0
    end
    if not UnitDamage then return 0 end
    local mn, mx, omn, omx = Stat("melee", UnitDamage("player"))
    if which == "off" then
        omn, omx = Safe(omn), Safe(omx)
        return (omn and omx and omx > 0) and (omn + omx) / 2 or 0
    end
    mn, mx = Safe(mn), Safe(mx)
    return (mn and mx) and (mn + mx) / 2 or 0
end

local function AttackPower()
    if not UnitAttackPower then return 0 end
    local base, pos, neg = Stat("ap", UnitAttackPower("player"))
    return (Safe(base) or 0) + (Safe(pos) or 0) + (Safe(neg) or 0)
end

local function HasSchoolDamage(text)
    for school in pairs(SCHOOLS) do
        if text:find(school .. " damage") then return true end
    end
    return false
end

-- Returns damage (number) and extra info, or nil if not weapon-based
local function ParseWeapon(text)
    if HasSchoolDamage(text) then return nil end
    local ranged = text:find("ranged") ~= nil
    local function W() return WeaponAvg(ranged and "ranged" or "main") end
    local a, b

    -- Execute: "causing 125 damage and converting each extra point of rage into 3 additional damage"
    a = text:match("each extra point of rage into (%d+) additional damage")
    if a then
        b = text:match("causing (%d+) damage")
        if b then return tonumber(b), { perRage = tonumber(a) } end
    end
    -- Bloodthirst: "45% of your attack power plus 30"
    a, b = text:match("(%d+)%% of your attack power plus (%d+)")
    if a then return tonumber(a) / 100 * AttackPower() + tonumber(b) end
    a = text:match("(%d+)%% of your attack power")
    if a then return tonumber(a) / 100 * AttackPower() end
    -- Hemorrhage: "100% weapon damage (145% if a dagger is equipped)"
    a, b = text:match("(%d+)%% weapon damage %((%d+)%% if a dagger is equipped%)")
    if a then
        local pct = tonumber(a)
        local itemID = GetInventoryItemID and GetInventoryItemID("player", 16)
        if itemID and C_Item and C_Item.GetItemInfoInstant then
            local _, _, _, _, _, classID, subClassID = C_Item.GetItemInfoInstant(itemID)
            if classID == 2 and subClassID == 15 then pct = tonumber(b) end
        end
        return pct / 100 * WeaponAvg("main")
    end
    -- Claw: "140% normal damage plus 27"
    a, b = text:match("(%d+)%% normal damage plus (%d+)")
    if a then return tonumber(a) / 100 * WeaponAvg("main") + tonumber(b) end
    -- Maul: "increases the druid's next attack by 18 damage"
    a = text:match("next attack by (%d+) damage")
    if a then return WeaponAvg("main") + tonumber(a) end
    -- Multi-Shot (Forever): "fires several missiles, hitting 3 targets." (plain ranged damage)
    if text:find("fires several missiles") and not text:find("additional %d+ damage") then
        return WeaponAvg("ranged")
    end
    -- Backstab / Ambush / Shred: "150% weapon damage plus 11", "225% damage plus 54"
    a, b = text:match("(%d+)%% weapon damage plus (%d+)")
    if not a then a, b = text:match("(%d+)%% damage plus (%d+)") end
    if a then return tonumber(a) / 100 * W() + tonumber(b) end
    -- Mortal Strike / Cleave / Overpower / Slam: "weapon damage plus 85"
    a = text:match("weapon damage plus (%d+)")
    if a then return W() + tonumber(a) end
    -- Sinister Strike: "3 damage in addition to your normal weapon damage"
    a = text:match("(%d+) damage in addition to your normal weapon damage")
    if a then return W() + tonumber(a) end
    -- Heroic Strike / Raptor Strike / Maul: "increases melee damage by 11"
    a = text:match("increases melee damage by (%d+)")
    if a then return WeaponAvg("main") + tonumber(a) end
    -- Aimed Shot: "increases ranged damage by 70"
    a = text:match("increases ranged damage by (%d+)")
    if a then return WeaponAvg("ranged") + tonumber(a) end
    -- Multi-Shot: "fires several missiles ... for an additional 75 damage"
    a = text:match("for an additional (%d+) damage")
    if a and text:find("fire") then return WeaponAvg("ranged") + tonumber(a) end
    -- Claw: "causing 27 additional damage"
    a = text:match("causing (%d+) additional damage")
    if a then return WeaponAvg("main") + tonumber(a) end
    -- Whirlwind: "weapon damage from both melee weapons"
    if text:find("weapon damage from both") then return WeaponAvg("main") + WeaponAvg("off") end
    -- "150% weapon damage" / plain "weapon damage"
    a = text:match("(%d+)%% weapon damage")
    if a then return tonumber(a) / 100 * W() end
    if text:find("causing weapon damage") or text:find("normal weapon damage") then return W() end
    return nil
end

-- Returns { direct = avg instant dmg, dot = total periodic dmg,
--           duration = sec, school = index or nil }  or nil
local function ParseDescription(desc)
    if not desc or desc == "" then return nil end

    local text = desc:gsub("|c%x%x%x%x%x%x%x%x", ""):gsub("|r", ""):lower()
    text = text:gsub("(%d),(%d)", "%1%2")
    text = text:gsub("\226\128\147", "-"):gsub("\226\128\148", "-")   -- en/em dash -> "-"
    text = text:gsub("\194\160", " ")                                   -- non-breaking space

    -- Costs to yourself (runes, some trinkets) are not damage on the target
    local selfCost
    for _, pat in ipairs({
        "(%d+) to (%d+) damage to you", "(%d+) damage to you",
        "cost of (%d+) to (%d+) life", "cost of (%d+) to (%d+) health",
        "cost of (%d+) life", "cost of (%d+) health",
    }) do
        local s1, e1, a1, b1 = text:find(pat)
        if s1 then
            selfCost = b1 and (tonumber(a1) + tonumber(b1)) / 2 or tonumber(a1)
            text = Blank(text, s1, e1)
            break
        end
    end

    local r = { direct = 0, dot = 0, duration = 0, mana = ParseMana(text), selfCost = selfCost }
    r.heal, text = ParseHeal(text)
    local function NoteSchool(word)
        if not r.school and word and SCHOOLS[word] then r.school = SCHOOLS[word] end
    end

    -- Drain Mana (Forever): "transfers 44 mana every 1 sec from the target to the
    -- caster. lasts 5 sec." -> what you gain is also what the target loses
    if r.mana > 0 and text:find("mana every") and text:find("from the target") then
        r.manaDrain = r.mana
    end

    -- Mana Burn (Forever): "drains 199 to 211 mana from a target. For each mana
    -- drained in this way, the target takes 0.5 shadow damage."
    do
        local s1, e1, a1, b1 = text:find("drains (%d+) to (%d+) mana from")
        if not s1 then s1, e1, a1, b1 = text:find("destroys (%d+) to (%d+) mana") end
        if s1 then
            local avg = (tonumber(a1) + tonumber(b1)) / 2
            r.manaDrain = avg
            text = Blank(text, s1, e1)
            local s2, e2, f, school = text:find("(%d+%.?%d*) (%a+) damage")
            if s2 then
                r.direct = avg * tonumber(f)
                NoteSchool(school)
            end
            return r
        end
    end

    -- Finishing moves: "1 point : 6-10 damage", "2 points: 40 damage over 10 sec" ...
    local combo, comboMax = {}, 0
    local pos = 1
    while true do
        local s1, e1, n = text:find("(%d) points?%s*:", pos)
        if not s1 then break end
        local nextStart = text:find("%d points?%s*:", e1 + 1)
        local rest = text:sub(e1 + 1, (nextStart or #text + 1) - 1)
        rest = rest:match("^[^\n]*") or rest
        n = tonumber(n)
        if rest:find("damage") then
            local entry = { direct = 0, dot = 0, duration = 0 }
            local a, b = rest:match("(%d+)%s*%-%s*(%d+)")
            if not a then a, b = rest:match("(%d+) to (%d+)") end
            local over = rest:match("over (%d+%.?%d*) sec")
            if a then
                entry.direct = (tonumber(a) + tonumber(b)) / 2
            else
                local single = rest:match("(%d+)")
                if single and over then
                    entry.dot, entry.duration = tonumber(single), tonumber(over)
                elseif single then
                    entry.direct = tonumber(single)
                end
            end
            if entry.direct > 0 or entry.dot > 0 then
                combo[n] = entry
                if n > comboMax then comboMax = n end
            end
        end
        pos = e1 + 1
    end
    if comboMax > 0 then
        r.combo, r.comboMax = combo, comboMax
        return r            -- damage comes from the table, nothing else to parse
    end

    local weaponDmg, extra = ParseWeapon(text)
    if weaponDmg and weaponDmg > 0 then
        r.direct, r.weapon = weaponDmg, true
        r.perRage = extra and extra.perRage
        return r
    end

    local s, e, a, b, c, d

    -- 1) Periodic, written per tick ------------------------------------
    -- "26 arcane damage each second for 3 sec"
    s, e, a, b, c = text:find("(%d+)%s+(%a*)%s*damage each second for (%d+%.?%d*) sec")
    if s then
        r.duration = tonumber(c); r.dot = tonumber(a) * r.duration
        NoteSchool(b); text = Blank(text, s, e)
    else
        -- "10 shadow damage every 3 sec for 15 sec" / "... every 1 sec. lasts 5 sec"
        s, e, a, b, c, d = text:find("(%d+)%s+(%a*)%s*damage every (%d+%.?%d*) sec.-for (%d+%.?%d*) sec")
        if not s then
            s, e, a, b, c, d = text:find("(%d+)%s+(%a*)%s*damage every (%d+%.?%d*) sec.-lasts (%d+%.?%d*) sec")
        end
        if s then
            r.duration = tonumber(d); r.dot = tonumber(a) * r.duration / tonumber(c)
            NoteSchool(b); text = Blank(text, s, e)
        else
            -- Drain Life: "transfers 10 health every 1 sec ... lasts 5 sec"
            s, e, a, c, d = text:find("(%d+) health every (%d+%.?%d*) sec.-lasts (%d+%.?%d*) sec")
            if s then
                r.duration = tonumber(d); r.dot = tonumber(a) * r.duration / tonumber(c)
                r.school = r.school or SCHOOLS.shadow; text = Blank(text, s, e)
            end
        end
    end

    -- 2) Periodic, written as a total: "30 shadow damage over 18 sec" ---
    if r.dot == 0 then
        s, e, a, b, c = text:find("(%d+)%s+(%a*)%s*damage[%a%s]-over (%d+%.?%d*) sec")
        if s then
            r.dot = tonumber(a); r.duration = tonumber(c)
            NoteSchool(b); text = Blank(text, s, e)
        end
    end

    -- 3) Direct range: "13 to 18 shadow damage" -------------------------
    s, e, a, b, c = text:find("(%d+) to (%d+)%s+(%a*)%s*damage")
    if s then
        r.direct = (tonumber(a) + tonumber(b)) / 2
        NoteSchool(c); text = Blank(text, s, e)
    else
        -- 4) Direct single value: "25 fire damage immediately" ----------
        s, e, a, b = text:find("(%d+)%s+(%a*)%s*damage")
        local before = s and text:sub(math.max(1, s - 12), s - 1) or ""
        if s and not (before:find("absorb") or before:find("reduc") or before:find("prevent")) then
            r.direct = tonumber(a)
            NoteSchool(b); text = Blank(text, s, e)
        end
    end

    if r.direct == 0 and r.dot == 0 and r.mana == 0 and not r.selfCost
       and r.heal.direct == 0 and r.heal.dot == 0 then return nil end
    return r
end

---------------------------------------------------------------------------
-- Spell data
---------------------------------------------------------------------------
local function GetSpellData(spellID)
    local name, castTime, maxRange
    if C_Spell and C_Spell.GetSpellInfo then
        local info = C_Spell.GetSpellInfo(spellID)
        if info then name, castTime, maxRange = info.name, info.castTime, info.maxRange end
    elseif GetSpellInfo then
        local _
        name, _, _, castTime, _, maxRange = GetSpellInfo(spellID)
    end

    local desc
    if C_Spell and C_Spell.GetSpellDescription then
        desc = C_Spell.GetSpellDescription(spellID)
    elseif GetSpellDescription then
        desc = GetSpellDescription(spellID)
    end
    return name, Safe(castTime) or 0, Safe(desc), Safe(maxRange)
end

-- Per-spell results that never change for a given spell ID (wiped on SPELLS_CHANGED)
local channelCache, kindCache = {}, {}

local function IsChanneledUncached(spellID)
    if not (C_TooltipInfo and C_TooltipInfo.GetSpellByID) then return nil end
    local ok, data = pcall(C_TooltipInfo.GetSpellByID, spellID)
    if not ok or not data or not data.lines then return nil end
    for _, line in ipairs(data.lines) do
        local t = Safe(line.leftText)
        if t and t:lower():find("channeled") then return true end
        t = Safe(line.rightText)
        if t and t:lower():find("channeled") then return true end
    end
    return false
end

local function IsChanneled(spellID)
    local c = channelCache[spellID]
    if c == nil then
        c = IsChanneledUncached(spellID)
        if c == nil then return false end   -- data not ready: don't cache, try again later
        channelCache[spellID] = c
    end
    return c
end

local function LowLevelPenalty(spellID)
    if not (C_Spell and C_Spell.GetSpellLevelLearned) then return 1 end
    local ok, lvl = pcall(C_Spell.GetSpellLevelLearned, spellID)
    lvl = ok and Safe(lvl)
    if lvl and lvl > 0 and lvl < 20 then
        return 1 - (20 - lvl) * 0.0375
    end
    return 1
end

-- Classic-style spell power coefficients.
local function GetCoefficients(spellID, name, castTimeMs, parsed)
    local o = name and OVERRIDES[name]
    if o then return o.direct or 0, o.dot or 0 end

    local castSec = math.max((castTimeMs or 0) / 1000, 1.5) -- instants count as 1.5 s
    local ct = castSec / 3.5
    local dotC = (parsed.duration or 0) / 15
    local directCoef, dotCoef = 0, 0

    if parsed.dot > 0 and IsChanneled(spellID) then
        dotCoef = (parsed.duration or 0) / 3.5
        directCoef = parsed.direct > 0 and ct or 0
    elseif parsed.direct > 0 and parsed.dot > 0 then
        -- hybrid spell: split the budget between the two parts
        directCoef = (ct * ct) / (ct + dotC)
        dotCoef    = (dotC * dotC) / (ct + dotC)
    elseif parsed.direct > 0 then
        directCoef = ct
    else
        dotCoef = dotC
    end

    local p = LowLevelPenalty(spellID)
    return directCoef * p, dotCoef * p
end

local function GetSpellPower(school)
    if not GetSpellBonusDamage then return 0 end
    if school then return Safe(Stat("sp" .. school, GetSpellBonusDamage(school))) or 0 end
    local best = 0                         -- unknown school: best caster school
    for i = 2, 7 do
        local v = Safe(Stat("sp" .. i, GetSpellBonusDamage(i))) or 0
        if v > best then best = v end
    end
    return best
end

local function GetHealingPower()
    if not GetSpellBonusHealing then return 0 end
    return Safe(Stat("hp", GetSpellBonusHealing())) or 0
end

-- Average partial-resist reduction from the target's level-based resistance.
-- NPC resistance comes from level and is the same for every magic school,
-- so this only needs to know that the damage is magic.
local function GetResistMultiplier(isMagic)
    if not DB.useResist or not isMagic then return 1 end
    -- In instances/combat these can be "secret"; Safe() turns that into "unknown"
    if not Safe(UnitExists("target")) or not Safe(UnitCanAttack("player", "target")) then return 1 end
    local pl = Safe(UnitLevel("player"))
    local tl = Safe(UnitLevel("target"))
    if not pl or not tl or pl < 1 then return 1 end
    if tl == -1 then tl = pl + 3 end      -- ?? / boss
    local diff = tl - pl
    if diff <= 0 then return 1 end
    local resistance = diff * 8
    -- 75% cap = 5 x caster level, but never below level 20 (100 resistance),
    -- otherwise low-level characters would lose ~24% vs a mob one level higher
    local avg = math.min(0.75, 0.75 * resistance / (math.max(pl, 20) * 5))
    return 1 - avg
end

-- Current combo points (nil if the game hides the value)
local function GetCurrentComboPoints()
    local cp
    if UnitPower and Enum and Enum.PowerType and Enum.PowerType.ComboPoints then
        cp = Safe(UnitPower("player", Enum.PowerType.ComboPoints))
    end
    if (not cp or cp == 0) and GetComboPoints then
        local alt = Safe(GetComboPoints("player", "target"))
        if alt and alt > 0 then cp = alt end
    end
    return cp
end

---------------------------------------------------------------------------
-- Armor (physical damage). Enemy armor can't be read by addons, so it is
-- estimated from the target's level: ~59 armor per level puts a level 63
-- boss at ~3700, the usual Classic boss value. Bleeds ignore armor.
---------------------------------------------------------------------------
local ARMOR_PER_LEVEL = 59

-- Armor removed by debuffs on the target (Sunder Armor, Expose Armor, and any
-- other debuff whose tooltip says "Armor decreased by X").
-- Sunder Armor: per-stack value from the spell text ("reducing it by 90 per
-- Sunder Armor") x stacks. Others: the number in the debuff's own tooltip.
local function GetTargetArmorDebuffs()
    if not (C_UnitAuras and C_UnitAuras.GetAuraDataByIndex) then return 0 end
    local total = 0
    for i = 1, 40 do
        local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, "target", i, "HARMFUL")
        if not ok or not aura then break end
        local name = Safe(aura.name)
        local id = Safe(aura.spellId)
        local stacks = Safe(aura.applications) or 1
        if stacks < 1 then stacks = 1 end
        local amount
        if name and name:lower() == "sunder armor" and id and C_Spell and C_Spell.GetSpellDescription then
            local desc = Safe(C_Spell.GetSpellDescription(id))
            local per = desc and tonumber(desc:lower():gsub("(%d),(%d)", "%1%2"):match("reducing it by (%d+) per"))
            if per then amount = per * stacks end
        end
        if not amount and C_TooltipInfo and C_TooltipInfo.GetUnitDebuff then
            local ok2, data = pcall(C_TooltipInfo.GetUnitDebuff, "target", i)
            if ok2 and data and data.lines then
                for _, line in ipairs(data.lines) do
                    local t = Safe(line.leftText)
                    t = t and t:lower():gsub("(%d),(%d)", "%1%2")
                    local n = t and (t:match("armor decreased by (%d+)") or t:match("armor reduced by (%d+)"))
                    if n then amount = tonumber(n); break end
                end
            end
        end
        if amount then total = total + amount end
    end
    return total
end

local function GetArmorMultiplier()
    if not DB.useArmor then return 1, 0, 0 end
    local pl = Safe(UnitLevel("player"))
    if not pl or pl < 1 then return 1, 0, 0 end
    local tl = pl                                   -- no target: assume a mob of your level
    local debuffs = 0
    if Safe(UnitExists("target")) and Safe(UnitCanAttack("player", "target")) then
        tl = Safe(UnitLevel("target")) or pl
        if tl == -1 then tl = pl + 3 end            -- ?? / boss
        debuffs = GetTargetArmorDebuffs()
    end
    local armor = math.max(0, ARMOR_PER_LEVEL * tl - debuffs)
    -- Classic formula (confirmed for Forever: 75% cap = 3 x (400 + 85 x level),
    -- i.e. 17,265 armor vs a level 63 attacker). No extra level-60+ term.
    local k = 400 + 85 * pl
    local reduction = math.min(0.75, armor / (armor + k))
    return 1 - reduction, armor, debuffs
end

local function PaidWithRageOrEnergy(spellID)
    if not (C_Spell and C_Spell.GetSpellPowerCost) then return false end
    local ok, list = pcall(C_Spell.GetSpellPowerCost, spellID)
    if not ok or type(list) ~= "table" then return false end
    for _, c in ipairs(list) do
        local t = Safe(c.type)
        if t == 1 or t == 3 then return true end    -- Rage / Energy
    end
    return false
end

-- Spells whose tooltip doesn't say what they are. Add to this list when the
-- debug window shows a spell sorted wrong. Name (lower case) -> school.
local DAMAGE_TYPE_EXCEPTIONS = {
    ["corruption"]     = "shadow",
    ["curse of agony"] = "shadow",
    ["siphon life"]    = "shadow",
    ["drain life"]     = "shadow",
    ["drain soul"]     = "shadow",
    ["drain mana"]     = "shadow",
    ["mana burn"]      = "shadow",
    ["life tap"]       = "shadow",
    ["intercept"]      = "physical",
    ["deadly throw"]   = "physical",
}

-- Is the damage physical (armor) or magic (resistance)? Checked in order:
--   1. magic school named in the tooltip          -> magic
--   2. finishing move / mentions weapon damage     -> physical
--   3. on the exception list                       -> as listed
--   4. by range: melee/self (<= 8 yd) -> physical, ranged -> magic
--   5. range unknown: Rage/Energy cost             -> physical
-- The answer never changes for a spell, so it is worked out once and cached.
local function ClassifyDamage(spellID, name, parsed, desc, maxRange)
    local c = kindCache[spellID]
    if c then return c end
    c = {}
    local ex = name and DAMAGE_TYPE_EXCEPTIONS[name:lower()]
    if parsed.school then
        c.physical, c.rule = false, "school in tooltip"
    elseif parsed.combo then
        c.physical, c.rule = true, "finishing move"
    elseif parsed.weapon then
        c.physical, c.rule = true, "weapon-based"
    elseif desc and desc:lower():find("weapon") then
        c.physical, c.rule = true, "mentions weapon"
    elseif ex then
        c.physical, c.school, c.rule = ex == "physical", SCHOOLS[ex], "exception list"
    elseif maxRange then
        c.physical, c.rule = maxRange <= 8, "range " .. maxRange .. " yd"
    else
        c.physical, c.rule = PaidWithRageOrEnergy(spellID), "cost type"
    end
    kindCache[spellID] = c
    return c
end

local function IsWandEquipped()
    if not (GetInventoryItemID and C_Item and C_Item.GetItemInfoInstant) then return false end
    local itemID = GetInventoryItemID("player", 18)
    if not itemID then return false end
    local _, _, _, _, _, classID, subClassID = C_Item.GetItemInfoInstant(itemID)
    return classID == 2 and subClassID == 19
end

---------------------------------------------------------------------------
-- Auto attacks: melee "Attack", hunter "Auto Shot", wand/bow/gun "Shoot", "Throw"
---------------------------------------------------------------------------
local AUTO_ATTACKS = {
    ["attack"] = "melee", ["auto attack"] = "melee",
    ["auto shot"] = "ranged", ["shoot"] = "ranged", ["throw"] = "ranged",
    ["shoot bow"] = "ranged", ["shoot gun"] = "ranged", ["shoot crossbow"] = "ranged",
}
local AUTO_IDS = { [6603] = "melee", [75] = "ranged", [5019] = "ranged", [3018] = "ranged", [2764] = "ranged" }

local function CalculateAutoAttack(kind, name, castTime)
    local avg, speed, offAvg, offSpeed = 0, 0, 0, 0
    if kind == "melee" then
        if not (UnitDamage and UnitAttackSpeed) then return nil end
        local minD, maxD, offMin, offMax = Stat("melee", UnitDamage("player"))
        minD, maxD, offMin, offMax = Safe(minD), Safe(maxD), Safe(offMin), Safe(offMax)
        local mainSpeed, offSpd = Stat("speed", UnitAttackSpeed("player"))
        speed, offSpeed = Safe(mainSpeed) or 0, Safe(offSpd) or 0
        if not (minD and maxD) or speed <= 0 then return nil end
        avg = (minD + maxD) / 2
        if offMin and offMax and offSpeed > 0 and offMax > 0 then offAvg = (offMin + offMax) / 2 end
    else
        if not UnitRangedDamage then return nil end
        local rs, minD, maxD = Stat("ranged", UnitRangedDamage("player"))
        speed, minD, maxD = Safe(rs) or 0, Safe(minD), Safe(maxD)
        if not (minD and maxD) or speed <= 0 or maxD <= 0 then return nil end
        avg = (minD + maxD) / 2
    end

    -- Wands deal magic damage (level resistance), everything else is physical (armor)
    local mult, armorMult, armor, armorDebuffs = 1, 1, 0, 0
    local isWand = kind == "ranged" and IsWandEquipped()
    if isWand then
        mult = GetResistMultiplier(true)
    else
        armorMult, armor, armorDebuffs = GetArmorMultiplier()
    end
    avg, offAvg = avg * mult * armorMult, offAvg * mult * armorMult

    local dps = avg / speed + (offAvg > 0 and offAvg / offSpeed or 0)
    local none = { direct = 0, dot = 0, duration = 0 }
    return avg, avg, {
        armorMult = armorMult, armor = armor, armorDebuffs = armorDebuffs, physical = not isWand,
        name = name, castTime = castTime, mult = mult, sp = 0, realSP = 0, spBonus = 0,
        directCoef = 0, dotCoef = 0, direct = avg, dot = 0, mana = 0,
        healInstant = 0, healTotal = 0, realHP = 0, hpBonus = 0,
        parsed = { direct = avg, dot = 0, duration = 0, mana = 0, heal = none },
        auto = { kind = kind, speed = speed, offAvg = offAvg, offSpeed = offSpeed, dps = dps },
    }
end

-- Returns instant, total, breakdown   (or nil)
-- The "Use: ..." line of an item's tooltip (helmets, trinkets, runes ...)
local useTextCache = {}
local function GetItemUseText(itemID)
    if type(itemID) ~= "number" then return nil end
    if useTextCache[itemID] then return useTextCache[itemID] end
    if not (C_TooltipInfo and C_TooltipInfo.GetItemByID) then return nil end
    local ok, data = pcall(C_TooltipInfo.GetItemByID, itemID)
    if not ok or not data or not data.lines then return nil end
    local parts = {}
    for _, line in ipairs(data.lines) do
        local t = Safe(line.leftText)
        local use = t and t:match("^Use: (.+)")
        if use then table.insert(parts, use) end
    end
    if #parts == 0 then return nil end
    useTextCache[itemID] = table.concat(parts, " ")
    return useTextCache[itemID]
end

-- isItem: false/nil for spells, or the item ID for items
local function CalculateSpell(spellID, isItem)
    local name, castTime, desc, maxRange = GetSpellData(spellID)
    local useText = GetItemUseText(isItem)
    if useText then desc = useText end
    local autoKind = not isItem and (AUTO_IDS[spellID] or (name and AUTO_ATTACKS[name:lower()]))
    if autoKind then return CalculateAutoAttack(autoKind, name, castTime) end
    local parsed = ParseDescription(desc)
    if not parsed then return nil end

    -- Finishing move: use the row for the current combo points (0 = nothing)
    local comboPoints
    if parsed.combo then
        comboPoints = GetCurrentComboPoints()
        if not comboPoints or comboPoints < 1 then return nil end
        local e = parsed.combo[math.min(comboPoints, parsed.comboMax)]
        if not e then return nil end
        parsed.direct, parsed.dot, parsed.duration = e.direct, e.dot, e.duration
    end
    local kind = (parsed.direct > 0 or parsed.dot > 0) and ClassifyDamage(spellID, name, parsed, desc, maxRange)
    local physical = kind and kind.physical or false
    if kind and kind.school and not parsed.school then parsed.school = kind.school end
    local noScale = isItem or physical                -- physical damage: no spell power

    -- Execute: extra rage above the cost adds damage
    if parsed.perRage then
        local rage = Safe(UnitPower("player", 1)) or 0
        local cost = 0
        if C_Spell and C_Spell.GetSpellPowerCost then
            local ok, list = pcall(C_Spell.GetSpellPowerCost, spellID)
            if ok and type(list) == "table" then
                for _, c in ipairs(list) do
                    if Safe(c.type) == 1 then cost = Safe(c.cost) or 0 end
                end
            end
        end
        if cost > 100 then cost = cost / 10 end      -- rage reported x10
        parsed.direct = parsed.direct + parsed.perRage * math.max(0, rage - cost)
    end

    -- Damage ----------------------------------------------------------
    local realSP = noScale and 0 or GetSpellPower(parsed.school)
    local sp = DB.tooltipIncludesSP and 0 or realSP
    local dc, oc = 0, 0
    if not noScale and (parsed.direct > 0 or parsed.dot > 0) then
        dc, oc = GetCoefficients(spellID, name, castTime, parsed)
    end
    local mult = GetResistMultiplier(not physical)
    -- Physical abilities: armor reduces the direct part (bleeds/DoTs ignore armor)
    local armorMult, armor = 1, 0
    local armorDebuffs = 0
    if parsed.direct > 0 and physical then
        armorMult, armor, armorDebuffs = GetArmorMultiplier()
    end
    local direct = parsed.direct > 0 and (parsed.direct + sp * dc) * mult * armorMult or 0
    local dot    = parsed.dot    > 0 and (parsed.dot    + sp * oc) * mult or 0
    local spBonus = realSP * ((parsed.direct > 0 and dc or 0) + (parsed.dot > 0 and oc or 0)) * mult

    -- Healing ---------------------------------------------------------
    local h = parsed.heal
    local realHP, hdc, hoc, healDirect, healDot = 0, 0, 0, 0, 0
    if h.direct > 0 or h.dot > 0 then
        realHP = (isItem or h.noScale) and 0 or GetHealingPower()
        local hp = DB.tooltipIncludesSP and 0 or realHP
        if h.absorb then
            local o = name and OVERRIDES[name]
            hdc = o and o.direct or 0.1      -- Classic shields: ~10% of healing power
        elseif not isItem and not h.noScale then
            hdc, hoc = GetCoefficients(spellID, name, castTime, h)
        end
        healDirect = h.direct > 0 and h.direct + hp * hdc or 0
        healDot    = h.dot    > 0 and h.dot    + hp * hoc or 0
    end
    local hpBonus = realHP * ((h.direct > 0 and hdc or 0) + (h.dot > 0 and hoc or 0))

    return direct, direct + dot, {
        name = name, parsed = parsed, sp = sp, directCoef = dc, dotCoef = oc,
        mult = mult, castTime = castTime, direct = direct, dot = dot,
        mana = parsed.mana or 0,
        realSP = realSP, spBonus = spBonus,
        healInstant = healDirect, healTotal = healDirect + healDot,
        realHP = realHP, hpBonus = hpBonus, healDirectCoef = hdc, healDotCoef = hoc,
        comboPoints = comboPoints, armorMult = armorMult, armor = armor, armorDebuffs = armorDebuffs,
        physical = physical, maxRange = maxRange, kindRule = kind and kind.rule,
        absorb = parsed.heal.absorb,
    }
end

---------------------------------------------------------------------------
-- Action bar labels
---------------------------------------------------------------------------
local function GetActionSlot(button)
    local slot = button.action
    if not slot and button.CalculateAction then
        local ok, v = pcall(button.CalculateAction, button)
        if ok then slot = v end
    end
    return slot
end

local function GetItemSpellID(itemID)
    local getter = (C_Item and C_Item.GetItemSpell) or GetItemSpell
    if not getter or not itemID then return nil end
    local _, spellID = getter(itemID)
    return spellID
end

-- Returns spellID, isItem
local function GetActionSpellID(slot)
    if not slot or not HasAction(slot) then return nil end
    local actionType, id, subType = GetActionInfo(slot)
    if actionType == "spell" then return id end
    if actionType == "item" then
        local sid = GetItemSpellID(id)
        if sid then return sid, id end
    end
    if actionType == "macro" then
        if subType == "spell" then return id end
        if subType == "item" then
            local sid = GetItemSpellID(id)
            if sid then return sid, id end
        end
        -- macros like "/use 1" (helmet) or "/use Demonic Rune"
        if GetMacroItem then
            local _, link = GetMacroItem(id)
            local itemID = link and tonumber(link:match("item:(%d+)"))
            local sid = itemID and GetItemSpellID(itemID)
            if sid then return sid, itemID end
        end
        if GetMacroSpell then return GetMacroSpell(id) end
    end
    return nil
end

---------------------------------------------------------------------------
-- Resource cost & cast time helpers
---------------------------------------------------------------------------
local POWER_NAMES = { [0] = "Mana", [1] = "Rage", [3] = "Energy" }

local function GetResourceCosts(spellID)
    local costs = {}
    if not (C_Spell and C_Spell.GetSpellPowerCost) then return costs end
    local ok, list = pcall(C_Spell.GetSpellPowerCost, spellID)
    if not ok or type(list) ~= "table" then return costs end
    for _, c in ipairs(list) do
        local ptype = Safe(c.type)
        local cost = Safe(c.cost) or 0
        if cost == 0 and Safe(c.costPercent) and ptype == 0 then
            cost = c.costPercent / 100 * MaxMana()
        end
        if ptype and POWER_NAMES[ptype] and cost > 0 then
            table.insert(costs, { name = POWER_NAMES[ptype], cost = cost })
        end
    end
    return costs
end

-- Seconds one use of the spell occupies you (for DPS / HPS)
local function GetUseTime(spellID, d, duration)
    local castSec, how = (d.castTime or 0) / 1000, "cast"
    if castSec <= 0 and duration > 0 and IsChanneled(spellID) then
        castSec, how = duration, "channel"
    end
    if castSec < 1.5 then castSec, how = 1.5, "GCD" end   -- instants: one global cooldown
    return castSec, how
end

---------------------------------------------------------------------------
-- The numbers. Each has a colour and a spot on the action button; numbers
-- sharing a spot are stacked.
---------------------------------------------------------------------------
local WHITE, GOLD, LIGHTGOLD = { 1, 1, 1 }, { 1, 0.82, 0 }, { 1, 0.93, 0.6 }
-- Mana: #6FC3FF, much easier to read than dark blue on spell icons
local GREEN, LIGHTGREEN, BLUE = { 0.2, 1, 0.2 }, { 0.7, 1, 0.7 }, { 111 / 255, 195 / 255, 1 }
local GREY = { 0.6, 0.6, 0.6 }

local METRICS = {
    { key = "dmgInstant",  label = "Instant damage",            color = WHITE,      anchor = "TOP" },
    { key = "dmgTotal",    label = "Total damage",              color = GOLD,       anchor = "BOTTOMLEFT" },
    { key = "dps",         label = "DPS",                       color = GOLD,       anchor = "TOPLEFT" },
    { key = "dmgPerRes",   label = "Damage per Mana/Rage/Energy", color = GOLD,     anchor = "BOTTOMRIGHT" },
    { key = "spBonus",     label = "Bonus from spell power",    color = LIGHTGOLD,  anchor = "TOPLEFT" },
    { key = "healInstant", label = "Instant healing",           color = LIGHTGREEN, anchor = "TOP" },
    { key = "healTotal",   label = "Total healing",             color = GREEN,      anchor = "BOTTOMLEFT" },
    { key = "hps",         label = "HPS",                       color = GREEN,      anchor = "TOPLEFT" },
    { key = "healPerRes",  label = "Healing per Mana/Rage/Energy", color = GREEN,   anchor = "BOTTOMRIGHT" },
    { key = "hpBonus",     label = "Bonus from healing power",  color = LIGHTGREEN, anchor = "TOPLEFT" },
    { key = "mana",        label = "Mana gained",               color = BLUE,       anchor = "TOP" },
    { key = "selfCost",    label = "Damage to you (cost)",      color = { 1, 0.25, 0.25 }, anchor = "RIGHT" },
    { key = "manaDrain",   label = "Mana drained from target",  color = BLUE,       anchor = "RIGHT" },
}

-- Spots on a button, in the order the settings button cycles through them
local SPOTS = { "TOPLEFT", "TOP", "TOPRIGHT", "LEFT", "CENTER", "RIGHT", "BOTTOMLEFT", "BOTTOM", "BOTTOMRIGHT" }
local SPOT_LABELS = {
    TOPLEFT = "Top L", TOP = "Top", TOPRIGHT = "Top R", LEFT = "Left", CENTER = "Middle",
    RIGHT = "Right", BOTTOMLEFT = "Bot L", BOTTOM = "Bottom", BOTTOMRIGHT = "Bot R",
}

local function GetAnchor(m)
    local a = DB.pos and DB.pos[m.key]
    if a and SPOT_LABELS[a] then return a end
    return m.anchor
end

-- Current colour of a number (custom or default)
local function GetColor(m)
    local c = DB.colors and DB.colors[m.key]
    if type(c) == "table" and c[1] then return c end
    return m.color
end

-- Button text: whole numbers (decimals are too small to read on a button).
-- Per-resource values below 10 keep one decimal, as "1" vs "1.4" matters there.
local function Short(x)
    return tostring(Round(x))
end

local function ShortRatio(x)
    if x >= 10 then return tostring(Round(x)) end
    return string.format("%.1f", x)
end

-- Returns { [metricKey] = { bar = "text", tip = { {left, right}, ... } } }, breakdown
local function BuildMetrics(spellID, isItem)
    local _, total, d = CalculateSpell(spellID, isItem)
    if not d then return nil end
    local v = {}
    local costs
    local function Costs()
        costs = costs or GetResourceCosts(spellID)
        return costs
    end

    -- Damage
    local i, t = Round(d.direct), Round(d.direct + d.dot)
    if t > 0 then
        local hybrid = i > 0 and t > i
        if hybrid then
            v.dmgInstant = { bar = i, tip = { { "Instant damage", i } } }
        end
        v.dmgTotal = { bar = t, tip = { { d.auto and "Damage per hit"
            or d.parsed.perRage and "Total damage (incl. current rage)"
            or d.parsed.weapon and "Total damage (incl. weapon)" or d.comboPoints and ("Total damage (" .. d.comboPoints .. " combo points)") or "Total damage",
            hybrid and string.format("%d  (%d + %d DoT)", t, i, t - i) or t } } }

        if d.auto then
            local a = d.auto
            local tip = { { "DPS", string.format("%.1f", a.dps) },
                          { "Main hand", string.format("%d per hit, %.2f s speed", t, a.speed) } }
            if a.kind == "ranged" then tip[2][1] = "Ranged" end
            if a.offAvg > 0 then
                table.insert(tip, { "Off hand", string.format("%d per hit, %.2f s speed",
                    Round(a.offAvg), a.offSpeed) })
            end
            v.dps = { bar = Short(a.dps), tip = tip }
        else
            local sec, how = GetUseTime(spellID, d, d.parsed.duration)
            v.dps = { bar = Short(total / sec),
                      tip = { { "DPS", string.format("%.1f  (%.1f s %s)", total / sec, sec, how) } } }
        end

        if #Costs() > 0 then
            local tip = {}
            for _, c in ipairs(Costs()) do
                table.insert(tip, { "Damage per " .. c.name, string.format("%.2f", total / c.cost) })
            end
            v.dmgPerRes = { bar = ShortRatio(total / Costs()[1].cost), tip = tip }
        end
        if d.realSP > 0 and d.spBonus > 0 then
            v.spBonus = { bar = "+" .. Round(d.spBonus), tip = { { "From spell power",
                string.format("+%d  (%d SP)", Round(d.spBonus), d.realSP) } } }
        end
    end

    -- Healing
    local hi, ht = Round(d.healInstant), Round(d.healTotal)
    if ht > 0 then
        local hybrid = hi > 0 and ht > hi
        if hybrid then
            v.healInstant = { bar = hi, tip = { { "Instant healing", hi } } }
        end
        v.healTotal = { bar = ht, tip = { { d.absorb and "Total healing (absorb)" or "Total healing",
            hybrid and string.format("%d  (%d + %d HoT)", ht, hi, ht - hi) or ht } } }

        local sec, how = GetUseTime(spellID, d, d.parsed.heal.duration)
        v.hps = { bar = Short(d.healTotal / sec),
                  tip = { { "HPS", string.format("%.1f  (%.1f s %s)", d.healTotal / sec, sec, how) } } }

        if #Costs() > 0 then
            local tip = {}
            for _, c in ipairs(Costs()) do
                table.insert(tip, { "Healing per " .. c.name, string.format("%.2f", d.healTotal / c.cost) })
            end
            v.healPerRes = { bar = ShortRatio(d.healTotal / Costs()[1].cost), tip = tip }
        end
        if d.realHP > 0 and d.hpBonus > 0 then
            v.hpBonus = { bar = "+" .. Round(d.hpBonus), tip = { { "From healing power",
                string.format("+%d  (%d HP)", Round(d.hpBonus), d.realHP) } } }
        end
    end

    -- Mana
    if d.mana > 0 then
        v.mana = { bar = Round(d.mana), tip = { { "Mana gained", Round(d.mana) } } }
    end

    -- Mana taken from the target (Mana Burn): blue, with a minus
    if d.parsed and d.parsed.manaDrain and d.parsed.manaDrain > 0 then
        v.manaDrain = { bar = "-" .. Round(d.parsed.manaDrain),
                        tip = { { "Mana drained from target", Round(d.parsed.manaDrain) } } }
    end

    -- Health it costs you to use (runes, some trinkets): red
    if d.parsed and d.parsed.selfCost and d.parsed.selfCost > 0 then
        v.selfCost = { bar = "-" .. Round(d.parsed.selfCost),
                       tip = { { "Damage to you", Round(d.parsed.selfCost) .. " health" } } }
    end

    return v, d
end

---------------------------------------------------------------------------
-- Numbers on the action buttons
---------------------------------------------------------------------------
local function StyleLabels(ov)
    local font = NumberFontNormal and NumberFontNormal:GetFont() or STANDARD_TEXT_FONT
    local outline = DB.thickOutline and "THICKOUTLINE" or "OUTLINE"
    for _, fs in pairs(ov.fs) do fs:SetFont(font, DB.fontSize, outline) end
    if ov.dotText then ov.dotText:SetFont(font, DB.fontSize, outline) end
end

local function CreateOverlay(button)
    local ov = CreateFrame("Frame", nil, button)
    ov:SetAllPoints(button)
    ov:SetFrameLevel(button:GetFrameLevel() + 5)
    ov.fs = {}
    for _, m in ipairs(METRICS) do
        ov.fs[m.key] = ov:CreateFontString(nil, "OVERLAY")
    end
    StyleLabels(ov)

    -- Skull (raid target icon 8), lower middle: next cast kills the target.
    -- In combat the target's health is a "secret" the addon may not compare,
    -- but it may still be shown on a StatusBar. So: an invisible bar runs from
    -- <damage> to <damage + 1> and the skull is pinned to the right end of its
    -- fill, inside a 14x14 clipping box. Health above the damage -> bar full ->
    -- skull pushed out of the box (hidden). Health at or below -> bar empty ->
    -- skull inside the box (visible). The addon itself never learns the health.
    local clip = CreateFrame("Frame", nil, ov)
    clip:SetSize(14, 14)
    clip:SetPoint("BOTTOM", ov, "BOTTOM", 0, 2)
    clip:SetClipsChildren(true)
    local bar = CreateFrame("StatusBar", nil, clip)
    bar:SetPoint("TOPLEFT", clip, "TOPLEFT", 0, 0)
    bar:SetSize(14, 14)
    bar:SetStatusBarTexture("Interface\\Buttons\\WHITE8X8")
    bar:GetStatusBarTexture():SetAlpha(0)
    bar:SetMinMaxValues(0, 1)
    local skull = clip:CreateTexture(nil, "OVERLAY")
    skull:SetTexture("Interface\\TargetingFrame\\UI-RaidTargetingIcon_8")
    skull:SetSize(14, 14)
    skull:SetPoint("LEFT", bar:GetStatusBarTexture(), "RIGHT", 0, 0)
    clip:Hide()
    ov.skull, ov.killBar = clip, bar

    -- Damage left on this spell's DoT, just above the icon (red)
    ov.dotText = ov:CreateFontString(nil, "OVERLAY")
    ov.dotText:SetPoint("BOTTOM", ov, "TOP", 0, 1)
    ov.dotText:Hide()
    -- 1 px white bar under it: time until the next tick (shrinks to 0 at the tick)
    ov.dotBar = ov:CreateTexture(nil, "OVERLAY")
    ov.dotBar:SetColorTexture(1, 1, 1, 1)
    if PixelUtil and PixelUtil.SetHeight then PixelUtil.SetHeight(ov.dotBar, 1) else ov.dotBar:SetHeight(1) end
    ov.dotBar:Hide()
    StyleLabels(ov)            -- give the new text a font too (it was created after the first styling)

    button.DPC = ov
    return ov
end

local UpdateKillSkull

-- Would the damage of one cast kill the current target?
-- Target health can be hidden from addons in combat: then no skull is shown.
local function WillKill(d)
    if not DB.showKill or not d then return false end
    local dmg = (d.direct or 0) + (d.dot or 0)
    if dmg <= 0 then return false end
    if not Safe(UnitExists("target")) or not Safe(UnitCanAttack("player", "target")) then return false end
    if Safe(UnitIsDead("target")) then return false end
    local hp = Safe(UnitHealth("target"))
    if not hp or hp <= 0 then return false end
    return dmg >= hp
end

-- Feeds the (possibly secret) target health to the skull's hidden bar
UpdateKillSkull = function(ov, d)
    ov.skull:Hide()
    if not DB.showKill or not d then return end
    local dmg = (d.direct or 0) + (d.dot or 0)
    if dmg <= 0 then return end
    if not Safe(UnitExists("target")) or not Safe(UnitCanAttack("player", "target")) then return end
    if Safe(UnitIsDead("target")) then return end
    ov.killBar:SetMinMaxValues(dmg, dmg + 1)
    ov.killBar:SetValue(UnitHealth("target"))      -- secret values are allowed here
    if ov.killBar.SetToTargetValue then ov.killBar:SetToTargetValue() end
    ov.skull:Show()
end

local function LayoutButton(ov, v)
    for _, fs in pairs(ov.fs) do fs:Hide(); fs:ClearAllPoints() end
    if ov.skull then ov.skull:Hide() end
    if not v then return end

    local stacks, order = {}, {}
    for _, m in ipairs(METRICS) do
        if DB.bar[m.key] and v[m.key] then
            local a = GetAnchor(m)
            if not stacks[a] then stacks[a] = {}; table.insert(order, a) end
            table.insert(stacks[a], m)
        end
    end

    local lh = DB.fontSize + 1
    for _, anchor in ipairs(order) do
        local list = stacks[anchor]
        local n = #list
        for idx, m in ipairs(list) do
            local y
            if anchor == "CENTER" or anchor == "LEFT" or anchor == "RIGHT" then
                y = ((n + 1) / 2 - idx) * lh          -- centred block, first on top
            elseif anchor:find("^TOP") then
                y = -2 - (idx - 1) * lh               -- grows downwards
            else
                y = 2 + (idx - 1) * lh                -- first one at the very bottom
            end
            local x = anchor:find("LEFT") and 2 or (anchor:find("RIGHT") and -2 or 0)
            local fs = ov.fs[m.key]
            fs:SetPoint(anchor, ov, anchor, x, y)
            local c = GetColor(m)
            fs:SetTextColor(c[1], c[2], c[3])
            fs:SetText(v[m.key].bar)
            fs:Show()
        end
    end
end

---------------------------------------------------------------------------
-- Cooldown Manager icons (Essential / Utility / Tracked Buffs)
---------------------------------------------------------------------------
local CDM_VIEWERS = { "EssentialCooldownViewer", "UtilityCooldownViewer", "BuffIconCooldownViewer" }
local cdmIcons = {}
local hookedViewers = {}
local RequestUpdate   -- defined below
local OnCDMIconEnter  -- defined below

local function GetCDMSpellID(item)
    local id
    if item.GetSpellID then
        local ok, v = pcall(item.GetSpellID, item)
        if ok then id = Safe(v) end
    end
    if not id and item.GetCooldownInfo then
        local ok, info = pcall(item.GetCooldownInfo, item)
        if ok and type(info) == "table" then
            id = Safe(info.overrideSpellID) or Safe(info.spellID)
        end
    end
    if not id and item.GetCooldownID and C_CooldownViewer
       and C_CooldownViewer.GetCooldownViewerCooldownInfo then
        local ok, cdID = pcall(item.GetCooldownID, item)
        cdID = ok and Safe(cdID)
        if cdID then
            local ok2, info = pcall(C_CooldownViewer.GetCooldownViewerCooldownInfo, cdID)
            if ok2 and type(info) == "table" then
                id = Safe(info.overrideSpellID) or Safe(info.spellID)
            end
        end
    end
    if type(id) == "number" and id > 0 then return id end
    return nil
end

-- Picks up new icons (the Cooldown Manager creates/reuses them on the fly)
local function CollectCDM()
    for _, name in ipairs(CDM_VIEWERS) do
        local viewer = _G[name]
        if viewer then
            if not hookedViewers[viewer] then
                hookedViewers[viewer] = true
                for _, method in ipairs({ "RefreshLayout", "RefreshData", "OnAcquireItemFrame" }) do
                    if type(viewer[method]) == "function" then
                        hooksecurefunc(viewer, method, function() RequestUpdate() end)
                    end
                end
            end
            local items
            if viewer.GetItemFrames then
                local ok, list = pcall(viewer.GetItemFrames, viewer)
                if ok and type(list) == "table" then items = list end
            end
            items = items or { viewer:GetChildren() }
            for _, item in ipairs(items) do
                if not item.DPC and (item.GetSpellID or item.GetCooldownInfo or item.GetCooldownID) then
                    CreateOverlay(item)
                    item.DPC_GetSpell = GetCDMSpellID
                    table.insert(cdmIcons, item)
                    item:HookScript("OnEnter", function(self) OnCDMIconEnter(self) end)
                    if type(item.OnCooldownIDSet) == "function" then
                        hooksecurefunc(item, "OnCooldownIDSet", function() RequestUpdate() end)
                    end
                end
            end
        end
    end
end

local function UpdateButton(button)
    local ov = button.DPC
    if not ov then return end
    local isCDM = button.DPC_GetSpell ~= nil
    if not DB.enabled or (isCDM and not DB.cdm) then LayoutButton(ov, nil); return end
    local spellID, isItem
    if isCDM then
        if not button:IsShown() then LayoutButton(ov, nil); return end
        spellID = button.DPC_GetSpell(button)
    else
        spellID, isItem = GetActionSpellID(GetActionSlot(button))
    end
    if not spellID then ov.dotName = nil; LayoutButton(ov, nil); return end
    local fullName = GetSpellData(spellID)
    local lower = fullName and fullName:lower()
    if lower then DB.seenNames[lower] = fullName end
    -- unticked in the Spell lists window for this place: show nothing on this icon
    if lower and (isCDM and DB.hideCDM or DB.hideBar)[lower] then
        ov.dotName = nil
        LayoutButton(ov, nil)
        return
    end
    ov.dotName = (not isItem and lower) or nil
    local v, d = BuildMetrics(spellID, isItem)
    if not v and Spell and Spell.CreateFromSpellID then
        -- description may not be cached yet; retry once it loads
        local spell = Spell:CreateFromSpellID(spellID)
        if spell and not spell:IsSpellDataCached() then
            spell:ContinueOnSpellLoad(function() UpdateButton(button) end)
        end
    end
    LayoutButton(ov, v)
    if v and ov.skull then UpdateKillSkull(ov, d) end
end

-- Each button is updated on its own: if one spell fails (e.g. a value the game
-- hides in combat), that button is just left blank and the rest still update.
local loggedErrors = {}
local function SafeUpdateButton(button)
    local ok, err = pcall(UpdateButton, button)
    if not ok then
        if button.DPC then pcall(LayoutButton, button.DPC, nil) end
        local key = tostring(err)
        if not loggedErrors[key] then           -- log each distinct error once
            loggedErrors[key] = true
            Log("Button error: " .. key)
        end
    end
end

local function UpdateAll()
    for _, button in ipairs(buttons) do SafeUpdateButton(button) end
    local ok, err = pcall(CollectCDM)
    if not ok then Log("Cooldown Manager scan error: " .. tostring(err)) end
    for _, icon in ipairs(cdmIcons) do SafeUpdateButton(icon) end
end

local pending = false
RequestUpdate = function()
    if pending then return end
    pending = true
    C_Timer.After(0.1, function()
        pending = false
        local ok, err = pcall(UpdateAll)
        if not ok then Log("Update error: " .. tostring(err)) end
    end)
end

local function CollectButtons()
    for _, prefix in ipairs(BAR_PREFIXES) do
        for i = 1, 12 do
            local b = _G[prefix .. i]
            if b and not b.DPC then
                CreateOverlay(b)
                table.insert(buttons, b)
                if b.UpdateAction then hooksecurefunc(b, "UpdateAction", RequestUpdate) end
            end
        end
    end
end

---------------------------------------------------------------------------
-- Mouseover tooltip
---------------------------------------------------------------------------
local function AddTooltipForSpell(tt, spellID, isItem, noShow)
    if not DB or not DB.tooltipEnabled or not spellID then return end
    local v, d = BuildMetrics(spellID, isItem)
    if not v then return end

    local any = false
    for _, m in ipairs(METRICS) do
        if DB.tip[m.key] and v[m.key] then
            if not any then
                tt:AddLine(" ")
                tt:AddLine("DamagePerClick", 0.2, 1, 0.6)
                any = true
            end
            local c = GetColor(m)
            for _, l in ipairs(v[m.key].tip) do
                tt:AddDoubleLine(l[1], tostring(l[2]), c[1], c[2], c[3], 1, 1, 1)
            end
        end
    end
    if not any then return end
    if WillKill(d) then
        tt:AddLine("Next cast kills the target", 1, 0.3, 0.3)
    end
    if d.mult < 1 and Round(d.direct + d.dot) > 0 then
        tt:AddLine(string.format("Incl. %.0f%% avg. resist vs. target level", (1 - d.mult) * 100),
            GREY[1], GREY[2], GREY[3])
    end
    if d.armorMult and d.armorMult < 1 and Round(d.direct + d.dot) > 0 then
        local extra = (d.armorDebuffs or 0) > 0
            and string.format(", %d removed by Sunder/Expose Armor", d.armorDebuffs) or ""
        tt:AddLine(string.format("Incl. %.0f%% armor reduction (est. %d armor%s)",
            (1 - d.armorMult) * 100, d.armor or 0, extra), GREY[1], GREY[2], GREY[3])
    end
    if not noShow then tt:Show() end
end

local function AddTooltipLines(tt, slot)
    local spellID, isItem = GetActionSpellID(slot)
    AddTooltipForSpell(tt, spellID, isItem)
end

-- Cooldown Manager icons.
-- The Cooldown Manager rebuilds its tooltip continuously, which wiped lines
-- added once on mouseover. With TooltipDataProcessor our lines are added
-- every time the tooltip is (re)built.
local usePostCall = false

local function AddCDMLines(tt, noShow)
    local owner = tt.GetOwner and tt:GetOwner()
    if not (owner and owner.DPC_GetSpell) then return end
    local ok, err = pcall(AddTooltipForSpell, tt, owner.DPC_GetSpell(owner), false, noShow)
    if not ok then Log("CDM tooltip error: " .. tostring(err)) end
end

OnCDMIconEnter = function(icon)
    if usePostCall then return end          -- handled by the post-call below
    if GameTooltip:IsOwned(icon) then AddCDMLines(GameTooltip) end
end

local function HookTooltip()
    if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall
       and Enum and Enum.TooltipDataType and Enum.TooltipDataType.Spell then
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Spell, function(tt)
            if tt == GameTooltip then AddCDMLines(tt, true) end
        end)
        usePostCall = true
    end
    if GameTooltip and GameTooltip.SetAction then
        hooksecurefunc(GameTooltip, "SetAction", function(tt, slot)
            local ok, err = pcall(AddTooltipLines, tt, slot)
            if not ok then Log("Tooltip error (slot " .. tostring(slot) .. "): " .. tostring(err)) end
        end)
    end
end

---------------------------------------------------------------------------
-- Debug
---------------------------------------------------------------------------
---------------------------------------------------------------------------
-- Debug window: a copy-friendly text report
---------------------------------------------------------------------------
local function GetVersion()
    local get = (C_AddOns and C_AddOns.GetAddOnMetadata) or GetAddOnMetadata
    return get and get(ADDON, "Version") or "?"
end

local function OnOff(v) return v and "on" or "off" end

local function BuildReport()
    local out = {}
    local function L(fmt, ...) table.insert(out, select("#", ...) > 0 and string.format(fmt, ...) or fmt) end

    local version, build, _, interface = GetBuildInfo()
    L("DamagePerClick debug report")
    L("Addon %s | Client %s build %s interface %s | %s", GetVersion(), tostring(version),
        tostring(build), tostring(interface), date("%Y-%m-%d %H:%M"))

    local _, class = UnitClass("player")
    L("Player: %s level %s | in combat %s | stats hidden by the game: %s",
        tostring(class), tostring(Safe(UnitLevel("player"))), tostring(Safe(UnitAffectingCombat("player"))),
        tostring(issecretvalue and issecretvalue((UnitDamage("player"))) or false))
    usingCachedStats = false
    if Safe(UnitExists("target")) then
        L("Target: %s level %s, attackable %s | mob ID (GUID) %s - DoTs %s remembered when swapping target",
            tostring(Safe(UnitName("target"))),
            tostring(Safe(UnitLevel("target"))), tostring(Safe(UnitCanAttack("player", "target"))),
            Safe(UnitGUID("target")) and "readable" or "hidden",
            Safe(UnitGUID("target")) and "ARE" or "are NOT")
        local rawHP, rawMax = UnitHealth("target"), UnitHealthMax("target")
        local hp, maxHP = Safe(rawHP), Safe(rawMax)
        L("Target health: %s / %s (secret: %s) | in combat: you %s, target %s | dead %s | tapped by others %s",
            hp and tostring(hp) or "hidden", maxHP and tostring(maxHP) or "hidden",
            tostring(issecretvalue and issecretvalue(rawHP) or false),
            tostring(Safe(UnitAffectingCombat("player"))), tostring(Safe(UnitAffectingCombat("target"))),
            tostring(Safe(UnitIsDead("target"))),
            tostring(UnitIsTapDenied and Safe(UnitIsTapDenied("target"))))
    else
        L("Target: none")
    end

    local sp = {}
    for name, idx in pairs(SCHOOLS) do
        local raw = GetSpellBonusDamage and GetSpellBonusDamage(idx)
        local shown
        if issecretvalue and issecretvalue(raw) then shown = "hidden"   -- never compare a secret
        else shown = tostring(raw) end
        table.insert(sp, name .. " " .. (GetSpellBonusDamage and shown or "no API"))
    end
    table.sort(sp)
    L("Spell power: %s", table.concat(sp, ", "))
    L("Values remembered from before combat: %s", next(statCache) and "yes" or "none yet")
    do
        local readable = "no debuffs"
        if C_UnitAuras and C_UnitAuras.GetAuraDataByIndex and Safe(UnitExists("target")) then
            local ok, aura = pcall(C_UnitAuras.GetAuraDataByIndex, "target", 1, "HARMFUL")
            if ok and aura then
                readable = (issecretvalue and issecretvalue(aura.expirationTime)) and "hidden" or "readable"
            end
        end
        local n = 0
        for _ in pairs(dotsByName) do n = n + 1 end
        local frames, ids = 0, 0
        if TargetFrame then
            local okF = pcall(ForEachTargetDebuffFrame, function(fr)
                if fr:IsShown() then
                    frames = frames + 1
                    if Safe(fr.auraInstanceID) then ids = ids + 1 end
                end
            end)
            if not okF then frames = -1 end
        end
        L("Target debuff timers: %s | target frame aura icons: %d via %s (IDs readable: %d) | DoTs tracked: %d | setting %s",
            readable, frames, lastAuraScanMethod, ids, n, OnOff(DB.dotAboveIcons))
    end
    L("Healing power: %s | Max mana: %s | Base mana regen/s: %.2f",
        tostring(GetHealingPower()), tostring(MaxMana()), BaseManaRegen())

    local am, ar = GetArmorMultiplier()
    L("Armor estimate vs target: %d armor after %d from debuffs -> x%.3f", ar, select(3, GetArmorMultiplier()), am)
    L("Settings: numbers %s, tooltip %s, lower vs higher level %s, armor %s, tooltips incl. SP %s, font %d",
        OnOff(DB.enabled), OnOff(DB.tooltipEnabled), OnOff(DB.useResist), OnOff(DB.useArmor),
        OnOff(DB.tooltipIncludesSP), DB.fontSize)
    local barOn, tipOn = {}, {}
    for _, m in ipairs(METRICS) do
        if DB.bar[m.key] then table.insert(barOn, m.key) end
        if DB.tip[m.key] then table.insert(tipOn, m.key) end
    end
    L("Button numbers: %s", table.concat(barOn, ", "))
    L("Tooltip numbers: %s", table.concat(tipOn, ", "))
    L("Action buttons found: %d | Cooldown Manager icons: %d", #buttons, #cdmIcons)
    L("")
    L("=== Spells on action bars ===")

    local seen = {}
    for _, button in ipairs(buttons) do
        local slot = GetActionSlot(button)
        local id, isItem = GetActionSpellID(slot)
        if id and not seen[id] then
            seen[id] = true
            local name, castTime, desc = GetSpellData(id)
            local useText = GetItemUseText(isItem)
            L("")
            L("[slot %s] %s (spell %d)%s", tostring(slot), tostring(name), id,
                isItem and (" [item " .. tostring(isItem) .. "]") or "")
            L("  Text%s: %s", useText and " (item Use: line)" or "",
                (useText or desc or "<empty>"):gsub("\r?\n", " / "))
            local costs = {}
            for _, c in ipairs(GetResourceCosts(id)) do
                table.insert(costs, string.format("%s %.0f", c.name, c.cost))
            end
            L("  Cast %d ms | channeled %s | cost %s", castTime, tostring(IsChanneled(id)),
                #costs > 0 and table.concat(costs, ", ") or "none")

            local instant, total, d = CalculateSpell(id, isItem)
            if not d then
                local pd = ParseDescription(desc)
                if pd and pd.combo then
                    L("  -> finishing move, %d rows read; shows nothing at %s combo points",
                        pd.comboMax, tostring(GetCurrentComboPoints()))
                elseif not isItem and (AUTO_IDS[id] or (name and AUTO_ATTACKS[name:lower()])) then
                    local rs, rmin, rmax = Stat("ranged", UnitRangedDamage("player"))
                    local mmin, mmax = Stat("melee", UnitDamage("player"))
                    L("  -> auto attack without data: wand equipped %s | ranged speed %s min %s max %s | melee min %s max %s",
                        tostring(IsWandEquipped()), tostring(Safe(rs)), tostring(Safe(rmin)), tostring(Safe(rmax)),
                        tostring(Safe(mmin)), tostring(Safe(mmax)))
                else
                    L("  -> nothing recognised in the text")
                end
            else
                local p, h = d.parsed, d.parsed.heal
                if p.combo then
                    local rows = {}
                    for n = 1, p.comboMax do
                        local e = p.combo[n]
                        if e then table.insert(rows, string.format("%d: %.0f+%.0f", n, e.direct, e.dot)) end
                    end
                    L("  Finisher table: %s | current combo points %s", table.concat(rows, ", "),
                        tostring(d.comboPoints))
                end
                local hasDamage = (p.direct or 0) + (p.dot or 0) > 0
                if hasDamage then
                    L("  Damage type: %s, decided by: %s (school %s, range %s yd)",
                        d.physical and "physical (armor)" or "magic (resistance)",
                        tostring(d.kindRule), tostring(p.school), tostring(d.maxRange))
                    L("  Parsed damage: direct %.1f, DoT %.1f over %ss",
                        p.direct, p.dot, tostring(p.duration))
                    L("  Damage: SP %s (used %s) coef %.3f / %.3f, resist x%.3f, armor x%.3f -> instant %.1f, total %.1f",
                        tostring(d.realSP), tostring(d.sp), d.directCoef, d.dotCoef, d.mult,
                        d.armorMult or 1, instant, total)
                end
                if h.direct > 0 or h.dot > 0 or d.mana > 0 then
                    L("  Parsed heal: direct %.1f, HoT %.1f over %ss | mana +%.1f",
                        h.direct, h.dot, tostring(h.duration), d.mana)
                end
                if (d.direct or 0) + (d.dot or 0) > 0 then
                    local hp = Safe(UnitHealth("target"))
                    L("  Kill check: damage %.0f vs target health %s%s (setting %s)",
                        (d.direct or 0) + (d.dot or 0), hp and tostring(hp) or "hidden",
                        hp and (" -> skull " .. tostring(WillKill(d)))
                            or " -> decided by the hidden health bar, check the button",
                        OnOff(DB.showKill))
                end
                if d.healTotal > 0 then
                    L("  Healing: HP %s coef %.3f / %.3f -> instant %.1f, total %.1f",
                        tostring(d.realHP), d.healDirectCoef or 0, d.healDotCoef or 0,
                        d.healInstant, d.healTotal)
                end
            end
        end
    end

    L("")
    L("=== Frame under the mouse ===")
    local okFrames, errFrames = pcall(function()
        -- Aura icons can be "forbidden" frames that addons may not look into;
        -- every frame is checked inside pcall so one of those cannot break the report.
        do
            local focus
            if GetMouseFoci then
                local foci = GetMouseFoci()
                focus = foci and foci[1]
            elseif GetMouseFocus then
                focus = GetMouseFocus()
            end
            if not focus then
                L("(none)")
            else
                local chain, f = {}, focus
                for _ = 1, 8 do
                    if not f then break end
                    local ok, n = pcall(f.GetName, f)
                    local okT, t = pcall(f.GetObjectType, f)
                    table.insert(chain, string.format("%s(%s)", tostring(ok and n or "?"), tostring(okT and t or "?")))
                    local okP, p = pcall(f.GetParent, f)
                    f = okP and p or nil
                end
                L("Chain: %s", table.concat(chain, " < "))
                local okKeys, errKeys = pcall(function()
                    local keys = {}
                    for k, v in pairs(focus) do
                        if type(k) == "string" and type(v) ~= "function" and k ~= "0" then
                            local shown = (issecretvalue and issecretvalue(v)) and "secret" or type(v)
                            table.insert(keys, k .. "=" .. shown)
                        end
                    end
                    table.sort(keys)
                    L("Fields: %s", table.concat(keys, ", ", 1, math.min(#keys, 40)))
                    L("auraInstanceID readable: %s", tostring(Safe(focus.auraInstanceID)))
                end)
                if not okKeys then L("Fields: protected frame, addons may not look inside (%s)", tostring(errKeys)) end
            end
        end
        if TargetFrame then
            local names = {}
            for _, c in ipairs({ TargetFrame:GetChildren() }) do
                local ok, n = pcall(c.GetName, c)
                table.insert(names, tostring(ok and n or "?"))
            end
            L("TargetFrame children: %s", table.concat(names, ", "))
        else
            L("TargetFrame: missing")
        end

        -- Every visible aura-like icon anywhere in the UI, with where it sits
        if EnumerateFrames then
            local listed, frame = 0, EnumerateFrames()
            L("Visible aura icons in the whole UI:")
            while frame and listed < 15 do
                local ok, shown = pcall(frame.IsVisible, frame)
                shown = Safe(shown)          -- visibility itself can be secret
                local okLook, looksLikeAura = pcall(function()
                    return not frame.DPC and not frame.action and (frame.auraInstanceID
                        or (frame.Icon and frame.Cooldown) or (frame.icon and frame.cooldown)) and true or false
                end)
                if not okLook then
                    local okN, n = pcall(frame.GetName, frame)
                    L("  %s | protected frame (addons may not look inside)", tostring(okN and n or "?"))
                    listed = listed + 1
                elseif ok and shown and looksLikeAura and (frame.auraInstanceID or (frame.Icon and frame.Cooldown)
                                      or (frame.icon and frame.cooldown)) then
                    local chain, f = {}, frame
                    for _ = 1, 5 do
                        if not f then break end
                        local okN, n = pcall(f.GetName, f)
                        table.insert(chain, tostring(okN and n or "?"))
                        local okP, p = pcall(f.GetParent, f)
                        f = okP and p or nil
                    end
                    L("  %s | auraInstanceID %s", table.concat(chain, " < "),
                        frame.auraInstanceID and (Safe(frame.auraInstanceID) and "readable" or "hidden") or "none")
                    listed = listed + 1
                end
                frame = EnumerateFrames(frame)
            end
            if listed == 0 then L("  (none found)") end
        end
    end)
    if not okFrames then L("(could not inspect: %s)", tostring(errFrames)) end

    L("")
    L("=== Cooldown Manager icons ===")
    if #cdmIcons == 0 then L("(none found)") end
    for _, icon in ipairs(cdmIcons) do
        local id = icon.DPC_GetSpell(icon)
        local name = id and GetSpellData(id)
        L("  %s: spell %s %s, shown %s", tostring(icon:GetParent() and icon:GetParent():GetName()),
            tostring(id), tostring(name), tostring(icon:IsShown()))
    end

    L("")
    L("=== Log ===")
    if #logLines == 0 then L("(empty)") end
    for _, line in ipairs(logLines) do L(line) end

    -- "|" is an escape character in WoW text; double it so the raw text is copied
    return (table.concat(out, "\n"):gsub("|", "||"))
end

-- The template's X button closes through Blizzard's panel system, which can
-- refuse during combat. Our windows are plain frames, so just hide them.
local function MakeClosableInCombat(fr)
    if fr.CloseButton then
        fr.CloseButton:SetScript("OnClick", function() fr:Hide() end)
    end
end

local debugFrame

local function BuildDebugWindow()
    local fr = CreateFrame("Frame", "DamagePerClickDebug", UIParent, "BasicFrameTemplateWithInset")
    fr:SetSize(620, 440)
    fr:SetPoint("CENTER")
    fr:SetFrameStrata("DIALOG")
    fr:SetMovable(true)
    fr:EnableMouse(true)
    fr:RegisterForDrag("LeftButton")
    fr:SetScript("OnDragStart", fr.StartMoving)
    fr:SetScript("OnDragStop", fr.StopMovingOrSizing)
    fr:Hide()
    table.insert(UISpecialFrames, "DamagePerClickDebug")
    MakeClosableInCombat(fr)

    local title = fr.TitleText or fr:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    if not fr.TitleText then title:SetPoint("TOP", 0, -5) end
    title:SetText("DamagePerClick - Debug (Ctrl+A, Ctrl+C to copy)")

    local scroll = CreateFrame("ScrollFrame", nil, fr, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 14, -32)
    scroll:SetPoint("BOTTOMRIGHT", -32, 44)

    local edit = CreateFrame("EditBox", nil, scroll)
    edit:SetMultiLine(true)
    edit:SetAutoFocus(false)
    edit:SetFontObject(ChatFontNormal)
    edit:SetWidth(560)
    edit:SetScript("OnEscapePressed", function() fr:Hide() end)
    scroll:SetScrollChild(edit)
    fr.edit = edit

    local function Fill()
        local ok, report = pcall(BuildReport)
        if not ok then
            report = "The debug report failed: " .. tostring(report):gsub("|", "||")
        end
        edit:SetText(report)
        edit:SetCursorPosition(0)
        edit:SetFocus()
        edit:HighlightText()
    end
    fr.Fill = Fill

    local refresh = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    refresh:SetSize(100, 22)
    refresh:SetText("Refresh")
    refresh:SetPoint("BOTTOMLEFT", 14, 12)
    refresh:SetScript("OnClick", Fill)

    local selectAll = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    selectAll:SetSize(100, 22)
    selectAll:SetText("Select all")
    selectAll:SetPoint("LEFT", refresh, "RIGHT", 8, 0)
    selectAll:SetScript("OnClick", function() edit:SetFocus(); edit:HighlightText() end)

    local hint = fr:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("LEFT", selectAll, "RIGHT", 10, 0)
    hint:SetText("Text is selected - press Ctrl+C and paste it to Claude")

    local close = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    close:SetSize(80, 22)
    close:SetText("Close")
    close:SetPoint("BOTTOMRIGHT", -14, 12)
    close:SetScript("OnClick", function() fr:Hide() end)

    fr:SetScript("OnShow", Fill)
    return fr
end

local function ToggleDebugWindow()
    debugFrame = debugFrame or BuildDebugWindow()
    debugFrame:SetShown(not debugFrame:IsShown())
end

---------------------------------------------------------------------------
-- Damage left on your DoTs (red number).
--
-- Forever's target frame debuff icons are protected: addons can't find or write
-- on them in combat, nor even see where they are. So the addon tracks your own
-- DoT casts itself and shows the damage left just above the spell's action
-- button / Cooldown Manager icon. (A number under the target frame was left
-- out: without seeing the icons it can't be guaranteed to sit under the right
-- one.) The number drops once per tick (every 3 sec for most DoTs), like the real
-- damage, instead of counting down smoothly.
---------------------------------------------------------------------------
local DOT_RED = { 1, 0.25, 0.25 }
local DOT_TICK = { ["rupture"] = 2, ["insect swarm"] = 2 }   -- everything else: 3 sec
local targetSerial = 0       -- goes up every time you change target
local dotTicker

local function DotInfoForSpell(spellID)
    local _, _, d = CalculateSpell(spellID, false)
    if not d or not d.parsed or (d.dot or 0) <= 0 then return nil end
    local duration = d.parsed.duration or 0
    if duration <= 0 or IsChanneled(spellID) then return nil end
    return { total = d.dot, duration = duration }
end

local function OnPlayerCast(spellID)
    spellID = Safe(spellID)
    if not spellID then return end
    local name = GetSpellData(spellID)
    if not name then return end
    local info = DotInfoForSpell(spellID)
    if not info then return end
    name = name:lower()
    info.start = GetTime()
    info.interval = DOT_TICK[name] or 3
    info.guid = Safe(UnitGUID("target"))
    info.serial = targetSerial
    -- One entry per spell per mob, so swapping back to a mob finds its DoT again.
    -- If the game hides which mob it is, only "the current target" can be tracked.
    local key = info.guid and (name .. "@" .. info.guid) or (name .. "@?")
    dotsByName[key] = info
end

local function OnTargetChanged()
    targetSerial = targetSerial + 1
end

-- Damage left right now, in whole ticks; nil if not running on this target
-- Damage left on <spell name> on the current target, in whole ticks, plus how
-- far the next tick is (1 = just ticked, 0 = ticking now); nil if not running
local function DotLeft(name)
    if not name then return nil end
    if not Safe(UnitExists("target")) or Safe(UnitIsDead("target")) then return nil end
    local now = GetTime()
    -- forget DoTs that have run out (on any mob)
    for key, t in pairs(dotsByName) do
        if now - t.start >= t.duration then dotsByName[key] = nil end
    end
    local guid = Safe(UnitGUID("target"))
    local t
    if guid then
        t = dotsByName[name .. "@" .. guid]
    end
    if not t then
        -- cast while the mob couldn't be identified: only valid until you swap target
        local u = dotsByName[name .. "@?"]
        if u and u.serial == targetSerial then t = u end
    end
    if not t then return nil end
    local elapsed = now - t.start
    local ticks = math.max(1, Round(t.duration / t.interval))
    local done = math.floor(elapsed / t.interval)
    local left = t.total * (ticks - done) / ticks
    if left < 0.5 then return nil end
    local untilTick = t.interval - (elapsed - done * t.interval)
    return left, untilTick / t.interval
end

local function ShowDot(ov, value, frac)
    local fs, bar = ov.dotText, ov.dotBar
    if value then
        fs:SetTextColor(DOT_RED[1], DOT_RED[2], DOT_RED[3])
        fs:SetText(Round(value))
        fs:Show()
        if bar and frac then
            local full = DB.fontSize * 1.8           -- about three digits wide
            bar:ClearAllPoints()
            bar:SetPoint("TOPLEFT", fs, "BOTTOM", -full / 2, -1)
            bar:SetWidth(math.max(0.01, full * frac))
            bar:Show()
        elseif bar then
            bar:Hide()
        end
    else
        fs:Hide()
        if bar then bar:Hide() end
    end
end

local dotsWereShown = false
local function RefreshDotTexts()
    -- nothing running and nothing on screen: skip the work
    if not next(dotsByName) and not dotsWereShown then return end
    local anyShown = false
    local function UpdateOne(btn)
        local ov = btn.DPC
        if ov and ov.dotText then
            local left, frac
            if DB.enabled and DB.dotAboveIcons and btn:IsShown() then
                left, frac = DotLeft(ov.dotName)
            end
            if left then anyShown = true end
            ShowDot(ov, left, frac)
        end
    end
    for _, b in ipairs(buttons) do UpdateOne(b) end
    for _, icon in ipairs(cdmIcons) do UpdateOne(icon) end
    dotsWereShown = anyShown
end


local dotErrorsLogged = {}
local function SafeRefreshDotTexts()
    local ok, err = pcall(RefreshDotTexts)
    if not ok then
        local key = tostring(err)
        if not dotErrorsLogged[key] then           -- log each distinct error once
            dotErrorsLogged[key] = true
            Log("DoT text error: " .. key)
        end
    end
end

local function SetupDotTexts()
    dotTicker = dotTicker or C_Timer.NewTicker(0.05, SafeRefreshDotTexts)
end

-- Kept for the debug report: tries to find aura icons on the target frame
ForEachTargetDebuffFrame = function(fn)
    local tf = TargetFrame
    if not tf then lastAuraScanMethod = "no TargetFrame"; return end
    local found = false
    if tf.auraPools and tf.auraPools.EnumerateActive then
        for frame in tf.auraPools:EnumerateActive() do found = true; fn(frame) end
    end
    lastAuraScanMethod = found and "auraPools" or "not accessible"
end

---------------------------------------------------------------------------
-- Settings window (opened from the addon compartment by the minimap)
---------------------------------------------------------------------------
local settingsFrame

-- Opens Blizzard's colour wheel (with brightness slider)
local function OpenColorPicker(c, onChange, onCancel)
    local cp = ColorPickerFrame
    if not cp then return end
    cp:SetFrameStrata("FULLSCREEN_DIALOG")
    if cp.SetupColorPickerAndShow then
        cp:SetupColorPickerAndShow({
            r = c[1], g = c[2], b = c[3],
            hasOpacity = false,
            swatchFunc = function()
                local r, g, b = cp:GetColorRGB()
                onChange(r, g, b)
            end,
            cancelFunc = function() onCancel() end,
        })
    else                                    -- older client API
        cp.hasOpacity = false
        cp.func = function()
            local r, g, b = cp:GetColorRGB()
            onChange(r, g, b)
        end
        cp.cancelFunc = function() onCancel() end
        cp:SetColorRGB(c[1], c[2], c[3])
        cp:Hide()
        cp:Show()
    end
end

---------------------------------------------------------------------------
-- Spell lists window: every spell you know (and anything seen on your bars or
-- Cooldown Manager), with a tick for "Action bar" and one for "Cooldown
-- Manager". Unticked = no DamagePerClick numbers on that kind of icon, e.g. so
-- Blizzard's cooldown timer on a small Cooldown Manager icon is easy to read.
-- New spells are ticked automatically (only unticked ones are stored).
---------------------------------------------------------------------------
local function CollectKnownSpellNames()
    local names = {}
    local function Add(n)
        if type(n) == "string" and n ~= "" then names[n:lower()] = n end
    end
    if C_SpellBook and C_SpellBook.GetNumSpellBookSkillLines then
        local bank = Enum and Enum.SpellBookSpellBank and Enum.SpellBookSpellBank.Player or 0
        local spellType = Enum and Enum.SpellBookItemType and Enum.SpellBookItemType.Spell
        for i = 1, C_SpellBook.GetNumSpellBookSkillLines() do
            local line = C_SpellBook.GetSpellBookSkillLineInfo(i)
            if line and line.itemIndexOffset and line.numSpellBookItems then
                for j = line.itemIndexOffset + 1, line.itemIndexOffset + line.numSpellBookItems do
                    local ok, info = pcall(C_SpellBook.GetSpellBookItemInfo, j, bank)
                    if ok and info and not info.isPassive
                       and (spellType == nil or info.itemType == spellType) then
                        Add(info.name)
                    end
                end
            end
        end
    elseif GetNumSpellTabs and GetSpellTabInfo and GetSpellBookItemName then   -- older clients
        for tab = 1, GetNumSpellTabs() do
            local _, _, offset, num = GetSpellTabInfo(tab)
            for j = offset + 1, offset + num do
                local passive = IsPassiveSpell and IsPassiveSpell(j, "spell")
                if not passive then Add(GetSpellBookItemName(j, "spell")) end
            end
        end
    end
    for lower, n in pairs(DB.seenNames or {}) do names[lower] = n end
    return names
end

local spellListFrame
local function BuildSpellListWindow()
    local fr = CreateFrame("Frame", "DamagePerClickSpellLists", UIParent, "BasicFrameTemplateWithInset")
    fr:SetSize(380, 460)
    fr:SetPoint("CENTER", 220, 0)
    fr:SetFrameStrata("DIALOG")
    fr:SetMovable(true)
    fr:EnableMouse(true)
    fr:RegisterForDrag("LeftButton")
    fr:SetScript("OnDragStart", fr.StartMoving)
    fr:SetScript("OnDragStop", fr.StopMovingOrSizing)
    fr:Hide()
    table.insert(UISpecialFrames, "DamagePerClickSpellLists")
    MakeClosableInCombat(fr)

    local title = fr.TitleText or fr:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    if not fr.TitleText then title:SetPoint("TOP", 0, -5) end
    title:SetText("DamagePerClick - Spell lists")

    local COL_BAR, COL_CDM = 230, 300
    local function Header(x, y, text)
        local h = fr:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        h:SetPoint("TOPLEFT", x, y)
        h:SetText(text)
        return h
    end
    Header(16, -32, "Spell")
    Header(COL_BAR - 14, -32, "Action bar")
    Header(COL_CDM - 4, -32, "Cooldown")
    local hint = fr:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("TOPLEFT", 16, -48)
    hint:SetText("Untick to remove the numbers from that place.")

    local scroll = CreateFrame("ScrollFrame", nil, fr, "UIPanelScrollFrameTemplate")
    scroll:SetPoint("TOPLEFT", 10, -64)
    scroll:SetPoint("BOTTOMRIGHT", -30, 14)
    local content = CreateFrame("Frame", nil, scroll)
    content:SetSize(330, 10)
    scroll:SetScrollChild(content)

    local rows = {}
    local function Row(i)
        local r = rows[i]
        if r then return r end
        r = CreateFrame("Frame", nil, content)
        r:SetSize(330, 22)
        r:SetPoint("TOPLEFT", 0, -(i - 1) * 22)
        r.text = r:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
        r.text:SetPoint("LEFT", 6, 0)
        r.text:SetWidth(200)
        r.text:SetJustifyH("LEFT")
        r.bar = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate")
        r.bar:SetSize(22, 22)
        r.bar:SetPoint("LEFT", COL_BAR - 10, 0)
        r.cdm = CreateFrame("CheckButton", nil, r, "UICheckButtonTemplate")
        r.cdm:SetSize(22, 22)
        r.cdm:SetPoint("LEFT", COL_CDM - 10, 0)
        local function Bind(cb, listKey)
            cb:SetScript("OnClick", function(self)
                DB[listKey][r.key] = (not self:GetChecked()) or nil   -- only unticked are stored
                RequestUpdate()
            end)
        end
        Bind(r.bar, "hideBar")
        Bind(r.cdm, "hideCDM")
        rows[i] = r
        return r
    end

    function fr:Fill()
        local names = CollectKnownSpellNames()
        local list = {}
        for lower, n in pairs(names) do table.insert(list, { key = lower, name = n }) end
        table.sort(list, function(a, b) return a.key < b.key end)
        for i, entry in ipairs(list) do
            local r = Row(i)
            r.key = entry.key
            r.text:SetText(entry.name)
            r.bar:SetChecked(not DB.hideBar[entry.key])
            r.cdm:SetChecked(not DB.hideCDM[entry.key])
            r:Show()
        end
        for i = #list + 1, #rows do rows[i]:Hide() end
        content:SetHeight(math.max(10, #list * 22))
    end
    fr:SetScript("OnShow", fr.Fill)
    return fr
end

local function ToggleSpellLists()
    spellListFrame = spellListFrame or BuildSpellListWindow()
    spellListFrame:SetShown(not spellListFrame:IsShown())
end

local function RestyleAll()
    for _, btn in ipairs(buttons) do StyleLabels(btn.DPC) end
    for _, icon in ipairs(cdmIcons) do StyleLabels(icon.DPC) end
    RequestUpdate()
end

local function BuildSettings()
    local fr = CreateFrame("Frame", "DamagePerClickSettings", UIParent, "BasicFrameTemplateWithInset")
    fr:SetWidth(500)
    fr:SetPoint("CENTER")
    fr:SetFrameStrata("DIALOG")
    fr:SetMovable(true)
    fr:EnableMouse(true)
    fr:RegisterForDrag("LeftButton")
    fr:SetScript("OnDragStart", fr.StartMoving)
    fr:SetScript("OnDragStop", fr.StopMovingOrSizing)
    fr:Hide()
    table.insert(UISpecialFrames, "DamagePerClickSettings")   -- close with Esc
    MakeClosableInCombat(fr)

    local title = fr.TitleText or fr:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    if not fr.TitleText then title:SetPoint("TOP", 0, -5) end
    title:SetText("DamagePerClick")

    local COL_BUTTON, COL_TIP, COL_COLOR, COL_SPOT = 252, 312, 376, 420   -- x of the columns
    local swatches = {}
    local y = -34
    local checks = {}

    local function Text(x, yy, text, font, color)
        local fs = fr:CreateFontString(nil, "OVERLAY", font or "GameFontHighlight")
        fs:SetPoint("TOPLEFT", x, yy)
        fs:SetText(text)
        if color then fs:SetTextColor(color[1], color[2], color[3]) end
        return fs
    end

    local function Check(tbl, key, x, yy)
        local cb = CreateFrame("CheckButton", nil, fr, "UICheckButtonTemplate")
        cb:SetSize(24, 24)
        cb:SetPoint("TOPLEFT", x, yy)
        cb:SetScript("OnClick", function(self)
            DB[tbl][key] = self:GetChecked() and true or false
            RequestUpdate()
        end)
        table.insert(checks, { cb = cb, tbl = tbl, key = key })
        return cb
    end

    -- Proxy so Check() can also bind top-level DB keys
    local ROOT = "root"
    local function Get(tbl, key) return tbl == ROOT and DB[key] or DB[tbl][key] end

    local function RootCheck(key, x, yy)
        local cb = CreateFrame("CheckButton", nil, fr, "UICheckButtonTemplate")
        cb:SetSize(24, 24)
        cb:SetPoint("TOPLEFT", x, yy)
        cb:SetScript("OnClick", function(self)
            DB[key] = self:GetChecked() and true or false
            RequestUpdate()
        end)
        table.insert(checks, { cb = cb, tbl = ROOT, key = key })
        return cb
    end

    -- Header row: Number | Button | Tooltip
    Text(16, y, "Number", "GameFontNormal")
    Text(COL_BUTTON - 6, y, "Button", "GameFontNormal")
    Text(COL_TIP - 6, y, "Tooltip", "GameFontNormal")
    Text(COL_COLOR - 8, y, "Colour", "GameFontNormal")
    Text(COL_SPOT + 6, y, "Spot", "GameFontNormal")
    y = y - 20

    -- Master switches
    Text(16, y - 5, "Show (all on/off)")
    RootCheck("enabled", COL_BUTTON, y)
    RootCheck("tooltipEnabled", COL_TIP, y)
    y = y - 24
    Text(16, y - 5, "Also on Cooldown Manager icons")
    RootCheck("cdm", COL_BUTTON, y)
    y = y - 24
    Text(16, y - 5, "Skull if next cast kills the target")
    RootCheck("showKill", COL_BUTTON, y)
    y = y - 24
    Text(16, y - 5, "DoT damage left: above the spell icon")
    RootCheck("dotAboveIcons", COL_BUTTON, y)

    y = y - 28

    -- One row per number
    for _, m in ipairs(METRICS) do
        local label = Text(24, y - 5, m.label, nil, GetColor(m))

        -- colour square: click to open the colour wheel
        local sw = CreateFrame("Button", nil, fr)
        sw:SetSize(18, 18)
        sw:SetPoint("TOPLEFT", COL_COLOR, y - 3)
        local border = sw:CreateTexture(nil, "BACKGROUND")
        border:SetAllPoints()
        border:SetColorTexture(0.85, 0.85, 0.85)
        local fill = sw:CreateTexture(nil, "ARTWORK")
        fill:SetPoint("TOPLEFT", 1, -1)
        fill:SetPoint("BOTTOMRIGHT", -1, 1)
        local function Refresh()
            local c = GetColor(m)
            fill:SetColorTexture(c[1], c[2], c[3])
            label:SetTextColor(c[1], c[2], c[3])
        end
        local function Apply(r, g, b)
            DB.colors[m.key] = { r, g, b }
            Refresh()
            RequestUpdate()
        end
        sw:SetScript("OnClick", function()
            local c = GetColor(m)
            local prev = { c[1], c[2], c[3] }
            OpenColorPicker(prev, Apply, function() Apply(prev[1], prev[2], prev[3]) end)
        end)
        sw:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(m.label)
            GameTooltip:AddLine("Click to choose a colour", 1, 1, 1)
            GameTooltip:Show()
        end)
        sw:SetScript("OnLeave", function() GameTooltip:Hide() end)
        Refresh()
        table.insert(swatches, Refresh)

        -- spot on the button: click to cycle (right-click goes back)
        local spot = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
        spot:SetSize(62, 20)
        spot:SetPoint("TOPLEFT", COL_SPOT, y - 2)
        spot:RegisterForClicks("LeftButtonUp", "RightButtonUp")
        local function RefreshSpot() spot:SetText(SPOT_LABELS[GetAnchor(m)]) end
        spot:SetScript("OnClick", function(_, mouse)
            local cur = GetAnchor(m)
            local idx = 1
            for i, a in ipairs(SPOTS) do if a == cur then idx = i end end
            idx = (mouse == "RightButton") and (idx - 2) % #SPOTS + 1 or idx % #SPOTS + 1
            DB.pos[m.key] = SPOTS[idx]
            RefreshSpot()
            RequestUpdate()
        end)
        spot:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText("Spot on the button")
            GameTooltip:AddLine("Left-click: next spot. Right-click: previous spot.", 1, 1, 1, true)
            GameTooltip:AddLine("Middle is where Blizzard shows cooldown timers, top right the key binding "
                .. "and bottom right item counts.", 0.8, 0.8, 0.8, true)
            GameTooltip:Show()
        end)
        spot:SetScript("OnLeave", function() GameTooltip:Hide() end)
        RefreshSpot()
        table.insert(swatches, RefreshSpot)

        Check("bar", m.key, COL_BUTTON, y)
        Check("tip", m.key, COL_TIP, y)
        y = y - 24
    end
    y = y - 10

    -- Font size  [-] 11 [+]
    local sizeLabel = Text(16, y - 4, "")
    local minus = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    minus:SetSize(24, 20); minus:SetText("-")
    minus:SetPoint("TOPLEFT", COL_BUTTON, y)
    local plus = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    plus:SetSize(24, 20); plus:SetText("+")
    plus:SetPoint("LEFT", minus, "RIGHT", 4, 0)
    local function SetSize(n)
        DB.fontSize = math.max(6, math.min(24, n))
        sizeLabel:SetText("Font size on buttons: " .. DB.fontSize)
        RestyleAll()
    end
    minus:SetScript("OnClick", function() SetSize(DB.fontSize - 1) end)
    plus:SetScript("OnClick", function() SetSize(DB.fontSize + 1) end)
    y = y - 26

    -- Thick black border around the numbers
    local thick = CreateFrame("CheckButton", nil, fr, "UICheckButtonTemplate")
    thick:SetSize(24, 24)
    thick:SetPoint("TOPLEFT", COL_BUTTON, y)
    Text(16, y - 5, "Thick black border on numbers")
    thick:SetScript("OnClick", function(self)
        DB.thickOutline = self:GetChecked() and true or false
        RestyleAll()
    end)
    table.insert(swatches, function() thick:SetChecked(DB.thickOutline) end)
    y = y - 32

    -- Calculation options
    -- Reset colours
    local reset = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    reset:SetSize(150, 20)
    reset:SetText("Reset colours & spots")
    reset:SetPoint("TOPLEFT", 16, y)
    local dbg = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    dbg:SetSize(110, 20)
    dbg:SetText("Debug window")
    dbg:SetPoint("LEFT", reset, "RIGHT", 8, 0)
    dbg:SetScript("OnClick", ToggleDebugWindow)

    local lists = CreateFrame("Button", nil, fr, "UIPanelButtonTemplate")
    lists:SetSize(110, 20)
    lists:SetText("Spell lists")
    lists:SetPoint("LEFT", dbg, "RIGHT", 8, 0)
    lists:SetScript("OnClick", ToggleSpellLists)

    reset:SetScript("OnClick", function()
        DB.colors = {}
        DB.pos = {}
        for _, refresh in ipairs(swatches) do refresh() end
        RequestUpdate()
    end)
    y = y - 32

    Text(16, y, "Calculation", "GameFontNormal")
    y = y - 22
    -- "?" icon with an explanation on mouseover
    local function Help(anchorText, title, lines)
        local h = CreateFrame("Button", nil, fr)
        h:SetSize(22, 16)
        h:SetPoint("LEFT", anchorText, "RIGHT", 4, 0)
        local t = h:CreateFontString(nil, "OVERLAY", "GameFontNormal")
        t:SetPoint("CENTER")
        t:SetText("(?)")
        h:SetScript("OnEnter", function(self)
            GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
            GameTooltip:SetText(title)
            for _, line in ipairs(lines) do GameTooltip:AddLine(line, 1, 1, 1, true) end
            GameTooltip:Show()
        end)
        h:SetScript("OnLeave", function() GameTooltip:Hide() end)
    end

    RootCheck("useResist", 20, y)
    local resistText = Text(48, y - 5, "Average partial resists (higher-level enemies)")
    Help(resistText, "Average partial resists (higher-level enemies)", {
        "Resistances don't lower every hit. Most spell hits land in full; now and then a hit is partly "
            .. "resisted (25%, 50% or 75%), and higher-level enemies resist more often.",
        "Off (default): the numbers show a normal, full hit.",
        "On: the numbers are lowered by the estimated average loss from partial resists vs. a target "
            .. "above your level. That average is rarely what one hit actually does.",
        "Only affects magic damage. Misses are never counted, just like crits.",
    })
    y = y - 24
    RootCheck("useArmor", 20, y)
    local armorText = Text(48, y - 5, "Lower physical damage by enemy armor")
    Help(armorText, "Lower physical damage by enemy armor", {
        "Physical attacks (auto attack, Heroic Strike, Sinister Strike, Eviscerate ...) are reduced by "
            .. "the enemy's armor.",
        "Addons can't read an enemy's armor, so it is estimated from its level (about 59 armor per "
            .. "level, e.g. ~3700 for a level 63 boss). Without a target, an enemy of your level is assumed.",
        "Bleeds (Rend, Rupture, Garrote), spells and wands are not affected.",
    })
    y = y - 24
    RootCheck("tooltipIncludesSP", 20, y)
    local spText = Text(48, y - 5, "Game tooltips already include spell power")
    Help(spText, "Game tooltips already include spell power", {
        "DamagePerClick reads the base damage from the spell's normal tooltip and adds your "
            .. "spell power / healing power on top.",
        "If the game's own tooltip numbers already go up when you equip spell power gear, tick this "
            .. "so your spell power is not counted twice.",
        "How to check: note a spell's tooltip number, put on gear with spell damage, and see if the "
            .. "tooltip number changed. Changed = tick this. Unchanged = leave it off.",
    })
    y = y - 30

    fr:SetHeight(-y + 10)
    fr:SetScript("OnShow", function()
        for _, c in ipairs(checks) do c.cb:SetChecked(Get(c.tbl, c.key)) end
        for _, refresh in ipairs(swatches) do refresh() end
        sizeLabel:SetText("Font size on buttons: " .. DB.fontSize)
    end)
    return fr
end

local function ToggleSettings()
    if InCombatLockdown() and not settingsFrame then
        Print("settings can't be opened the first time during combat")
        return
    end
    settingsFrame = settingsFrame or BuildSettings()
    settingsFrame:SetShown(not settingsFrame:IsShown())
end

-- Called by the Addon Compartment (see the .toc)
function DamagePerClick_OnAddonCompartmentClick()
    ToggleSettings()
end

function DamagePerClick_OnAddonCompartmentEnter(_, button)
    local owner = (type(button) == "table" and button.GetObjectType and button) or AddonCompartmentFrame
    GameTooltip:SetOwner(owner, "ANCHOR_LEFT")
    GameTooltip:SetText("DamagePerClick")
    GameTooltip:AddLine("Click to open settings", 1, 1, 1)
    GameTooltip:Show()
end

function DamagePerClick_OnAddonCompartmentLeave()
    GameTooltip:Hide()
end

---------------------------------------------------------------------------
-- Events & slash commands
---------------------------------------------------------------------------
local f = CreateFrame("Frame")
f:RegisterEvent("ADDON_LOADED")
local OnEvent
f:SetScript("OnEvent", function(self, event, ...)
    local ok, err = pcall(OnEvent, self, event, ...)
    if not ok then Log("Event " .. tostring(event) .. " error: " .. tostring(err)) end
end)
OnEvent = function(self, event, arg1, arg2, arg3)
    if event == "UNIT_SPELLCAST_SUCCEEDED" then
        if arg1 == "player" then OnPlayerCast(arg3) end
        return
    end
    if event == "UNIT_AURA" and arg1 == "target" then
        SafeRefreshDotTexts()
    end
    if event == "PLAYER_TARGET_CHANGED" then
        OnTargetChanged()
        SafeRefreshDotTexts()
    end
    if event == "UNIT_POWER_FREQUENT" or event == "UNIT_POWER_UPDATE" then
        if arg2 ~= "COMBO_POINTS" and arg2 ~= "RAGE" then return end  -- ignore energy/mana ticks
    end
    if event == "ADDON_LOADED" then
        if arg1 ~= ADDON then return end
        DamagePerClickDB = DamagePerClickDB or {}
        DB = DamagePerClickDB
        for k, v in pairs(DEFAULTS) do
            if type(v) == "table" then
                if type(DB[k]) ~= "table" then DB[k] = {} end
                for k2, v2 in pairs(v) do
                    if DB[k][k2] == nil then DB[k][k2] = v2 end
                end
            elseif DB[k] == nil then
                DB[k] = v
            end
        end
        if not DB.migratedIncludesSP then      -- 1.0.14.0: default changed to on
            DB.tooltipIncludesSP = true
            DB.migratedIncludesSP = true
        end
        if not DB.migratedResistOff then       -- 1.0.27.0: partial-resist average off by default
            DB.useResist = false
            DB.migratedResistOff = true
        end
        if not DB.migratedFont12 then          -- 1.0.21.0: default font 11 -> 12
            if DB.fontSize == 11 then DB.fontSize = 12 end
            DB.migratedFont12 = true
        end
        self:UnregisterEvent("ADDON_LOADED")

        local events = {
            "PLAYER_LOGIN", "PLAYER_ENTERING_WORLD",
            "ACTIONBAR_SLOT_CHANGED", "ACTIONBAR_PAGE_CHANGED",
            "UPDATE_BONUS_ACTIONBAR", "UPDATE_SHAPESHIFT_FORM",
            "PLAYER_TARGET_CHANGED", "PLAYER_LEVEL_UP",
            "PLAYER_EQUIPMENT_CHANGED", "SPELLS_CHANGED",
            "PLAYER_DAMAGE_DONE_MODS", "UNIT_INVENTORY_CHANGED", "PLAYER_REGEN_ENABLED",
            "COOLDOWN_VIEWER_DATA_LOADED", "COOLDOWN_VIEWER_SPELL_OVERRIDE_UPDATED",
            "EDIT_MODE_LAYOUTS_UPDATED",
        }
        for _, ev in ipairs(events) do pcall(self.RegisterEvent, self, ev) end
        pcall(self.RegisterEvent, self, "PLAYER_TARGET_CHANGED")
        for _, ev in ipairs({ "UNIT_AURA", "UNIT_MAXPOWER", "UNIT_STATS", "UNIT_POWER_FREQUENT",
                              "UNIT_ATTACK_SPEED", "UNIT_DAMAGE", "UNIT_RANGEDDAMAGE",
                              "UNIT_ATTACK_POWER", "UNIT_RANGED_ATTACK_POWER", "UNIT_MAXHEALTH",
                              "UNIT_HEALTH", "UNIT_SPELLCAST_SUCCEEDED" }) do
            if ev == "UNIT_AURA" or ev == "UNIT_HEALTH" then
                pcall(self.RegisterUnitEvent, self, ev, "player", "target")   -- target: armor debuffs
            else
                pcall(self.RegisterUnitEvent, self, ev, "player")
            end
        end
        return
    end
    if event == "SPELLS_CHANGED" and spellListFrame and spellListFrame:IsShown() then
        spellListFrame:Fill()                  -- newly learned spells appear straight away
    end
    if event == "SPELLS_CHANGED" or event == "PLAYER_LEVEL_UP" then
        wipe(channelCache); wipe(kindCache)
    end
    if event == "PLAYER_LOGIN" then
        CollectButtons(); HookTooltip(); SetupDotTexts()
        Log("Login: " .. #buttons .. " action buttons found, tooltip hook "
            .. ((GameTooltip and GameTooltip.SetAction) and "OK" or "MISSING")
            .. ", CDM tooltip via " .. (usePostCall and "TooltipDataProcessor" or "OnEnter"))
    end
    RequestUpdate()
end

SLASH_DAMAGEPERCLICK1 = "/dpc"
SLASH_DAMAGEPERCLICK2 = "/damageperclick"
SlashCmdList.DAMAGEPERCLICK = function(msg)
    local cmd, arg = (msg or ""):lower():match("^(%S*)%s*(.-)$")
    if cmd == "" then                       -- plain /dpc opens the settings
        ToggleSettings(); return
    elseif cmd == "on" or cmd == "off" then
        DB.enabled = (cmd == "on")
        Print("labels " .. (DB.enabled and "shown" or "hidden"))
    elseif cmd == "resist" then
        DB.useResist = not DB.useResist
        Print("level resistance " .. (DB.useResist and "ON" or "OFF"))
    elseif cmd == "sp" then
        DB.tooltipIncludesSP = not DB.tooltipIncludesSP
        Print("tooltip already includes spell power: " .. (DB.tooltipIncludesSP and "YES" or "NO"))
    elseif cmd == "size" and tonumber(arg) then
        DB.fontSize = math.max(6, math.min(24, tonumber(arg)))
        RestyleAll()
        Print("font size " .. DB.fontSize)
    elseif cmd == "debug" then
        local delay = tonumber(arg)
        if delay and delay > 0 then
            Print("debug report in " .. delay .. " sec - hover the icon now")
            C_Timer.After(delay, function()
                if debugFrame and debugFrame:IsShown() then debugFrame:Hide() end
                ToggleDebugWindow()
            end)
        else
            ToggleDebugWindow()
        end
        return
    elseif cmd == "config" or cmd == "settings" then
        ToggleSettings(); return
    else
        Print("commands:")
        print("  /dpc on | off      - show / hide numbers")
        print("  /dpc resist        - toggle target level resistance")
        print("  /dpc sp            - toggle 'tooltip already includes spell power'")
        print("  /dpc size <n>      - font size (now " .. DB.fontSize .. ")")
        print("  /dpc               - open the settings window")
        print("  /dpc help          - this list")
        print("  /dpc debug         - open the debug window (copy/paste report)")
        print("  /dpc debug 5       - same, after 5 seconds (time to hover an icon)")
        return
    end
    RequestUpdate()
end
