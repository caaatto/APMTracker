-- APM Tracker: Core.lua
-- Addon lifecycle, saved variables, options and slash commands.

local ADDON_NAME, APM = ...

APM.NAME   = "APM Tracker"
APM.PREFIX = "|cff33ccffAPM|r "

local GetAddOnMetadata = C_AddOns and C_AddOns.GetAddOnMetadata
APM.VERSION = (GetAddOnMetadata and GetAddOnMetadata(ADDON_NAME, "Version")) or "dev"

-- The one sentence that makes the number mean something. Printed by
-- "/apm what", shown in the settings panel and in the minimap tooltip.
-- Two addons that count differently produce two different APMs, so the
-- definition is part of the user interface, not an implementation detail.
APM.ACTION_DEFINITION =
    "One action = one successfully completed spell cast by you. " ..
    "Instants and hard casts both count, on or off the global cooldown. " ..
    "Auto-attacks do not count (they are not a keypress). " ..
    "Failed and interrupted casts do not count. " ..
    "A channel counts once, at its start."

function APM:Print(msg, ...)
    if select("#", ...) > 0 then
        msg = string.format(msg, ...)
    end
    print(self.PREFIX .. tostring(msg))
end

-- ── Defaults ─────────────────────────────────────────────────────────────────

APM.DB_DEFAULTS = {
    -- Measurement
    rollingWindow    = 10,      -- seconds behind "now" for the live figure
    minFightDuration = 10,      -- shorter segments are not written to history
    maxFights        = 500,     -- per character, oldest dropped first
    trackSpellUsage  = true,    -- per-session spell tally, feeds "/apm spells"
    ignoreList       = {},      -- [spellID] = true, user-maintained denylist

    -- Per-fight timeline. Every cast of a fight is kept with its offset from
    -- the start, which is what the curve and the spell lanes are drawn from.
    -- Only the newest few fights keep theirs: a full timeline is a few hundred
    -- numbers, and five hundred of them would bloat the saved file for data
    -- nobody looks at.
    recordTimeline = true,
    maxTimelines   = 20,
    timelineLanes  = 8,         -- spell rows drawn before the rest is folded up

    -- A fight with more casts than this keeps its summary but no timeline.
    -- Half an hour of merged trash cannot be read off a 450 pixel chart
    -- anyway, and twenty of them would be megabytes of saved file for a view
    -- that would show one column per twelve seconds.
    maxStoredTimelineEvents = 2000,

    -- HUD
    hudShown           = true,
    -- Which figure is the big one. "live" is the rolling window and moves
    -- constantly, "average" is the running average of the fight so far and
    -- settles. The other one is shown small next to it.
    hudDisplayMode     = "live",
    hudLocked          = false,
    hudBackground      = true,
    hudBackgroundAlpha = 0.45,
    hudShowLabel       = true,
    hudShowAverage     = true,
    hudHideOutOfCombat = false,
    hudFontSize        = 22,
    hudScale           = 1.0,
    hudPosition        = { point = "CENTER", x = 0, y = 200 },

    -- Colour of the number. "static" is a fixed colour, "class" follows the
    -- player's class colour, "threshold" switches between three colours.
    colorMode     = "static",
    color         = { r = 1.00, g = 0.82, b = 0.00 },
    thresholdLow  = 30,
    thresholdHigh = 60,
    colorLow      = { r = 1.00, g = 0.35, b = 0.35 },
    colorMid      = { r = 1.00, g = 0.85, b = 0.20 },
    colorHigh     = { r = 0.35, g = 1.00, b = 0.45 },

    -- Minimap button (LibDBIcon owns the contents of this table)
    minimap = { hide = false, minimapPos = 200 },
}

APM.COLOR_MODES   = { "static", "class", "threshold" }
APM.DISPLAY_MODES = { "live", "average" }

local function ApplyDefaults(target, defaults)
    for k, v in pairs(defaults) do
        if type(v) == "table" then
            if type(target[k]) ~= "table" then
                target[k] = {}
            end
            ApplyDefaults(target[k], v)
        elseif target[k] == nil then
            target[k] = v
        end
    end
    return target
end
APM.ApplyDefaults = ApplyDefaults

-- ── Per-character storage ────────────────────────────────────────────────────

--- Identity of the current character. Tests override this to write into a
--- throwaway database without touching the real one.
function APM:CharKey()
    if self.charKeyOverride then return self.charKeyOverride end
    local name = UnitName("player")
    if not name or name == "" then return nil end
    local realm = GetNormalizedRealmName() or ""
    return name .. "-" .. realm
end

--- Per-character sub-table, created on demand.
function APM:GetCharDB()
    if not self.db then return nil end
    local key = self:CharKey()
    if not key then return nil end
    if not self.db.chars then self.db.chars = {} end
    local chr = self.db.chars[key]
    if not chr then
        chr = { fights = {} }
        self.db.chars[key] = chr
    end
    if type(chr.fights) ~= "table" then chr.fights = {} end
    return chr
end

--- Records the class once the player exists. Not available in ADDON_LOADED.
function APM:RecordCharClass()
    local chr = self:GetCharDB()
    if not chr then return end
    local _, classFile = UnitClass("player")
    if classFile then chr.class = classFile end
    chr.lastSeen = time()
end

-- ── Storage housekeeping ─────────────────────────────────────────────────────

--- Enforces the caps across the whole saved database and drops entries that
--- hold nothing. The per-fight path already caps as it writes, but a cap that
--- the user lowers in the settings would otherwise not take effect until the
--- next fight ended.
---@return number droppedChars, number droppedTimelines, number droppedFights
function APM:RunStorageHousekeeping()
    if not self.db or type(self.db.chars) ~= "table" then return 0, 0, 0 end

    local droppedChars, droppedTimelines, droppedFights = 0, 0, 0
    local fightCap = self.db.maxFights or 500

    for key, chr in pairs(self.db.chars) do
        if type(chr) ~= "table" or type(chr.fights) ~= "table"
            or #chr.fights == 0 then
            -- A login that never fought leaves an empty shell behind.
            self.db.chars[key] = nil
            droppedChars = droppedChars + 1
        else
            local fights = chr.fights
            while #fights > fightCap do
                table.remove(fights, 1)
                droppedFights = droppedFights + 1
            end

            local before = 0
            for _, f in ipairs(fights) do
                if f.ts then before = before + 1 end
            end
            self:PruneTimelines(fights)
            local after = 0
            for _, f in ipairs(fights) do
                if f.ts then after = after + 1 end
            end
            droppedTimelines = droppedTimelines + (before - after)
        end
    end

    return droppedChars, droppedTimelines, droppedFights
end

--- Roughly what a value costs in the saved variables file, in characters.
--- Not exact, and does not need to be: it is there to answer "is this thing
--- eating my disk" with a number instead of a shrug.
function APM:EstimateSize(value, seen)
    local kind = type(value)
    if kind == "number"  then return #tostring(value) + 1 end
    if kind == "string"  then return #value + 3 end
    if kind == "boolean" then return 5 end
    if kind ~= "table"   then return 0 end

    seen = seen or {}
    if seen[value] then return 0 end
    seen[value] = true

    local bytes = 2
    for k, v in pairs(value) do
        if type(k) == "string" then
            bytes = bytes + #k + 5
        else
            bytes = bytes + #tostring(k) + 4
        end
        bytes = bytes + self:EstimateSize(v, seen)
    end
    return bytes
end

--- Deletes stored history. "me" is the current character, "others" every
--- character but this one, "all" the lot.
---@return number characters, number bytes
function APM:PurgeCharacters(scope)
    if not self.db or type(self.db.chars) ~= "table" then return 0, 0 end

    local me = self:CharKey()
    local removed, bytes = 0, 0

    for key, chr in pairs(self.db.chars) do
        local drop = (scope == "all")
            or (scope == "others" and key ~= me)
            or (scope == "me" and key == me)
        if drop then
            bytes = bytes + self:EstimateSize(chr)
            self.db.chars[key] = nil
            removed = removed + 1
        end
    end

    return removed, bytes
end

-- ── Lifecycle ────────────────────────────────────────────────────────────────

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:RegisterEvent("PLAYER_LOGIN")

frame:SetScript("OnEvent", function(_, event, ...)
    if event == "ADDON_LOADED" then
        local name = ...
        if name == ADDON_NAME then
            APM:OnAddonLoaded()
        end
    elseif event == "PLAYER_LOGIN" then
        APM:OnPlayerLogin()
    end
end)

function APM:OnAddonLoaded()
    if type(APMTrackerDB) ~= "table" then
        APMTrackerDB = {}
    end
    ApplyDefaults(APMTrackerDB, self.DB_DEFAULTS)
    self.db = APMTrackerDB

    -- A rolling window of zero or a negative one divides by zero later.
    if type(self.db.rollingWindow) ~= "number" or self.db.rollingWindow < 3 then
        self.db.rollingWindow = self.DB_DEFAULTS.rollingWindow
    end

    self:RegisterSlashCommands()

    -- Settings must be registered during ADDON_LOADED, before the UI exists.
    local ok, err = pcall(function() self:RegisterSettings() end)
    if not ok then
        self:Print("|cffff4444Settings error:|r %s", tostring(err))
    end
end

function APM:OnPlayerLogin()
    -- Runs before the character table is touched, so an empty shell left by a
    -- previous login is cleared rather than immediately recreated and kept.
    local ok, err = pcall(function()
        local chars, timelines, fights = self:RunStorageHousekeeping()
        if chars + timelines + fights > 0 then
            self.housekeeping = { chars = chars, timelines = timelines, fights = fights }
        end
    end)
    if not ok then
        self:Print("|cffff4444housekeeping error:|r %s", tostring(err))
    end

    -- UnitClass / UnitGUID are empty during ADDON_LOADED, so anything that
    -- reads player state waits until here.
    self:RecordCharClass()

    local ok, err = pcall(function() self:InitTracker() end)
    if not ok then
        self:Print("|cffff4444Tracker error:|r %s", tostring(err))
    end

    ok, err = pcall(function() self:InitUI() end)
    if not ok then
        self:Print("|cffff4444UI error:|r %s", tostring(err))
    end
end

-- ── Option helpers used by the UI and the slash commands ─────────────────────

--- Applies a colour to the HUD number and refreshes it.
function APM:SetColor(r, g, b)
    self.db.color.r, self.db.color.g, self.db.color.b = r, g, b
    self.db.colorMode = "static"
    if self.RefreshHUD then self:RefreshHUD(true) end
end

--- Switches which figure the display leads with.
function APM:SetDisplayMode(mode)
    for _, m in ipairs(self.DISPLAY_MODES) do
        if m == mode then
            self.db.hudDisplayMode = mode
            if self.ApplyHUDSettings then self:ApplyHUDSettings() end
            return true
        end
    end
    return false
end

function APM:SetColorMode(mode)
    for _, m in ipairs(self.COLOR_MODES) do
        if m == mode then
            self.db.colorMode = mode
            if self.RefreshHUD then self:RefreshHUD(true) end
            return true
        end
    end
    return false
end

--- Parses "255 128 0", "1 0.5 0" or "ff8000" into r, g, b in 0..1.
--- Returns nil when the input is not a colour.
function APM:ParseColor(text)
    if type(text) ~= "string" then return nil end
    text = strtrim(text)

    local hex = text:match("^#?(%x%x%x%x%x%x)$")
    if hex then
        return tonumber(hex:sub(1, 2), 16) / 255,
               tonumber(hex:sub(3, 4), 16) / 255,
               tonumber(hex:sub(5, 6), 16) / 255
    end

    local r, g, b = text:match("^([%d%.]+)%s+([%d%.]+)%s+([%d%.]+)$")
    r, g, b = tonumber(r), tonumber(g), tonumber(b)
    if not (r and g and b) then return nil end

    -- Anything above 1 must have been meant as 0-255.
    if r > 1 or g > 1 or b > 1 then
        r, g, b = r / 255, g / 255, b / 255
    end
    local function clamp(v) return v < 0 and 0 or (v > 1 and 1 or v) end
    return clamp(r), clamp(g), clamp(b)
end

-- ── Slash commands ───────────────────────────────────────────────────────────

function APM:RegisterSlashCommands()
    SLASH_APMTRACKER1 = "/apm"
    SLASH_APMTRACKER2 = "/apmtracker"
    SlashCmdList["APMTRACKER"] = function(msg)
        local ok, err = pcall(function() APM:HandleSlashCommand(msg) end)
        if not ok then
            APM:Print("|cffff4444Command error:|r %s", tostring(err))
        end
    end
end

local function OnOff(v)
    return v and "|cff44ff44on|r" or "|cffff4444off|r"
end

function APM:PrintHelp()
    self:Print("commands (%s):", self.VERSION)
    print("  |cffffff00/apm|r                 toggle the display")
    print("  |cffffff00/apm mode|r            swap the big number between live and average")
    print("  |cffffff00/apm timeline|r        open the timeline of the current fight")
    print("  |cffffff00/apm lock|r            lock or unlock dragging")
    print("  |cffffff00/apm bg|r              toggle the background")
    print("  |cffffff00/apm avg|r             toggle the average next to the number")
    print("  |cffffff00/apm color|r           open the colour picker")
    print("  |cffffff00/apm color 255 128 0|r set the colour, also accepts ff8000")
    print("  |cffffff00/apm color class|r     follow the class colour")
    print("  |cffffff00/apm color apm|r       colour by how high the APM is")
    print("  |cffffff00/apm window 10|r       length of the live window in seconds")
    print("  |cffffff00/apm history|r         open the fight history")
    print("  |cffffff00/apm config|r          open the settings panel")
    print("  |cffffff00/apm what|r            what this addon counts as an action")
    print("  |cffffff00/apm dbg|r             diagnostics")
    print("  |cffffff00/apm spells|r          spells seen this session, most used first")
    print("  |cffffff00/apm size|r            what is stored and roughly what it weighs")
    print("  |cffffff00/apm purge|r           delete this character's history")
    print("  |cffffff00/apm purge others|r    delete every other character's history")
    print("  |cffffff00/apm ignore 12345|r    stop counting a spell ID")
    print("  |cffffff00/apm unignore 12345|r  count it again")
    print("  |cffffff00/apm reset|r           clear the live window and the session")
    print("  |cffffff00/apm force|r           feed synthetic casts in, to see it move")
    print("  |cffffff00/apm test|r            run the test suite")
end

function APM:HandleSlashCommand(msg)
    msg = strtrim(msg or ""):lower()

    -- Exact matches first, then longer prefixes, then patterns. A pattern
    -- like "^color%s*(.*)$" placed early would swallow everything after it.
    if msg == "" or msg == "toggle" then
        self:ToggleHUD()

    elseif msg == "show" then
        self:ToggleHUD(true)

    elseif msg == "hide" then
        self:ToggleHUD(false)

    elseif msg == "lock" then
        self.db.hudLocked = not self.db.hudLocked
        self:Print("display locked: %s", OnOff(self.db.hudLocked))
        self:ApplyHUDSettings()

    elseif msg == "unlock" then
        self.db.hudLocked = false
        self:Print("display locked: %s", OnOff(false))
        self:ApplyHUDSettings()

    elseif msg == "bg" or msg == "background" then
        self.db.hudBackground = not self.db.hudBackground
        self:Print("background: %s", OnOff(self.db.hudBackground))
        self:ApplyHUDSettings()

    elseif msg == "avg" or msg == "average" then
        self.db.hudShowAverage = not self.db.hudShowAverage
        self:Print("average shown: %s", OnOff(self.db.hudShowAverage))
        self:ApplyHUDSettings()

    elseif msg == "mode" then
        local next_ = self.db.hudDisplayMode == "live" and "average" or "live"
        self:SetDisplayMode(next_)
        self:Print("big number: %s", next_ == "live"
            and "|cff44ff44live|r, the rolling window"
            or  "|cff44ff44average|r, the fight so far")

    elseif msg == "mode live" or msg == "mode rolling" then
        self:SetDisplayMode("live")
        self:Print("big number: live, the rolling window.")

    elseif msg == "mode average" or msg == "mode avg" then
        self:SetDisplayMode("average")
        self:Print("big number: average of the fight so far.")

    elseif msg == "history" or msg == "fights" then
        self:ToggleHistory()

    elseif msg == "timeline" or msg == "graph" then
        self:ToggleHistory(true)
        self:ShowTimelineFor(nil)

    elseif msg == "config" or msg == "options" or msg == "settings" then
        self:OpenSettings()

    elseif msg == "what" or msg == "counts" then
        self:Print("what counts as an action:")
        print("  " .. self.ACTION_DEFINITION)

    elseif msg == "dbg" or msg == "debug" then
        self:PrintDiagnostics()

    elseif msg == "spells" then
        self:PrintSpellUsage()

    elseif msg == "size" or msg == "storage" then
        self:PrintStorage()

    elseif msg == "purge" then
        local n, bytes = self:PurgeCharacters("me")
        self:Print("cleared this character's history, %d entry, about %s freed.",
            n, self:FormatBytes(bytes))

    elseif msg == "purge others" then
        local n, bytes = self:PurgeCharacters("others")
        self:Print("cleared %d other character(s), about %s freed.",
            n, self:FormatBytes(bytes))

    elseif msg == "purge all" then
        local n, bytes = self:PurgeCharacters("all")
        self:Print("cleared every character, %d in total, about %s freed.",
            n, self:FormatBytes(bytes))

    elseif msg == "reset" then
        self:ResetTracking()
        self:Print("live window and session cleared.")

    elseif msg == "force" or msg == "test force" then
        self:ForceDemo()

    elseif msg == "test" then
        if self.RunTests then
            self:RunTests()
        else
            self:Print("test suite is not loaded.")
        end

    elseif msg == "color" or msg == "colour" then
        self:OpenColorPicker()

    elseif msg == "color class" or msg == "colour class" then
        self:SetColorMode("class")
        self:Print("colour follows the class colour.")

    elseif msg == "color apm" or msg == "colour apm" or msg == "color threshold" then
        self:SetColorMode("threshold")
        self:Print("colour follows the APM, below %d and above %d.",
            self.db.thresholdLow, self.db.thresholdHigh)

    elseif msg:match("^colou?r%s+(.+)$") then
        local rest = msg:match("^colou?r%s+(.+)$")
        local r, g, b = self:ParseColor(rest)
        if r then
            self:SetColor(r, g, b)
            self:Print("colour set to |cff%02x%02x%02xthis|r.",
                r * 255, g * 255, b * 255)
        else
            self:Print("could not read a colour from %q. Try \"255 128 0\" or \"ff8000\".",
                rest)
        end

    elseif msg:match("^window%s+([%d%.]+)$") then
        local secs = tonumber(msg:match("^window%s+([%d%.]+)$"))
        if secs and secs >= 3 and secs <= 120 then
            self.db.rollingWindow = secs
            self:Print("live window is now %d seconds.", secs)
        else
            self:Print("window must be between 3 and 120 seconds.")
        end

    elseif msg:match("^scale%s+([%d%.]+)$") then
        local scale = tonumber(msg:match("^scale%s+([%d%.]+)$"))
        if scale and scale >= 0.5 and scale <= 3 then
            self.db.hudScale = scale
            self:ApplyHUDSettings()
            self:Print("scale is now %.2f.", scale)
        else
            self:Print("scale must be between 0.5 and 3.")
        end

    elseif msg:match("^ignore%s+(%d+)$") then
        local id = tonumber(msg:match("^ignore%s+(%d+)$"))
        self.db.ignoreList[id] = true
        local name = self:SpellName(id)
        self:Print("ignoring %s (%d).", name, id)

    elseif msg:match("^unignore%s+(%d+)$") then
        local id = tonumber(msg:match("^unignore%s+(%d+)$"))
        self.db.ignoreList[id] = nil
        local name = self:SpellName(id)
        self:Print("counting %s (%d) again.", name, id)

    else
        self:PrintHelp()
    end
end

--- Opens the Blizzard settings panel on our category.
function APM:OpenSettings()
    if self.settingsCategory and Settings and Settings.OpenToCategory then
        Settings.OpenToCategory(self.settingsCategory:GetID())
    else
        self:Print("settings panel is not available, use the slash commands.")
    end
end

-- ── Diagnostics ──────────────────────────────────────────────────────────────

--- Prints the raw inputs and the resolved decision behind the current figure.
--- Remote debugging without this is guesswork.
function APM:PrintDiagnostics()
    local now = GetTime()
    local tr  = self.tr

    self:Print("diagnostics, version %s", self.VERSION)
    print(string.format("  character      %s", tostring(self:CharKey())))
    print(string.format("  window         %.0f s, %d actions in it",
        self.db.rollingWindow, self:CountSince(now - self.db.rollingWindow)))
    print(string.format("  live APM       %.1f", self:RollingAPM(now)))
    print(string.format("  ring buffer    %d of %d slots used, head at %d",
        tr.count, self.RING_SIZE, tr.head))
    print(string.format("  session        %d actions over %.0f s, %.1f APM",
        tr.sessionActions, now - tr.sessionStart, self:SessionAPM(now)))

    for _, kind in ipairs({ "combat", "encounter", "challenge" }) do
        local seg = self.segments[kind]
        if seg then
            print(string.format("  %-14s %s, %.0f s, %d actions, %.1f APM%s",
                kind, seg.name or "?", (seg.endTime or now) - seg.startTime,
                seg.actions, self:SegmentAPM(seg, now),
                seg.pendingEnd and ", ending" or ""))
        else
            print(string.format("  %-14s none active", kind))
        end
    end

    local ignored = 0
    for _ in pairs(self.db.ignoreList) do ignored = ignored + 1 end
    print(string.format("  ignored spells %d user entries, %d built in",
        ignored, self.BUILTIN_IGNORED_COUNT or 0))
    print(string.format("  dropped        %d repeats, %d ignored casts",
        tr.droppedRepeat, tr.droppedIgnored))

    local chr = self:GetCharDB()
    print(string.format("  history        %d fights stored, cap %d",
        chr and #chr.fights or 0, self.db.maxFights))
    print(string.format("  colour         mode %s", self.db.colorMode))
end

--- What the addon is actually storing, per character, with an estimate of
--- what it weighs. Growth is capped, but a cap nobody can see is a cap nobody
--- believes.
function APM:PrintStorage()
    local total = self:EstimateSize(self.db)
    local me    = self:CharKey()

    self:Print("stored data, about %s in total", self:FormatBytes(total))

    local rows = {}
    for key, chr in pairs(self.db.chars or {}) do
        local fights = (type(chr.fights) == "table") and #chr.fights or 0
        local timelines, events = 0, 0
        if type(chr.fights) == "table" then
            for _, f in ipairs(chr.fights) do
                if f.ts then
                    timelines = timelines + 1
                    events = events + #f.ts
                end
            end
        end
        rows[#rows + 1] = {
            key = key, fights = fights, timelines = timelines,
            events = events, bytes = self:EstimateSize(chr),
        }
    end

    table.sort(rows, function(a, b) return a.bytes > b.bytes end)

    for _, r in ipairs(rows) do
        print(string.format("  %-24s %4d fights  %2d timelines  %6d casts  %9s%s",
            r.key, r.fights, r.timelines, r.events, self:FormatBytes(r.bytes),
            r.key == me and "  |cff33ccffthis character|r" or ""))
    end
    if #rows == 0 then
        print("  nothing stored yet")
    end

    print(string.format("  caps: %d fights and %d timelines per character, "
        .. "no timeline past %d casts in one fight",
        self.db.maxFights, self.db.maxTimelines, self.db.maxStoredTimelineEvents))

    local hk = self.housekeeping
    if hk then
        print(string.format("  cleared on login: %d characters, %d timelines, %d fights",
            hk.chars, hk.timelines, hk.fights))
    end
    print("  |cffffff00/apm purge others|r removes every character but this one")
end

--- Every spell that produced an action this session, most used first. This is
--- the list the ignore denylist should be built from — guessing which hidden
--- trigger spells fire SUCCEEDED does not work.
function APM:PrintSpellUsage()
    local tr = self.tr
    local list = {}
    for id, count in pairs(tr.spellCounts) do
        list[#list + 1] = { id = id, count = count }
    end
    if #list == 0 then
        self:Print("no casts recorded this session yet.")
        return
    end
    table.sort(list, function(a, b) return a.count > b.count end)

    self:Print("spells seen this session:")
    for i = 1, math.min(#list, 30) do
        local e = list[i]
        local flag = self:IsIgnored(e.id) and " |cffff4444ignored|r" or ""
        print(string.format("  %5d x %6d  %s%s",
            e.count, e.id, self:SpellName(e.id), flag))
    end
    if #list > 30 then
        print(string.format("  and %d more", #list - 30))
    end
end

--- Spell name lookup that survives the API moving around between patches.
function APM:SpellName(spellID)
    if C_Spell and C_Spell.GetSpellInfo then
        local info = C_Spell.GetSpellInfo(spellID)
        if info and info.name then return info.name end
    end
    if GetSpellInfo then
        local name = GetSpellInfo(spellID)
        if name then return name end
    end
    return "spell " .. tostring(spellID)
end

function APM:SpellIcon(spellID)
    if C_Spell and C_Spell.GetSpellTexture then
        local tex = C_Spell.GetSpellTexture(spellID)
        if tex then return tex end
    end
    if GetSpellTexture then
        local tex = GetSpellTexture(spellID)
        if tex then return tex end
    end
    return "Interface\\Icons\\INV_Misc_QuestionMark"
end
